-- Restore flag only applies when a vehicle is actually archived or Wholesale,
-- and is always cleared after an admin restore so later updates can archive again.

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
  allow_restore boolean := current_setting('recon.restore', true) = 'on';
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

  if allow_restore and (old.archived_at is not null or old.exit_outcome is not null) then
    if new.stage is distinct from old.stage then
      raise exception 'A restore keeps the vehicle in its last stage.' using errcode = '23514';
    end if;
    if new.exit_outcome is not null then
      raise exception 'A restore cannot set an exit.' using errcode = '23514';
    end if;
    new.exit_outcome := null;
    new.exited_at := null;
    new.exited_by := null;
    new.archived_at := null;
    new.stage_entered_at := now();
    return new;
  end if;

  if allow_override then
    if new.stage is distinct from old.stage then
      if private.recon_stage_index(new.stage) is null then
        raise exception 'Unknown stage.' using errcode = '23514';
      end if;
      new.stage_entered_at := now();
    elsif old.exit_outcome is not null and new.exit_outcome is null then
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

-- ---------------------------------------------------------------------------
-- Quote matching and archive reads
-- ---------------------------------------------------------------------------

create or replace function private.recon_restore_vehicle(p_vehicle uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
  v public.recon_vehicles%rowtype;
begin
  if uid is null or not private.is_admin() then
    raise exception 'Only an admin can restore a vehicle.' using errcode = '42501';
  end if;

  select * into v from public.recon_vehicles where id = p_vehicle for update;
  if not found then
    raise exception 'Vehicle not found.';
  end if;
  if v.archived_at is null and v.exit_outcome is null then
    raise exception 'This vehicle is already on the recon board.';
  end if;

  perform set_config('recon.restore', 'on', true);
  update public.recon_vehicles
     set archived_at = null,
         exit_outcome = null,
         exited_at = null,
         exited_by = null
   where id = p_vehicle;

  insert into public.recon_stage_events (vehicle_id, event_type, from_stage, to_stage, actor_id, actor_name, note)
  values (p_vehicle, 'restore', v.stage, v.stage, uid, private.recon_actor_name(), 'Restored by an admin');

  select * into v from public.recon_vehicles where id = p_vehicle;
  return jsonb_build_object('id', v.id, 'stock', v.stock, 'stage', v.stage);
end;
$$;
