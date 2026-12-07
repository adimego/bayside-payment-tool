-- Recon and shop portal: vehicles, append-only stage history, work requests,
-- line items, per-line approvals, and saved items.
-- Rules enforced in the database (not the browser):
--   * five stages, strictly in order, no skips for anyone (trigger on recon_vehicles)
--   * Wholesale is an exit, allowed only when every line item is declined
--   * stage moves and approvals are stamped with auth.uid() and now() by the server
--   * history and approvals cannot be updated, deleted, or truncated
-- Clients get SELECT only (plus saved items); every write is a SECURITY DEFINER
-- function in the private schema, reached through thin SECURITY INVOKER wrappers.

-- ---------------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------------

create table public.recon_vehicles (
  id uuid primary key default gen_random_uuid(),
  stock text not null,
  vin text,
  year integer,
  make text,
  model text,
  trim_level text,
  stage text not null default 'New Arrival'
    check (stage in ('New Arrival', 'CDJR Shop', 'Pending Approval', 'CDJR Shop Approved', 'Frontline Ready')),
  stage_entered_at timestamptz not null default now(),
  source text not null default 'vauto' check (source in ('vauto', 'backfill', 'manual')),
  archived_at timestamptz,
  exit_outcome text check (exit_outcome in ('wholesale')),
  exited_at timestamptz,
  exited_by uuid,
  created_at timestamptz not null default now(),
  created_by uuid,
  constraint recon_vehicles_stock_key unique (stock),
  constraint recon_vehicles_exit_consistent check ((exit_outcome is null) = (exited_at is null))
);

create table public.recon_stage_events (
  id bigint generated always as identity primary key,
  vehicle_id uuid not null references public.recon_vehicles (id) on delete restrict,
  event_type text not null check (event_type in ('arrival', 'move', 'return', 'wholesale', 'archive', 'restore')),
  from_stage text,
  to_stage text,
  actor_id uuid,
  actor_name text,
  note text,
  created_at timestamptz not null default now()
);

create table public.recon_work_requests (
  id uuid primary key default gen_random_uuid(),
  vehicle_id uuid not null references public.recon_vehicles (id) on delete restrict,
  requested_by uuid,
  requested_by_name text,
  requested_at timestamptz not null default now(),
  no_work boolean not null default false,
  status text not null default 'open' check (status in ('open', 'closed')),
  closed_at timestamptz
);

create unique index recon_one_open_request on public.recon_work_requests (vehicle_id) where status = 'open';

create table public.recon_work_items (
  id uuid primary key default gen_random_uuid(),
  vehicle_id uuid not null references public.recon_vehicles (id) on delete restrict,
  request_id uuid not null references public.recon_work_requests (id) on delete restrict,
  description text not null check (length(btrim(description)) > 0),
  kind text not null check (kind in ('required', 'recommended')),
  parts_cost numeric(10, 2) not null default 0 check (parts_cost >= 0),
  labor_cost numeric(10, 2) not null default 0 check (labor_cost >= 0),
  status text not null default 'pending' check (status in ('pending', 'approved', 'declined', 'completed')),
  completed_at timestamptz,
  completed_by uuid,
  created_by uuid,
  created_at timestamptz not null default now()
);

create table public.recon_approvals (
  id bigint generated always as identity primary key,
  item_id uuid not null references public.recon_work_items (id) on delete restrict,
  vehicle_id uuid not null references public.recon_vehicles (id) on delete restrict,
  request_id uuid not null references public.recon_work_requests (id) on delete restrict,
  decision text not null check (decision in ('approved', 'declined')),
  decided_by uuid not null,
  decided_by_name text not null,
  decided_at timestamptz not null default now(),
  notes text
);

create table public.recon_saved_items (
  id uuid primary key default gen_random_uuid(),
  description text not null check (length(btrim(description)) > 0),
  kind text not null default 'recommended' check (kind in ('required', 'recommended')),
  parts_cost numeric(10, 2) not null default 0 check (parts_cost >= 0),
  labor_cost numeric(10, 2) not null default 0 check (labor_cost >= 0),
  created_by uuid,
  created_at timestamptz not null default now(),
  updated_by uuid,
  updated_at timestamptz not null default now()
);

create index recon_vehicles_stage_idx on public.recon_vehicles (stage) where archived_at is null and exit_outcome is null;
create index recon_stage_events_vehicle_idx on public.recon_stage_events (vehicle_id, id);
create index recon_work_requests_vehicle_idx on public.recon_work_requests (vehicle_id);
create index recon_work_items_vehicle_idx on public.recon_work_items (vehicle_id);
create index recon_work_items_request_idx on public.recon_work_items (request_id);
create index recon_approvals_item_idx on public.recon_approvals (item_id);
create index recon_approvals_vehicle_idx on public.recon_approvals (vehicle_id);
create index recon_approvals_request_idx on public.recon_approvals (request_id);

comment on table public.recon_vehicles is 'Used and trade units in the recon process. Stage changes only via recon_move_stage(); Wholesale is an exit, not a stage.';
comment on table public.recon_stage_events is 'Append-only stage history, stamped by the server.';
comment on table public.recon_approvals is 'Append-only per-line approve or decline decisions, stamped by the server.';

-- ---------------------------------------------------------------------------
-- Guards
-- ---------------------------------------------------------------------------

create or replace function private.recon_stage_index(p_stage text)
returns integer
language sql
immutable
set search_path = ''
as $$
  select array_position(
    array['New Arrival', 'CDJR Shop', 'Pending Approval', 'CDJR Shop Approved', 'Frontline Ready'],
    p_stage
  );
$$;

-- History can never change, for any role.
create or replace function private.recon_block_mutation()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  raise exception 'This history is append-only and cannot be changed or deleted.' using errcode = '42501';
end;
$$;

create trigger recon_stage_events_append_only
  before update or delete on public.recon_stage_events
  for each row execute function private.recon_block_mutation();
create trigger recon_stage_events_no_truncate
  before truncate on public.recon_stage_events
  for each statement execute function private.recon_block_mutation();
create trigger recon_approvals_append_only
  before update or delete on public.recon_approvals
  for each row execute function private.recon_block_mutation();
create trigger recon_approvals_no_truncate
  before truncate on public.recon_approvals
  for each statement execute function private.recon_block_mutation();

-- The stage rules live on the table itself, so they hold for every caller,
-- including admins and the table owner.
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
    if not exists (select 1 from public.recon_work_items where vehicle_id = new.id)
       or exists (select 1 from public.recon_work_items where vehicle_id = new.id and status <> 'declined') then
      raise exception 'Wholesale is only allowed when every line item is declined.' using errcode = '23514';
    end if;
    new.exited_at := coalesce(new.exited_at, now());
  elsif new.exited_at is distinct from old.exited_at or new.exited_by is distinct from old.exited_by then
    raise exception 'Exit details cannot be edited.' using errcode = '23514';
  end if;

  return new;
end;
$$;

create trigger recon_vehicles_guard
  before insert or update on public.recon_vehicles
  for each row execute function private.recon_vehicle_guard();

-- Saved items: the server stamps who and when.
create or replace function private.recon_saved_item_stamp()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    new.created_by := (select auth.uid());
    new.created_at := now();
  else
    new.created_by := old.created_by;
    new.created_at := old.created_at;
  end if;
  new.updated_by := (select auth.uid());
  new.updated_at := now();
  return new;
end;
$$;

create trigger recon_saved_items_stamp
  before insert or update on public.recon_saved_items
  for each row execute function private.recon_saved_item_stamp();

-- ---------------------------------------------------------------------------
-- Row Level Security: read-only for clients, except saved items
-- ---------------------------------------------------------------------------

alter table public.recon_vehicles enable row level security;
alter table public.recon_stage_events enable row level security;
alter table public.recon_work_requests enable row level security;
alter table public.recon_work_items enable row level security;
alter table public.recon_approvals enable row level security;
alter table public.recon_saved_items enable row level security;

revoke all on table public.recon_vehicles from public, anon, authenticated;
revoke all on table public.recon_stage_events from public, anon, authenticated;
revoke all on table public.recon_work_requests from public, anon, authenticated;
revoke all on table public.recon_work_items from public, anon, authenticated;
revoke all on table public.recon_approvals from public, anon, authenticated;
revoke all on table public.recon_saved_items from public, anon, authenticated;

grant select on table public.recon_vehicles to authenticated;
grant select on table public.recon_stage_events to authenticated;
grant select on table public.recon_work_requests to authenticated;
grant select on table public.recon_work_items to authenticated;
grant select on table public.recon_approvals to authenticated;
grant select, insert, update, delete on table public.recon_saved_items to authenticated;

-- Everyone with a recon role (Sales included) can read the board and history.
create policy recon_vehicles_select on public.recon_vehicles
  for select to authenticated using ((select private.is_recon_viewer()));
create policy recon_stage_events_select on public.recon_stage_events
  for select to authenticated using ((select private.is_recon_viewer()));

-- Requests, line items (with costs), and approvals: Shop, Approver, Admin only.
create policy recon_work_requests_select on public.recon_work_requests
  for select to authenticated using ((select private.is_recon_staff()));
create policy recon_work_items_select on public.recon_work_items
  for select to authenticated using ((select private.is_recon_staff()));
create policy recon_approvals_select on public.recon_approvals
  for select to authenticated using ((select private.is_recon_staff()));

-- Saved items: Shop and Admin create and edit, only Admin deletes. Approvers read.
create policy recon_saved_items_select on public.recon_saved_items
  for select to authenticated using ((select private.is_recon_staff()));
create policy recon_saved_items_insert on public.recon_saved_items
  for insert to authenticated
  with check ((select private.has_role('shop')) or (select private.is_admin()));
create policy recon_saved_items_update on public.recon_saved_items
  for update to authenticated
  using ((select private.has_role('shop')) or (select private.is_admin()))
  with check ((select private.has_role('shop')) or (select private.is_admin()));
create policy recon_saved_items_delete on public.recon_saved_items
  for delete to authenticated using ((select private.is_admin()));

-- ---------------------------------------------------------------------------
-- Write paths (SECURITY DEFINER, private schema)
-- ---------------------------------------------------------------------------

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

create or replace function private.recon_mark_wholesale(p_vehicle uuid, p_note text default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
  v public.recon_vehicles%rowtype;
begin
  if uid is null or not private.has_role('approver') then
    raise exception 'Only Approvers can mark a vehicle Wholesale.' using errcode = '42501';
  end if;

  select * into v from public.recon_vehicles where id = p_vehicle for update;
  if not found then
    raise exception 'Vehicle not found.';
  end if;
  if v.archived_at is not null or v.exit_outcome is not null then
    raise exception 'This vehicle is no longer in the recon process.';
  end if;

  -- The vehicle trigger rejects this unless the stage is Pending Approval
  -- and every line item is declined.
  update public.recon_vehicles
     set exit_outcome = 'wholesale', exited_at = now(), exited_by = uid
   where id = v.id;

  update public.recon_work_requests
     set status = 'closed', closed_at = now()
   where vehicle_id = v.id and status = 'open';

  insert into public.recon_stage_events (vehicle_id, event_type, from_stage, to_stage, actor_id, actor_name, note)
  values (v.id, 'wholesale', v.stage, null, uid, private.recon_actor_name(), nullif(btrim(p_note), ''));

  return jsonb_build_object('id', v.id, 'exit', 'wholesale');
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
begin
  if uid is null or not private.has_role('approver') then
    raise exception 'Only Approvers can approve or decline shop work.' using errcode = '42501';
  end if;
  if p_decision not in ('approved', 'declined') then
    raise exception 'Decision must be approved or declined.';
  end if;
  if p_decision = 'declined' and length(btrim(coalesce(p_notes, ''))) = 0 then
    raise exception 'Add a note when declining a line.';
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

  return jsonb_build_object('item', it.id, 'status', p_decision);
end;
$$;

create or replace function private.recon_add_vehicle(
  p_stock text, p_vin text default null, p_year integer default null,
  p_make text default null, p_model text default null, p_trim text default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
  s text := upper(btrim(coalesce(p_stock, '')));
  new_id uuid;
begin
  if uid is null or not private.has_role('shop') then
    raise exception 'Only Shop users can add a vehicle.' using errcode = '42501';
  end if;
  if s = '' then
    raise exception 'Enter a stock number.';
  end if;
  if exists (select 1 from public.recon_vehicles where stock = s) then
    raise exception 'Stock % is already in the recon list.', s using errcode = '23505';
  end if;

  insert into public.recon_vehicles (stock, vin, year, make, model, trim_level, source, created_by)
  values (s, nullif(btrim(coalesce(p_vin, '')), ''), p_year, nullif(btrim(coalesce(p_make, '')), ''),
          nullif(btrim(coalesce(p_model, '')), ''), nullif(btrim(coalesce(p_trim, '')), ''), 'manual', uid)
  returning id into new_id;

  insert into public.recon_stage_events (vehicle_id, event_type, from_stage, to_stage, actor_id, actor_name, note)
  values (new_id, 'arrival', null, 'New Arrival', uid, private.recon_actor_name(), 'Added manually');

  return jsonb_build_object('id', new_id, 'stock', s);
end;
$$;

revoke all on function private.recon_move_stage(uuid, text, text) from public, anon;
revoke all on function private.recon_mark_wholesale(uuid, text) from public, anon;
revoke all on function private.recon_decide_item(uuid, text, text) from public, anon;
revoke all on function private.recon_add_vehicle(text, text, integer, text, text, text) from public, anon;
grant execute on function private.recon_move_stage(uuid, text, text) to authenticated;
grant execute on function private.recon_mark_wholesale(uuid, text) to authenticated;
grant execute on function private.recon_decide_item(uuid, text, text) to authenticated;
grant execute on function private.recon_add_vehicle(text, text, integer, text, text, text) to authenticated;

-- Thin API wrappers: SECURITY INVOKER, so none of them is a definer function in the exposed schema.
create or replace function public.recon_move_stage(p_vehicle uuid, p_to text, p_note text default null)
returns jsonb language sql security invoker set search_path = ''
as $$ select private.recon_move_stage(p_vehicle, p_to, p_note); $$;

create or replace function public.recon_mark_wholesale(p_vehicle uuid, p_note text default null)
returns jsonb language sql security invoker set search_path = ''
as $$ select private.recon_mark_wholesale(p_vehicle, p_note); $$;

create or replace function public.recon_decide_item(p_item uuid, p_decision text, p_notes text default null)
returns jsonb language sql security invoker set search_path = ''
as $$ select private.recon_decide_item(p_item, p_decision, p_notes); $$;

create or replace function public.recon_add_vehicle(
  p_stock text, p_vin text default null, p_year integer default null,
  p_make text default null, p_model text default null, p_trim text default null)
returns jsonb language sql security invoker set search_path = ''
as $$ select private.recon_add_vehicle(p_stock, p_vin, p_year, p_make, p_model, p_trim); $$;

revoke all on function public.recon_move_stage(uuid, text, text) from public, anon;
revoke all on function public.recon_mark_wholesale(uuid, text) from public, anon;
revoke all on function public.recon_decide_item(uuid, text, text) from public, anon;
revoke all on function public.recon_add_vehicle(text, text, integer, text, text, text) from public, anon;
grant execute on function public.recon_move_stage(uuid, text, text) to authenticated;
grant execute on function public.recon_mark_wholesale(uuid, text) to authenticated;
grant execute on function public.recon_decide_item(uuid, text, text) to authenticated;
grant execute on function public.recon_add_vehicle(text, text, integer, text, text, text) to authenticated;
