-- Read-only completion-time distribution. Same vehicles as the overall average
-- in private.recon_metrics: first move to Frontline Ready, measured from the
-- first arrival (or the metrics start, if later), excluding Wholesale.
-- Existing recon data and functions are unchanged.
create function private.recon_completion_distribution(p_days integer default 30, p_store integer default null)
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
  if not private.has_role('approver') then
    raise exception 'Only Approvers can view shop time.' using errcode = '42501';
  end if;

  with
  allowed as (
    select st.id, st.code, st.name, st.short_name, st.active
      from public.stores st
     where st.id in (select private.visible_store_ids())
       and (p_store is null or st.id = p_store)
  ),
  vids as (
    select v.id, v.store_id
      from public.recon_vehicles v
     where v.store_id in (select id from allowed)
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
    select v.store_id,
           extract(epoch from (r.ready_at - greatest(a.arrived_at, v_metrics_start))) as seconds
      from first_ready r
      join first_arrival a on a.vehicle_id = r.vehicle_id
      join vids v on v.id = r.vehicle_id
     where r.ready_at >= v_window_start
       and r.ready_at >= v_metrics_start
       and r.ready_at > greatest(a.arrived_at, v_metrics_start)
  ),
  counts as (
    select al.id,
           count(c.store_id)::integer as units,
           jsonb_build_array(
             count(*) filter (where c.store_id is not null and c.seconds <= 5 * 86400),
             count(*) filter (where c.seconds > 5 * 86400 and c.seconds <= 10 * 86400),
             count(*) filter (where c.seconds > 10 * 86400 and c.seconds <= 15 * 86400),
             count(*) filter (where c.seconds > 15 * 86400 and c.seconds <= 20 * 86400),
             count(*) filter (where c.seconds > 20 * 86400 and c.seconds <= 25 * 86400),
             count(*) filter (where c.seconds > 25 * 86400)
           ) as buckets
      from allowed al
      left join completed c on c.store_id = al.id
     group by al.id
  )
  select jsonb_build_object(
    'days', v_days,
    'since', v_window_start,
    'until', now(),
    'metrics_start', v_metrics_start,
    'stores', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', al.id,
               'code', al.code,
               'name', al.name,
               'short_name', al.short_name,
               'active', al.active,
               'units', ct.units,
               'buckets', ct.buckets
             ) order by al.id)
        from allowed al join counts ct on ct.id = al.id
    ), '[]'::jsonb)
  ) into v_result;

  return v_result;
end;
$function$;

create function public.recon_completion_distribution(p_days integer default 30, p_store integer default null)
returns jsonb
language sql
stable
set search_path to ''
as $function$ select private.recon_completion_distribution(p_days, p_store); $function$;

revoke all on function private.recon_completion_distribution(integer, integer) from public, anon, authenticated;
revoke all on function public.recon_completion_distribution(integer, integer) from public, anon, authenticated;
grant execute on function private.recon_completion_distribution(integer, integer) to authenticated;
grant execute on function public.recon_completion_distribution(integer, integer) to authenticated, service_role;
