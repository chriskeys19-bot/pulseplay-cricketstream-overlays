-- Manual "Play all ads" and a stop that actually clears a run.
--
-- A manual run uses the same cursor as an automatic one (auto_ad_run_id
-- and auto_ad_index) but kind = 'manual'. It plays every selected ad,
-- including the flyer, and it does not write pp_auto_ad_fires, so the
-- pre-roll and innings-break once-per-match rows stay unused.
--
-- Stopping is a ground update that leaves ad mode or changes the ad
-- without moving the run cursor. The before-update trigger clears the
-- run, which is what a Logos + Score or single-ad save does. The return
-- function does the same, including when a run is still on screen.
-- Apply by hand after review. Does not replace the per-ground ad save
-- function and does not insert or delete ad assignments.

alter table public.pp_grounds
  add column if not exists auto_ad_run_kind text;

alter table public.pp_grounds
  drop constraint if exists pp_grounds_auto_ad_run_kind_check;

alter table public.pp_grounds
  add constraint pp_grounds_auto_ad_run_kind_check
  check (auto_ad_run_kind is null or auto_ad_run_kind in ('auto', 'manual'));

comment on column public.pp_grounds.auto_ad_run_kind is
  'auto skips the flyer and records a once-per-match fire. manual plays every selected ad and records nothing.';

-- Automatic playlists skip the flyer. A manual play-all passes true.
create or replace function private.pp_auto_ad_playlist(p_ground_id text, p_include_flyer boolean)
returns text[]
language sql
stable
set search_path = ''
as $$
  select coalesce(
    array_agg(a.id order by ga.position),
    '{}'::text[]
  )
  from public.pp_ground_ads as ga
  join public.pp_assets as a on a.id = ga.asset_id
  where ga.ground_id = p_ground_id
    and a.kind = 'ad'
    and (
      p_include_flyer
      or not private.pp_is_ad_flyer(a.label, a.description)
    );
$$;

revoke all on function private.pp_auto_ad_playlist(text, boolean) from public, anon, authenticated;

create or replace function private.pp_auto_ad_begin(
  p_ground_id text,
  p_trigger text,
  p_match_key text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  g record;
  v_playlist text[];
  v_first text;
  v_inserted bigint;
  v_run uuid;
begin
  if p_trigger not in ('pre_roll', 'innings_break') then
    return jsonb_build_object('started', false, 'reason', 'trigger');
  end if;
  if p_match_key is null or p_match_key !~ '^[A-Za-z0-9:._-]{1,80}$' then
    return jsonb_build_object('started', false, 'reason', 'match');
  end if;

  select id, mode, auto_ads_enabled, auto_ad_run_id
    into g
  from public.pp_grounds
  where id = p_ground_id
  for update;

  if not found then
    return jsonb_build_object('started', false, 'reason', 'ground');
  end if;
  if g.auto_ads_enabled is distinct from true then
    return jsonb_build_object('started', false, 'reason', 'off');
  end if;
  if g.mode = 'ad' or g.auto_ad_run_id is not null then
    return jsonb_build_object('started', false, 'reason', 'busy');
  end if;

  v_playlist := private.pp_auto_ad_playlist(p_ground_id, false);
  if coalesce(array_length(v_playlist, 1), 0) < 1 then
    return jsonb_build_object('started', false, 'reason', 'empty');
  end if;
  v_first := v_playlist[1];

  insert into public.pp_auto_ad_fires as fire (ground_id, match_key, trigger)
  values (p_ground_id, p_match_key, p_trigger)
  on conflict (ground_id, match_key, trigger) do nothing
  returning fire.id into v_inserted;

  if v_inserted is null then
    return jsonb_build_object('started', false, 'reason', 'already');
  end if;

  v_run := pg_catalog.gen_random_uuid();
  update public.pp_grounds
  set mode = 'ad',
      active_ad_id = v_first,
      auto_ad_run_id = v_run,
      auto_ad_index = 0,
      auto_ad_run_kind = 'auto',
      updated_at = now()
  where id = p_ground_id;

  return jsonb_build_object(
    'started', true,
    'reason', 'started',
    'run_id', v_run,
    'run_kind', 'auto',
    'active_ad', v_first
  );
end;
$$;

revoke all on function private.pp_auto_ad_begin(text, text, text) from public, anon, authenticated;
grant execute on function private.pp_auto_ad_begin(text, text, text) to service_role;

create or replace function public.pp_auto_ad_advance(
  p_ground_id text,
  p_ad_id text,
  p_seen_at timestamptz
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  g record;
  v_playlist text[];
  v_len integer;
  v_hold numeric;
  v_started timestamptz;
  v_next integer;
  v_manual boolean;
  v_mode text;
  v_ad text;
  v_run uuid;
  v_kind text;
  v_index integer;
  v_updated timestamptz;
begin
  if p_ground_id is null or p_ad_id is null or p_seen_at is null then
    return jsonb_build_object('ok', false, 'reason', 'match');
  end if;

  select
    id,
    mode,
    active_ad_id,
    updated_at,
    ad_started_at,
    auto_ads_enabled,
    auto_ad_run_id,
    auto_ad_index,
    auto_ad_run_kind
    into g
  from public.pp_grounds
  where id = p_ground_id
  for update;

  if not found then
    return jsonb_build_object('ok', false, 'reason', 'ground');
  end if;
  if g.mode is distinct from 'ad'
    or g.active_ad_id is distinct from p_ad_id
    or g.updated_at is distinct from p_seen_at
  then
    return jsonb_build_object('ok', false, 'reason', 'moved');
  end if;
  if g.auto_ad_run_id is null then
    return jsonb_build_object('ok', false, 'reason', 'manual');
  end if;

  v_manual := coalesce(g.auto_ad_run_kind, '') = 'manual';
  v_playlist := private.pp_auto_ad_playlist(p_ground_id, v_manual);
  v_len := coalesce(array_length(v_playlist, 1), 0);
  if g.auto_ad_index is null
    or g.auto_ad_index < 0
    or g.auto_ad_index >= v_len
    or v_playlist[g.auto_ad_index + 1] is distinct from g.active_ad_id
  then
    update public.pp_grounds
    set auto_ad_run_id = null,
        auto_ad_index = null,
        auto_ad_run_kind = null
    where id = p_ground_id;
    return jsonb_build_object('ok', false, 'reason', 'manual');
  end if;

  -- Turning automatic ads off stops an automatic run. A manual play-all
  -- keeps going until it finishes or someone switches the scene.
  if g.auto_ads_enabled is distinct from true and not v_manual then
    update public.pp_grounds
    set mode = 'logos_score',
        active_ad_id = null,
        auto_ad_run_id = null,
        auto_ad_index = null,
        auto_ad_run_kind = null,
        updated_at = now()
    where id = p_ground_id
    returning mode, active_ad_id, updated_at, auto_ad_run_id, auto_ad_index, auto_ad_run_kind
      into v_mode, v_ad, v_updated, v_run, v_index, v_kind;
    return jsonb_build_object(
      'ok', true,
      'reason', 'off',
      'mode', v_mode,
      'active_ad', v_ad,
      'updated_at', v_updated,
      'run_id', v_run,
      'run_kind', v_kind,
      'index', v_index
    );
  end if;

  v_hold := private.pp_auto_ad_hold_seconds(g.active_ad_id);
  v_started := coalesce(g.ad_started_at, g.updated_at);
  if v_started is not null and now() < v_started + ((v_hold - 2) * interval '1 second') then
    return jsonb_build_object('ok', false, 'reason', 'early');
  end if;

  v_next := g.auto_ad_index + 1;
  if v_next < v_len then
    update public.pp_grounds
    set active_ad_id = v_playlist[v_next + 1],
        auto_ad_index = v_next,
        updated_at = now()
    where id = p_ground_id
    returning mode, active_ad_id, updated_at, auto_ad_run_id, auto_ad_index, auto_ad_run_kind
      into v_mode, v_ad, v_updated, v_run, v_index, v_kind;
  else
    update public.pp_grounds
    set mode = 'logos_score',
        active_ad_id = null,
        auto_ad_run_id = null,
        auto_ad_index = null,
        auto_ad_run_kind = null,
        updated_at = now()
    where id = p_ground_id
    returning mode, active_ad_id, updated_at, auto_ad_run_id, auto_ad_index, auto_ad_run_kind
      into v_mode, v_ad, v_updated, v_run, v_index, v_kind;
  end if;

  return jsonb_build_object(
    'ok', true,
    'reason', case when v_mode = 'ad' then 'next' else 'logos' end,
    'mode', v_mode,
    'active_ad', v_ad,
    'updated_at', v_updated,
    'run_id', v_run,
    'run_kind', v_kind,
    'index', v_index
  );
end;
$$;

comment on function public.pp_auto_ad_advance(text, text, timestamptz) is
  'Move a run to the next ad, or back to Logos + Score after the last one. A manual run includes the flyer. A newer scene switch wins because updated_at has to match.';

revoke all on function public.pp_auto_ad_advance(text, text, timestamptz) from public;
grant execute on function public.pp_auto_ad_advance(text, text, timestamptz) to anon, authenticated, service_role;

-- A scene switch that leaves the ad, or changes the ad without moving the
-- run cursor, is a stop. Play-all and advance both change the cursor in
-- the same update, so they are left alone.
create or replace function private.pp_grounds_stop_ad_run()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op <> 'UPDATE' then
    return new;
  end if;
  if new.mode is distinct from 'ad' or new.active_ad_id is null then
    new.auto_ad_run_id := null;
    new.auto_ad_index := null;
    new.auto_ad_run_kind := null;
  elsif new.auto_ad_run_id is null then
    new.auto_ad_index := null;
    new.auto_ad_run_kind := null;
  elsif new.auto_ad_run_id is not distinct from old.auto_ad_run_id
    and new.auto_ad_index is not distinct from old.auto_ad_index
    and (
      new.active_ad_id is distinct from old.active_ad_id
      or new.mode is distinct from old.mode
    )
  then
    new.auto_ad_run_id := null;
    new.auto_ad_index := null;
    new.auto_ad_run_kind := null;
  end if;
  return new;
end;
$$;

revoke all on function private.pp_grounds_stop_ad_run() from public, anon, authenticated;

drop trigger if exists pp_grounds_stop_ad_run on public.pp_grounds;
create trigger pp_grounds_stop_ad_run
  before update on public.pp_grounds
  for each row
  execute function private.pp_grounds_stop_ad_run();

-- Returning to logos now also stops a run. An image that is part of a run
-- stops too, so the flyer does not stay up. A manual image with no run
-- still stays until someone switches.
create or replace function public.pulseplay_return_to_logos(
  p_ground_id text,
  p_ad_id text,
  p_seen_at timestamptz
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  updated_count integer;
begin
  update public.pp_grounds as g
  set mode = 'logos_score',
      active_ad_id = null,
      auto_ad_run_id = null,
      auto_ad_index = null,
      auto_ad_run_kind = null,
      updated_at = now()
  where g.id = p_ground_id
    and g.mode = 'ad'
    and g.active_ad_id = p_ad_id
    and g.updated_at = p_seen_at
    and (
      g.auto_ad_run_id is not null
      or exists (
        select 1
        from public.pp_assets as a
        where a.id = g.active_ad_id
          and a.kind = 'ad'
          and (
            a.media_type = 'video'
            or (a.media_type is null and a.mime like 'video/%')
          )
      )
    );
  get diagnostics updated_count = row_count;
  return updated_count > 0;
end;
$$;

revoke all on function public.pulseplay_return_to_logos(text, text, timestamptz) from public;
grant execute on function public.pulseplay_return_to_logos(text, text, timestamptz) to anon, authenticated;

create or replace function private.pulseplay_expire_stuck_video_ads()
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  updated_count integer;
begin
  update public.pp_grounds as g
  set
    mode = 'logos_score',
    active_ad_id = null,
    auto_ad_run_id = null,
    auto_ad_index = null,
    auto_ad_run_kind = null,
    updated_at = now()
  where g.mode = 'ad'
    and g.active_ad_id is not null
    and g.ad_started_at is not null
    and (
      g.auto_ad_run_id is null
      or not exists (
        select 1
        from (
          select
            a.id,
            (row_number() over (order by ga.position) - 1)::integer as idx
          from public.pp_ground_ads as ga
          join public.pp_assets as a on a.id = ga.asset_id
          where ga.ground_id = g.id
            and a.kind = 'ad'
            and (
              coalesce(g.auto_ad_run_kind, '') = 'manual'
              or not private.pp_is_ad_flyer(a.label, a.description)
            )
        ) as playlist
        where playlist.idx = g.auto_ad_index
          and playlist.id = g.active_ad_id
      )
    )
    and exists (
      select 1
      from public.pp_assets as a
      where a.id = g.active_ad_id
        and a.kind = 'ad'
        and (
          a.media_type = 'video'
          or (a.media_type is null and a.mime like 'video/%')
        )
        and a.duration_seconds is not null
        and a.duration_seconds > 0
        and now() > g.ad_started_at + (a.duration_seconds + 3) * interval '1 second'
    );
  get diagnostics updated_count = row_count;
  return updated_count;
end;
$$;

revoke all on function private.pulseplay_expire_stuck_video_ads() from public, anon, authenticated;
