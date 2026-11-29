/*
 * Automatic ad rotation for one ground.
 * The automatic playlist is that ground's pp_ground_ads, in position order,
 * without the ad flyer. A manual play-all includes every selected ad.
 * An ad is the flyer when its label or description contains the word
 * "flyer", or "adflyer" once punctuation is removed. There is no tag
 * column. "Interval Flyer" matches. Sponsor file names do not.
 *
 * Pre-roll timing and the innings score check live in the database so a
 * closed laptop cannot miss them. This file is the renderer's copy of the
 * playlist rule and the score-url match key.
 */
(function (root, factory) {
  var api = factory();
  if (typeof module === "object" && module.exports) module.exports = api;
  if (root) root.PulsePlayAutoAds = api;
})(typeof window !== "undefined" ? window : this, function () {
  var HOLD_FALLBACK_SECONDS = 15;
  var STILL_HOLD_SECONDS = 5;
  var CHAIN_PAD_SECONDS = 2.5;

  function clean(value) {
    return String(value || "").replace(/^\s+|\s+$/g, "");
  }

  function isFlyer(asset) {
    var text = ((asset && asset.label) || "") + " " + ((asset && asset.description) || "");
    var words = " " + text.toLowerCase().replace(/[^a-z0-9]+/g, " ").replace(/^\s+|\s+$/g, "") + " ";
    var flat = text.toLowerCase().replace(/[^a-z0-9]+/g, "");
    if (words.indexOf(" flyer ") !== -1) return true;
    return flat.indexOf("adflyer") !== -1;
  }

  function playlist(doc, ground, includeFlyer) {
    var ids = (ground && ground.ad_ids) || [];
    var assets = (doc && doc.assets) || [];
    var byId = {};
    var out = [];
    var i;
    var asset;
    for (i = 0; i < assets.length; i++) {
      if (assets[i] && assets[i].id) byId[assets[i].id] = assets[i];
    }
    for (i = 0; i < ids.length; i++) {
      asset = byId[ids[i]];
      if (!asset || asset.kind !== "ad") continue;
      if (!includeFlyer && isFlyer(asset)) continue;
      out.push(asset.id);
    }
    return out;
  }

  function runPlaylist(doc, ground) {
    return playlist(doc, ground, !!(ground && ground.auto_ad_run_kind === "manual"));
  }

  /* A lone image, or the last step of the last cycle, has to return to logos. */
  function isLastRunStep(doc, ground) {
    var list;
    var index;
    var cycle;
    var cycles;
    if (!ground || !ground.auto_ad_run_id) return true;
    list = runPlaylist(doc, ground);
    index = parseInt(ground.auto_ad_index, 10);
    if (!list.length || !isFinite(index)) return true;
    if (index < list.length - 1) return false;
    cycle = parseInt(ground.auto_ad_cycle, 10);
    cycles = parseInt(ground.auto_ad_cycles, 10);
    if (!isFinite(cycle)) cycle = 1;
    if (!isFinite(cycles)) cycles = 1;
    return cycle >= cycles;
  }

  function isStillAd(asset) {
    var mime;
    var path;
    if (!asset || asset.kind === "logo") return false;
    if (asset.media_type === "video") return false;
    mime = String(asset.mime || "").toLowerCase();
    if (mime.indexOf("video/") === 0) return false;
    if (asset.media_type === "image" || mime.indexOf("image/") === 0) return true;
    path = String(asset.storage_path || asset.src || "").toLowerCase().split("?")[0];
    return /\.(png|jpe?g|gif|webp|svg)$/.test(path);
  }

  function holdSeconds(asset) {
    var n;
    if (isStillAd(asset)) return STILL_HOLD_SECONDS;
    n = Number(asset && asset.duration_seconds);
    if (isFinite(n) && n > 0) return n;
    return HOLD_FALLBACK_SECONDS;
  }

  function shouldChain(doc, ground, adId) {
    var list;
    var index;
    var current;
    if (!ground || !ground.auto_ad_run_id) return false;
    if (ground.auto_ad_run_kind !== "manual" && ground.auto_ads_enabled === false) return false;
    if (ground.mode !== "ad") return false;
    current = adId || ground.active_ad;
    if (!current) return false;
    list = runPlaylist(doc, ground);
    index = parseInt(ground.auto_ad_index, 10);
    if (!isFinite(index) || index < 0) return false;
    return list[index] === current;
  }

  /*
   * Open from five minutes before the scheduled start until two and a half
   * minutes before it. Same window as pp_auto_ad_preroll.
   */
  function preRollDue(startMs, nowMs) {
    var start = Number(startMs);
    var now = Number(nowMs);
    if (!isFinite(start) || !isFinite(now)) return false;
    return now >= start - 5 * 60 * 1000 && now < start - (2 * 60 * 1000 + 30 * 1000);
  }

  function remainingMs(asset, startedAt, nowMs) {
    var pad = isStillAd(asset) ? 0 : CHAIN_PAD_SECONDS;
    var total = Math.round((holdSeconds(asset) + pad) * 1000);
    var started = Date.parse(startedAt || "");
    var left;
    if (!isFinite(started)) return total;
    left = started + total - Number(nowMs);
    if (left < 250) return 0;
    return left;
  }

  function hostIsCricClubs(host) {
    host = String(host || "").toLowerCase();
    return host === "cricclubs.com" || host.slice(-14) === ".cricclubs.com";
  }

  function matchFromUrl(url) {
    var parsed;
    var clubId;
    var matchId;
    try {
      parsed = new URL(String(url || ""), "https://cricclubs.com");
    } catch (error) {
      return null;
    }
    if (!hostIsCricClubs(parsed.hostname)) return null;
    clubId = parsed.searchParams.get("clubId") || "";
    matchId = parsed.searchParams.get("matchId") || "";
    if (!/^\d{1,12}$/.test(clubId) || !/^\d{1,12}$/.test(matchId)) return null;
    return { kind: "rest", clubId: clubId, matchId: matchId };
  }

  function overlayCodeFallback(url) {
    var match = /^https:\/\/overlay\.cricclubs\.com\/([A-Za-z0-9_-]{4,32})\/?(?:$|\?)/i.exec(String(url || ""));
    var code;
    var reserved = {
      ninjacaster: 1,
      cc12: 1,
      cc_1712: 1,
      milc: 1,
      logsview: 1,
      scoreview: 1,
      clientupdates: 1,
      assets: 1
    };
    if (!match) return "";
    code = match[1];
    if (reserved[code.toLowerCase()]) return "";
    return code;
  }

  function matchKey(url) {
    var match = matchFromUrl(url);
    var code;
    if (match && match.kind === "rest") return match.clubId + ":" + match.matchId;
    if (match && match.kind === "sse") return "sse:" + match.code;
    code = overlayCodeFallback(url);
    return code ? "sse:" + code : "";
  }

  function currentScoreUrl(ground) {
    var list = (ground && ground.score_overlays) || [];
    var i;
    for (i = 0; i < list.length; i++) {
      if (list[i] && list[i].active === true && clean(list[i].url)) return clean(list[i].url);
    }
    return clean(ground && ground.score_url);
  }

  function scorePhase(view) {
    if (!view) return "unknown";
    if (view.phase === "break" || view.alert === "break") return "break";
    if (view.phase === "done") return "final";
    return "other";
  }

  return {
    HOLD_FALLBACK_SECONDS: HOLD_FALLBACK_SECONDS,
    STILL_HOLD_SECONDS: STILL_HOLD_SECONDS,
    isStillAd: isStillAd,
    CHAIN_PAD_SECONDS: CHAIN_PAD_SECONDS,
    isFlyer: isFlyer,
    playlist: playlist,
    runPlaylist: runPlaylist,
    isLastRunStep: isLastRunStep,
    holdSeconds: holdSeconds,
    shouldChain: shouldChain,
    preRollDue: preRollDue,
    remainingMs: remainingMs,
    matchFromUrl: matchFromUrl,
    matchKey: matchKey,
    currentScoreUrl: currentScoreUrl,
    scorePhase: scorePhase
  };
});
