-- Phases 3 and 4: line items, saved items, completion, approvals queue, and the approver email.
-- Admin now satisfies the Shop and Approver checks (Adam's decision). Stage order and the
-- Wholesale-only-when-all-declined rule still apply to everyone, admins included.

-- Admin implies Shop and Approver. Sales stays an explicit role.
create or replace function private.has_role(p_role text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select case
    when p_role = 'admin' then private.is_admin()
    when p_role in ('shop', 'approver') and private.is_admin() then true
    else exists (
      select 1
      from public.user_roles r
      join public.profiles p on p.id = r.user_id
      where r.user_id = (select auth.uid())
        and r.role = p_role
        and p.status = 'approved'
    )
  end;
$$;

alter table public.recon_work_items add column if not exists completed_by_name text;

create or replace function private.recon_vehicle_guard()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  oi integer;
  ni integer;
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

  if new.stage is distinct from old.stage then
    if old.exit_outcome is not null then
      raise exception 'This vehicle has left the recon process.' using errcode = '23514';
    end if;
    oi := private.recon_stage_index(old.stage);
    ni := private.recon_stage_index(new.stage);
    -- next stage only, or a return for revision (Pending -> Shop, Approved -> Pending)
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
    -- Judged on the current request only, so lines from an earlier, closed request never block it.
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

create or replace function private.recon_move_stage(p_vehicle uuid, p_to text, p_note text default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
  v public.recon_vehicles%rowtype;
  req public.recon_work_requests%rowtype;
  oi integer;
  ni integer;
  kind text;
  n_pending integer := 0;
  n_approved integer := 0;
  n_declined integer := 0;
begin
  if uid is null or not private.is_approved() then
    raise exception 'Sign in with an approved staff account.' using errcode = '42501';
  end if;

  select * into v from public.recon_vehicles where id = p_vehicle for update;
  if not found then
    raise exception 'Vehicle not found.';
  end if;
  if v.archived_at is not null or v.exit_outcome is not null then
    raise exception 'This vehicle is no longer in the recon process.';
  end if;

  oi := private.recon_stage_index(v.stage);
  ni := private.recon_stage_index(p_to);
  if ni is null then
    raise exception 'Unknown stage.';
  end if;
  if ni = oi + 1 then
    kind := 'move';
  elsif (oi = 3 and ni = 2) or (oi = 4 and ni = 3) then
    kind := 'return';
  else
    raise exception 'Stages must be followed in order. Cannot move from % to %.', v.stage, p_to
      using errcode = '23514';
  end if;

  select * into req from public.recon_work_requests where vehicle_id = v.id and status = 'open';
  if req.id is not null then
    select count(*) filter (where status = 'pending'),
           count(*) filter (where status = 'approved'),
           count(*) filter (where status = 'declined')
      into n_pending, n_approved, n_declined
      from public.recon_work_items where request_id = req.id;
  end if;

  if oi = 1 and ni = 2 then
    if not private.has_role('shop') then
      raise exception 'Only Shop users can start shop work.' using errcode = '42501';
    end if;
  elsif oi = 2 and ni = 3 then
    if not private.has_role('shop') then
      raise exception 'Only Shop users can request approval.' using errcode = '42501';
    end if;
    if req.id is null or not (req.no_work or n_pending + n_approved + n_declined > 0) then
      raise exception 'Submit a work request (or a no-work request) first.' using errcode = '23514';
    end if;
  elsif oi = 3 and ni = 4 then
    if not private.has_role('approver') then
      raise exception 'Only Approvers can approve shop work.' using errcode = '42501';
    end if;
    if req.id is null or not (req.no_work or (n_pending = 0 and n_approved > 0)) then
      raise exception 'Every line must be decided, with at least one approved.' using errcode = '23514';
    end if;
  elsif oi = 3 and ni = 2 then
    if not private.has_role('approver') then
      raise exception 'Only Approvers can return work to the shop.' using errcode = '42501';
    end if;
    if req.id is null or req.no_work or n_pending > 0 or n_approved > 0 or n_declined = 0 then
      raise exception 'Work can return to the shop only when every line is declined.' using errcode = '23514';
    end if;
  elsif oi = 4 and ni = 5 then
    if not private.has_role('shop') then
      raise exception 'Only Shop users can finish work.' using errcode = '42501';
    end if;
    if exists (select 1 from public.recon_work_items where vehicle_id = v.id and status = 'approved') then
      raise exception 'Every approved line must be marked complete first.' using errcode = '23514';
    end if;
  elsif oi = 4 and ni = 3 then
    if not private.has_role('shop') then
      raise exception 'Only Shop users can request more approval.' using errcode = '42501';
    end if;
    if req.id is null or not (req.no_work or n_pending + n_approved + n_declined > 0) then
      raise exception 'Submit a follow-up work request first.' using errcode = '23514';
    end if;
  end if;

  -- Submitting for approval stamps who asked and when, on the server.
  if ni = 3 and oi in (2, 4) and req.id is not null then
    update public.recon_work_requests
       set requested_by = uid, requested_by_name = private.recon_actor_name(), requested_at = now()
     where id = req.id;
  end if;

  -- The request is closed when it leaves Pending Approval.
  if oi = 3 and req.id is not null then
    update public.recon_work_requests set status = 'closed', closed_at = now() where id = req.id;
  end if;

  update public.recon_vehicles set stage = p_to, stage_entered_at = now() where id = v.id;
  insert into public.recon_stage_events (vehicle_id, event_type, from_stage, to_stage, actor_id, actor_name, note)
  values (v.id, kind, v.stage, p_to, uid, private.recon_actor_name(), nullif(btrim(p_note), ''));

  return jsonb_build_object('id', v.id, 'stage', p_to, 'event', kind);
end;
$$;

create or replace function private.recon_decide_item(p_item uuid, p_decision text, p_notes text default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
  it public.recon_work_items%rowtype;
  v public.recon_vehicles%rowtype;
  req public.recon_work_requests%rowtype;
  who text;
  n_pending integer;
  n_approved integer;
  moved boolean := false;
begin
  if uid is null or not private.has_role('approver') then
    raise exception 'Only Approvers can approve or decline shop work.' using errcode = '42501';
  end if;
  if p_decision not in ('approved', 'declined') then
    raise exception 'Decision must be approved or declined.';
  end if;

  select * into it from public.recon_work_items where id = p_item for update;
  if not found then
    raise exception 'Line item not found.';
  end if;
  if it.status <> 'pending' then
    raise exception 'This line has already been decided.' using errcode = '23514';
  end if;

  select * into v from public.recon_vehicles where id = it.vehicle_id for update;
  select * into req from public.recon_work_requests where id = it.request_id;
  if v.stage <> 'Pending Approval' or v.archived_at is not null or v.exit_outcome is not null or req.status <> 'open' then
    raise exception 'This line is not waiting for approval.' using errcode = '23514';
  end if;

  who := coalesce(private.recon_actor_name(), 'Approver');
  insert into public.recon_approvals (item_id, vehicle_id, request_id, decision, decided_by, decided_by_name, decided_at, notes)
  values (it.id, it.vehicle_id, it.request_id, p_decision, uid, who, now(), nullif(btrim(p_notes), ''));

  update public.recon_work_items set status = p_decision where id = it.id;

  -- When no line is left pending and at least one is approved, the vehicle moves on by itself.
  select count(*) filter (where status = 'pending'), count(*) filter (where status = 'approved')
    into n_pending, n_approved
    from public.recon_work_items where request_id = it.request_id;
  if n_pending = 0 and n_approved > 0 then
    perform private.recon_move_stage(it.vehicle_id, 'CDJR Shop Approved', 'All lines decided');
    moved := true;
  end if;

  return jsonb_build_object('item', it.id, 'status', p_decision, 'moved', moved);
end;
$$;

-- ---------------------------------------------------------------------------
-- Line items (Shop, while the vehicle is in CDJR Shop)
-- ---------------------------------------------------------------------------

create or replace function private.recon_check_item_input(p_description text, p_kind text, p_parts numeric, p_labor numeric)
returns void
language plpgsql
immutable
set search_path = ''
as $$
begin
  if length(btrim(coalesce(p_description, ''))) = 0 then
    raise exception 'Enter a description.';
  end if;
  if length(p_description) > 200 then
    raise exception 'Keep the description under 200 characters.';
  end if;
  if p_kind not in ('required', 'recommended') then
    raise exception 'Choose Required or Recommended.';
  end if;
  if coalesce(p_parts, 0) < 0 or coalesce(p_labor, 0) < 0 or coalesce(p_parts, 0) > 99999 or coalesce(p_labor, 0) > 99999 then
    raise exception 'Costs must be between 0 and 99,999.';
  end if;
end;
$$;

create or replace function private.recon_add_item(
  p_vehicle uuid, p_description text, p_kind text, p_parts numeric default 0, p_labor numeric default 0)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
  v public.recon_vehicles%rowtype;
  req_id uuid;
  new_id uuid;
begin
  if uid is null or not private.has_role('shop') then
    raise exception 'Only Shop users can add line items.' using errcode = '42501';
  end if;
  perform private.recon_check_item_input(p_description, p_kind, p_parts, p_labor);

  select * into v from public.recon_vehicles where id = p_vehicle for update;
  if not found then
    raise exception 'Vehicle not found.';
  end if;
  if v.stage <> 'CDJR Shop' or v.archived_at is not null or v.exit_outcome is not null then
    raise exception 'Line items can only be added while the vehicle is in CDJR Shop.' using errcode = '23514';
  end if;

  select id into req_id from public.recon_work_requests where vehicle_id = v.id and status = 'open';
  if req_id is null then
    insert into public.recon_work_requests (vehicle_id, requested_by, requested_by_name)
    values (v.id, uid, private.recon_actor_name())
    returning id into req_id;
  end if;

  insert into public.recon_work_items (vehicle_id, request_id, description, kind, parts_cost, labor_cost, created_by)
  values (v.id, req_id, btrim(p_description), p_kind, round(coalesce(p_parts, 0), 2), round(coalesce(p_labor, 0), 2), uid)
  returning id into new_id;

  return jsonb_build_object('id', new_id);
end;
$$;

-- Shared guard for edit and remove: the line is still pending, on an open request, in CDJR Shop.
create or replace function private.recon_editable_item(p_item uuid)
returns public.recon_work_items
language plpgsql
security definer
set search_path = ''
as $$
declare
  it public.recon_work_items%rowtype;
  v public.recon_vehicles%rowtype;
begin
  if (select auth.uid()) is null or not private.has_role('shop') then
    raise exception 'Only Shop users can change line items.' using errcode = '42501';
  end if;
  select * into it from public.recon_work_items where id = p_item for update;
  if not found then
    raise exception 'Line item not found.';
  end if;
  select * into v from public.recon_vehicles where id = it.vehicle_id for update;
  if it.status <> 'pending' or v.stage <> 'CDJR Shop' or v.archived_at is not null or v.exit_outcome is not null
     or not exists (select 1 from public.recon_work_requests r where r.id = it.request_id and r.status = 'open') then
    raise exception 'This line can no longer be changed.' using errcode = '23514';
  end if;
  return it;
end;
$$;

create or replace function private.recon_update_item(
  p_item uuid, p_description text, p_kind text, p_parts numeric default 0, p_labor numeric default 0)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  it public.recon_work_items%rowtype;
begin
  it := private.recon_editable_item(p_item);
  perform private.recon_check_item_input(p_description, p_kind, p_parts, p_labor);
  update public.recon_work_items
     set description = btrim(p_description), kind = p_kind,
         parts_cost = round(coalesce(p_parts, 0), 2), labor_cost = round(coalesce(p_labor, 0), 2)
   where id = it.id;
  return jsonb_build_object('id', it.id);
end;
$$;

create or replace function private.recon_remove_item(p_item uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  it public.recon_work_items%rowtype;
begin
  it := private.recon_editable_item(p_item);
  delete from public.recon_work_items where id = it.id;
  -- A request with no lines left is just an empty draft; drop it.
  delete from public.recon_work_requests r
   where r.id = it.request_id and r.status = 'open' and r.no_work = false
     and not exists (select 1 from public.recon_work_items i where i.request_id = r.id);
  return jsonb_build_object('id', it.id);
end;
$$;

-- Shop marks an approved line done while the vehicle is in CDJR Shop Approved.
create or replace function private.recon_complete_item(p_item uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
  it public.recon_work_items%rowtype;
  v public.recon_vehicles%rowtype;
begin
  if uid is null or not private.has_role('shop') then
    raise exception 'Only Shop users can complete work.' using errcode = '42501';
  end if;
  select * into it from public.recon_work_items where id = p_item for update;
  if not found then
    raise exception 'Line item not found.';
  end if;
  select * into v from public.recon_vehicles where id = it.vehicle_id for update;
  if it.status <> 'approved' or v.stage <> 'CDJR Shop Approved' or v.archived_at is not null or v.exit_outcome is not null then
    raise exception 'Only an approved line on a vehicle in CDJR Shop Approved can be completed.' using errcode = '23514';
  end if;
  update public.recon_work_items
     set status = 'completed', completed_at = now(), completed_by = uid, completed_by_name = private.recon_actor_name()
   where id = it.id;
  return jsonb_build_object('id', it.id, 'status', 'completed');
end;
$$;

-- Sales: approved and completed lines with the Required or Recommended flag. No costs, no pending or declined lines.
create or replace function private.recon_vehicle_work(p_vehicle uuid)
returns table (id uuid, description text, kind text, status text)
language sql
stable
security definer
set search_path = ''
as $$
  select i.id, i.description, i.kind, i.status
    from public.recon_work_items i
   where i.vehicle_id = p_vehicle
     and i.status in ('approved', 'completed')
     and private.is_recon_viewer()
   order by i.created_at;
$$;

-- ---------------------------------------------------------------------------
-- Approver email
-- ---------------------------------------------------------------------------

create or replace function private.recon_approver_emails()
returns text[]
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(array_agg(distinct lower(p.email)), '{}'::text[])
    from public.profiles p
   where p.status = 'approved'
     and coalesce(btrim(p.email), '') <> ''
     and (p.role = 'admin'
          or exists (select 1 from public.user_roles r where r.user_id = p.id and r.role in ('approver', 'admin')));
$$;

-- When a vehicle goes to Pending Approval, tell every Approver and Admin. Same pattern as
-- notify_pending_staff: pg_net, the shared Vault secret, errors logged and swallowed so a
-- stage move is never blocked.
create or replace function private.notify_pending_approval()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  hook_secret text;
  v public.recon_vehicles%rowtype;
  emails text[];
  n_lines integer := 0;
  total numeric := 0;
begin
  select * into v from public.recon_vehicles where id = new.vehicle_id;
  emails := private.recon_approver_emails();
  if coalesce(array_length(emails, 1), 0) = 0 then
    raise warning 'notify_pending_approval: no approver emails';
    return new;
  end if;

  select dec.decrypted_secret into hook_secret
    from vault.decrypted_secrets as dec
   where dec.name = 'notify_pending_staff_secret'
   limit 1;
  if hook_secret is null or btrim(hook_secret) = '' then
    raise warning 'notify_pending_approval: vault secret notify_pending_staff_secret is missing';
    return new;
  end if;

  select count(*), coalesce(sum(i.parts_cost + i.labor_cost), 0)
    into n_lines, total
    from public.recon_work_items i
    join public.recon_work_requests r on r.id = i.request_id
   where r.vehicle_id = new.vehicle_id and r.status = 'open';

  perform net.http_post(
    url := 'https://ilvebrdfrtlmvizwrgdy.supabase.co/functions/v1/notify-pending-approval',
    body := jsonb_build_object(
      'vehicle_id', v.id,
      'stock', v.stock,
      'title', btrim(concat_ws(' ', v.year, v.make, v.model, v.trim_level)),
      'requested_by', new.actor_name,
      'requested_at', new.created_at,
      'line_count', n_lines,
      'total', total,
      'emails', to_jsonb(emails)
    ),
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-notify-secret', hook_secret),
    timeout_milliseconds := 15000
  );
  return new;
exception
  when others then
    raise warning 'notify_pending_approval: %', sqlerrm;
    return new;
end;
$$;

drop trigger if exists recon_stage_events_notify_approvers on public.recon_stage_events;
create trigger recon_stage_events_notify_approvers
  after insert on public.recon_stage_events
  for each row
  when (new.to_stage = 'Pending Approval' and new.event_type in ('move', 'return'))
  execute function private.notify_pending_approval();

-- ---------------------------------------------------------------------------
-- Grants and thin public wrappers
-- ---------------------------------------------------------------------------

revoke all on function private.recon_check_item_input(text, text, numeric, numeric) from public, anon, authenticated;
revoke all on function private.recon_editable_item(uuid) from public, anon, authenticated;
revoke all on function private.recon_approver_emails() from public, anon, authenticated;
revoke all on function private.notify_pending_approval() from public, anon, authenticated;
revoke all on function private.recon_add_item(uuid, text, text, numeric, numeric) from public, anon;
revoke all on function private.recon_update_item(uuid, text, text, numeric, numeric) from public, anon;
revoke all on function private.recon_remove_item(uuid) from public, anon;
revoke all on function private.recon_complete_item(uuid) from public, anon;
revoke all on function private.recon_vehicle_work(uuid) from public, anon;
grant execute on function private.recon_add_item(uuid, text, text, numeric, numeric) to authenticated;
grant execute on function private.recon_update_item(uuid, text, text, numeric, numeric) to authenticated;
grant execute on function private.recon_remove_item(uuid) to authenticated;
grant execute on function private.recon_complete_item(uuid) to authenticated;
grant execute on function private.recon_vehicle_work(uuid) to authenticated;

create or replace function public.recon_add_item(p_vehicle uuid, p_description text, p_kind text, p_parts numeric default 0, p_labor numeric default 0)
returns jsonb language sql security invoker set search_path = ''
as $$ select private.recon_add_item(p_vehicle, p_description, p_kind, p_parts, p_labor); $$;

create or replace function public.recon_update_item(p_item uuid, p_description text, p_kind text, p_parts numeric default 0, p_labor numeric default 0)
returns jsonb language sql security invoker set search_path = ''
as $$ select private.recon_update_item(p_item, p_description, p_kind, p_parts, p_labor); $$;

create or replace function public.recon_remove_item(p_item uuid)
returns jsonb language sql security invoker set search_path = ''
as $$ select private.recon_remove_item(p_item); $$;

create or replace function public.recon_complete_item(p_item uuid)
returns jsonb language sql security invoker set search_path = ''
as $$ select private.recon_complete_item(p_item); $$;

create or replace function public.recon_vehicle_work(p_vehicle uuid)
returns table (id uuid, description text, kind text, status text)
language sql security invoker set search_path = ''
as $$ select * from private.recon_vehicle_work(p_vehicle); $$;

revoke all on function public.recon_add_item(uuid, text, text, numeric, numeric) from public, anon;
revoke all on function public.recon_update_item(uuid, text, text, numeric, numeric) from public, anon;
revoke all on function public.recon_remove_item(uuid) from public, anon;
revoke all on function public.recon_complete_item(uuid) from public, anon;
revoke all on function public.recon_vehicle_work(uuid) from public, anon;
grant execute on function public.recon_add_item(uuid, text, text, numeric, numeric) to authenticated;
grant execute on function public.recon_update_item(uuid, text, text, numeric, numeric) to authenticated;
grant execute on function public.recon_remove_item(uuid) to authenticated;
grant execute on function public.recon_complete_item(uuid) to authenticated;
grant execute on function public.recon_vehicle_work(uuid) to authenticated;
