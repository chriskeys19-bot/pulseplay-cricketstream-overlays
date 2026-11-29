-- Automatic ads for one ground at a time.
--
-- A ground with auto_ads_enabled plays its pp_ground_ads in order, skipping
-- any ad whose label or description contains the word "flyer" (the PSD
-- "Interval Flyer"), then returns to logos + score.
--
-- Trigger pre_roll: pp_streams start time, five minutes before, for a stream
-- whose ground name maps to this ground. The clock is Postgres now(), in the
-- stream's timezone (Pacific unless the row says Central).
-- Trigger innings_break: the live score for the score URL on the ground
-- (active score overlay, else score_url, else a PSD pp_streams.scorecard_url
-- for that ground). Once per match.
--
-- The YoloBox overlay calls pp_auto_ad_advance when the ad's own timer
-- finishes, so the cuts are back to back. private.pp_auto_ad_service_tick
-- runs every minute even if that page is closed: it starts due pre-rolls,
-- reads the CricClubs live score, and advances a run the page did not.
--
-- Apply by hand after review. Touches only pp_ tables and private helpers.
-- Does not change pp_set_ground_ads or the per-ground ad save path.
-- Manual Logos + Score and single-ad switches still write pp_grounds
-- themselves. pulseplay_return_to_logos ignores a row that is inside a run,
-- so an older overlay cannot end the run on the first video.

do $$
begin
  if not exists (
    select 1
    from information_schema.columns
    where table_schema = 'public'
      and table_name = 'pp_grounds'
      and column_name = 'auto_ads_enabled'
  ) then
    alter table public.pp_grounds
      add column auto_ads_enabled boolean not null default true;
    update public.pp_grounds
    set auto_ads_enabled = false
    where id = 'pms1'
       or lower(btrim(name)) in ('pms1', 'pms-1');
  end if;
end $$;

alter table public.pp_grounds
  add column if not exists auto_ad_run_id uuid,
  add column if not exists auto_ad_index integer;

alter table public.pp_grounds
  drop constraint if exists pp_grounds_auto_ad_index_check;

alter table public.pp_grounds
  add constraint pp_grounds_auto_ad_index_check
  check (auto_ad_index is null or auto_ad_index >= 0);

comment on column public.pp_grounds.auto_ads_enabled is
  'When true, this ground plays its ads automatically at the pre-roll and the innings break. Defaults on. PMS1 is off.';

comment on column public.pp_grounds.auto_ad_run_id is
  'Set while an automatic ad rotation is on air. Null for Logos + Score and for a manual ad.';

comment on column public.pp_grounds.auto_ad_index is
  'Zero-based index into the flyer-skipped playlist for auto_ad_run_id.';

create table if not exists public.pp_auto_ad_fires (
  id bigint generated always as identity primary key,
  ground_id text not null,
  match_key text not null,
  trigger text not null check (trigger in ('pre_roll', 'innings_break')),
  fired_at timestamptz not null default now(),
  constraint pp_auto_ad_fires_key_len check (char_length(match_key) between 1 and 80),
  constraint pp_auto_ad_fires_once unique (ground_id, match_key, trigger)
);

comment on table public.pp_auto_ad_fires is
  'One successful automatic rotation per ground, match, and trigger. A busy or empty attempt is not recorded, so it can retry.';

create index if not exists pp_auto_ad_fires_ground_idx
  on public.pp_auto_ad_fires (ground_id, fired_at desc);

alter table public.pp_auto_ad_fires enable row level security;

revoke all on public.pp_auto_ad_fires from public, anon;
grant select on public.pp_auto_ad_fires to authenticated;

drop policy if exists pp_auto_ad_fires_admin_select on public.pp_auto_ad_fires;
create policy pp_auto_ad_fires_admin_select
  on public.pp_auto_ad_fires
  for select
  to authenticated
  using ((select private.is_pp_admin()));

create table if not exists public.pp_auto_ad_fetches (
  id bigint generated always as identity primary key,
  ground_id text not null,
  match_key text not null,
  request_id bigint not null,
  created_at timestamptz not null default now(),
  constraint pp_auto_ad_fetches_key_len check (char_length(match_key) between 1 and 80)
);

comment on table public.pp_auto_ad_fetches is
  'In-flight pg_net reads of the CricClubs live score for automatic innings detection. Not a client table.';

create index if not exists pp_auto_ad_fetches_ground_idx
  on public.pp_auto_ad_fetches (ground_id, created_at desc);

alter table public.pp_auto_ad_fetches enable row level security;

revoke all on public.pp_auto_ad_fetches from public, anon, authenticated;

-- "flyer" as its own word, or "adflyer" with the space and punctuation removed.
-- "Interval Flyer" and "Ad Flyer" match. Sponsor file names do not.
create or replace function private.pp_is_ad_flyer(p_label text, p_description text)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select
    (
      ' ' || regexp_replace(
        lower(coalesce(p_label, '') || ' ' || coalesce(p_description, '')),
        '[^a-z0-9]+',
        ' ',
        'g'
      ) || ' '
    ) like '% flyer %'
    or regexp_replace(
      lower(coalesce(p_label, '') || ' ' || coalesce(p_description, '')),
      '[^a-z0-9]+',
      '',
      'g'
    ) like '%adflyer%';
$$;

revoke all on function private.pp_is_ad_flyer(text, text) from public, anon, authenticated;

create or replace function private.pp_auto_ad_playlist(p_ground_id text)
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
    and not private.pp_is_ad_flyer(a.label, a.description);
$$;

revoke all on function private.pp_auto_ad_playlist(text) from public, anon, authenticated;

create or replace function private.pp_auto_ad_hold_seconds(p_asset_id text)
returns numeric
language sql
stable
set search_path = ''
as $$
  select coalesce(
    (
      select a.duration_seconds
      from public.pp_assets as a
      where a.id = p_asset_id
        and a.duration_seconds > 0
    ),
    15
  );
$$;

comment on function private.pp_auto_ad_hold_seconds(text) is
  'Seconds the automatic rotation holds an ad. A missing duration, including an image that is not the flyer, holds for 15 seconds.';

revoke all on function private.pp_auto_ad_hold_seconds(text) from public, anon, authenticated;

-- Same ground names as js/streams.js and js/scope.js, including PMS-2, HPMS, and Sycamore 3.
create or replace function private.pp_auto_ground_matches(p_id text, p_name text, p_stream_ground text)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select
    lower(btrim(coalesce(p_stream_ground, ''))) = lower(btrim(coalesce(p_name, '')))
    or lower(btrim(coalesce(p_stream_ground, ''))) = lower(btrim(coalesce(p_id, '')))
    or exists (
      select 1
      from (
        values
          ('stanford', 'stanfordu9'),
          ('cts west', 'ctsu11'),
          ('4leaf east', '4leaf'),
          ('4leaf', '4leaf'),
          ('sycamore 2', 'sycamore2'),
          ('sycamore 3', 'sycamore3'),
          ('sycamore3', 'sycamore3'),
          ('pms-1', 'pms1'),
          ('pms1', 'pms1'),
          ('pms-2', 'pms2'),
          ('pms2', 'pms2'),
          ('hpms', 'hpms')
      ) as alias (stream_ground, ground_id)
      where alias.stream_ground = lower(btrim(coalesce(p_stream_ground, '')))
        and alias.ground_id = lower(btrim(coalesce(p_id, '')))
    );
$$;

revoke all on function private.pp_auto_ground_matches(text, text, text) from public, anon, authenticated;

-- "8:30 AM" in Pacific, or Central when the stream row says so.
create or replace function private.pp_stream_start(p_date date, p_start text, p_zone text)
returns timestamptz
language sql
stable
set search_path = ''
as $$
  select case
    when p_date is not null
      and btrim(coalesce(p_start, '')) ~* '^[0-9]{1,2}:[0-9]{2} [AP]M$'
    then (
      p_date + to_timestamp(upper(btrim(p_start)), 'HH12:MI AM')::time
    ) at time zone case lower(btrim(coalesce(p_zone, '')))
      when 'central' then 'America/Chicago'
      else 'America/Los_Angeles'
    end
    else null
  end;
$$;

revoke all on function private.pp_stream_start(date, text, text) from public, anon, authenticated;

create or replace function private.pp_auto_ad_key_for_url(p_url text)
returns text
language plpgsql
immutable
set search_path = ''
as $$
declare
  v_url text := coalesce(p_url, '');
  v_club text;
  v_match text;
  v_code text;
begin
  if v_url !~* '^https://([a-z0-9-]+\.)*cricclubs\.com($|/|\?)' then
    return null;
  end if;
  v_club := substring(v_url from '[?&]clubId=([0-9]{1,12})');
  v_match := substring(v_url from '[?&]matchId=([0-9]{1,12})');
  if v_club is not null and v_match is not null then
    return v_club || ':' || v_match;
  end if;
  v_code := substring(v_url from '^https://overlay\.cricclubs\.com/([A-Za-z0-9_-]{4,32})/?($|\?)');
  if v_code is null then
    return null;
  end if;
  if lower(v_code) in (
    'ninjacaster', 'cc12', 'cc_1712', 'milc', 'logsview', 'scoreview', 'clientupdates', 'assets'
  ) then
    return null;
  end if;
  return 'sse:' || v_code;
end;
$$;

revoke all on function private.pp_auto_ad_key_for_url(text) from public, anon, authenticated;

create or replace function private.pp_auto_ad_key_linked(p_ground_id text, p_match_key text)
returns boolean
language plpgsql
stable
set search_path = ''
as $$
declare
  g record;
  v_url text;
begin
  if p_match_key is null or btrim(p_match_key) = '' then
    return false;
  end if;
  select id, name, score_url, score_overlays
    into g
  from public.pp_grounds
  where id = p_ground_id;
  if not found then
    return false;
  end if;
  if private.pp_auto_ad_key_for_url(g.score_url) = p_match_key then
    return true;
  end if;
  if exists (
    select 1
    from jsonb_array_elements(coalesce(g.score_overlays, '[]'::jsonb)) as ov
    where private.pp_auto_ad_key_for_url(ov->>'url') = p_match_key
  ) then
    return true;
  end if;
  return exists (
    select 1
    from public.pp_streams as s
    where private.pp_auto_ground_matches(g.id, g.name, s.ground)
      and upper(btrim(coalesce(s.event, ''))) = 'PSD'
      and private.pp_auto_ad_key_for_url(s.scorecard_url) = p_match_key
  );
end;
$$;

revoke all on function private.pp_auto_ad_key_linked(text, text) from public, anon, authenticated;

-- Mirrors js/cricclubs-live.js assess() for the REST liveScoreOverlayData body.
-- break: first innings all out or overs complete, or the between-innings state.
-- passed: match over, or the second innings has already started for real.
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
  v_started boolean;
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
  if lower(btrim(coalesce(v_values->>'isSuperOver', v_data->>'isSuperOver', ''))) in ('1', 'true', 't', 'yes')
    or lower(btrim(coalesce(v_values->>'isTestOr2x', v_data->>'isIs2XCricket', ''))) in ('1', 'true', 't', 'yes')
  then
    return 'other';
  end if;
  begin
    v_overs := coalesce(nullif(btrim(coalesce(v_values->>'overs', '')), '')::numeric, 0);
    v_wickets := coalesce(nullif(btrim(coalesce(v_values->>'tWickets', '')), '')::numeric, 0);
    v_revised := coalesce(nullif(btrim(coalesce(v_values->>'revisedOvers', '')), '')::numeric, 0);
    v_scheduled := coalesce(nullif(btrim(coalesce(v_values->>'totalOvers', '')), '')::numeric, 0);
  exception
    when others then
      return 'unknown';
  end;
  if v_revised > 0 then
    v_scheduled := v_revised;
  end if;
  v_total := btrim(coalesce(v_values->>'tTotal', ''));
  v_started := v_overs > 0 or v_wickets > 0 or (v_total <> '' and v_total <> '0');
  if v_ended then
    return 'passed';
  end if;
  if v_second and not v_started then
    return 'break';
  end if;
  if not v_second and v_scheduled > 0 and (v_overs >= v_scheduled or v_wickets >= 10) then
    return 'break';
  end if;
  if v_second and v_started then
    return 'passed';
  end if;
  return 'other';
end;
$$;

revoke all on function private.pp_auto_ad_score_phase(jsonb) from public, anon, authenticated;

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
  select id, name, score_url, score_overlays
    into g
  from public.pp_grounds
  where id = p_ground_id;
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

  v_playlist := private.pp_auto_ad_playlist(p_ground_id);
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
      updated_at = now()
  where id = p_ground_id;

  return jsonb_build_object(
    'started', true,
    'reason', 'started',
    'run_id', v_run,
    'active_ad', v_first
  );
end;
$$;

revoke all on function private.pp_auto_ad_begin(text, text, text) from public, anon, authenticated;
grant execute on function private.pp_auto_ad_begin(text, text, text) to service_role;

create or replace function public.pp_auto_ad_preroll(p_ground_id text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  g record;
  v_row record;
  v_start timestamptz;
  v_result jsonb;
  v_seen boolean := false;
begin
  select id, name, auto_ads_enabled
    into g
  from public.pp_grounds
  where id = p_ground_id;
  if not found then
    return jsonb_build_object('started', false, 'reason', 'ground');
  end if;
  if g.auto_ads_enabled is distinct from true then
    return jsonb_build_object('started', false, 'reason', 'off');
  end if;

  for v_row in
    select s.id, s.date, s.start_local, s.timezone, s.status
    from public.pp_streams as s
    where private.pp_auto_ground_matches(g.id, g.name, s.ground)
      and upper(btrim(coalesce(s.event, ''))) = 'PSD'
      and s.date between ((now() at time zone 'America/Los_Angeles')::date - 1)
                      and ((now() at time zone 'America/Los_Angeles')::date + 1)
      and lower(btrim(coalesce(s.status, ''))) not in ('ended', 'complete', 'revoked')
    order by s.date, s.start_local
  loop
    v_start := private.pp_stream_start(v_row.date, v_row.start_local, v_row.timezone);
    if v_start is null then
      continue;
    end if;
    -- Open from five minutes before the start until two and a half minutes
    -- before it. The rotation is about two and a half minutes, so a start at
    -- the end of the window still finishes as the match begins.
    if now() < v_start - interval '5 minutes'
      or now() >= v_start - interval '2 minutes 30 seconds'
    then
      continue;
    end if;
    v_seen := true;
    v_result := private.pp_auto_ad_begin(p_ground_id, 'pre_roll', v_row.id);
    if coalesce(v_result->>'started', '') = 'true'
      or coalesce(v_result->>'reason', '') in ('busy', 'off')
    then
      return v_result;
    end if;
  end loop;

  if v_seen then
    return coalesce(v_result, jsonb_build_object('started', false, 'reason', 'already'));
  end if;
  return jsonb_build_object('started', false, 'reason', 'none');
end;
$$;

comment on function public.pp_auto_ad_preroll(text) is
  'Start the automatic rotation if a PSD stream for this ground is inside the five-minute window. Anonymous renderers may call it. It does not return stream keys.';

revoke all on function public.pp_auto_ad_preroll(text) from public;
grant execute on function public.pp_auto_ad_preroll(text) to anon, authenticated, service_role;

create or replace function public.pp_auto_ad_innings(p_ground_id text, p_match_key text)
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
  return private.pp_auto_ad_begin(p_ground_id, 'innings_break', p_match_key);
end;
$$;

comment on function public.pp_auto_ad_innings(text, text) is
  'Start the innings-break rotation once for a match id that is already linked to this ground. The caller has to have seen the break. The minute tick checks the live score itself before it calls this.';

revoke all on function public.pp_auto_ad_innings(text, text) from public;
grant execute on function public.pp_auto_ad_innings(text, text) to anon, authenticated, service_role;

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
  v_mode text;
  v_ad text;
  v_run uuid;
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
    auto_ad_index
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

  v_playlist := private.pp_auto_ad_playlist(p_ground_id);
  v_len := coalesce(array_length(v_playlist, 1), 0);
  if g.auto_ad_index is null
    or g.auto_ad_index < 0
    or g.auto_ad_index >= v_len
    or v_playlist[g.auto_ad_index + 1] is distinct from g.active_ad_id
  then
    update public.pp_grounds
    set auto_ad_run_id = null,
        auto_ad_index = null
    where id = p_ground_id;
    return jsonb_build_object('ok', false, 'reason', 'manual');
  end if;

  if g.auto_ads_enabled is distinct from true then
    update public.pp_grounds
    set mode = 'logos_score',
        active_ad_id = null,
        auto_ad_run_id = null,
        auto_ad_index = null,
        updated_at = now()
    where id = p_ground_id
    returning mode, active_ad_id, updated_at, auto_ad_run_id, auto_ad_index
      into v_mode, v_ad, v_updated, v_run, v_index;
    return jsonb_build_object(
      'ok', true,
      'reason', 'off',
      'mode', v_mode,
      'active_ad', v_ad,
      'updated_at', v_updated,
      'run_id', v_run,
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
    returning mode, active_ad_id, updated_at, auto_ad_run_id, auto_ad_index
      into v_mode, v_ad, v_updated, v_run, v_index;
  else
    update public.pp_grounds
    set mode = 'logos_score',
        active_ad_id = null,
        auto_ad_run_id = null,
        auto_ad_index = null,
        updated_at = now()
    where id = p_ground_id
    returning mode, active_ad_id, updated_at, auto_ad_run_id, auto_ad_index
      into v_mode, v_ad, v_updated, v_run, v_index;
  end if;

  return jsonb_build_object(
    'ok', true,
    'reason', case when v_mode = 'ad' then 'next' else 'logos' end,
    'mode', v_mode,
    'active_ad', v_ad,
    'updated_at', v_updated,
    'run_id', v_run,
    'index', v_index
  );
end;
$$;

comment on function public.pp_auto_ad_advance(text, text, timestamptz) is
  'Move an automatic rotation to the next ad, or back to Logos + Score after the last one. A newer manual switch wins because updated_at has to match.';

revoke all on function public.pp_auto_ad_advance(text, text, timestamptz) from public;
grant execute on function public.pp_auto_ad_advance(text, text, timestamptz) to anon, authenticated, service_role;

-- Same headers the public CricClubs overlay page already sends.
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
    if now() >= coalesce(v_row.ad_started_at, v_row.updated_at)
      + ((private.pp_auto_ad_hold_seconds(v_row.active_ad_id) + 2.5) * interval '1 second')
    then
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

  return v_actions;
end;
$$;

comment on function private.pp_auto_ad_service_tick() is
  'Minute job: pre-roll from pp_streams, innings break from the CricClubs live score, and advance a rotation the overlay did not.';

revoke all on function private.pp_auto_ad_service_tick() from public, anon, authenticated;
grant execute on function private.pp_auto_ad_service_tick() to service_role;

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
      updated_at = now()
  where g.id = p_ground_id
    and g.mode = 'ad'
    and g.active_ad_id = p_ad_id
    and g.updated_at = p_seen_at
    and g.auto_ad_run_id is null
    and exists (
      select 1
      from public.pp_assets as a
      where a.id = g.active_ad_id
        and a.kind = 'ad'
        and (
          a.media_type = 'video'
          or (a.media_type is null and a.mime like 'video/%')
        )
    );
  get diagnostics updated_count = row_count;
  return updated_count > 0;
end;
$$;

revoke all on function public.pulseplay_return_to_logos(text, text, timestamptz) from public;
grant execute on function public.pulseplay_return_to_logos(text, text, timestamptz) to anon, authenticated;

-- The production minute job. A matching automatic run is left for the tick
-- above. Any other video that has run past its length still returns to logos.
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
            and not private.pp_is_ad_flyer(a.label, a.description)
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

do $$
declare
  existing bigint;
begin
  select jobid
    into existing
  from cron.job
  where jobname = 'pp-auto-ads';
  if existing is not null then
    perform cron.unschedule(existing);
  end if;
end $$;

select cron.schedule(
  'pp-auto-ads',
  '* * * * *',
  $cron$select private.pp_auto_ad_service_tick()$cron$
);
