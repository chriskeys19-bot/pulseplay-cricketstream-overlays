const assert = require("node:assert/strict");
const test = require("node:test");
const { readFileSync } = require("node:fs");
const { join } = require("node:path");
const ads = require("../js/auto-ads.js");
const live = require("../js/cricclubs-live.js");

const root = join(__dirname, "..");
const STATIC = "https://static.cricclubs.com/overlay-cc/CC_1712/ccindex.html?matchId=281&clubId=3833";
const SCORECARD = "https://cricclubs.com/PSDYCT/viewScorecard.do?matchId=281&clubId=3833";
const OVERLAY = "https://overlay.cricclubs.com/H8J3AC/";

function doc(ids) {
  return {
    assets: [
      { id: "sponsor", kind: "ad", label: "PSD_TournamentSponsor_DSRVideo", description: "PSD Ad to be played across all age group", duration_seconds: 64.916 },
      { id: "bank", kind: "ad", label: "U13 Fremont Bank PSD AD", description: "U13 Fremont Bank PSD AD", duration_seconds: 30.03 },
      { id: "lunch", kind: "ad", label: "Lunch Time Ad", description: "Lunch Time Ad PSD All Groups", duration_seconds: 27.008 },
      { id: "grizzlies", kind: "ad", label: "U11 Grizzlies PSD AD", description: "U11 Grizzlies PSD AD", duration_seconds: 15 },
      { id: "flyer", kind: "ad", label: "Interval Flyer", description: "Interval Flyer", media_type: "image" },
      { id: "logo", kind: "logo", label: "Interval Flyer", description: "not an ad" }
    ]
  };
}

test("the ad flyer is the asset whose name or description says flyer", () => {
  assert.equal(ads.isFlyer({ label: "Interval Flyer", description: "Interval Flyer" }), true);
  assert.equal(ads.isFlyer({ label: "Ad Flyer", description: "" }), true);
  assert.equal(ads.isFlyer({ label: "ad-flyer", description: "" }), true);
  assert.equal(ads.isFlyer({ label: "PSD_TournamentSponsor_DSRVideo", description: "PSD Ad to be played across all age group" }), false);
  assert.equal(ads.isFlyer({ label: "U13 Fremont Bank PSD AD", description: "U13 Fremont Bank PSD AD" }), false);
  assert.equal(ads.isFlyer({ label: "Lunch Time Ad", description: "Lunch Time Ad PSD All Groups" }), false);
});

test("the rotation keeps ground order and skips the flyer", () => {
  const ground = {
    ad_ids: ["sponsor", "bank", "lunch", "grizzlies", "flyer", "logo"]
  };
  assert.deepEqual(ads.playlist(doc(), ground), ["sponsor", "bank", "lunch", "grizzlies"]);
  assert.deepEqual(ads.playlist(doc(), ground, true), ["sponsor", "bank", "lunch", "grizzlies", "flyer"]);
});

test("a chain advances only the ad the run is currently showing", () => {
  const library = doc();
  const ground = {
    mode: "ad",
    active_ad: "bank",
    auto_ads_enabled: true,
    auto_ad_run_id: "run-1",
    auto_ad_index: 1,
    ad_ids: ["sponsor", "bank", "flyer"]
  };
  assert.equal(ads.shouldChain(library, ground, "bank"), true);
  assert.equal(ads.shouldChain(library, ground, "sponsor"), false);
  ground.auto_ad_run_id = null;
  assert.equal(ads.shouldChain(library, ground, "bank"), false);
  ground.auto_ad_run_id = "run-1";
  ground.auto_ads_enabled = false;
  assert.equal(ads.shouldChain(library, ground, "bank"), false);
  ground.auto_ad_run_kind = "manual";
  ground.auto_ad_index = 2;
  ground.active_ad = "flyer";
  assert.equal(ads.shouldChain(library, ground, "flyer"), true);
  assert.deepEqual(ads.runPlaylist(library, ground), ["sponsor", "bank", "flyer"]);
});

test("pre-roll is due from five minutes before the start until two and a half minutes before", () => {
  const start = Date.parse("2026-11-29T16:30:00.000Z");
  assert.equal(ads.preRollDue(start, start - 5 * 60 * 1000), true);
  assert.equal(ads.preRollDue(start, start - 5 * 60 * 1000 - 1), false);
  assert.equal(ads.preRollDue(start, start - (2 * 60 * 1000 + 30 * 1000) - 1), true);
  assert.equal(ads.preRollDue(start, start - (2 * 60 * 1000 + 30 * 1000)), false);
  assert.equal(ads.preRollDue(start, start), false);
});

test("a static overlay and a viewScorecard link name the same match", () => {
  assert.equal(ads.matchKey(STATIC), "3833:281");
  assert.equal(ads.matchKey(SCORECARD), "3833:281");
  assert.equal(ads.matchKey(OVERLAY), "sse:H8J3AC");
  assert.equal(ads.matchKey("https://cricclubs.com/PSDYCT/viewScorecard.do"), "");
  assert.deepEqual(live.scorecardMatch(SCORECARD), { clubId: "3833", matchId: "281" });
  assert.equal(live.sourceFromUrl(SCORECARD).kind, "rest");
  assert.equal(live.sourceFromUrl("https://cricclubs.com/"), null);
  assert.equal(live.sourceFromUrl(STATIC).matchId, "281");
});

test("the score on air is the active overlay, then the ground score url", () => {
  const ground = {
    score_url: STATIC,
    score_overlays: [
      { id: "am", url: "https://cricclubs.com/PSDYCT/viewScorecard.do?matchId=100&clubId=3833", active: false },
      { id: "pm", url: SCORECARD, active: true }
    ]
  };
  assert.equal(ads.currentScoreUrl(ground), SCORECARD);
  assert.equal(ads.matchKey(ads.currentScoreUrl({ score_url: STATIC, score_overlays: [] })), "3833:281");
});

test("the innings break and a finished match are the score phases that start ads", () => {
  const broke = live.assess({
    ended: false, secondStarted: false, overs: 20, wickets: 6, total: "80", maxOvers: 20, code: "SAC"
  });
  const between = live.assess({
    ended: false, secondStarted: true, overs: 0, wickets: 0, total: "0", maxOvers: 20, code: "CHB"
  });
  const second = live.assess({
    ended: false, secondStarted: true, overs: 1, wickets: 0, total: "4", maxOvers: 20, code: "CHB"
  });
  const done = live.assess({
    ended: true, secondStarted: true, overs: 18, wickets: 4, total: "90", maxOvers: 20, code: "CHB"
  });
  const drinks = live.assess({
    ended: false, secondStarted: false, overs: 10, wickets: 1, total: "40", maxOvers: 20, code: "SAC"
  });
  assert.equal(ads.scorePhase(broke), "break");
  assert.equal(ads.scorePhase(between), "break");
  assert.equal(ads.scorePhase(second), "other");
  assert.equal(ads.scorePhase(done), "final");
  assert.equal(ads.scorePhase(drinks), "other");
});

test("any non-video ad holds for 5 seconds, and a video uses its length", () => {
  const started = Date.parse("2026-11-29T16:00:00.000Z");
  assert.equal(ads.STILL_HOLD_SECONDS, 5);
  assert.equal(ads.isStillAd({ kind: "ad", media_type: "image", label: "Interval Flyer" }), true);
  assert.equal(ads.isStillAd({ kind: "ad", label: "Thank you", mime: "image/png" }), true);
  assert.equal(ads.isStillAd({ kind: "ad", label: "Sponsor", storage_path: "ads/thanks.webp" }), true);
  assert.equal(ads.isStillAd({ kind: "ad", media_type: "video", mime: "video/mp4", storage_path: "ads/clip.mp4" }), false);
  assert.equal(ads.isStillAd({ kind: "logo", media_type: "image" }), false);
  assert.equal(ads.holdSeconds({ kind: "ad", media_type: "image" }), 5);
  assert.equal(ads.holdSeconds({ kind: "ad", mime: "image/jpeg", label: "Thank you" }), 5);
  assert.equal(ads.holdSeconds({ kind: "ad", media_type: "video", duration_seconds: 15 }), 15);
  assert.equal(ads.remainingMs({ kind: "ad", media_type: "image" }, new Date(started).toISOString(), started), 5000);
  assert.equal(ads.remainingMs({ kind: "ad", media_type: "video", duration_seconds: 15 }, new Date(started).toISOString(), started), 17500);
  const library = doc();
  const last = {
    mode: "ad",
    active_ad: "flyer",
    auto_ad_run_id: "run-1",
    auto_ad_run_kind: "manual",
    auto_ad_index: 4,
    ad_ids: ["sponsor", "bank", "lunch", "grizzlies", "flyer"]
  };
  assert.equal(ads.isLastRunStep(library, last), true);
  last.auto_ad_index = 2;
  last.active_ad = "lunch";
  assert.equal(ads.isLastRunStep(library, last), false);
  assert.equal(ads.isLastRunStep(library, { mode: "ad", active_ad: "flyer" }), true);
  last.auto_ad_index = 4;
  last.active_ad = "flyer";
  last.auto_ad_cycle = 1;
  last.auto_ad_cycles = 2;
  assert.equal(ads.isLastRunStep(library, last), false);
  last.auto_ad_cycle = 2;
  assert.equal(ads.isLastRunStep(library, last), true);
});

test("the migration keeps manual scene switches and the ad-save RPC, and leaves PMS1 off", () => {
  const sql = readFileSync(join(root, "supabase/migrations/20261129044225_pp_auto_ads.sql"), "utf8");
  const admin = readFileSync(join(root, "admin.js"), "utf8");
  assert.match(sql, /auto_ads_enabled boolean not null default true/);
  assert.match(sql, /id = 'pms1'/);
  assert.match(sql, /private\.pp_is_ad_flyer/);
  assert.match(sql, /like '% flyer %'/);
  assert.match(sql, /interval '5 minutes'/);
  assert.match(sql, /interval '2 minutes 30 seconds'/);
  assert.match(sql, /pp_auto_ad_advance/);
  assert.match(sql, /mode = 'logos_score'/);
  assert.match(sql, /g\.auto_ad_run_id is null/);
  assert.match(sql, /jobname = 'pp-auto-ads'/);
  assert.match(sql, /private\.pulseplay_expire_stuck_video_ads/);
  assert.doesNotMatch(sql, /create or replace function public\.pp_set_ground_ads/);
  assert.doesNotMatch(sql, /\bprofiles\b/);
  assert.match(admin, /function sceneFields\(ground, fields\)/);
  assert.match(admin, /next\.auto_ad_run_id = null/);
  assert.match(admin, /store\.writeGround\(ground, \{ live: true \}/);
  assert.match(admin, /Play all ads/);
  assert.match(admin, /Stop ads/);
  assert.match(admin, /auto_ad_run_kind: "manual"/);
  assert.doesNotMatch(admin, /pp_ground_ads\?ground_id=in/);
  const playAll = readFileSync(join(root, "supabase/migrations/20261129163806_pp_play_all_ads.sql"), "utf8");
  assert.match(playAll, /auto_ad_run_kind text/);
  assert.match(playAll, /'auto', 'manual'/);
  assert.match(playAll, /p_include_flyer/);
  assert.match(playAll, /auto_ad_run_kind = 'auto'/);
  assert.match(playAll, /coalesce\(g\.auto_ad_run_kind, ''\) = 'manual'/);
  assert.match(playAll, /pp_grounds_stop_ad_run/);
  assert.match(playAll, /g\.auto_ad_run_id is not null/);
  assert.doesNotMatch(playAll, /create or replace function public\.pp_set_ground_ads/);
  assert.doesNotMatch(playAll, /insert into public\.pp_ground_ads/);
  assert.doesNotMatch(playAll, /delete from public\.pp_ground_ads/);
  assert.doesNotMatch(playAll, /alter table public\.pp_ground_ads/);
  assert.doesNotMatch(playAll, /\bprofiles\b/);
  const still = readFileSync(join(root, "supabase/migrations/20261129170821_pp_still_ad_five_seconds.sql"), "utf8");
  assert.match(still, /pp_auto_ad_still_hold_seconds/);
  assert.match(still, /select 5::numeric/);
  assert.match(still, /pp_auto_ad_is_still/);
  assert.match(still, /image\/%/);
  assert.match(still, /interval '10 seconds'/);
  assert.match(still, /grounds\.score_url/);
  assert.match(still, /interval '4 seconds'/);
  assert.doesNotMatch(still, /create or replace function public\.pp_set_ground_ads/);
  assert.doesNotMatch(still, /\bprofiles\b/);
  const clear = readFileSync(join(root, "supabase/migrations/20261129203340_pp_clear_held_stills.sql"), "utf8");
  assert.match(clear, /pp_auto_ad_clear_held_stills/);
  assert.match(clear, /interval '8 seconds'/);
  assert.match(clear, /mode = 'logos_score'/);
  assert.match(clear, /'5 seconds'/);
  assert.match(clear, /pp-auto-ads-stills/);
  assert.doesNotMatch(clear, /create or replace function public\.pp_set_ground_ads/);
  assert.doesNotMatch(clear, /\bprofiles\b/);
  const post = readFileSync(join(root, "supabase/migrations/20261129205738_pp_post_game_ads.sql"), "utf8");
  assert.match(post, /when 'innings_break' then 2/);
  assert.match(post, /when 'post_game' then 2/);
  assert.match(post, /else 1/);
  assert.match(post, /pp_auto_ad_post_game/);
  assert.match(post, /auto_ad_cycle = coalesce\(g\.auto_ad_cycle, 1\) \+ 1/);
  assert.match(post, /fire\.trigger = 'post_game'/);
  assert.match(post, /status = 'ended'/);
  assert.match(post, /return 'final'/);
  assert.match(post, /return 'second'/);
  assert.match(post, /return 'break'/);
  assert.match(post, /isSecondInningsStarted/);
  assert.match(post, /totalOvers/);
  assert.doesNotMatch(post, /executeEnd|youtube/i);
  assert.doesNotMatch(post, /create or replace function public\.pp_set_ground_ads/);
  assert.doesNotMatch(post, /\bprofiles\b/);
});
