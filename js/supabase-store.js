/*
 * Supabase adapter for the cheetahs-club project. Plain fetch (XHR if fetch
 * is missing). No supabase-js. Renderers poll; a Realtime socket is optional
 * and never required for a switch to land.
 *
 * Reads use the publishable key (anon). Admin writes use the club admin's
 * access token. Anonymous renderers may call returnToLogos, and the
 * automatic-ad RPCs. returnToLogos only sets a finished manual video back
 * to Logos + Score. The automatic RPCs only start or advance that ground's
 * own playlist.
 */
(function (global) {
  var SESSION_KEY = "pulseplay.supabaseSession";
  var BUCKET = "pulseplay-assets";

  function createSupabaseStore(runtime) {
    var base = String(runtime.supabaseUrl || "").replace(/\/$/, "");
    var key = runtime.supabaseKey;
    var pollMs = runtime.pollMs || 2000;
    var loaded = false;
    var saveQueue = [];
    var saveActive = false;
    var saveGeneration = 0;
    var adsRpcAvailable = true;
    var socketOpen = false;
    var REALTIME_THROTTLE_MS = 2000;
    var realtimeAt = 0;
    var realtimeTimer = null;

    /*
     * PostgREST treats an unknown query param as a column filter.
     * On this project, /rest/v1/pp_grounds?_=1730000000000 is HTTP 400
     * PGRST100, and ?_=eq.1 is HTTP 400 42703 "column pp_grounds._ does
     * not exist". A cache-busting `_=` (or ppbust) must not be added to
     * /rest/v1/ URLs. GET/HEAD still bypass the WebView cache with
     * cache:no-store plus Cache-Control and Pragma. Other GET/HEAD URLs
     * can take `_=<timestamp>`.
     */
    function cacheBustUrl(url) {
      var hash = "";
      var baseUrl = String(url || "");
      var cut = baseUrl.indexOf("#");
      var stamp = String(new Date().getTime());
      if (cut !== -1) {
        hash = baseUrl.substring(cut);
        baseUrl = baseUrl.substring(0, cut);
      }
      return baseUrl + (baseUrl.indexOf("?") === -1 ? "?" : "&") + "_=" + stamp + hash;
    }

    function request(path, options, callback) {
      var opts = options || {};
      var headers = opts.headers || {};
      var method = String(opts.method || "GET").toUpperCase();
      var url = path.indexOf("http") === 0 ? path : base + path;
      var body = opts.body;
      var token = opts.token || key;
      var read = method === "GET" || method === "HEAD";
      var init;
      headers.apikey = key;
      if (!headers.Authorization) headers.Authorization = "Bearer " + token;
      if (read) {
        headers["Cache-Control"] = "no-cache";
        headers.Pragma = "no-cache";
        if (url.indexOf("/rest/v1/") === -1) url = cacheBustUrl(url);
      }
      if (global.fetch) {
        init = {
          method: method,
          headers: headers,
          body: body
        };
        if (read) init.cache = "no-store";
        global.fetch(url, init).then(function (response) {
          response.text().then(function (text) {
            var parsed = null;
            if (text) {
              try { parsed = JSON.parse(text); } catch (e) { parsed = text; }
            }
            if (!response.ok) {
              var error = new Error(errorText(parsed, response.status));
              error.status = response.status;
              callback(error);
              return;
            }
            callback(null, parsed);
          });
        }).catch(function (err) {
          callback(err);
        });
        return;
      }
      var xhr = new XMLHttpRequest();
      xhr.open(method, url, true);
      var name;
      for (name in headers) {
        if (headers.hasOwnProperty(name)) xhr.setRequestHeader(name, headers[name]);
      }
      xhr.onreadystatechange = function () {
        var parsed;
        if (xhr.readyState !== 4) return;
        parsed = null;
        if (xhr.responseText) {
          try { parsed = JSON.parse(xhr.responseText); } catch (e2) { parsed = xhr.responseText; }
        }
        if (xhr.status < 200 || xhr.status >= 300) {
          var error = new Error(errorText(parsed, xhr.status));
          error.status = xhr.status;
          callback(error);
          return;
        }
        callback(null, parsed);
      };
      xhr.send(body || null);
    }

    function errorText(parsed, status) {
      if (parsed && parsed.message) return parsed.message;
      if (parsed && parsed.error_description) return parsed.error_description;
      if (parsed && parsed.msg) return parsed.msg;
      return "Supabase request failed (" + status + ").";
    }

    function rest(path, method, token, body, prefer, callback) {
      var headers = { Accept: "application/json" };
      if (prefer) headers.Prefer = prefer;
      if (body !== undefined && body !== null) headers["Content-Type"] = "application/json";
      request("/rest/v1/" + path, {
        method: method,
        token: token,
        headers: headers,
        body: body === undefined || body === null ? null : JSON.stringify(body)
      }, callback);
    }

    function readSession() {
      var raw;
      try { raw = global.localStorage.getItem(SESSION_KEY); }
      catch (e) { return null; }
      if (!raw) return null;
      try { return JSON.parse(raw); }
      catch (e2) { return null; }
    }

    function writeSession(session) {
      try {
        if (!session) global.localStorage.removeItem(SESSION_KEY);
        else global.localStorage.setItem(SESSION_KEY, JSON.stringify(session));
      } catch (e) {}
    }

    function sessionFromAuth(data) {
      return {
        access_token: data.access_token,
        refresh_token: data.refresh_token,
        expires_at: new Date().getTime() + ((data.expires_in || 3600) * 1000),
        email: data.user && data.user.email,
        user_id: data.user && data.user.id
      };
    }

    function adoptSession(session, callback) {
      var expiresAt;
      if (!session || !session.access_token) {
        writeSession(null);
        if (callback) callback(null);
        return;
      }
      expiresAt = session.expires_at || 0;
      if (expiresAt && expiresAt < 100000000000) expiresAt = expiresAt * 1000;
      if (!expiresAt) expiresAt = new Date().getTime() + 3600 * 1000;
      writeSession({
        access_token: session.access_token,
        refresh_token: session.refresh_token,
        expires_at: expiresAt,
        email: session.user && session.user.email,
        user_id: session.user && session.user.id
      });
      if (callback) callback(null);
    }

    // Club role only. Pulse Play-only admins are checked against pp_admins
    // in the dashboard and are not given a Cheetahs profiles.role of admin.
    function fetchRole(callback) {
      getSession(function (session) {
        if (!session || !session.user_id) {
          callback(new Error("Sign in before checking the club role."));
          return;
        }
        rest("profiles?id=eq." + encodeURIComponent(session.user_id) + "&select=role", "GET", session.access_token, null, null, function (err, rows) {
          if (err) { callback(err); return; }
          callback(null, rows && rows[0] ? rows[0].role : "");
        });
      });
    }

    function refresh(session, callback) {
      request("/auth/v1/token?grant_type=refresh_token", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ refresh_token: session.refresh_token })
      }, function (err, data) {
        if (err) { writeSession(null); callback(err); return; }
        var next = sessionFromAuth(data);
        writeSession(next);
        callback(null, next);
      });
    }

    function getSession(callback) {
      var bridge = global.PulsePlaySupabase;
      var session;
      if (bridge && bridge.ready && bridge.ready() && bridge.currentSession) {
        bridge.currentSession(function (live) {
          if (!live || !live.access_token) { callback(null); return; }
          adoptSession(live, function () { callback(readSession()); });
        });
        return;
      }
      session = readSession();
      if (!session) { callback(null); return; }
      if (session.expires_at > new Date().getTime() + 60000) { callback(session); return; }
      refresh(session, function (err, next) {
        if (err) callback(null);
        else callback(next);
      });
    }

    function withToken(callback) {
      getSession(function (session) {
        if (!session) {
          callback(new Error("Sign in as a club admin before changing overlays."));
          return;
        }
        callback(null, session.access_token);
      });
    }

    function publicUrl(storagePath) {
      return base + "/storage/v1/object/public/" + BUCKET + "/" + storagePath;
    }

    function displaySrc(row) {
      if (!row.storage_path) return "";
      if (row.storage_path.indexOf("http") === 0) return row.storage_path;
      return publicUrl(row.storage_path);
    }

    function assemble(settingsRows, assetRows, groundRows, linkRows) {
      var settings = (settingsRows && settingsRows[0]) || {};
      var assets = [];
      var grounds = [];
      var byGround = {};
      var i;
      var row;
      var ground;
      for (i = 0; i < (assetRows || []).length; i++) {
        row = assetRows[i];
        assets.push({
          id: row.id,
          kind: row.kind,
          label: row.label,
          description: row.description || "",
          src: displaySrc(row),
          storage_path: row.storage_path,
          mime: row.mime,
          size: row.size,
          logo_type: row.logo_type,
          auto_return: row.auto_return,
          media_type: row.kind === "ad" ? (row.media_type === "image" ? "image" : "video") : null,
          logo_scale: row.kind === "logo" && row.logo_scale != null ? Number(row.logo_scale) : null,
          duration_seconds: row.kind === "ad" && row.duration_seconds != null ? Number(row.duration_seconds) : null,
          created_at: row.created_at
        });
      }
      for (i = 0; i < (groundRows || []).length; i++) {
        row = groundRows[i];
        ground = {
          id: row.id,
          name: row.name,
          short_link: row.short_link,
          resolved_url: row.resolved_url,
          device: row.device,
          mode: row.mode,
          active_ad: row.active_ad_id,
          score_url: row.score_url,
          logos: {
            age_group_sponsor: row.logo_age_id || "",
            tournament: row.logo_tournament_id || "",
            cricketcraze: row.logo_cricketcraze_id || ""
          },
          ad_ids: [],
          layout: row.layout || null,
          external_video_audio: row.external_video_audio === true,
          score_overlays: row.score_overlays || [],
          show_subscribe_ticker: row.show_subscribe_ticker !== false,
          ticker_trigger_at: row.ticker_trigger_at || null,
          updated_at: row.updated_at,
          ad_started_at: row.ad_started_at || null,
          expires_at: row.expires_at || null,
          auto_ads_loaded: Object.prototype.hasOwnProperty.call(row, "auto_ads_enabled"),
          auto_ads_enabled: row.auto_ads_enabled === true,
          auto_ad_run_id: row.auto_ad_run_id || null,
          auto_ad_index: row.auto_ad_index == null ? null : row.auto_ad_index,
          auto_ad_run_kind_loaded: Object.prototype.hasOwnProperty.call(row, "auto_ad_run_kind"),
          auto_ad_run_kind: row.auto_ad_run_kind || null,
          auto_ad_cycle: Object.prototype.hasOwnProperty.call(row, "auto_ad_cycle") && row.auto_ad_cycle != null ? row.auto_ad_cycle : null,
          auto_ad_cycles: Object.prototype.hasOwnProperty.call(row, "auto_ad_cycles") && row.auto_ad_cycles != null ? row.auto_ad_cycles : null
        };
        byGround[ground.id] = ground;
        grounds.push(ground);
      }
      for (i = 0; i < (linkRows || []).length; i++) {
        row = linkRows[i];
        ground = byGround[row.ground_id];
        if (ground) ground.ad_ids.push(row.asset_id);
      }
      return {
        version: 3,
        poll_ms: settings.poll_ms || pollMs,
        auto_return_on_end: settings.auto_return_on_end !== false,
        ticker_enabled: settings.ticker_enabled !== false,
        ticker_interval_seconds: settings.ticker_interval_seconds || 600,
        ticker_duration_seconds: settings.ticker_duration_seconds || 20,
        ticker_messages: settings.ticker_messages || null,
        assets: assets,
        grounds: grounds
      };
    }

    function read(callback) {
      var pending = 4;
      var failed = false;
      var bag = {};
      var gen = saveGeneration;
      function done(name, rows) {
        if (failed) return;
        bag[name] = rows || [];
        pending -= 1;
        if (pending === 0) {
          loaded = true;
          callback(null, assemble(bag.settings, bag.assets, bag.grounds, bag.links), "supabase", gen);
        }
      }
      function fail(err) {
        if (failed) return;
        failed = true;
        callback(err);
      }
      rest("pp_settings?select=*", "GET", key, null, null, function (err, rows) {
        if (err) fail(err); else done("settings", rows);
      });
      rest("pp_assets?select=*&order=created_at.asc", "GET", key, null, null, function (err, rows) {
        if (err) fail(err); else done("assets", rows);
      });
      rest("pp_grounds?select=*&order=name.asc", "GET", key, null, null, function (err, rows) {
        if (err) fail(err); else done("grounds", rows);
      });
      rest("pp_ground_ads?select=*&order=position.asc", "GET", key, null, null, function (err, rows) {
        if (err) fail(err); else done("links", rows);
      });
    }

    function emptyToNull(value) {
      return value ? value : null;
    }

    function enqueueSave(task, callback) {
      saveGeneration += 1;
      saveQueue.push({ task: task, callback: callback });
      pumpSaves();
    }

    function pumpSaves() {
      var job;
      if (saveActive || !saveQueue.length) return;
      saveActive = true;
      job = saveQueue.shift();
      job.task(function () {
        var args = arguments;
        saveActive = false;
        if (job.callback) job.callback.apply(null, args);
        pumpSaves();
      });
    }

    function isSaving() {
      return saveActive || saveQueue.length > 0;
    }

    function currentSaveGeneration() {
      return saveGeneration;
    }

    function realtimeOpen() {
      return socketOpen;
    }

    /*
     * A full-config write used to DELETE every pp_ground_ads row for every
     * ground, then insert them again. A stalled request died after the
     * DELETE and left all 8 grounds with no ads. That path now requires
     * an explicit bulk flag, refuses an empty or unloaded copy, and
     * replaces each ground's ads in its own call.
     */
    function write(doc, options, callback) {
      if (typeof options === "function") {
        callback = options;
        options = {};
      }
      options = options || {};
      if (!options.bulk) {
        callback(new Error("Full-config save is only for an explicit bulk action. Nothing was deleted."));
        return;
      }
      if (!liveCopy(doc) || !doc.grounds.length || !doc.assets.length) {
        callback(new Error("Config is empty, not loaded, or not from Supabase. Nothing was deleted."));
        return;
      }
      enqueueSave(function (done) {
        withToken(function (err, token) {
          var assets = [];
          var grounds = [];
          var assetIds = [];
          var groundIds = [];
          var i;
          var asset;
          var ground;
          if (err) { done(err); return; }
          if (!liveCopy(doc) || !doc.grounds.length || !doc.assets.length) {
            done(new Error("Config is empty, not loaded, or not from Supabase. Nothing was deleted."));
            return;
          }
          for (i = 0; i < doc.assets.length; i++) {
            asset = doc.assets[i];
            if (!asset || !asset.id) continue;
            assetIds.push(asset.id);
            assets.push(assetRow(asset));
          }
          for (i = 0; i < doc.grounds.length; i++) {
            ground = doc.grounds[i];
            if (!ground || !ground.id) continue;
            groundIds.push(ground.id);
            grounds.push(groundRow(ground, true));
          }
          if (!assetIds.length || !groundIds.length) {
            done(new Error("Refusing a full save with nothing to keep. Nothing was deleted."));
            return;
          }
          rest("pp_settings?on_conflict=id", "POST", token, [settingsRow(doc)], "resolution=merge-duplicates,return=minimal", function (settingsErr) {
            if (settingsErr) { done(settingsErr); return; }
            upsert("pp_assets", assets, token, function (assetErr) {
              if (assetErr) { done(assetErr); return; }
              upsert("pp_grounds", grounds, token, function (groundErr) {
                if (groundErr) { done(groundErr); return; }
                writeAdsAt(0);
              });
            });
          });
          function writeAdsAt(index) {
            var item;
            if (index >= doc.grounds.length) {
              removeMissing("pp_grounds", groundIds, token, function (delGroundErr) {
                if (delGroundErr) { done(delGroundErr); return; }
                removeMissing("pp_assets", assetIds, token, function (delAssetErr) {
                  if (delAssetErr) done(delAssetErr);
                  else done(null, doc, "supabase");
                });
              });
              return;
            }
            item = doc.grounds[index];
            if (!item || !item.id || !item.ad_ids || !item.ad_ids.length) {
              writeAdsAt(index + 1);
              return;
            }
            setGroundAds(item.id, item.ad_ids, token, function (linkErr) {
              if (linkErr) { done(linkErr); return; }
              writeAdsAt(index + 1);
            });
          }
        });
      }, callback);
    }

    function liveCopy(doc) {
      if (!loaded) return false;
      if (!doc || !doc.grounds || !doc.assets) return false;
      if (doc.adapter && doc.adapter !== "supabase") return false;
      return true;
    }

    function settingsRow(doc) {
      return {
        id: 1,
        poll_ms: doc.poll_ms || pollMs,
        auto_return_on_end: doc.auto_return_on_end !== false,
        ticker_enabled: doc.ticker_enabled !== false,
        ticker_interval_seconds: doc.ticker_interval_seconds || 600,
        ticker_duration_seconds: doc.ticker_duration_seconds || 20,
        ticker_messages: doc.ticker_messages || null
      };
    }

    function assetRow(asset) {
      return {
        id: asset.id,
        kind: asset.kind,
        label: asset.label,
        description: asset.description || "",
        storage_path: asset.storage_path,
        mime: asset.mime || null,
        size: asset.size || null,
        logo_type: asset.logo_type || null,
        media_type: asset.kind === "ad" ? (asset.media_type === "image" ? "image" : "video") : null,
        auto_return: asset.kind === "ad" && asset.media_type !== "image" ? asset.auto_return !== false : null,
        logo_scale: asset.kind === "logo" && asset.logo_scale != null ? asset.logo_scale : null,
        duration_seconds: asset.kind === "ad" && asset.duration_seconds != null ? asset.duration_seconds : null,
        created_at: asset.created_at
      };
    }

    function groundRow(ground, live) {
      var row = {
        id: ground.id,
        name: ground.name,
        short_link: ground.short_link,
        resolved_url: ground.resolved_url,
        device: ground.device,
        score_url: ground.score_url,
        logo_age_id: emptyToNull(ground.logos && ground.logos.age_group_sponsor),
        logo_tournament_id: emptyToNull(ground.logos && ground.logos.tournament),
        logo_cricketcraze_id: emptyToNull(ground.logos && ground.logos.cricketcraze),
        layout: ground.layout || null,
        external_video_audio: ground.external_video_audio === true,
        score_overlays: ground.score_overlays || [],
        show_subscribe_ticker: ground.show_subscribe_ticker !== false,
        ticker_trigger_at: ground.ticker_trigger_at || null
      };
      if (ground.auto_ads_loaded) {
        row.auto_ads_enabled = ground.auto_ads_enabled === true;
      }
      if (live) {
        row.mode = ground.mode || "logos_score";
        row.active_ad_id = emptyToNull(ground.active_ad);
        row.updated_at = ground.updated_at;
        if (ground.auto_ads_loaded) {
          row.auto_ad_run_id = ground.auto_ad_run_id || null;
          row.auto_ad_index = ground.auto_ad_index == null ? null : ground.auto_ad_index;
        }
        if (ground.auto_ad_run_kind_loaded) {
          row.auto_ad_run_kind = ground.auto_ad_run_kind || null;
        }
      }
      return row;
    }

    function groundFromRow(row, adIds) {
      return {
        id: row.id,
        name: row.name,
        short_link: row.short_link,
        resolved_url: row.resolved_url,
        device: row.device,
        mode: row.mode,
        active_ad: row.active_ad_id,
        score_url: row.score_url,
        logos: {
          age_group_sponsor: row.logo_age_id || "",
          tournament: row.logo_tournament_id || "",
          cricketcraze: row.logo_cricketcraze_id || ""
        },
        ad_ids: adIds || [],
        layout: row.layout || null,
        external_video_audio: row.external_video_audio === true,
        score_overlays: row.score_overlays || [],
        show_subscribe_ticker: row.show_subscribe_ticker !== false,
        ticker_trigger_at: row.ticker_trigger_at || null,
        updated_at: row.updated_at,
        ad_started_at: row.ad_started_at || null,
        expires_at: row.expires_at || null,
        auto_ads_loaded: Object.prototype.hasOwnProperty.call(row, "auto_ads_enabled"),
        auto_ads_enabled: row.auto_ads_enabled === true,
        auto_ad_run_id: row.auto_ad_run_id || null,
        auto_ad_index: row.auto_ad_index == null ? null : row.auto_ad_index,
        auto_ad_run_kind_loaded: Object.prototype.hasOwnProperty.call(row, "auto_ad_run_kind"),
        auto_ad_run_kind: row.auto_ad_run_kind || null,
        auto_ad_cycle: Object.prototype.hasOwnProperty.call(row, "auto_ad_cycle") && row.auto_ad_cycle != null ? row.auto_ad_cycle : null,
        auto_ad_cycles: Object.prototype.hasOwnProperty.call(row, "auto_ad_cycles") && row.auto_ad_cycles != null ? row.auto_ad_cycles : null
      };
    }

    function writeGround(ground, options, callback) {
      if (typeof options === "function") {
        callback = options;
        options = {};
      }
      options = options || {};
      if (!ground || !ground.id) {
        callback(new Error("Saved 0 rows. This ground has no id."));
        return;
      }
      if (!loaded) {
        callback(new Error("Config is not loaded from Supabase. Nothing was deleted."));
        return;
      }
      enqueueSave(function (done) {
        withToken(function (err, token) {
          if (err) { done(err); return; }
          rest("pp_grounds?on_conflict=id", "POST", token, [groundRow(ground, !!options.live)], "resolution=merge-duplicates,return=representation", function (saveErr, rows) {
            if (saveErr) { done(saveErr); return; }
            if (!rows || !rows.length) {
              done(new Error("Saved 0 rows. This account may not be allowed to update " + (ground.name || ground.id) + "."));
              return;
            }
            if (!ground.ad_ids) {
              done(null, groundFromRow(rows[0], []), rows.length);
              return;
            }
            setGroundAds(ground.id, ground.ad_ids, token, function (linkErr) {
              if (linkErr) { done(linkErr); return; }
              done(null, groundFromRow(rows[0], ground.ad_ids), rows.length);
            });
          });
        });
      }, callback);
    }

    function writeSettings(doc, callback) {
      if (!loaded || !doc) {
        callback(new Error("Config is not loaded from Supabase. Nothing was saved."));
        return;
      }
      enqueueSave(function (done) {
        withToken(function (err, token) {
          if (err) { done(err); return; }
          rest("pp_settings?on_conflict=id", "POST", token, [settingsRow(doc)], "resolution=merge-duplicates,return=minimal", function (saveErr) {
            if (saveErr) done(saveErr);
            else done(null, doc, "supabase");
          });
        });
      }, callback);
    }

    function writeAssets(assets, callback) {
      var rows = [];
      var i;
      if (!loaded) {
        callback(new Error("Config is not loaded from Supabase. Nothing was saved."));
        return;
      }
      for (i = 0; i < (assets || []).length; i++) {
        if (assets[i] && assets[i].id) rows.push(assetRow(assets[i]));
      }
      if (!rows.length) { callback(null); return; }
      enqueueSave(function (done) {
        withToken(function (err, token) {
          if (err) { done(err); return; }
          upsert("pp_assets", rows, token, function (saveErr) {
            if (saveErr) done(saveErr);
            else done(null, rows.length);
          });
        });
      }, callback);
    }

    function deleteAsset(id, callback) {
      if (!loaded || !id) {
        callback(new Error("Config is not loaded from Supabase. Nothing was deleted."));
        return;
      }
      enqueueSave(function (done) {
        withToken(function (err, token) {
          if (err) { done(err); return; }
          rest("pp_assets?id=eq." + encodeURIComponent(id), "DELETE", token, null, "return=minimal", function (delErr) {
            if (delErr) done(delErr);
            else done(null);
          });
        });
      }, callback);
    }

    function deleteGround(id, callback) {
      if (!loaded || !id) {
        callback(new Error("Config is not loaded from Supabase. Nothing was deleted."));
        return;
      }
      enqueueSave(function (done) {
        withToken(function (err, token) {
          if (err) { done(err); return; }
          rest("pp_grounds?id=eq." + encodeURIComponent(id), "DELETE", token, null, "return=minimal", function (delErr) {
            if (delErr) done(delErr);
            else done(null);
          });
        });
      }, callback);
    }

    function returnToLogos(groundId, adId, seenAt, callback) {
      rest("rpc/pulseplay_return_to_logos", "POST", key, {
        p_ground_id: groundId,
        p_ad_id: adId,
        p_seen_at: seenAt
      }, null, function (err, changed) {
        if (err) { callback(err); return; }
        callback(null, changed === true);
      });
    }

    function autoAdCall(name, args, callback) {
      rest("rpc/" + name, "POST", key, args, null, function (err, body) {
        if (err) { callback(err); return; }
        callback(null, body && typeof body === "object" ? body : {});
      });
    }

    function autoAdPreroll(groundId, callback) {
      autoAdCall("pp_auto_ad_preroll", { p_ground_id: groundId }, callback || function () {});
    }

    function autoAdInnings(groundId, matchKey, callback) {
      autoAdCall("pp_auto_ad_innings", {
        p_ground_id: groundId,
        p_match_key: matchKey
      }, callback || function () {});
    }

    function autoAdPostGame(groundId, matchKey, callback) {
      autoAdCall("pp_auto_ad_post_game", {
        p_ground_id: groundId,
        p_match_key: matchKey
      }, callback || function () {});
    }

    function autoAdAdvance(groundId, adId, seenAt, callback) {
      autoAdCall("pp_auto_ad_advance", {
        p_ground_id: groundId,
        p_ad_id: adId,
        p_seen_at: seenAt
      }, callback || function () {});
    }

    function upsert(table, rows, token, callback) {
      if (!rows.length) { callback(null); return; }
      rest(table + "?on_conflict=id", "POST", token, rows, "resolution=merge-duplicates,return=minimal", callback);
    }

    function quoteFilterValue(value) {
      return "\"" + String(value).replace(/\\/g, "\\\\").replace(/"/g, "\\\"") + "\"";
    }

    function quotedList(ids) {
      var parts = [];
      var i;
      for (i = 0; i < ids.length; i++) parts.push(encodeURIComponent(quoteFilterValue(ids[i])));
      return parts.join(",");
    }

    function cleanAdIds(assetIds) {
      var out = [];
      var i;
      var id;
      if (!assetIds) return null;
      for (i = 0; i < assetIds.length; i++) {
        id = assetIds[i];
        if (!id || out.indexOf(id) !== -1) continue;
        out.push(id);
      }
      return out;
    }

    function rpcMissing(err) {
      var msg = err && err.message ? String(err.message) : "";
      if (err && err.status === 404) return true;
      return msg.indexOf("Could not find the function") !== -1
        || msg.indexOf("PGRST202") !== -1
        || msg.indexOf("schema cache") !== -1;
    }

    /*
     * Before pp_set_ground_ads exists, keep every ad that should stay by
     * upserting first and only then deleting rows that are no longer in
     * the list. A cut-off request cannot leave the ground with zero ads.
     */
    function diffGroundAds(groundId, assetIds, token, callback) {
      var rows = [];
      var i;
      for (i = 0; i < assetIds.length; i++) {
        rows.push({ ground_id: groundId, asset_id: assetIds[i], position: i });
      }
      function deleteExtras() {
        var filter = "pp_ground_ads?ground_id=eq." + encodeURIComponent(groundId);
        if (assetIds.length) filter += "&asset_id=not.in.(" + quotedList(assetIds) + ")";
        rest(filter, "DELETE", token, null, "return=minimal", callback);
      }
      if (!rows.length) {
        deleteExtras();
        return;
      }
      rest("pp_ground_ads?on_conflict=ground_id,asset_id", "POST", token, rows, "resolution=merge-duplicates,return=minimal", function (err) {
        if (err) { callback(err); return; }
        deleteExtras();
      });
    }

    function setGroundAds(groundId, assetIds, token, callback) {
      var ids = cleanAdIds(assetIds);
      if (!loaded || !groundId) {
        callback(new Error("Config is not loaded from Supabase. Ads were not changed."));
        return;
      }
      if (!ids) { callback(null); return; }
      if (!adsRpcAvailable) {
        diffGroundAds(groundId, ids, token, callback);
        return;
      }
      rest("rpc/pp_set_ground_ads", "POST", token, {
        p_ground_id: groundId,
        p_asset_ids: ids
      }, null, function (err) {
        if (err && rpcMissing(err)) {
          adsRpcAvailable = false;
          diffGroundAds(groundId, ids, token, callback);
          return;
        }
        callback(err);
      });
    }

    function removeMissing(table, ids, token, callback) {
      if (!loaded || !ids || !ids.length) {
        callback(null);
        return;
      }
      rest(table + "?id=not.in.(" + quotedList(ids) + ")", "DELETE", token, null, "return=minimal", callback);
    }

    function subscribe(listener) {
      var stopped = false;
      var ws = null;
      var ref = 0;
      var beat = null;
      function send(topic, event, payload) {
        ref += 1;
        if (!ws || ws.readyState !== 1) return;
        ws.send(JSON.stringify({ topic: topic, event: event, payload: payload, ref: String(ref) }));
      }
      function connect() {
        var wsUrl;
        if (stopped || !global.WebSocket) return;
        wsUrl = base.replace(/^http/, "ws") + "/realtime/v1/websocket?apikey=" + encodeURIComponent(key) + "&vsn=1.0.0";
        try { ws = new global.WebSocket(wsUrl); }
        catch (e) { return; }
        ws.onopen = function () {
          socketOpen = true;
          send("realtime:pulseplay-grounds", "phx_join", {
            config: {
              broadcast: { self: false },
              presence: { key: "" },
              postgres_changes: [{ event: "*", schema: "public", table: "pp_grounds" }]
            },
            access_token: key
          });
        };
        ws.onmessage = function (event) {
          var msg;
          try { msg = JSON.parse(event.data); } catch (e) { return; }
          if (!msg || !msg.event || msg.event.indexOf("postgres_changes") === -1) return;
          scheduleRealtime();
        };
        ws.onclose = function () {
          socketOpen = false;
          if (!stopped) global.setTimeout(connect, 5000);
        };
      }
      function deliverRealtime() {
        read(function (err, doc, source, gen) {
          if (stopped || err || !doc) return;
          if (gen !== saveGeneration || saveActive || saveQueue.length) return;
          listener(null, doc, "realtime", gen);
        });
      }
      function scheduleRealtime() {
        var now = new Date().getTime();
        var wait;
        if (!realtimeAt || now - realtimeAt >= REALTIME_THROTTLE_MS) {
          realtimeAt = now;
          if (realtimeTimer) {
            global.clearTimeout(realtimeTimer);
            realtimeTimer = null;
          }
          deliverRealtime();
          return;
        }
        if (realtimeTimer) return;
        wait = REALTIME_THROTTLE_MS - (now - realtimeAt);
        realtimeTimer = global.setTimeout(function () {
          realtimeTimer = null;
          realtimeAt = new Date().getTime();
          deliverRealtime();
        }, wait);
      }
      connect();
      beat = global.setInterval(function () { send("phoenix", "heartbeat", {}); }, 25000);
      return function () {
        stopped = true;
        socketOpen = false;
        realtimeAt = 0;
        global.clearInterval(beat);
        if (realtimeTimer) {
          global.clearTimeout(realtimeTimer);
          realtimeTimer = null;
        }
        if (ws) {
          try { ws.close(); } catch (e) {}
        }
      };
    }

    function extOf(file) {
      var name = (file.name || "").toLowerCase();
      var dot = name.lastIndexOf(".");
      if (dot !== -1) return name.substring(dot);
      if ((file.type || "").indexOf("video/") === 0) return ".mp4";
      if (file.type === "image/jpeg" || file.type === "image/jpg") return ".jpg";
      if (file.type === "image/webp") return ".webp";
      if (file.type === "image/svg+xml") return ".svg";
      return ".png";
    }

    function putBlob(id, file, callback) {
      withToken(function (err, token) {
        var folder = file.adFolder || ((file.type || "").indexOf("video/") === 0 ? "ads" : "logos");
        var path = folder + "/" + id + extOf(file);
        if (err) { callback(err); return; }
        if (file.size > 50 * 1024 * 1024) {
          callback(new Error("This file is over 50 MB. The Supabase free plan rejects it. Compress it under 50 MB."));
          return;
        }
        request("/storage/v1/object/" + BUCKET + "/" + path, {
          method: "POST",
          token: token,
          headers: {
            "Content-Type": file.type || "application/octet-stream",
            "x-upsert": "true"
          },
          body: file
        }, function (uploadErr) {
          if (uploadErr) { callback(uploadErr); return; }
          callback(null, {
            src: publicUrl(path),
            storage_path: path,
            mime: file.type || "",
            size: file.size || 0
          });
        });
      });
    }

    function deleteBlob(storagePath, callback) {
      if (!storagePath || storagePath.indexOf("idb:") === 0 || storagePath.indexOf("assets/") === 0) {
        callback(null);
        return;
      }
      withToken(function (err, token) {
        if (err) { callback(err); return; }
        request("/storage/v1/object/" + BUCKET + "/" + storagePath, {
          method: "DELETE",
          token: token
        }, function (delErr) {
          callback(delErr);
        });
      });
    }

    function mediaUrl(src, callback) {
      if (!src) { callback(new Error("Missing media path.")); return; }
      callback(null, src);
    }

    function signIn(email, password, callback) {
      request("/auth/v1/token?grant_type=password", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ email: email, password: password })
      }, function (err, data) {
        if (err) { callback(err); return; }
        writeSession(sessionFromAuth(data));
        callback(null);
      });
    }

    function signOut(callback) {
      var session = readSession();
      writeSession(null);
      if (!session) { callback(null); return; }
      request("/auth/v1/logout", {
        method: "POST",
        token: session.access_token,
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ scope: "local" })
      }, function () { callback(null); });
    }

    function reset(callback) {
      callback(new Error("Reset applies to the mock store. Supabase rows stay until an admin deletes them."));
    }

    return {
      read: read,
      write: write,
      writeGround: writeGround,
      writeSettings: writeSettings,
      writeAssets: writeAssets,
      deleteAsset: deleteAsset,
      deleteGround: deleteGround,
      isSaving: isSaving,
      saveGeneration: currentSaveGeneration,
      realtimeOpen: realtimeOpen,
      returnToLogos: returnToLogos,
      autoAdPreroll: autoAdPreroll,
      autoAdInnings: autoAdInnings,
      autoAdPostGame: autoAdPostGame,
      autoAdAdvance: autoAdAdvance,
      reset: reset,
      subscribe: subscribe,
      mediaUrl: mediaUrl,
      putBlob: putBlob,
      deleteBlob: deleteBlob,
      getSession: getSession,
      signIn: signIn,
      signOut: signOut,
      adoptSession: adoptSession,
      fetchRole: fetchRole
    };
  }

  if (!global.PulsePlayStore) global.PulsePlayStore = {};
  global.PulsePlayStore.createSupabaseStore = createSupabaseStore;
})(window);
