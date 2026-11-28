const assert = require("node:assert/strict");
const test = require("node:test");
const { readFileSync } = require("node:fs");
const { join } = require("node:path");

const root = join(__dirname, "..");

test("full admins save one ground and the dashboard does not poll every 2 seconds", () => {
  const admin = readFileSync(join(root, "admin.js"), "utf8");
  const patch = admin.slice(admin.indexOf("function patch("), admin.indexOf("function tickerMessagesFromDoc"));
  assert.equal(patch.includes("!isFullAdmin() && store.writeGround"), false);
  assert.match(patch, /store\.writeGround\(ground, \{ live: true \}/);
  assert.match(admin, /var ADMIN_POLL_MS = 15000/);
  assert.match(admin, /setInterval\(refreshFromServer, ADMIN_POLL_MS\)/);
  assert.match(admin, /store\.isSaving && store\.isSaving\(\)/);
  assert.match(admin, /Full-config save is blocked\. Nothing was deleted\./);
  assert.match(admin, /Config is not loaded from Supabase\. Nothing was deleted\./);
  assert.doesNotMatch(admin, /pp_ground_ads\?ground_id=in/);
});

test("the renderer slows polling only while realtime is open and leaves the ad watchdog at 2 seconds", () => {
  const overlay = readFileSync(join(root, "renderer/overlay.js"), "utf8");
  assert.match(overlay, /REALTIME_POLL_FLOOR_MS = 10000/);
  assert.match(overlay, /store\.realtimeOpen && store\.realtimeOpen\(\)/);
  assert.match(overlay, /setInterval\(tickWatchdog, 2000\)/);
  assert.match(overlay, /function onEnded\(adId\)/);
  assert.doesNotMatch(overlay, /setInterval\(tickWatchdog, 10000\)/);
});

test("the ground-ads migration is atomic, invoker-checked, and does not touch profiles", () => {
  const sql = readFileSync(join(root, "supabase/migrations/20261128220000_pp_ground_ads_atomic.sql"), "utf8");
  assert.match(sql, /create or replace function public\.pp_set_ground_ads/);
  assert.match(sql, /security invoker/);
  const rpc = sql.slice(sql.indexOf("function public.pp_set_ground_ads"), sql.indexOf("comment on function public.pp_set_ground_ads"));
  assert.doesNotMatch(rpc, /security definer/i);
  assert.match(rpc, /delete from public\.pp_ground_ads/);
  assert.match(rpc, /insert into public\.pp_ground_ads/);
  assert.match(sql, /create table if not exists public\.pp_ground_ads_history/);
  assert.match(sql, /auth_uid uuid/);
  assert.match(sql, /op text not null check \(op in \('insert', 'delete'\)\)/);
  assert.match(sql, /add column if not exists created_at timestamptz not null default now\(\)/);
  assert.match(sql, /after insert or delete on public\.pp_ground_ads/);
  assert.match(sql, /execute function private\.pp_ground_ads_history_log\(\)/);
  assert.match(sql, /security definer/);
  assert.match(sql, /enable row level security/);
  assert.match(sql, /grant select on public\.pp_ground_ads_history to authenticated/);
  assert.doesNotMatch(sql, /grant insert|grant update|grant delete/);
  assert.doesNotMatch(sql, /\bprofiles\b/);
  assert.doesNotMatch(sql, /alter table public\.profiles/);
});
