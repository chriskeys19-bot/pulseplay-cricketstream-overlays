-- Force Logos + Score when a non-video ad has been up for 8 seconds.
-- The overlay asks for that at 5 seconds. This job is the backup that
-- does not wait for the one-minute score tick and does not depend on
-- the run id still being set. pg_cron 1.6 accepts a 5 second interval.
--
-- Apply by hand after review. Does not replace the per-ground ad save
-- function and does not insert or delete ad assignments.

create or replace function private.pp_auto_ad_clear_held_stills()
returns integer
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
  where g.mode = 'ad'
    and g.active_ad_id is not null
    and private.pp_auto_ad_is_still(g.active_ad_id)
    and coalesce(g.ad_started_at, g.updated_at) <= now() - interval '8 seconds';
  get diagnostics updated_count = row_count;
  return updated_count;
end;
$$;

comment on function private.pp_auto_ad_clear_held_stills() is
  'Every few seconds, a png or other non-video ad that has been on screen for 8 seconds is cleared and the run ends.';

revoke all on function private.pp_auto_ad_clear_held_stills() from public, anon, authenticated;
grant execute on function private.pp_auto_ad_clear_held_stills() to service_role;

do $$
declare
  existing bigint;
begin
  select jobid
    into existing
  from cron.job
  where jobname = 'pp-auto-ads-stills';
  if existing is not null then
    perform cron.unschedule(existing);
  end if;
end $$;

select cron.schedule(
  'pp-auto-ads-stills',
  '5 seconds',
  $cron$select private.pp_auto_ad_clear_held_stills()$cron$
);
