-- Phase 5: rolling 30-day shop-time metrics and the customer work sheet.
-- Metrics come from the append-only, server-stamped stage history. Wholesale
-- exits are counted separately and left out of the overall average.
-- The work sheet reuses the Sales-safe read path (completed work only, no costs).

-- One stay in a stage: starts when the vehicle enters (arrival, move, return, restore)
-- and ends at the next leave (move, return, wholesale, archive) or, for a current
-- stay, at now(). Return visits to the same stage are separate stays and are added
-- together later, per vehicle, as the mockup says.
create or replace function private.recon_stage_stays()
returns table (
  vehicle_id uuid,
  stage text,
  started_at timestamptz,
  ended_at timestamptz,
  duration interval,
  ended boolean,
  end_event text
)
language sql
stable
security definer
set search_path = ''
as $$
  with ev as (
    select e.id, e.vehicle_id, e.event_type, e.from_stage, e.to_stage, e.created_at,
           coalesce(
             e.to_stage,
             case when e.event_type = 'restore' then (
               select e2.to_stage
                 from public.recon_stage_events e2
                where e2.vehicle_id = e.vehicle_id
                  and e2.to_stage is not null
                  and (e2.created_at, e2.id) < (e.created_at, e.id)
                order by e2.created_at desc, e2.id desc
                limit 1
             ) end
           ) as enter_stage,
           lead(e.created_at) over (partition by e.vehicle_id order by e.created_at, e.id) as next_at,
           lead(e.event_type) over (partition by e.vehicle_id order by e.created_at, e.id) as next_event
      from public.recon_stage_events e
  )
  select ev.vehicle_id,
         ev.enter_stage as stage,
         ev.created_at as started_at,
         coalesce(ev.next_at, now()) as ended_at,
         coalesce(ev.next_at, now()) - ev.created_at as duration,
         ev.next_at is not null as ended,
         ev.next_event as end_event
    from ev
   where ev.event_type in ('arrival', 'move', 'return', 'restore')
     and ev.enter_stage is not null;
$$;

-- Rolling 30-day averages for Approvers and Admins. p_days is for tests; the
-- live page always uses 30. A stay is in the window if the vehicle left that
-- stage in the last p_days days. Open stays are not in the average. Return
-- visits are summed per vehicle before averaging, so one unit that went back
-- to the shop counts once, with both visits added together.
-- Overall time is New Arrival to first Frontline Ready, wholesale excluded.
-- Wholesale time is arrival to the wholesale event.
create or replace function private.recon_metrics(p_days integer default 30)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  days integer := greatest(coalesce(p_days, 30), 1);
  since timestamptz := now() - make_interval(days => days);
  result jsonb;
begin
  if not private.has_role('approver') then
    raise exception 'Only Approvers can view shop time.' using errcode = '42501';
  end if;

  with
  stays as (
    select * from private.recon_stage_stays()
  ),
  -- Per vehicle, per stage: total time in that stage for stays that ended in the window.
  stage_per_vehicle as (
    select s.vehicle_id, s.stage, sum(s.duration) as total
      from stays s
     where s.ended
       and s.ended_at >= since
       and s.stage in ('New Arrival', 'CDJR Shop', 'Pending Approval', 'CDJR Shop Approved', 'Frontline Ready')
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
    select extract(epoch from avg(r.ready_at - a.arrived_at)) as avg_seconds,
           count(*)::integer as units
      from first_ready r
      join first_arrival a on a.vehicle_id = r.vehicle_id
      join public.recon_vehicles v on v.id = r.vehicle_id
     where r.ready_at >= since
       and v.exit_outcome is distinct from 'wholesale'
  ),
  wholesale as (
    select extract(epoch from avg(w.created_at - a.arrived_at)) as avg_seconds,
           count(*)::integer as units
      from public.recon_stage_events w
      join first_arrival a on a.vehicle_id = w.vehicle_id
     where w.event_type = 'wholesale'
       and w.created_at >= since
  )
  select jsonb_build_object(
    'days', days,
    'since', since,
    'until', now(),
    'overall', jsonb_build_object(
      'avg_seconds', coalesce((select avg_seconds from overall), null),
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

revoke all on function private.recon_stage_stays() from public, anon, authenticated;
revoke all on function private.recon_metrics(integer) from public, anon;
grant execute on function private.recon_metrics(integer) to authenticated;

create or replace function public.recon_metrics(p_days integer default 30)
returns jsonb
language sql
stable
security invoker
set search_path = ''
as $$ select private.recon_metrics(p_days); $$;

revoke all on function public.recon_metrics(integer) from public, anon;
grant execute on function public.recon_metrics(integer) to authenticated;

comment on function public.recon_metrics(integer) is
  'Rolling shop-time averages for Approvers and Admins, computed from server-stamped stage history.';


-- Completion date on the Sales-safe path, for the customer work sheet. Still no
-- costs and no approver names. Approved lines (not yet completed) have a null date.
drop function if exists public.recon_vehicle_work(uuid);
drop function if exists private.recon_vehicle_work(uuid);

create or replace function private.recon_vehicle_work(p_vehicle uuid)
returns table (id uuid, description text, kind text, status text, completed_at timestamptz)
language sql
stable
security definer
set search_path = ''
as $$
  select i.id, i.description, i.kind, i.status, i.completed_at
    from public.recon_work_items i
   where i.vehicle_id = p_vehicle
     and i.status in ('approved', 'completed')
     and private.is_recon_viewer()
   order by i.created_at, i.id;
$$;

revoke all on function private.recon_vehicle_work(uuid) from public, anon;
grant execute on function private.recon_vehicle_work(uuid) to authenticated;

create or replace function public.recon_vehicle_work(p_vehicle uuid)
returns table (id uuid, description text, kind text, status text, completed_at timestamptz)
language sql
stable
security invoker
set search_path = ''
as $$ select * from private.recon_vehicle_work(p_vehicle); $$;

revoke all on function public.recon_vehicle_work(uuid) from public, anon;
grant execute on function public.recon_vehicle_work(uuid) to authenticated;
