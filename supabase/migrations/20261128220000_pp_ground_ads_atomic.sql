-- Replace one ground's ad playlist in a single transaction, and keep an
-- audit row for every insert and delete on pp_ground_ads.
--
-- Pulse Play tables only. Does not change club tables.
-- Apply this by hand after review. Until it is applied, the dashboard
-- falls back to an upsert-then-delete-extras write for that one ground
-- and does not delete every ground's ads first.

alter table public.pp_ground_ads
  add column if not exists created_at timestamptz not null default now();

comment on column public.pp_ground_ads.created_at is
  'When this ad was assigned to the ground. Left unchanged when only position changes.';

create or replace function public.pp_set_ground_ads(
  p_ground_id text,
  p_asset_ids text[]
)
returns void
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_asset_id text;
  v_seen text[] := '{}';
  v_pos integer := 0;
begin
  if p_ground_id is null or btrim(p_ground_id) = '' then
    raise exception 'ground id is required' using errcode = '22023';
  end if;
  if p_asset_ids is null then
    raise exception 'ad id list is required' using errcode = '22023';
  end if;

  -- SECURITY INVOKER: this select and the writes below run as the caller,
  -- so pp_grounds and pp_ground_ads row level security still apply.
  if not exists (
    select 1
    from public.pp_grounds as g
    where g.id = p_ground_id
  ) then
    raise exception 'ground not found or not visible' using errcode = '42501';
  end if;

  delete from public.pp_ground_ads as link
  where link.ground_id = p_ground_id
    and not (link.asset_id = any (p_asset_ids));

  foreach v_asset_id in array p_asset_ids loop
    if v_asset_id is null or btrim(v_asset_id) = '' then
      continue;
    end if;
    if v_asset_id = any (v_seen) then
      continue;
    end if;
    v_seen := array_append(v_seen, v_asset_id);
    insert into public.pp_ground_ads as link (ground_id, asset_id, position)
    values (p_ground_id, v_asset_id, v_pos)
    on conflict (ground_id, asset_id) do update
      set position = excluded.position;
    v_pos := v_pos + 1;
  end loop;
end;
$$;

comment on function public.pp_set_ground_ads(text, text[]) is
  'Replace one ground''s ordered ad ids in one transaction. Empty array clears that ground only. Null is rejected.';

revoke all on function public.pp_set_ground_ads(text, text[]) from public;
revoke all on function public.pp_set_ground_ads(text, text[]) from anon;
grant execute on function public.pp_set_ground_ads(text, text[]) to authenticated;

create table if not exists public.pp_ground_ads_history (
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  ground_id text not null,
  asset_id text not null,
  op text not null check (op in ('insert', 'delete')),
  auth_uid uuid
);

comment on table public.pp_ground_ads_history is
  'Append-only log of pp_ground_ads inserts and deletes. No foreign keys, so the row remains after the ad or ground is removed.';

create index if not exists pp_ground_ads_history_ground_at_idx
  on public.pp_ground_ads_history (ground_id, at desc);

create index if not exists pp_ground_ads_history_asset_idx
  on public.pp_ground_ads_history (asset_id);

alter table public.pp_ground_ads_history enable row level security;

revoke all on public.pp_ground_ads_history from public, anon;
grant select on public.pp_ground_ads_history to authenticated;

drop policy if exists pp_ground_ads_history_admin_select on public.pp_ground_ads_history;
create policy pp_ground_ads_history_admin_select
  on public.pp_ground_ads_history
  for select
  to authenticated
  using ((select private.is_pp_admin()));

-- Security definer so the log insert is not blocked by the lack of an
-- insert policy. auth.uid() still reads the caller JWT. Clients cannot
-- insert history rows themselves.
create or replace function private.pp_ground_ads_history_log()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid;
begin
  v_uid := auth.uid();
  if tg_op = 'INSERT' then
    insert into public.pp_ground_ads_history (ground_id, asset_id, op, auth_uid)
    values (new.ground_id, new.asset_id, 'insert', v_uid);
    return new;
  end if;
  if tg_op = 'DELETE' then
    insert into public.pp_ground_ads_history (ground_id, asset_id, op, auth_uid)
    values (old.ground_id, old.asset_id, 'delete', v_uid);
    return old;
  end if;
  return null;
end;
$$;

revoke all on function private.pp_ground_ads_history_log() from public;
revoke all on function private.pp_ground_ads_history_log() from anon;
grant execute on function private.pp_ground_ads_history_log() to authenticated, service_role;

drop trigger if exists pp_ground_ads_history_trg on public.pp_ground_ads;
create trigger pp_ground_ads_history_trg
  after insert or delete on public.pp_ground_ads
  for each row
  execute function private.pp_ground_ads_history_log();
