-- Average approved ticket cost report, plus last known odometer readings.
-- Additive: existing recon tables, data, and functions are unchanged.
create table private.recon_vehicle_odometers (
  vehicle_id uuid primary key references public.recon_vehicles(id) on delete cascade,
  odometer numeric not null check (odometer >= 0),
  updated_at timestamptz not null default now()
);
alter table private.recon_vehicle_odometers enable row level security;
revoke all on table private.recon_vehicle_odometers from public, anon, authenticated;

create function private.save_recon_odometers(p_store integer, p_data jsonb)
returns integer
language plpgsql
security definer
set search_path to ''
as $function$
declare
  n integer;
begin
  if jsonb_typeof(p_data -> 'vehicles') is distinct from 'array' then
    raise exception 'Inventory feed looks empty or malformed.';
  end if;

  with feed as (
    select upper(btrim(x ->> 'stock')) as stock,
           nullif(upper(btrim(x ->> 'vin')), '') as vin,
           case when (x ->> 'odometer') ~ '^[0-9]+(\.[0-9]+)?$'
                then (x ->> 'odometer')::numeric end as odometer
      from jsonb_array_elements(p_data -> 'vehicles') x
     where x ->> 'condition' = 'Used'
  ), matched as (
    select distinct on (v.id) v.id, f.odometer
      from public.recon_vehicles v
      join feed f
        on (nullif(upper(btrim(v.vin)), '') is not null and f.vin is not null
            and upper(btrim(v.vin)) = f.vin)
        or ((nullif(upper(btrim(v.vin)), '') is null or f.vin is null)
            and upper(btrim(v.stock)) = f.stock)
     where v.store_id = p_store and f.odometer is not null
     order by v.id, (nullif(btrim(v.vin), '') is not null and f.vin is not null) desc nulls last
  )
  insert into private.recon_vehicle_odometers as o (vehicle_id, odometer)
    select id, odometer from matched
  on conflict (vehicle_id) do update
    set odometer = excluded.odometer, updated_at = now()
    where o.odometer is distinct from excluded.odometer;
  get diagnostics n = row_count;
  return n;
end;
$function$;

-- Separate job, so the existing inventory sync is not replaced. Readings for
-- vehicles that leave a feed are kept.
create function private.sync_recon_odometers()
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  feed record;
  resp extensions.http_response;
  results jsonb := '{}'::jsonb;
begin
  for feed in
    select f.store_id, s.code, f.json_path
      from private.recon_store_feeds f
      join public.stores s on s.id = f.store_id
     where f.enabled and s.active
     order by f.store_id
  loop
    begin
      select * into resp from extensions.http_get(
        'https://adimego.github.io/bayside-payment-tool/' || feed.json_path
        || '?odo=' || extract(epoch from now())::bigint::text
      );
      if resp.status <> 200 then
        raise exception 'Inventory fetch failed with HTTP %.', resp.status;
      end if;
      results := results || jsonb_build_object(feed.code,
        private.save_recon_odometers(feed.store_id, resp.content::jsonb));
    exception when others then
      raise warning 'sync_recon_odometers: %: %', feed.code, sqlerrm;
      results := results || jsonb_build_object(feed.code, jsonb_build_object('error', sqlerrm));
    end;
  end loop;
  return results;
end;
$function$;

create function private.recon_spend_report(p_days integer default 30, p_store integer default null)
returns jsonb
language plpgsql
stable
security definer
set search_path to ''
as $function$
declare
  v_days integer := greatest(coalesce(p_days, 30), 1);
  v_window_start timestamptz := now() - make_interval(days => v_days);
  v_metrics_start timestamptz := private.recon_metrics_start();
  v_result jsonb;
begin
  if not coalesce(private.has_role('approver'), false)
     or not coalesce(private.is_recon_staff(), false) then
    raise exception 'Only Approvers can view spend reports.' using errcode = '42501';
  end if;

  with
  vids as (
    select v.id, v.store_id, s.code as store_code, v.stock, v.vin, v.year
      from public.recon_vehicles v
      join public.stores s on s.id = v.store_id
     where v.store_id in (select private.visible_store_ids())
       and (p_store is null or v.store_id = p_store)
       and v.exit_outcome is distinct from 'wholesale'
  ),
  first_ready as (
    select distinct on (e.vehicle_id) e.vehicle_id, e.created_at as ready_at
      from public.recon_stage_events e
     where e.event_type = 'move' and e.to_stage = 'Frontline Ready'
       and e.vehicle_id in (select id from vids)
     order by e.vehicle_id, e.created_at, e.id
  ),
  first_arrival as (
    select distinct on (e.vehicle_id) e.vehicle_id, e.created_at as arrived_at
      from public.recon_stage_events e
     where e.event_type = 'arrival'
       and e.vehicle_id in (select id from vids)
     order by e.vehicle_id, e.created_at, e.id
  ),
  completed as (
    select v.*
      from first_ready r
      join first_arrival a on a.vehicle_id = r.vehicle_id
      join vids v on v.id = r.vehicle_id
     where r.ready_at >= v_window_start
       and r.ready_at >= v_metrics_start
       and r.ready_at > greatest(a.arrived_at, v_metrics_start)
  ),
  decided as (
    select c.id, c.store_id, c.store_code, c.stock, c.vin, c.year, o.odometer,
           sum(case when i.status in ('approved', 'completed')
                    then coalesce(i.parts_cost, 0) + coalesce(i.labor_cost, 0)
                    else 0 end) as approved_cost
      from completed c
      join public.recon_work_items i on i.vehicle_id = c.id
      left join private.recon_vehicle_odometers o on o.vehicle_id = c.id
     where i.status in ('approved', 'completed', 'declined')
     group by c.id, c.store_id, c.store_code, c.stock, c.vin, c.year, o.odometer
  )
  select jsonb_build_object(
    'days', v_days,
    'since', v_window_start,
    'until', now(),
    'metrics_start', v_metrics_start,
    'completed_units', (select count(*) from completed),
    'vehicles', coalesce((select jsonb_agg(to_jsonb(d) order by d.store_id, d.stock) from decided d), '[]'::jsonb)
  ) into v_result;
  return v_result;
end;
$function$;

create function public.recon_spend_report(p_days integer default 30, p_store integer default null)
returns jsonb
language sql
stable
set search_path to ''
as $function$ select private.recon_spend_report(p_days, p_store); $function$;

revoke all on function private.save_recon_odometers(integer, jsonb) from public, anon, authenticated;
revoke all on function private.sync_recon_odometers() from public, anon, authenticated;
revoke all on function private.recon_spend_report(integer, integer) from public, anon, authenticated;
revoke all on function public.recon_spend_report(integer, integer) from public, anon, authenticated;
grant execute on function private.recon_spend_report(integer, integer) to authenticated;
grant execute on function public.recon_spend_report(integer, integer) to authenticated, service_role;

select cron.schedule('recon-sync-odometers', '15 11-21 * * *', 'select private.sync_recon_odometers()');
