-- Post-game ads, and two full cycles for the innings break.
-- Pre-roll stays one cycle. Setting a stream status does not stop the broadcast.

alter table public.pp_grounds
  add column if not exists auto_ad_cycle integer,
  add column if not exists auto_ad_cycles integer,
  add column if not exists auto_ad_match_key text;

alter table public.pp_auto_ad_fires
  drop constraint if exists pp_auto_ad_fires_trigger_check;

alter table public.pp_auto_ad_fires
  add constraint pp_auto_ad_fires_trigger_check
  check (trigger in ('pre_roll', 'innings_break', 'post_game'));

create or replace function private.pp_auto_ad_cycles_for(p_trigger text)
returns integer
language sql
immutable
as $$
  select case p_trigger
    when 'innings_break' then 2
    when 'post_game' then 2
    else 1
  end;
$$;

revoke all on function private.pp_auto_ad_cycles_for(text) from public, anon, authenticated;

-- Mark the matching stream ended once a post-game run finishes or is
-- cancelled. The day board treats this status as complete. The broadcast
-- itself is left running.
create or replace function private.pp_auto_ad_end_stream(p_ground_id text, p_match_key text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_today date := (now() at time zone 'America/Los_Angeles')::date;
  v_id text;
begin
  if p_ground_id is null or p_match_key is null or p_match_key = '' then
    return;
  end if;

  select s.id
    into v_id
  from public.pp_streams as s
  join public.pp_grounds as g on g.id = p_ground_id
  where private.pp_auto_ground_matches(g.id, g.name, s.ground)
    and upper(coalesce(s.event, '')) = 'PSD'
    and s.date between v_today - 1 and v_today + 1
    and lower(coalesce(s.status, '')) not in ('ended', 'complete', 'revoked', 'failed')
    and (
      private.pp_auto_ad_key_for_url(s.scorecard_url) = p_match_key
      or private.pp_stream_start(s.date, s.start_local, s.timezone) <= now()
    )
  order by
    case when private.pp_auto_ad_key_for_url(s.scorecard_url) = p_match_key then 0 else 1 end,
    private.pp_stream_start(s.date, s.start_local, s.timezone) desc nulls last
  limit 1;

  if v_id is null then
    return;
  end if;

  update public.pp_streams
  set status = 'ended',
      updated_at = now()
  where id = v_id;
end;
$$;

revoke all on function private.pp_auto_ad_end_stream(text, text) from public, anon, authenticated;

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
  if p_trigger not in ('pre_roll', 'innings_break', 'post_game') then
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
      auto_ad_cycle = 1,
      auto_ad_cycles = private.pp_auto_ad_cycles_for(p_trigger),
      auto_ad_match_key = case when p_trigger = 'post_game' then p_match_key else null end,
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

create or replace function public.pp_auto_ad_post_game(p_ground_id text, p_match_key text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
begin
  if p_match_key is null
    or (
      p_match_key !~ '^[0-9]{1,12}:[0-9]{1,12}$'
      and p_match_key !~ '^sse:[A-Za-z0-9_-]{4,32}$'
    )
  then
    return jsonb_build_object('started', false, 'reason', 'match');
  end if;
  if not private.pp_auto_ad_key_linked(p_ground_id, p_match_key) then
    return jsonb_build_object('started', false, 'reason', 'unlinked');
  end if;
  return private.pp_auto_ad_begin(p_ground_id, 'post_game', p_match_key);
end;
$$;

comment on function public.pp_auto_ad_post_game(text, text) is
  'Play the automatic playlist twice once the match is final, then return to Logos + Score.';

revoke all on function public.pp_auto_ad_post_game(text, text) from public;
grant execute on function public.pp_auto_ad_post_game(text, text) to anon, authenticated, service_role;

create or replace function private.pp_auto_ad_score_phase(p_body jsonb)
returns text
language plpgsql
stable
set search_path = ''
as $$
declare
  v_data jsonb;
  v_values jsonb;
  v_second boolean;
  v_ended boolean;
  v_overs numeric;
  v_wickets numeric;
  v_revised numeric;
  v_scheduled numeric;
  v_total text;
  v_total_num numeric := 0;
  v_target numeric := 0;
  v_started boolean;
  v_text text;
begin
  if p_body is null or jsonb_typeof(p_body) <> 'object' then
    return 'unknown';
  end if;
  v_data := p_body->'data';
  if v_data is null or jsonb_typeof(v_data) <> 'object' then
    v_data := p_body;
  end if;
  v_values := v_data->'values';
  if v_values is null or jsonb_typeof(v_values) <> 'object' then
    return 'unknown';
  end if;
  v_second := lower(btrim(coalesce(v_values->>'isSecondInningsStarted', ''))) in ('1', 'true', 't', 'yes')
    or lower(btrim(coalesce(v_data->>'isSecondInningsStarted', ''))) in ('1', 'true', 't', 'yes');
  v_ended := lower(btrim(coalesce(v_values->>'isMatchEnded', ''))) in ('1', 'true', 't', 'yes');
  v_text := lower(concat_ws(' ',
    v_values->>'result',
    v_values->>'matchResult',
    v_values->>'resultText',
    v_values->>'matchStatus',
    v_values->>'status',
    v_values->>'wonBy',
    v_data->>'result',
    v_data->>'matchStatus'
  ));
  begin
    v_overs := coalesce(nullif(btrim(coalesce(v_values->>'overs', '')), '')::numeric, 0);
    v_wickets := coalesce(nullif(btrim(coalesce(v_values->>'tWickets', '')), '')::numeric, 0);
    v_revised := coalesce(nullif(btrim(coalesce(v_values->>'revisedOvers', '')), '')::numeric, 0);
    v_scheduled := coalesce(nullif(btrim(coalesce(v_values->>'totalOvers', '')), '')::numeric, 0);
    v_total_num := coalesce(nullif(btrim(coalesce(v_values->>'tTotal', '')), '')::numeric, 0);
  exception
    when others then
      return 'unknown';
  end;
  begin
    v_target := greatest(
      coalesce(nullif(btrim(coalesce(v_values->>'target', '')), '')::numeric, 0),
      coalesce(nullif(btrim(coalesce(v_values->>'revisedTarget', '')), '')::numeric, 0),
      coalesce(nullif(btrim(coalesce(v_data->>'target', '')), '')::numeric, 0)
    );
  exception
    when others then
      v_target := 0;
  end;
  if v_revised > 0 then
    v_scheduled := v_revised;
  end if;
  v_total := btrim(coalesce(v_values->>'tTotal', ''));
  v_started := v_overs > 0 or v_wickets > 0 or (v_total <> '' and v_total <> '0');
  if v_ended then
    return 'final';
  end if;
  if lower(btrim(coalesce(v_values->>'isSuperOver', v_data->>'isSuperOver', ''))) in ('1', 'true', 't', 'yes')
    or lower(btrim(coalesce(v_values->>'isTestOr2x', v_data->>'isIs2XCricket', ''))) in ('1', 'true', 't', 'yes')
  then
    return 'other';
  end if;
  if v_second and v_started and v_text ~ '(won by|\ywon\y|\ytied?\y|\ydrawn?\y|no result|abandoned)' then
    return 'final';
  end if;
  if v_second and v_started and v_scheduled > 0 and v_overs >= v_scheduled then
    return 'final';
  end if;
  if v_second and v_started and v_wickets >= 10 then
    return 'final';
  end if;
  if v_second and v_started and v_target > 0 and v_total_num >= v_target then
    return 'final';
  end if;
  if v_second and not v_started then
    return 'break';
  end if;
  if not v_second and v_scheduled > 0 and (v_overs >= v_scheduled or v_wickets >= 10) then
    return 'break';
  end if;
  if v_second and v_started then
    return 'second';
  end if;
  return 'other';
end;
$$;

revoke all on function private.pp_auto_ad_score_phase(jsonb) from public, anon, authenticated;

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
  v_cycle integer;
  v_cycles integer;
  v_updated timestamptz;
begin
  if p_ground_id is null or p_ad_id is null or p_seen_at is null then
    return jsonb_build_object('ok', false, 'reason', 'match');
  end if;

  select
    id, mode, active_ad_id, updated_at, ad_started_at, auto_ads_enabled,
    auto_ad_run_id, auto_ad_index, auto_ad_run_kind, auto_ad_cycle, auto_ad_cycles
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
          auto_ad_cycle = null,
          auto_ad_cycles = null,
          auto_ad_match_key = null,
          updated_at = now()
      where id = p_ground_id
      returning mode, active_ad_id, updated_at, auto_ad_run_id, auto_ad_index, auto_ad_run_kind, auto_ad_cycle, auto_ad_cycles
        into v_mode, v_ad, v_updated, v_run, v_index, v_kind, v_cycle, v_cycles;
      return jsonb_build_object(
        'ok', true, 'reason', 'logos', 'mode', v_mode, 'active_ad', v_ad,
        'updated_at', v_updated, 'run_id', v_run, 'run_kind', v_kind,
        'index', v_index, 'cycle', v_cycle, 'cycles', v_cycles
      );
    end if;
    update public.pp_grounds
    set auto_ad_run_id = null,
        auto_ad_index = null,
        auto_ad_run_kind = null,
        auto_ad_cycle = null,
        auto_ad_cycles = null,
        auto_ad_match_key = null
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
        auto_ad_cycle = null,
        auto_ad_cycles = null,
        auto_ad_match_key = null,
        updated_at = now()
    where id = p_ground_id
    returning mode, active_ad_id, updated_at, auto_ad_run_id, auto_ad_index, auto_ad_run_kind, auto_ad_cycle, auto_ad_cycles
      into v_mode, v_ad, v_updated, v_run, v_index, v_kind, v_cycle, v_cycles;
    return jsonb_build_object(
      'ok', true, 'reason', 'off', 'mode', v_mode, 'active_ad', v_ad,
      'updated_at', v_updated, 'run_id', v_run, 'run_kind', v_kind,
      'index', v_index, 'cycle', v_cycle, 'cycles', v_cycles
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
    returning mode, active_ad_id, updated_at, auto_ad_run_id, auto_ad_index, auto_ad_run_kind, auto_ad_cycle, auto_ad_cycles
      into v_mode, v_ad, v_updated, v_run, v_index, v_kind, v_cycle, v_cycles;
  elsif coalesce(g.auto_ad_cycle, 1) < coalesce(g.auto_ad_cycles, 1) then
    update public.pp_grounds
    set active_ad_id = v_playlist[1],
        auto_ad_index = 0,
        auto_ad_cycle = coalesce(g.auto_ad_cycle, 1) + 1,
        updated_at = now()
    where id = p_ground_id
    returning mode, active_ad_id, updated_at, auto_ad_run_id, auto_ad_index, auto_ad_run_kind, auto_ad_cycle, auto_ad_cycles
      into v_mode, v_ad, v_updated, v_run, v_index, v_kind, v_cycle, v_cycles;
  else
    update public.pp_grounds
    set mode = 'logos_score',
        active_ad_id = null,
        auto_ad_run_id = null,
        auto_ad_index = null,
        auto_ad_run_kind = null,
        auto_ad_cycle = null,
        auto_ad_cycles = null,
        auto_ad_match_key = null,
        updated_at = now()
    where id = p_ground_id
    returning mode, active_ad_id, updated_at, auto_ad_run_id, auto_ad_index, auto_ad_run_kind, auto_ad_cycle, auto_ad_cycles
      into v_mode, v_ad, v_updated, v_run, v_index, v_kind, v_cycle, v_cycles;
  end if;

  return jsonb_build_object(
    'ok', true,
    'reason', case when v_mode = 'ad' then 'next' else 'logos' end,
    'mode', v_mode,
    'active_ad', v_ad,
    'updated_at', v_updated,
    'run_id', v_run,
    'run_kind', v_kind,
    'index', v_index,
    'cycle', v_cycle,
    'cycles', v_cycles
  );
end;
$$;

comment on function public.pp_auto_ad_advance(text, text, timestamptz) is
  'Move a run to the next ad. At the end of a cycle, start the next cycle when one remains, otherwise return to Logos + Score.';

revoke all on function public.pp_auto_ad_advance(text, text, timestamptz) from public;
grant execute on function public.pp_auto_ad_advance(text, text, timestamptz) to anon, authenticated, service_role;

create or replace function private.pp_grounds_stop_ad_run()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_clear boolean := false;
begin
  if tg_op <> 'UPDATE' then
    return new;
  end if;
  if new.mode is distinct from 'ad' or new.active_ad_id is null then
    v_clear := true;
  elsif new.auto_ad_run_id is null then
    v_clear := true;
  elsif new.auto_ad_run_id is not distinct from old.auto_ad_run_id
    and new.auto_ad_index is not distinct from old.auto_ad_index
    and (
      new.active_ad_id is distinct from old.active_ad_id
      or new.mode is distinct from old.mode
    )
  then
    v_clear := true;
  end if;

  if v_clear then
    if old.auto_ad_match_key is not null and old.auto_ad_run_id is not null then
      begin
        perform private.pp_auto_ad_end_stream(old.id, old.auto_ad_match_key);
      exception
        when others then
          null;
      end;
    end if;
    new.auto_ad_run_id := null;
    new.auto_ad_index := null;
    new.auto_ad_run_kind := null;
    new.auto_ad_cycle := null;
    new.auto_ad_cycles := null;
    new.auto_ad_match_key := null;
  end if;
  return new;
end;
$$;

revoke all on function private.pp_grounds_stop_ad_run() from public, anon, authenticated;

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
        elsif v_phase = 'final' then
          v_result := public.pp_auto_ad_post_game(v_row.ground_id, v_row.match_key);
          if coalesce(v_result->>'started', '') = 'true' then
            v_actions := v_actions + 1;
          end if;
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
          and fire.trigger = 'post_game'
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
  'Minute job. Innings break and post-game each play two cycles. Score fetches continue until the post-game fire exists.';

revoke all on function private.pp_auto_ad_service_tick() from public, anon, authenticated;
grant execute on function private.pp_auto_ad_service_tick() to service_role;
