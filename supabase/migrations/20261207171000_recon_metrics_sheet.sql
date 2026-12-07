-- Restore restarts a stay in the vehicle's current stage. The customer work
-- sheet needs the completion date on the Sales-safe path (still no costs or names).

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
