-- Line-item notes, Approver Wholesale from any active stage, and a metrics start.
-- Notes are append-only and stamped on the server. Approvers may add notes too.
-- Sales see notes unless the note is marked as mentioning costs, or it contains
-- a dollar amount. The customer work sheet does not show notes.
-- Wholesale anytime: Approvers (Admin included) from any active stage, with a
-- required reason, unless the old all-declined Pending Approval path applies.
-- Line items are left as they are; the open request is closed, as before.

-- ---------------------------------------------------------------------------
-- Notes
-- ---------------------------------------------------------------------------

create table public.recon_item_notes (
  id bigint generated always as identity primary key,
  item_id uuid not null references public.recon_work_items (id) on delete restrict,
  vehicle_id uuid not null references public.recon_vehicles (id) on delete restrict,
  body text not null check (length(btrim(body)) between 1 and 1000),
  mentions_cost boolean not null default false,
  author_id uuid,
  author_name text,
  created_at timestamptz not null default now()
);

create index recon_item_notes_vehicle_idx on public.recon_item_notes (vehicle_id, created_at);
create index recon_item_notes_item_idx on public.recon_item_notes (item_id, created_at);

alter table public.recon_item_notes enable row level security;
revoke all on table public.recon_item_notes from public, anon, authenticated;

create policy recon_item_notes_no_direct
  on public.recon_item_notes
  for all
  to authenticated, anon
  using (false)
  with check (false);

create trigger recon_item_notes_append_only
  before update or delete on public.recon_item_notes
  for each row execute function private.recon_block_mutation();
create trigger recon_item_notes_no_truncate
  before truncate on public.recon_item_notes
  for each statement execute function private.recon_block_mutation();

create or replace function private.note_mentions_cost(p_body text)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select coalesce(p_body, '') ~ '\$\s*[0-9]'
      or coalesce(p_body, '') ~* '[0-9][0-9,]*(\.[0-9]{1,2})?\s*(dollars|usd)\M';
$$;

create or replace function private.recon_add_item_note(
  p_item uuid,
  p_body text,
  p_mentions_cost boolean default false
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
  it public.recon_work_items%rowtype;
  body text := btrim(coalesce(p_body, ''));
  hide boolean;
  nid bigint;
begin
  if uid is null or not (private.has_role('shop') or private.has_role('approver')) then
    raise exception 'Only Shop, Approvers, and Admins can add a line note.' using errcode = '42501';
  end if;
  if body = '' then
    raise exception 'Write a note first.' using errcode = '22023';
  end if;
  if length(body) > 1000 then
    raise exception 'Keep the note under 1000 characters.' using errcode = '22023';
  end if;

  select * into it from public.recon_work_items where id = p_item;
  if not found then
    raise exception 'Line item not found.';
  end if;

  hide := coalesce(p_mentions_cost, false) or private.note_mentions_cost(body);

  insert into public.recon_item_notes (item_id, vehicle_id, body, mentions_cost, author_id, author_name)
  values (it.id, it.vehicle_id, body, hide, uid, private.recon_actor_name())
  returning id into nid;

  return jsonb_build_object('id', nid, 'item_id', it.id, 'mentions_cost', hide);
end;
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
  select n.id, n.item_id, n.body, n.mentions_cost, n.author_name, n.created_at
    from public.recon_item_notes n
   where n.vehicle_id = p_vehicle
     and (not sales_view or not n.mentions_cost)
   order by n.created_at, n.id;
end;
$$;

create or replace function public.recon_add_item_note(p_item uuid, p_body text, p_mentions_cost boolean default false)
returns jsonb
language sql
security invoker
set search_path = ''
as $$ select private.recon_add_item_note(p_item, p_body, p_mentions_cost); $$;

create or replace function public.recon_list_item_notes(p_vehicle uuid)
returns table (
  id bigint,
  item_id uuid,
  body text,
  mentions_cost boolean,
  author_name text,
  created_at timestamptz
)
language sql
stable
security invoker
set search_path = ''
as $$ select * from private.recon_list_item_notes(p_vehicle); $$;

revoke all on function private.note_mentions_cost(text) from public, anon, authenticated;
revoke all on function private.recon_add_item_note(uuid, text, boolean) from public, anon;
revoke all on function private.recon_list_item_notes(uuid) from public, anon;
revoke all on function public.recon_add_item_note(uuid, text, boolean) from public, anon;
revoke all on function public.recon_list_item_notes(uuid) from public, anon;
grant execute on function private.recon_add_item_note(uuid, text, boolean) to authenticated;
grant execute on function private.recon_list_item_notes(uuid) to authenticated;
grant execute on function public.recon_add_item_note(uuid, text, boolean) to authenticated;
grant execute on function public.recon_list_item_notes(uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- Wholesale from any active stage (Approver / Admin), reason required unless
-- the existing Pending Approval + every-line-declined path applies.
-- ---------------------------------------------------------------------------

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
  -- Set only inside recon_mark_wholesale, after it has checked the Approver role
  -- and required a reason. Lets an Approver send a vehicle to Wholesale from any
  -- active stage, even when some lines are not declined.
  allow_wholesale_any boolean := current_setting('recon.wholesale_any', true) = 'on'
                         and private.has_role('approver');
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

  if allow_wholesale_any and not allow_override
     and new.stage is not distinct from old.stage
     and old.exit_outcome is null
     and new.exit_outcome = 'wholesale'
     and new.archived_at is not distinct from old.archived_at then
    new.exited_at := coalesce(new.exited_at, now());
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

create or replace function private.recon_mark_wholesale(p_vehicle uuid, p_note text default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
  v public.recon_vehicles%rowtype;
  reason text := nullif(btrim(coalesce(p_note, '')), '');
  classic boolean;
begin
  if uid is null or not private.has_role('approver') then
    raise exception 'Only Approvers can mark a vehicle Wholesale.' using errcode = '42501';
  end if;
  if reason is not null and length(reason) > 300 then
    raise exception 'Keep the reason under 300 characters.' using errcode = '22023';
  end if;

  select * into v from public.recon_vehicles where id = p_vehicle for update;
  if not found then
    raise exception 'Vehicle not found.';
  end if;
  if v.archived_at is not null or v.exit_outcome is not null then
    raise exception 'This vehicle is no longer in the recon process.';
  end if;

  classic := v.stage = 'Pending Approval'
    and exists (
      select 1 from public.recon_work_items i
      join public.recon_work_requests r on r.id = i.request_id
      where r.vehicle_id = v.id and r.status = 'open')
    and not exists (
      select 1 from public.recon_work_items i
      join public.recon_work_requests r on r.id = i.request_id
      where r.vehicle_id = v.id and r.status = 'open' and i.status <> 'declined');

  if not classic and reason is null then
    raise exception 'Add a short reason to move this vehicle to Wholesale.' using errcode = '22023';
  end if;

  if not classic then
    perform set_config('recon.wholesale_any', 'on', true);
  end if;

  update public.recon_vehicles
     set exit_outcome = 'wholesale', exited_at = now(), exited_by = uid
   where id = v.id;

  -- Leave each line's status as it is. Close the open request so the unit
  -- drops out of the approval queue, same as the existing Wholesale path.
  update public.recon_work_requests
     set status = 'closed', closed_at = now()
   where vehicle_id = v.id and status = 'open';

  insert into public.recon_stage_events (vehicle_id, event_type, from_stage, to_stage, actor_id, actor_name, note)
  values (v.id, 'wholesale', v.stage, null, uid, private.recon_actor_name(), reason);

  return jsonb_build_object('id', v.id, 'exit', 'wholesale');
end;
$$;

-- ---------------------------------------------------------------------------
-- Metrics start
-- ---------------------------------------------------------------------------

create table private.recon_settings (
  id boolean primary key default true check (id),
  metrics_start timestamptz not null,
  updated_at timestamptz not null default now(),
  updated_by uuid
);

insert into private.recon_settings (id, metrics_start)
values (true, timestamptz '2026-12-08 00:00:00 America/New_York');

create or replace function private.recon_metrics_start()
returns timestamptz
language sql
stable
security definer
set search_path = ''
as $$
  select s.metrics_start from private.recon_settings s where s.id;
$$;

create or replace function public.recon_metrics_start()
returns timestamptz
language plpgsql
stable
security invoker
set search_path = ''
as $$
begin
  if not private.is_recon_viewer() then
    raise exception 'Not allowed.' using errcode = '42501';
  end if;
  return private.recon_metrics_start();
end;
$$;

create or replace function private.recon_set_metrics_start(p_start timestamptz)
returns timestamptz
language plpgsql
security definer
set search_path = ''
as $$
begin
  if (select auth.uid()) is null or not private.is_admin() then
    raise exception 'Only an admin can change the metrics start.' using errcode = '42501';
  end if;
  if p_start is null then
    raise exception 'Choose a start time.' using errcode = '22023';
  end if;
  update private.recon_settings
     set metrics_start = p_start, updated_at = now(), updated_by = (select auth.uid())
   where id;
  return p_start;
end;
$$;

create or replace function public.recon_set_metrics_start(p_start timestamptz)
returns timestamptz
language sql
security invoker
set search_path = ''
as $$ select private.recon_set_metrics_start(p_start); $$;

revoke all on table private.recon_settings from public, anon, authenticated;
revoke all on function private.recon_metrics_start() from public, anon, authenticated;
revoke all on function public.recon_metrics_start() from public, anon;
revoke all on function private.recon_set_metrics_start(timestamptz) from public, anon;
revoke all on function public.recon_set_metrics_start(timestamptz) from public, anon;
grant execute on function public.recon_metrics_start() to authenticated;
grant execute on function private.recon_set_metrics_start(timestamptz) to authenticated;
grant execute on function public.recon_set_metrics_start(timestamptz) to authenticated;

-- The public wrappers are SECURITY INVOKER, so callers need execute on the private helpers.
grant execute on function private.recon_metrics_start() to authenticated;
