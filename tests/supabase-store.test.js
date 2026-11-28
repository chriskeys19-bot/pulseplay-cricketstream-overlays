const assert = require("node:assert/strict");
const test = require("node:test");
const { readFileSync } = require("node:fs");
const { join } = require("node:path");
const vm = require("node:vm");

const root = join(__dirname, "..");
const BASE = "https://example.supabase.co";

function loadStore() {
  const calls = [];
  const sockets = [];
  let responder = null;
  const context = {
    Date,
    JSON,
    encodeURIComponent,
    window: {
      setInterval,
      clearInterval,
      setTimeout,
      clearTimeout,
      localStorage: {
        getItem(key) {
          if (key !== "pulseplay.supabaseSession") return null;
          return JSON.stringify({
            access_token: "admin-token",
            refresh_token: "refresh-token",
            expires_at: Date.now() + 60 * 60 * 1000,
            user_id: "user-1",
            email: "admin@example.com"
          });
        },
        setItem() {},
        removeItem() {}
      },
      fetch(url, init) {
        calls.push({ url: String(url), init: init || {}, transport: "fetch" });
        const produced = responder ? responder(String(url), init || {}) : null;
        const finish = (routed) => {
          const status = routed && routed.status ? routed.status : 200;
          const body = routed && Object.prototype.hasOwnProperty.call(routed, "body") ? routed.body : "[]";
          return {
            ok: status >= 200 && status < 300,
            status,
            text() { return Promise.resolve(body == null ? "" : String(body)); }
          };
        };
        if (produced && typeof produced.then === "function") return produced.then(finish);
        return Promise.resolve(finish(produced));
      },
      WebSocket: function WebSocket(url) {
        this.url = url;
        this.readyState = 1;
        this.sent = [];
        sockets.push(this);
      }
    }
  };
  context.window.WebSocket.prototype.send = function () {};
  context.window.WebSocket.prototype.close = function () {};
  context.XMLHttpRequest = function XMLHttpRequest() {
    this.headers = {};
    this.method = "";
    this.url = "";
    this.readyState = 0;
    this.status = 0;
    this.responseText = "";
  };
  context.XMLHttpRequest.prototype.open = function (method, url) {
    this.method = method;
    this.url = url;
  };
  context.XMLHttpRequest.prototype.setRequestHeader = function (name, value) {
    this.headers[name] = value;
  };
  context.XMLHttpRequest.prototype.send = function () {
    calls.push({
      url: this.url,
      init: { method: this.method, headers: this.headers },
      transport: "xhr"
    });
    this.readyState = 4;
    this.status = 200;
    this.responseText = "[]";
    if (this.onreadystatechange) this.onreadystatechange();
  };
  context.window.window = context.window;
  vm.createContext(context);
  let source = readFileSync(join(root, "js/supabase-store.js"), "utf8");
  source = source.replace(
    "return {\n      read: read,",
    "return {\n      request: request,\n      read: read,"
  );
  vm.runInContext(source, context, { filename: "js/supabase-store.js" });
  const store = context.window.PulsePlayStore.createSupabaseStore({
    supabaseUrl: BASE,
    supabaseKey: "publishable-test-key"
  });
  return {
    store,
    calls,
    sockets,
    window: context.window,
    setResponder(fn) { responder = fn; }
  };
}

function groundPayload() {
  return {
    id: "ground-1",
    name: "Ground 1",
    short_link: "https://example.test/g",
    resolved_url: "https://example.test/r",
    device: "pro",
    score_url: "https://overlay.cricclubs.com/g",
    mode: "logos_score",
    active_ad_id: null,
    logo_age_id: null,
    logo_tournament_id: null,
    logo_cricketcraze_id: null,
    layout: null,
    external_video_audio: false,
    score_overlays: [],
    show_subscribe_ticker: true,
    ticker_trigger_at: null,
    updated_at: "2026-11-28T21:37:00.000Z",
    ad_started_at: null,
    expires_at: null
  };
}

function sampleGround(adIds) {
  return {
    id: "ground-1",
    name: "Ground 1",
    short_link: "https://example.test/g",
    resolved_url: "https://example.test/r",
    device: "pro",
    score_url: "https://overlay.cricclubs.com/g",
    mode: "ad",
    active_ad: adIds[0] || null,
    logos: { age_group_sponsor: "", tournament: "", cricketcraze: "" },
    ad_ids: adIds,
    layout: null,
    updated_at: "2026-11-28T21:37:00.000Z"
  };
}

async function flush(times) {
  for (let i = 0; i < (times || 6); i++) await tick();
}

async function loadLiveStore() {
  const env = loadStore();
  await new Promise((resolve) => {
    env.store.read((err) => {
      assert.equal(err, null);
      resolve();
    });
  });
  await flush();
  env.calls.length = 0;
  return env;
}

function deletes(calls) {
  return calls.filter((call) => String(call.init.method || "GET").toUpperCase() === "DELETE");
}

function tick() {
  return new Promise((resolve) => setTimeout(resolve, 0));
}

function assertReadHeaders(call) {
  assert.equal(call.init.cache, "no-store");
  assert.equal(call.init.headers["Cache-Control"], "no-cache");
  assert.equal(call.init.headers.Pragma, "no-cache");
  assert.equal(call.init.headers.apikey, "publishable-test-key");
  assert.equal(call.init.method, "GET");
}

test("pp_grounds reads use no-store and do not add a PostgREST query param", async () => {
  const env = loadStore();
  let doc = null;
  env.store.read(function (err, next) {
    assert.equal(err, null);
    doc = next;
  });
  await tick();
  await tick();
  assert.ok(doc);
  assert.equal(env.calls.length, 4);
  const grounds = env.calls.find((call) => call.url.indexOf("/rest/v1/pp_grounds?") !== -1);
  assert.ok(grounds);
  assert.equal(grounds.url, BASE + "/rest/v1/pp_grounds?select=*&order=name.asc");
  assert.equal(grounds.url.indexOf("_="), -1);
  assert.equal(grounds.url.indexOf("ppbust="), -1);
  env.calls.forEach(assertReadHeaders);
  for (const path of [
    "/rest/v1/pp_settings?select=*",
    "/rest/v1/pp_assets?select=*&order=created_at.asc",
    "/rest/v1/pp_ground_ads?select=*&order=position.asc"
  ]) {
    assert.ok(env.calls.some((call) => call.url === BASE + path), path);
  }
});

test("a Realtime pp_grounds read stays cache-busted only by no-store headers", async () => {
  const env = loadStore();
  const stop = env.store.subscribe(function () {});
  assert.equal(env.sockets.length, 1);
  env.sockets[0].onopen();
  env.calls.length = 0;
  env.sockets[0].onmessage({ data: JSON.stringify({ event: "postgres_changes" }) });
  await tick();
  await tick();
  const grounds = env.calls.find((call) => call.url.indexOf("pp_grounds") !== -1);
  assert.ok(grounds);
  assert.equal(grounds.url, BASE + "/rest/v1/pp_grounds?select=*&order=name.asc");
  assertReadHeaders(grounds);
  stop();
});

test("non-PostgREST GET and HEAD reads can take a _ cache buster", async () => {
  const env = loadStore();
  await new Promise((resolve) => {
    env.store.request("https://cdn.example/logo.png?x=1#pic", { method: "GET", headers: {} }, function (err) {
      assert.equal(err, null);
      resolve();
    });
  });
  await new Promise((resolve) => {
    env.store.request("/storage/v1/object/public/pulseplay-assets/a.png", { method: "HEAD", headers: {} }, function (err) {
      assert.equal(err, null);
      resolve();
    });
  });
  assert.match(env.calls[0].url, /^https:\/\/cdn\.example\/logo\.png\?x=1&_=\d+#pic$/);
  assert.equal(env.calls[0].init.cache, "no-store");
  assert.match(env.calls[1].url, new RegExp("^" + BASE.replace(/[.*+?^${}()|[\]\\]/g, "\\$&") + "/storage/v1/object/public/pulseplay-assets/a\\.png\\?_=\\d+$"));
  assert.equal(env.calls[1].init.method, "HEAD");
  assert.equal(env.calls[1].init.cache, "no-store");
});

test("PostgREST writes are not cache-busted and XHR reads still send no-cache", () => {
  const env = loadStore();
  env.window.fetch = null;
  let posted = false;
  env.store.request("/rest/v1/pp_grounds?on_conflict=id", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: "{}"
  }, function (err) {
    assert.equal(err, null);
    posted = true;
  });
  assert.equal(posted, true);
  assert.equal(env.calls[0].transport, "xhr");
  assert.equal(env.calls[0].url, BASE + "/rest/v1/pp_grounds?on_conflict=id");
  assert.equal(env.calls[0].init.method, "POST");
  assert.equal(env.calls[0].init.headers["Cache-Control"], undefined);
  assert.equal(env.calls[0].init.headers.Pragma, undefined);

  env.calls.length = 0;
  let read = false;
  env.store.request("/rest/v1/pp_grounds?select=*&order=name.asc", { method: "GET", headers: {} }, function (err) {
    assert.equal(err, null);
    read = true;
  });
  assert.equal(read, true);
  assert.equal(env.calls[0].url, BASE + "/rest/v1/pp_grounds?select=*&order=name.asc");
  assert.equal(env.calls[0].init.headers["Cache-Control"], "no-cache");
  assert.equal(env.calls[0].init.headers.Pragma, "no-cache");
  assert.equal(env.calls[0].init.headers.apikey, "publishable-test-key");
});

test("a ground save calls pp_set_ground_ads and does not delete every ground's ads", async () => {
  const env = await loadLiveStore();
  env.setResponder((url, init) => {
    if (init.method === "POST" && url.indexOf("/rest/v1/pp_grounds?") !== -1) {
      return { status: 200, body: JSON.stringify([groundPayload()]) };
    }
    return { status: 200, body: "" };
  });
  let saved = null;
  let failed = null;
  env.store.writeGround(sampleGround(["ad-a", "ad-b"]), { live: true }, function (err, ground, count) {
    failed = err;
    saved = { ground, count };
  });
  await flush(10);
  assert.equal(failed, null);
  assert.equal(saved.count, 1);
  assert.deepEqual(saved.ground.ad_ids, ["ad-a", "ad-b"]);
  const rpc = env.calls.find((call) => call.url.indexOf("/rest/v1/rpc/pp_set_ground_ads") !== -1);
  assert.ok(rpc);
  assert.equal(rpc.init.method, "POST");
  assert.equal(rpc.init.headers.Authorization, "Bearer admin-token");
  assert.deepEqual(JSON.parse(rpc.init.body), {
    p_ground_id: "ground-1",
    p_asset_ids: ["ad-a", "ad-b"]
  });
  assert.equal(deletes(env.calls).length, 0);
  assert.equal(env.calls.some((call) => call.url.indexOf("ground_id=in.") !== -1), false);
});

test("a missing pp_set_ground_ads RPC upserts ads before deleting only the extras", async () => {
  const env = await loadLiveStore();
  env.setResponder((url, init) => {
    if (init.method === "POST" && url.indexOf("/rest/v1/pp_grounds?") !== -1) {
      return { status: 200, body: JSON.stringify([groundPayload()]) };
    }
    if (url.indexOf("/rest/v1/rpc/pp_set_ground_ads") !== -1) {
      return {
        status: 404,
        body: JSON.stringify({
          code: "PGRST202",
          message: "Could not find the function public.pp_set_ground_ads(p_ground_id, p_asset_ids) in the schema cache"
        })
      };
    }
    return { status: 200, body: "" };
  });
  let failed = null;
  env.store.writeGround(sampleGround(["ad-keep", "ad-new"]), { live: true }, function (err) {
    failed = err;
  });
  await flush(12);
  assert.equal(failed, null);
  const methods = env.calls.map((call) => call.init.method + " " + call.url.replace(BASE, ""));
  const upsertAt = methods.findIndex((line) => line.indexOf("POST /rest/v1/pp_ground_ads?") !== -1);
  const deleteAt = methods.findIndex((line) => line.indexOf("DELETE /rest/v1/pp_ground_ads?") !== -1);
  assert.ok(upsertAt !== -1 && deleteAt !== -1 && upsertAt < deleteAt);
  const upsert = env.calls[upsertAt];
  assert.match(upsert.url, /on_conflict=ground_id,asset_id/);
  assert.deepEqual(JSON.parse(upsert.init.body), [
    { ground_id: "ground-1", asset_id: "ad-keep", position: 0 },
    { ground_id: "ground-1", asset_id: "ad-new", position: 1 }
  ]);
  const removed = env.calls[deleteAt];
  assert.match(removed.url, /ground_id=eq\.ground-1/);
  assert.match(removed.url, /asset_id=not\.in\./);
  assert.equal(removed.url.indexOf("ground_id=in."), -1);
  assert.equal(env.calls.some((call) => call.url.indexOf("id=not.is.null") !== -1), false);
});

test("an unloaded, empty, or mock copy never deletes ads, grounds, or assets", async () => {
  const cold = loadStore();
  let unloaded = null;
  cold.store.writeGround(sampleGround(["ad-a"]), { live: true }, function (err) {
    unloaded = err;
  });
  let blocked = null;
  cold.store.write({ grounds: [], assets: [] }, { bulk: true }, function (err) {
    blocked = err;
  });
  let plain = null;
  cold.store.write({ grounds: [sampleGround(["ad-a"])], assets: [{ id: "ad-a", kind: "ad", label: "Ad" }] }, function (err) {
    plain = err;
  });
  await flush();
  assert.match(unloaded.message, /Nothing was deleted/);
  assert.match(blocked.message, /Nothing was deleted/);
  assert.match(plain.message, /Nothing was deleted/);
  assert.equal(deletes(cold.calls).length, 0);
  assert.equal(cold.calls.length, 0);

  const env = await loadLiveStore();
  let empty = null;
  env.store.write({ grounds: [], assets: [] }, { bulk: true }, function (err) {
    empty = err;
  });
  let mockDoc = null;
  env.store.write({
    adapter: "mock",
    grounds: [sampleGround(["ad-a"])],
    assets: [{ id: "ad-a", kind: "ad", label: "Ad" }]
  }, { bulk: true }, function (err) {
    mockDoc = err;
  });
  let noId = null;
  env.store.deleteGround("", function (err) { noId = err; });
  let noAsset = null;
  env.store.deleteAsset("", function (err) { noAsset = err; });
  await flush();
  assert.match(empty.message, /Nothing was deleted/);
  assert.match(mockDoc.message, /Nothing was deleted/);
  assert.match(noId.message, /Nothing was deleted/);
  assert.match(noAsset.message, /Nothing was deleted/);
  assert.equal(deletes(env.calls).length, 0);
});

test("one ground delete and one asset delete do not touch the other rows", async () => {
  const env = await loadLiveStore();
  let groundErr = null;
  let assetErr = null;
  env.store.deleteGround("ground-1", function (err) { groundErr = err; });
  env.store.deleteAsset("ad-a", function (err) { assetErr = err; });
  await flush(8);
  assert.equal(groundErr, null);
  assert.equal(assetErr, null);
  const gone = deletes(env.calls).map((call) => call.url);
  assert.deepEqual(gone, [
    BASE + "/rest/v1/pp_grounds?id=eq.ground-1",
    BASE + "/rest/v1/pp_assets?id=eq.ad-a"
  ]);
});

test("settings and asset upserts do not delete", async () => {
  const env = await loadLiveStore();
  let settingsErr = null;
  let assetErr = null;
  env.store.writeSettings({ poll_ms: 5000, ticker_messages: ["Hello"] }, function (err) {
    settingsErr = err;
  });
  env.store.writeAssets([{
    id: "logo-1",
    kind: "logo",
    label: "Logo",
    description: "",
    storage_path: "logos/logo-1.png",
    logo_type: "other",
    logo_scale: 1.1,
    created_at: "2026-11-28T21:37:00.000Z"
  }], function (err) {
    assetErr = err;
  });
  await flush(8);
  assert.equal(settingsErr, null);
  assert.equal(assetErr, null);
  assert.equal(deletes(env.calls).length, 0);
  assert.ok(env.calls.some((call) => call.url.indexOf("/rest/v1/pp_settings?") !== -1 && call.init.method === "POST"));
  const asset = env.calls.find((call) => call.url.indexOf("/rest/v1/pp_assets?") !== -1);
  assert.ok(asset);
  assert.equal(JSON.parse(asset.init.body)[0].id, "logo-1");
  assert.equal(env.calls.some((call) => call.url.indexOf("id=not.in.") !== -1), false);
});

test("overlapping ground saves run one at a time", async () => {
  const env = await loadLiveStore();
  let releaseFirst = null;
  let groundPosts = 0;
  env.setResponder((url, init) => {
    if (init.method === "POST" && url.indexOf("/rest/v1/pp_grounds?") !== -1) {
      groundPosts += 1;
      if (groundPosts === 1) {
        return new Promise((resolve) => {
          releaseFirst = () => resolve({ status: 200, body: JSON.stringify([groundPayload()]) });
        });
      }
      return { status: 200, body: JSON.stringify([Object.assign(groundPayload(), { id: "ground-2", name: "Ground 2" })]) };
    }
    return { status: 200, body: "" };
  });
  const done = [];
  env.store.writeGround(sampleGround(["ad-a"]), { live: true }, function (err) { done.push(err); });
  env.store.writeGround(Object.assign(sampleGround(["ad-b"]), { id: "ground-2", name: "Ground 2" }), { live: true }, function (err) {
    done.push(err);
  });
  await flush(6);
  assert.equal(env.calls.filter((call) => call.url.indexOf("/rest/v1/pp_grounds?") !== -1).length, 1);
  assert.equal(done.length, 0);
  assert.equal(env.store.isSaving(), true);
  releaseFirst();
  await flush(12);
  assert.equal(done.length, 2);
  assert.equal(done[0], null);
  assert.equal(done[1], null);
  assert.equal(env.store.isSaving(), false);
  const groundWrites = env.calls.filter((call) => call.init.method === "POST" && call.url.indexOf("/rest/v1/pp_grounds?") !== -1);
  assert.equal(groundWrites.length, 2);
  const firstRpc = env.calls.findIndex((call) => call.url.indexOf("pp_set_ground_ads") !== -1 && call.init.body.indexOf("ground-1") !== -1);
  const secondGround = env.calls.findIndex((call) => call.init.method === "POST" && call.url.indexOf("/rest/v1/pp_grounds?") !== -1 && call.init.body.indexOf("ground-2") !== -1);
  assert.ok(firstRpc !== -1 && secondGround !== -1 && firstRpc < secondGround);
});

test("realtime pp_grounds bursts share one full read", async () => {
  const env = loadStore();
  const seen = [];
  const stop = env.store.subscribe(function (err, doc) {
    if (!err && doc) seen.push(doc);
  });
  env.sockets[0].onopen();
  env.calls.length = 0;
  for (let i = 0; i < 5; i++) {
    env.sockets[0].onmessage({ data: JSON.stringify({ event: "postgres_changes", n: i }) });
  }
  await flush(4);
  assert.equal(env.calls.length, 4);
  assert.equal(env.store.realtimeOpen(), true);
  stop();
  assert.equal(env.store.realtimeOpen(), false);
});

test("a save in flight drops a realtime refresh of the in-memory copy", async () => {
  const env = await loadLiveStore();
  let releaseFirst = null;
  env.setResponder((url, init) => {
    if (init.method === "POST" && url.indexOf("/rest/v1/pp_grounds?") !== -1) {
      return new Promise((resolve) => {
        releaseFirst = () => resolve({ status: 200, body: JSON.stringify([groundPayload()]) });
      });
    }
    return { status: 200, body: "[]" };
  });
  env.store.writeGround(sampleGround(["ad-a"]), { live: true }, function () {});
  await flush(4);
  const stop = env.store.subscribe(function () {
    throw new Error("refresh replaced the copy during a save");
  });
  env.sockets[0].onopen();
  env.sockets[0].onmessage({ data: JSON.stringify({ event: "postgres_changes" }) });
  await flush(6);
  assert.equal(env.store.isSaving(), true);
  stop();
  releaseFirst();
  await flush(8);
  assert.equal(env.store.isSaving(), false);
});
