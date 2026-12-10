-- Service can add a line to any active recon vehicle and send a new approval request.
-- added_later: the line was added after the vehicle left CDJR Shop (shown with an "Added later" badge).
-- approval_sent_at: when approvers were asked to decide this line (stage move into Pending
-- Approval, or a "Send approval request"). Null on a pending line means it is not sent yet.

alter table public.recon_work_items
  add column if not exists added_later boolean not null default false,
  add column if not exists approval_sent_at timestamptz;

grant select (added_later, approval_sent_at) on public.recon_work_items to authenticated;

alter table public.recon_stage_events drop constraint recon_stage_events_event_type_check;
alter table public.recon_stage_events add constraint recon_stage_events_event_type_check
  check (event_type = any (array['arrival','move','return','wholesale','archive','restore','line_added','approval_resent']));

-- Lines on requests that were already submitted for approval count as sent.
update public.recon_work_items i
   set approval_sent_at = r.requested_at
  from public.recon_work_requests r
 where r.id = i.request_id
   and i.approval_sent_at is null
   and (r.status = 'closed' or exists (
     select 1 from public.recon_vehicles v
      where v.id = r.vehicle_id and v.stage in ('Pending Approval', 'CDJR Shop Approved', 'Frontline Ready')));

CREATE OR REPLACE FUNCTION private.recon_add_item(p_vehicle uuid, p_description text, p_kind text, p_parts numeric DEFAULT 0, p_labor numeric DEFAULT 0)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  uid uuid := (select auth.uid());
  v public.recon_vehicles%rowtype;
  req_id uuid;
  new_id uuid;
  later boolean;
begin
  if uid is null or not private.has_role('shop') then
    raise exception 'Only Shop users can add line items.' using errcode = '42501';
  end if;
  perform private.recon_check_item_input(p_description, p_kind, p_parts, p_labor);

  select * into v from public.recon_vehicles where id = p_vehicle for update;
  if not found then
    raise exception 'Vehicle not found.';
  end if;
  if v.archived_at is not null or v.exit_outcome is not null then
    raise exception 'This vehicle has left the recon process, so lines cannot be added.' using errcode = '23514';
  end if;
  -- Shop can add a line at any active stage. Outside CDJR Shop the line is "added later"
  -- and needs its own approval request (recon_send_approval_request).
  later := v.stage <> 'CDJR Shop';

  select id into req_id from public.recon_work_requests where vehicle_id = v.id and status = 'open';
  if req_id is null then
    insert into public.recon_work_requests (vehicle_id, requested_by, requested_by_name)
    values (v.id, uid, private.recon_actor_name())
    returning id into req_id;
  end if;

  insert into public.recon_work_items (vehicle_id, request_id, description, kind, parts_cost, labor_cost, created_by, added_later)
  values (v.id, req_id, btrim(p_description), p_kind, round(coalesce(p_parts, 0), 2), round(coalesce(p_labor, 0), 2), uid, later)
  returning id into new_id;

  if later then
    insert into public.recon_stage_events (vehicle_id, event_type, from_stage, to_stage, actor_id, actor_name, note)
    values (v.id, 'line_added', v.stage, null, uid, private.recon_actor_name(),
            btrim(p_description));
  end if;

  return jsonb_build_object('id', new_id, 'added_later', later);
end;
$function$;

CREATE OR REPLACE FUNCTION private.recon_decide_item(p_item uuid, p_decision text, p_notes text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
  -- A line added later and sent for approval can be decided while the vehicle stays in its stage.
  if (v.stage <> 'Pending Approval' and it.approval_sent_at is null)
     or v.archived_at is not null or v.exit_outcome is not null or req.status <> 'open' then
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
  if n_pending = 0 and n_approved > 0 and v.stage = 'Pending Approval' then
    perform private.recon_move_stage(it.vehicle_id, 'CDJR Shop Approved', 'All lines decided');
    moved := true;
  end if;

  return jsonb_build_object('item', it.id, 'status', p_decision, 'moved', moved);
end;
$function$;

CREATE OR REPLACE FUNCTION private.recon_decide_all(p_vehicle uuid, p_decision text, p_notes text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  uid uuid := (select auth.uid());
  v public.recon_vehicles%rowtype;
  it record;
  n integer := 0;
  last jsonb;
begin
  if uid is null or not private.has_role('approver') then
    raise exception 'Only Approvers can approve or decline shop work.' using errcode = '42501';
  end if;
  if p_decision not in ('approved', 'declined') then
    raise exception 'Decision must be approved or declined.' using errcode = '22023';
  end if;

  select * into v from public.recon_vehicles where id = p_vehicle for update;
  if not found then
    raise exception 'Vehicle not found.';
  end if;
  if (v.stage <> 'Pending Approval' and not exists (
        select 1 from public.recon_work_items i
        join public.recon_work_requests r on r.id = i.request_id
       where r.vehicle_id = v.id and r.status = 'open' and i.status = 'pending' and i.approval_sent_at is not null))
     or v.archived_at is not null or v.exit_outcome is not null then
    raise exception 'This vehicle is not waiting for approval.' using errcode = '23514';
  end if;

  for it in
    select i.id
      from public.recon_work_items i
      join public.recon_work_requests r on r.id = i.request_id
     where r.vehicle_id = v.id and r.status = 'open' and i.status = 'pending'
     order by i.created_at, i.id
  loop
    last := private.recon_decide_item(it.id, p_decision, p_notes);
    n := n + 1;
  end loop;

  if n = 0 then
    raise exception 'No lines are waiting for a decision.' using errcode = '23514';
  end if;

  select stage into v.stage from public.recon_vehicles where id = p_vehicle;
  return jsonb_build_object('decided', n, 'decision', p_decision, 'stage', v.stage);
end;
$function$;

CREATE OR REPLACE FUNCTION private.recon_move_stage(p_vehicle uuid, p_to text, p_note text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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

  -- Entering Pending Approval asks approvers about every pending line on the open request.
  if ni = 3 and oi in (2, 4) then
    update public.recon_work_items i
       set approval_sent_at = now()
     where i.vehicle_id = v.id and i.status = 'pending' and i.approval_sent_at is null
       and exists (select 1 from public.recon_work_requests r where r.id = i.request_id and r.status = 'open');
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
$function$;

CREATE OR REPLACE FUNCTION private.recon_admin_move(p_vehicle uuid, p_to text, p_reason text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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

  -- An Admin move into Pending Approval asks approvers about every pending line on the open request.
  if target = 'Pending Approval' and v.stage <> 'Pending Approval' then
    update public.recon_work_items i
       set approval_sent_at = now()
     where i.vehicle_id = v.id and i.status = 'pending' and i.approval_sent_at is null
       and exists (select 1 from public.recon_work_requests r where r.id = i.request_id and r.status = 'open');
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
$function$;


-- ---------------------------------------------------------------------------
-- Send one approval request for every pending line on the vehicle that has not been
-- sent yet. Shop and Admin. The vehicle stays in its stage. One history event
-- ("Approval request re-sent by X") whose insert fires the approver email/text alert.
create or replace function private.recon_send_approval_request(p_vehicle uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
  v public.recon_vehicles%rowtype;
  n integer;
  who text;
begin
  if uid is null or not private.has_role('shop') then
    raise exception 'Only Shop users can send an approval request.' using errcode = '42501';
  end if;

  select * into v from public.recon_vehicles where id = p_vehicle for update;
  if not found then
    raise exception 'Vehicle not found.';
  end if;
  if v.archived_at is not null or v.exit_outcome is not null then
    raise exception 'This vehicle has left the recon process.';
  end if;

  who := coalesce(private.recon_actor_name(), 'Shop');
  update public.recon_work_items i
     set approval_sent_at = now()
   where i.vehicle_id = v.id and i.status = 'pending' and i.approval_sent_at is null
     and exists (select 1 from public.recon_work_requests r where r.id = i.request_id and r.status = 'open');
  get diagnostics n = row_count;
  if n = 0 then
    raise exception 'There are no new lines to send for approval.' using errcode = '23514';
  end if;

  update public.recon_work_requests
     set requested_by = uid, requested_by_name = who, requested_at = now()
   where vehicle_id = v.id and status = 'open';

  insert into public.recon_stage_events (vehicle_id, event_type, from_stage, to_stage, actor_id, actor_name, note)
  values (v.id, 'approval_resent', v.stage, 'Pending Approval', uid, who,
          'Approval request re-sent by ' || who || ' (' || n || ' new ' || case when n = 1 then 'line' else 'lines' end || ')');

  return jsonb_build_object('id', v.id, 'sent', n, 'stage', v.stage);
end;
$$;

create or replace function public.recon_send_approval_request(p_vehicle uuid)
returns jsonb
language sql
set search_path = ''
as $$ select private.recon_send_approval_request(p_vehicle); $$;

revoke all on function private.recon_send_approval_request(uuid) from public, anon;
revoke all on function public.recon_send_approval_request(uuid) from public, anon;
grant execute on function private.recon_send_approval_request(uuid) to authenticated;
grant execute on function public.recon_send_approval_request(uuid) to authenticated;

CREATE OR REPLACE FUNCTION private.notify_recon_stage()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  hook_secret text;
  v public.recon_vehicles%rowtype;
  emails text[];
  texts text[];
  n_lines integer := 0;
  total numeric := 0;
  title text;
  vehicle_url text;
  payload jsonb;
  new_lines jsonb;
begin
  if new.to_stage not in ('CDJR Shop', 'CDJR Shop Approved', 'Pending Approval') then
    return new;
  end if;

  select * into v from public.recon_vehicles where id = new.vehicle_id;
  if not found then
    return new;
  end if;

  emails := case
    when new.to_stage = 'Pending Approval' then private.recon_approver_emails(v.store_id)
    else private.recon_shop_emails(v.store_id)
  end;
  texts := private.recon_stage_texts(new.to_stage, v.store_id);
  if coalesce(array_length(emails, 1), 0) = 0 and coalesce(array_length(texts, 1), 0) = 0 then
    raise warning 'notify_recon_stage: no recipients for %', new.to_stage;
    return new;
  end if;

  select dec.decrypted_secret into hook_secret
    from vault.decrypted_secrets as dec
   where dec.name = 'notify_pending_staff_secret'
   limit 1;
  if hook_secret is null or btrim(hook_secret) = '' then
    raise warning 'notify_recon_stage: vault secret notify_pending_staff_secret is missing';
    return new;
  end if;

  title := btrim(concat_ws(' ', v.year, v.make, v.model, v.trim_level));
  vehicle_url := 'https://adimego.github.io/bayside-payment-tool/#/recon/vehicle/'
    || replace(replace(replace(coalesce(v.stock, ''), '%', '%25'), '#', '%23'), ' ', '%20')
    || case when v.store_id <> private.public_store_id()
         then '?store=' || (select s.code from public.stores s where s.id = v.store_id)
         else '' end;

  payload := jsonb_build_object(
    'vehicle_id', v.id,
    'stock', v.stock,
    'year', v.year,
    'make', v.make,
    'model', v.model,
    'title', title,
    'stage', new.to_stage,
    'moved_by', new.actor_name,
    'moved_at', new.created_at,
    'requested_by', new.actor_name,
    'requested_at', new.created_at,
    'vehicle_url', vehicle_url,
    'store_name', (select s.name from public.stores s where s.id = v.store_id),
    'emails', to_jsonb(coalesce(emails, '{}'::text[])),
    'texts', to_jsonb(coalesce(texts, '{}'::text[]))
  );

  if new.to_stage = 'Pending Approval' then
    select count(*), coalesce(sum(i.parts_cost + i.labor_cost), 0)
      into n_lines, total
      from public.recon_work_items i
      join public.recon_work_requests r on r.id = i.request_id
     where r.vehicle_id = new.vehicle_id and r.status = 'open';
    payload := payload || jsonb_build_object('line_count', n_lines, 'total', total);
  end if;

  -- A re-sent approval request lists only the lines sent with it.
  if new.event_type = 'approval_resent' then
    select coalesce(jsonb_agg(jsonb_build_object(
             'description', i.description,
             'amount', round(i.parts_cost + i.labor_cost, 2)) order by i.created_at, i.id), '[]'::jsonb)
      into new_lines
      from public.recon_work_items i
     where i.vehicle_id = new.vehicle_id and i.approval_sent_at = new.created_at;
    payload := payload || jsonb_build_object('resent', true, 'new_lines', new_lines,
                                             'current_stage', v.stage);
  end if;

  perform net.http_post(
    url := 'https://ilvebrdfrtlmvizwrgdy.supabase.co/functions/v1/notify-pending-approval',
    body := payload,
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-notify-secret', hook_secret),
    timeout_milliseconds := 30000
  );
  return new;
exception
  when others then
    raise warning 'notify_recon_stage: %', sqlerrm;
    return new;
end;
$function$;
