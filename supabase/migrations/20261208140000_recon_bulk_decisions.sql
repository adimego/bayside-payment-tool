-- Approve all / decline all for the open request in Pending Approval, and
-- mark all approved lines completed in CDJR Shop Approved.
-- Each line still gets its own approval row (or completion stamp), through the
-- same single-line functions, so the automatic stage advance and the
-- all-declined Wholesale path behave exactly as when lines are decided one by one.
--
-- Line notes: the "mentions costs" flag is no longer used. Sales see every note,
-- with dollar amounts masked.

create or replace function private.recon_decide_all(p_vehicle uuid, p_decision text, p_notes text default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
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
  if v.stage <> 'Pending Approval' or v.archived_at is not null or v.exit_outcome is not null then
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
$$;

create or replace function public.recon_decide_all(p_vehicle uuid, p_decision text, p_notes text default null)
returns jsonb
language sql
security invoker
set search_path = ''
as $$ select private.recon_decide_all(p_vehicle, p_decision, p_notes); $$;

create or replace function private.recon_complete_all(p_vehicle uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
  v public.recon_vehicles%rowtype;
  it record;
  n integer := 0;
begin
  if uid is null or not private.has_role('shop') then
    raise exception 'Only Shop users can complete work.' using errcode = '42501';
  end if;

  select * into v from public.recon_vehicles where id = p_vehicle for update;
  if not found then
    raise exception 'Vehicle not found.';
  end if;
  if v.stage <> 'CDJR Shop Approved' or v.archived_at is not null or v.exit_outcome is not null then
    raise exception 'Lines can only be completed while the vehicle is in CDJR Shop Approved.' using errcode = '23514';
  end if;

  for it in
    select i.id
      from public.recon_work_items i
     where i.vehicle_id = v.id and i.status = 'approved'
     order by i.created_at, i.id
  loop
    perform private.recon_complete_item(it.id);
    n := n + 1;
  end loop;

  if n = 0 then
    raise exception 'No approved lines are waiting to be completed.' using errcode = '23514';
  end if;

  return jsonb_build_object('completed', n);
end;
$$;

create or replace function public.recon_complete_all(p_vehicle uuid)
returns jsonb
language sql
security invoker
set search_path = ''
as $$ select private.recon_complete_all(p_vehicle); $$;

create or replace function private.mask_costs(p_body text)
returns text
language sql
immutable
set search_path = ''
as $$
  select regexp_replace(
           regexp_replace(coalesce(p_body, ''), '\$\s*[0-9][0-9,]*(\.[0-9]{1,2})?', '[cost hidden]', 'g'),
           '[0-9][0-9,]*(\.[0-9]{1,2})?\s*(dollars|usd)\M', '[cost hidden]', 'gi');
$$;

create or replace function private.recon_list_item_notes(p_vehicle uuid)
returns table (
  id bigint,
  item_id uuid,
  body text,
  mentions_cost boolean,
  author_name text,
  created_at timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  sales_view boolean := not private.is_recon_staff();
begin
  if not private.is_recon_viewer() then
    raise exception 'Not allowed.' using errcode = '42501';
  end if;

  return query
  select n.id, n.item_id,
         case when sales_view then private.mask_costs(n.body) else n.body end,
         false,
         n.author_name, n.created_at
    from public.recon_item_notes n
   where n.vehicle_id = p_vehicle
   order by n.created_at, n.id;
end;
$$;

revoke all on function private.recon_decide_all(uuid, text, text) from public, anon;
revoke all on function public.recon_decide_all(uuid, text, text) from public, anon;
revoke all on function private.recon_complete_all(uuid) from public, anon;
revoke all on function public.recon_complete_all(uuid) from public, anon;
revoke all on function private.mask_costs(text) from public, anon, authenticated;
grant execute on function private.recon_decide_all(uuid, text, text) to authenticated;
grant execute on function public.recon_decide_all(uuid, text, text) to authenticated;
grant execute on function private.recon_complete_all(uuid) to authenticated;
grant execute on function public.recon_complete_all(uuid) to authenticated;
