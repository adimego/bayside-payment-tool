-- History shows "Line added by X" from the event type; the note holds just the line description.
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
