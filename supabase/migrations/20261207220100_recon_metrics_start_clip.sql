-- Averages only count time on or after the metrics start. A stage stint that
-- began earlier is clipped at the start, so time after the restart still counts
-- even if the vehicle was placed in that stage by an earlier manual move.
-- Stints that ended before the start are excluded entirely.

create or replace function private.recon_metrics(p_days integer default 30)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  days integer := greatest(coalesce(p_days, 30), 1);
  window_start timestamptz := now() - make_interval(days => days);
  metrics_start timestamptz := private.recon_metrics_start();
  result jsonb;
begin
  if not private.has_role('approver') then
    raise exception 'Only Approvers can view shop time.' using errcode = '42501';
  end if;

  with
  stays as (
    select s.vehicle_id,
           s.stage,
           greatest(s.started_at, metrics_start) as started_at,
           s.ended_at,
           s.ended_at - greatest(s.started_at, metrics_start) as duration,
           s.ended
      from private.recon_stage_stays() s
     where s.ended
       and s.ended_at >= window_start
       and s.ended_at >= metrics_start
       and s.ended_at > greatest(s.started_at, metrics_start)
  ),
  stage_per_vehicle as (
    select s.vehicle_id, s.stage, sum(s.duration) as total
      from stays s
     where s.stage in ('New Arrival', 'CDJR Shop', 'Pending Approval', 'CDJR Shop Approved', 'Frontline Ready')
     group by s.vehicle_id, s.stage
  ),
  stage_avg as (
    select stage,
           extract(epoch from avg(total)) as avg_seconds,
           count(*)::integer as units
      from stage_per_vehicle
     group by stage
  ),
  first_ready as (
    select distinct on (e.vehicle_id) e.vehicle_id, e.created_at as ready_at
      from public.recon_stage_events e
     where e.event_type = 'move' and e.to_stage = 'Frontline Ready'
     order by e.vehicle_id, e.created_at, e.id
  ),
  first_arrival as (
    select distinct on (e.vehicle_id) e.vehicle_id, e.created_at as arrived_at
      from public.recon_stage_events e
     where e.event_type = 'arrival'
     order by e.vehicle_id, e.created_at, e.id
  ),
  overall as (
    select extract(epoch from avg(r.ready_at - greatest(a.arrived_at, metrics_start))) as avg_seconds,
           count(*)::integer as units
      from first_ready r
      join first_arrival a on a.vehicle_id = r.vehicle_id
      join public.recon_vehicles v on v.id = r.vehicle_id
     where r.ready_at >= window_start
       and r.ready_at >= metrics_start
       and r.ready_at > greatest(a.arrived_at, metrics_start)
       and v.exit_outcome is distinct from 'wholesale'
  ),
  wholesale as (
    select extract(epoch from avg(w.created_at - greatest(a.arrived_at, metrics_start))) as avg_seconds,
           count(*)::integer as units
      from public.recon_stage_events w
      join first_arrival a on a.vehicle_id = w.vehicle_id
     where w.event_type = 'wholesale'
       and w.created_at >= window_start
       and w.created_at >= metrics_start
       and w.created_at > greatest(a.arrived_at, metrics_start)
  )
  select jsonb_build_object(
    'days', days,
    'since', window_start,
    'until', now(),
    'metrics_start', metrics_start,
    'overall', jsonb_build_object(
      'avg_seconds', (select avg_seconds from overall),
      'units', coalesce((select units from overall), 0)
    ),
    'stages', (
      select jsonb_agg(
               jsonb_build_object('stage', s.stage, 'avg_seconds', a.avg_seconds, 'units', coalesce(a.units, 0))
               order by array_position(
                 array['New Arrival', 'CDJR Shop', 'Pending Approval', 'CDJR Shop Approved', 'Frontline Ready'],
                 s.stage
               )
             )
        from unnest(array['New Arrival', 'CDJR Shop', 'Pending Approval', 'CDJR Shop Approved', 'Frontline Ready']) as s(stage)
        left join stage_avg a on a.stage = s.stage
    ),
    'wholesale', jsonb_build_object(
      'avg_seconds', (select avg_seconds from wholesale),
      'units', coalesce((select units from wholesale), 0)
    )
  ) into result;

  return result;
end;
$$;
