-- A non-video ad in a run holds for 5 seconds, then the run advances or
-- returns to Logos + Score. The minute job does this itself after 10
-- seconds, so a YoloBox that never calls advance cannot leave a png up.
--
-- The same job was aborting every minute: pp_auto_ad_score_target's
-- output column score_url made "select score_url" ambiguous, and that
-- error rolled back the advance in the same transaction.
--
-- Apply by hand after review. Does not replace the per-ground ad save
-- function and does not insert or delete ad assignments.

-- One place for the 5 second still-ad hold.
create or replace function private.pp_auto_ad_still_hold_seconds()
returns numeric
language sql
immutable
set search_path = ''
as $$
  select 5::numeric;
$$;

revoke all on function private.pp_auto_ad_still_hold_seconds() from public, anon, authenticated;

-- Image by media type, mime, or file extension. Not by the file's name.
create or replace function private.pp_auto_ad_is_still(p_asset_id text)
returns boolean
language sql
stable
set search_path = ''
as $$
  select exists (
    select 1
    from public.pp_assets as a
    where a.id = p_asset_id
      and a.kind = 'ad'
      and a.media_type is distinct from 'video'
      and (a.mime is null or a.mime not like 'video/%')
      and (
        a.media_type = 'image'
        or a.mime like 'image/%'
        or lower(coalesce(a.storage_path, '')) ~ '\.(png|jpe?g|gif|webp|svg)(\?|$)'
      )
  );
$$;

revoke all on function private.pp_auto_ad_is_still(text) from public, anon, authenticated;

create or replace function private.pp_auto_ad_hold_seconds(p_asset_id text)
returns numeric
language sql
stable
set search_path = ''
as $$
  select case
    when private.pp_auto_ad_is_still(p_asset_id) then private.pp_auto_ad_still_hold_seconds()
    else coalesce(
      (
        select a.duration_seconds
        from public.pp_assets as a
        where a.id = p_asset_id
          and a.duration_seconds > 0
      ),
      15
    )
  end;
$$;

comment on function private.pp_auto_ad_hold_seconds(text) is
  'Seconds a run holds an ad. A non-video ad holds for 5 seconds. A video uses its duration, or 15 seconds when that is missing.';

revoke all on function private.pp_auto_ad_hold_seconds(text) from public, anon, authenticated;

-- The one-argument playlist stays the automatic list (flyer skipped).
-- It calls the two-argument function so the two cannot drift.
create or replace function private.pp_auto_ad_playlist(p_ground_id text)
returns text[]
language sql
stable
set search_path = ''
as $$
  select private.pp_auto_ad_playlist(p_ground_id, false);
$$;

revoke all on function private.pp_auto_ad_playlist(text) from public, anon, authenticated;

-- Qualify the ground columns. The function's output column is also
-- named score_url, and an unqualified select aborted the minute job.
create or replace function private.pp_auto_ad_score_target(p_ground_id text)
returns table (score_url text, match_key text)
language plpgsql
stable
set search_path = ''
as $$
declare
  g record;
  v_url text;
  v_key text;
begin
  select grounds.id, grounds.name, grounds.score_url, grounds.score_overlays
    into g
  from public.pp_grounds as grounds
  where grounds.id = p_ground_id;
  if not found then
    return;
  end if;
  select ov->>'url'
    into v_url
  from jsonb_array_elements(coalesce(g.score_overlays, '[]'::jsonb)) as ov
  where ov->>'active' = 'true'
    and coalesce(ov->>'url', '') <> ''
  limit 1;
  if v_url is null or btrim(v_url) = '' then
    v_url := g.score_url;
  end if;
  v_key := private.pp_auto_ad_key_for_url(v_url);
  if v_key is null then
    select s.scorecard_url
      into v_url
    from public.pp_streams as s
    where private.pp_auto_ground_matches(g.id, g.name, s.ground)
      and upper(btrim(coalesce(s.event, ''))) = 'PSD'
      and coalesce(s.scorecard_url, '') <> ''
      and s.date between ((now() at time zone 'America/Los_Angeles')::date - 1)
                      and ((now() at time zone 'America/Los_Angeles')::date + 1)
    order by abs(extract(epoch from (private.pp_stream_start(s.date, s.start_local, s.timezone) - now())))
    limit 1;
    v_key := private.pp_auto_ad_key_for_url(v_url);
  end if;
  if v_key is null or v_url is null then
    return;
  end if;
  score_url := v_url;
  match_key := v_key;
  return next;
end;
$$;

revoke all on function private.pp_auto_ad_score_target(text) from public, anon, authenticated;

-- A still whose run cursor does not match goes to Logos + Score instead
-- of staying on screen with the run cleared.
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
    if private.pp_auto_ad_is_still(g.active_ad_id) then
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
        'reason', 'logos',
        'mode', v_mode,
        'active_ad', v_ad,
        'updated_at', v_updated,
        'run_id', v_run,
        'run_kind', v_kind,
        'index', v_index
      );
    end if;
    update public.pp_grounds
    set auto_ad_run_id = null,
        auto_ad_index = null,
        auto_ad_run_kind = null
    where id = p_ground_id;
    return jsonb_build_object('ok', false, 'reason', 'manual');
  end if;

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

revoke all on function public.pp_auto_ad_advance(text, text, timestamptz) from public;
grant execute on function public.pp_auto_ad_advance(text, text, timestamptz) to anon, authenticated, service_role;

-- A lone image tap can return after it has been up for 4 seconds.
-- A video still returns when it ends. An image with no run and no elapsed
-- time stays until someone switches.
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
      or (
        private.pp_auto_ad_is_still(g.active_ad_id)
        and coalesce(g.ad_started_at, g.updated_at) <= now() - interval '4 seconds'
      )
    );
  get diagnostics updated_count = row_count;
  return updated_count > 0;
end;
$$;

revoke all on function public.pulseplay_return_to_logos(text, text, timestamptz) from public;
grant execute on function public.pulseplay_return_to_logos(text, text, timestamptz) to anon, authenticated;

create or replace function private.pp_auto_ad_service_tick()
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actions integer := 0;
  v_row record;
  v_target record;
  v_phase text;
  v_body jsonb;
  v_request bigint;
  v_result jsonb;
  v_club text;
  v_match text;
  v_url text;
  v_due interval;
begin
  for v_row in
    select id
    from public.pp_grounds
    where auto_ads_enabled is true
  loop
    v_result := public.pp_auto_ad_preroll(v_row.id);
    if coalesce(v_result->>'started', '') = 'true' then
      v_actions := v_actions + 1;
    end if;
  end loop;

  -- Stills are due after 10 seconds, not after a video length.
  -- This commits even if the score fetch below fails.
  for v_row in
    select id, active_ad_id, updated_at, ad_started_at, auto_ad_run_id
    from public.pp_grounds
    where auto_ad_run_id is not null
      and mode = 'ad'
      and active_ad_id is not null
  loop
    if private.pp_auto_ad_is_still(v_row.active_ad_id) then
      v_due := interval '10 seconds';
    else
      v_due := (private.pp_auto_ad_hold_seconds(v_row.active_ad_id) + 2.5) * interval '1 second';
    end if;
    if now() >= coalesce(v_row.ad_started_at, v_row.updated_at) + v_due then
      v_result := public.pp_auto_ad_advance(v_row.id, v_row.active_ad_id, v_row.updated_at);
      if coalesce(v_result->>'ok', '') = 'true' then
        v_actions := v_actions + 1;
      end if;
    end if;
  end loop;

  update public.pp_grounds
  set auto_ad_run_id = null,
      auto_ad_index = null
  where auto_ad_run_id is not null
    and mode is distinct from 'ad';

  begin
    for v_row in
      select f.id, f.ground_id, f.match_key, f.created_at, r.status_code, r.content
      from public.pp_auto_ad_fetches as f
      left join net._http_response as r on r.id = f.request_id
      where f.created_at < now() - interval '2 seconds'
    loop
      if v_row.status_code = 200 and v_row.content is not null and char_length(v_row.content) < 500000 then
        begin
          v_body := v_row.content::jsonb;
          v_phase := private.pp_auto_ad_score_phase(v_body);
        exception
          when others then
            v_phase := 'unknown';
        end;
        if v_phase = 'break' then
          v_result := public.pp_auto_ad_innings(v_row.ground_id, v_row.match_key);
          if coalesce(v_result->>'started', '') = 'true' then
            v_actions := v_actions + 1;
          end if;
        elsif v_phase = 'passed' then
          insert into public.pp_auto_ad_fires (ground_id, match_key, trigger)
          values (v_row.ground_id, v_row.match_key, 'innings_break')
          on conflict (ground_id, match_key, trigger) do nothing;
        end if;
      end if;
      if v_row.status_code is not null or v_row.created_at < now() - interval '2 minutes' then
        delete from public.pp_auto_ad_fetches where id = v_row.id;
      end if;
    end loop;

    for v_row in
      select id
      from public.pp_grounds
      where auto_ads_enabled is true
    loop
      if exists (
        select 1
        from public.pp_auto_ad_fetches as f
        where f.ground_id = v_row.id
          and f.created_at > now() - interval '45 seconds'
      ) then
        continue;
      end if;
      select t.score_url, t.match_key
        into v_target
      from private.pp_auto_ad_score_target(v_row.id) as t;
      if not found or v_target.match_key is null or v_target.match_key !~ '^[0-9]{1,12}:[0-9]{1,12}$' then
        continue;
      end if;
      if exists (
        select 1
        from public.pp_auto_ad_fires as fire
        where fire.ground_id = v_row.id
          and fire.match_key = v_target.match_key
          and fire.trigger = 'innings_break'
      ) then
        continue;
      end if;
      v_club := split_part(v_target.match_key, ':', 1);
      v_match := split_part(v_target.match_key, ':', 2);
      v_url := 'https://core-prod-origin.cricclubs.com/core/scoring/livescore/liveScoreOverlayData?clubId='
        || v_club || '&matchId=' || v_match;
      begin
        v_request := net.http_get(
          v_url,
          '{}'::jsonb,
          jsonb_build_object(
            'Accept', 'application/json',
            'x-api-key', 'KmBjP2024',
            'x-consumer-key', 'raVI88cc'
          ),
          8000
        );
      exception
        when others then
          v_request := null;
      end;
      if v_request is not null then
        insert into public.pp_auto_ad_fetches (ground_id, match_key, request_id)
        values (v_row.id, v_target.match_key, v_request);
      end if;
    end loop;
  exception
    when others then
      null;
  end;

  return v_actions;
end;
$$;

comment on function private.pp_auto_ad_service_tick() is
  'Minute job. A non-video ad in a run advances after 10 seconds. A score-fetch error does not undo that.';

revoke all on function private.pp_auto_ad_service_tick() from public, anon, authenticated;
grant execute on function private.pp_auto_ad_service_tick() to service_role;
