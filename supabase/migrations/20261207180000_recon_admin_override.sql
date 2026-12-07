-- Admin override: an admin can move a vehicle to any of the five stages or to
-- Wholesale, or bring a Wholesale vehicle back. Non-admins still follow the
-- strict stage order and the Wholesale rule. Every override is recorded in the
-- append-only stage history with a flag, the admin, the time, and an optional reason.

alter table public.recon_stage_events
  add column if not exists is_override boolean not null default false;

comment on column public.recon_stage_events.is_override is
  'True when an admin used the override to move this vehicle, including a skip, a jump back, Wholesale, or a return from Wholesale.';

-- The regular stage and Wholesale rules still hold, unless the admin override
-- function has set a transaction-local flag. Stock stays immutable either way.
-- INSERT still requires New Arrival.
create or replace function private.recon_vehicle_guard()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  oi integer;
  ni integer;
  allow_override boolean := current_setting('recon.admin_override', true) = 'on'
                            and private.is_admin();
begin
  if tg_op = 'INSERT' then
    if new.stage <> 'New Arrival' then
      raise exception 'Every vehicle must start in New Arrival.' using errcode = '23514';
    end if;
    if new.exit_outcome is not null then
      raise exception 'A new vehicle cannot start in an exit.' using errcode = '23514';
    end if;
    return new;
  end if;

  if new.stock is distinct from old.stock then
    raise exception 'The stock number cannot change.' using errcode = '23514';
  end if;

  if allow_override then
    if new.stage is distinct from old.stage then
      if private.recon_stage_index(new.stage) is null then
        raise exception 'Unknown stage.' using errcode = '23514';
      end if;
      new.stage_entered_at := now();
    elsif old.exit_outcome is not null and new.exit_outcome is null then
      -- Re-entering the process, even in the same stage, starts a new stay.
      new.stage_entered_at := now();
    end if;

    if new.exit_outcome is distinct from old.exit_outcome then
      if new.exit_outcome is not null and new.exit_outcome is distinct from 'wholesale' then
        raise exception 'Invalid exit change.' using errcode = '23514';
      end if;
      if new.exit_outcome = 'wholesale' then
        new.exited_at := coalesce(new.exited_at, now());
      else
        new.exited_at := null;
        new.exited_by := null;
      end if;
    end if;
    return new;
  end if;

  if new.stage is distinct from old.stage then
    if old.exit_outcome is not null then
      raise exception 'This vehicle has left the recon process.' using errcode = '23514';
    end if;
    oi := private.recon_stage_index(old.stage);
    ni := private.recon_stage_index(new.stage);
    if not (ni = oi + 1 or (oi = 3 and ni = 2) or (oi = 4 and ni = 3)) then
      raise exception 'Stages must be followed in order. Cannot move from % to %.', old.stage, new.stage
        using errcode = '23514';
    end if;
    new.stage_entered_at := now();
  end if;

  if new.exit_outcome is distinct from old.exit_outcome then
    if old.exit_outcome is not null or new.exit_outcome is distinct from 'wholesale' then
      raise exception 'Invalid exit change.' using errcode = '23514';
    end if;
    if old.stage <> 'Pending Approval' then
      raise exception 'Wholesale is only allowed from Pending Approval.' using errcode = '23514';
    end if;
    if not exists (
         select 1 from public.recon_work_items i join public.recon_work_requests r on r.id = i.request_id
          where r.vehicle_id = new.id and r.status = 'open')
       or exists (
         select 1 from public.recon_work_items i join public.recon_work_requests r on r.id = i.request_id
          where r.vehicle_id = new.id and r.status = 'open' and i.status <> 'declined') then
      raise exception 'Wholesale is only allowed when every line item is declined.' using errcode = '23514';
    end if;
    new.exited_at := coalesce(new.exited_at, now());
  elsif new.exited_at is distinct from old.exited_at or new.exited_by is distinct from old.exited_by then
    raise exception 'Exit details cannot be edited.' using errcode = '23514';
  end if;

  return new;
end;
$$;

create or replace function private.recon_admin_move(p_vehicle uuid, p_to text, p_reason text default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
  v public.recon_vehicles%rowtype;
  target text := btrim(coalesce(p_to, ''));
  reason text := nullif(btrim(coalesce(p_reason, '')), '');
  ev_type text;
  ev_to text;
begin
  if uid is null or not private.is_admin() then
    raise exception 'Only an admin can move a vehicle to any stage.' using errcode = '42501';
  end if;

  if reason is not null and length(reason) > 300 then
    raise exception 'Keep the reason under 300 characters.';
  end if;

  select * into v from public.recon_vehicles where id = p_vehicle for update;
  if not found then
    raise exception 'Vehicle not found.';
  end if;
  if v.archived_at is not null then
    raise exception 'This vehicle is archived and is not in the recon process.';
  end if;

  if target = 'Wholesale' then
    if v.exit_outcome is not distinct from 'wholesale' then
      raise exception 'This vehicle is already Wholesale.';
    end if;
    ev_type := 'wholesale';
    ev_to := null;
    perform set_config('recon.admin_override', 'on', true);
    update public.recon_vehicles
       set exit_outcome = 'wholesale', exited_at = now(), exited_by = uid
     where id = v.id;
  else
    if private.recon_stage_index(target) is null then
      raise exception 'Choose a stage or Wholesale.';
    end if;
    if v.exit_outcome is null and v.stage = target then
      raise exception 'This vehicle is already in %.', target;
    end if;
    ev_type := 'move';
    ev_to := target;
    perform set_config('recon.admin_override', 'on', true);
    update public.recon_vehicles
       set stage = target,
           exit_outcome = null,
           exited_at = null,
           exited_by = null
     where id = v.id;
  end if;

  -- An open request is finished once the vehicle leaves Pending Approval or is marked Wholesale.
  if ev_type = 'wholesale' or v.stage = 'Pending Approval' then
    update public.recon_work_requests
       set status = 'closed', closed_at = now()
     where vehicle_id = v.id and status = 'open';
  end if;

  insert into public.recon_stage_events (
    vehicle_id, event_type, from_stage, to_stage, actor_id, actor_name, note, is_override
  ) values (
    v.id, ev_type, v.stage, ev_to, uid, private.recon_actor_name(), reason, true
  );

  if ev_type = 'wholesale' then
    return jsonb_build_object('id', v.id, 'exit', 'wholesale', 'override', true);
  end if;
  return jsonb_build_object('id', v.id, 'stage', target, 'override', true);
end;
$$;

revoke all on function private.recon_admin_move(uuid, text, text) from public, anon;
grant execute on function private.recon_admin_move(uuid, text, text) to authenticated;

create or replace function public.recon_admin_move(p_vehicle uuid, p_to text, p_reason text default null)
returns jsonb
language sql
security invoker
set search_path = ''
as $$ select private.recon_admin_move(p_vehicle, p_to, p_reason); $$;

revoke all on function public.recon_admin_move(uuid, text, text) from public, anon;
grant execute on function public.recon_admin_move(uuid, text, text) to authenticated;

comment on function public.recon_admin_move(uuid, text, text) is
  'Admin only. Move a vehicle to any stage or to Wholesale, or bring a Wholesale vehicle back. Recorded as an override in the stage history.';
