-- Store Admin: an admin for specific stores only.
--
-- A global Admin (profiles.role = 'admin') is unchanged and still sees and manages every store.
-- A Store Admin is granted PER STORE in public.user_store_admins (user_id, store_id), so one
-- person can be Store Admin at any number of stores without becoming admin at other stores
-- they can see. At a store where they are Store Admin they can do what an Admin can do for
-- that store: every Shop and Approver action, Admin moves to any stage or Wholesale, restoring
-- archived vehicles, additional tasks, and managing the users of that store.
--
-- Store Admins cannot: become or create a global Admin, grant or change Store Admin, edit a
-- global Admin or another Store Admin, change their own roles or stores, assign or remove
-- stores outside their Store Admin stores, change the global metrics start, delete saved
-- items (shared by every store), or see saved quotes (payment tool data).
--
-- Additive only: one new table, new helper functions, and replaced function bodies and
-- policies. No existing rows are changed or deleted.

create table if not exists public.user_store_admins (
  user_id uuid not null references public.profiles(id) on delete cascade,
  store_id integer not null references public.stores(id) on delete cascade,
  granted_by uuid references public.profiles(id) on delete set null,
  granted_at timestamptz not null default now(),
  primary key (user_id, store_id)
);
alter table public.user_store_admins enable row level security;
revoke all on public.user_store_admins from public, anon, authenticated;
grant select on public.user_store_admins to authenticated;
grant all on public.user_store_admins to service_role;

-- Stores where the signed-in, approved user is Store Admin.
create or replace function private.store_admin_store_ids()
returns setof integer
language sql stable security definer set search_path = ''
as $$
  select a.store_id
    from public.user_store_admins a
    join public.profiles p on p.id = a.user_id
   where a.user_id = (select auth.uid())
     and p.status = 'approved'
     and p.role <> 'admin';
$$;

create or replace function private.is_any_store_admin()
returns boolean
language sql stable security definer set search_path = ''
as $$
  select exists (select 1 from private.store_admin_store_ids());
$$;

-- Store Admin at this store (global Admins are not counted here; callers add is_admin()).
create or replace function private.is_store_admin_at(p_store integer)
returns boolean
language sql stable security definer set search_path = ''
as $$
  select p_store is not null and exists (select 1 from private.store_admin_store_ids() s(id) where s.id = p_store);
$$;

-- Global Admin, or Store Admin at this store.
create or replace function private.is_admin_at(p_store integer)
returns boolean
language sql stable security definer set search_path = ''
as $$
  select coalesce(private.is_admin(), false) or coalesce(private.is_store_admin_at(p_store), false);
$$;

-- Shop / Approver rights at one store. Store Admin counts as Shop and Approver only at
-- the stores where they are Store Admin.
create or replace function private.has_role_at(p_role text, p_store integer)
returns boolean
language sql stable security definer set search_path = ''
as $$
  select coalesce(private.has_role(p_role), false)
      or (p_role in ('shop', 'approver') and coalesce(private.is_store_admin_at(p_store), false));
$$;

create or replace function private.vehicle_store(p_vehicle uuid)
returns integer
language sql stable security definer set search_path = ''
as $$
  select v.store_id from public.recon_vehicles v where v.id = p_vehicle;
$$;

create or replace function private.item_store(p_item uuid)
returns integer
language sql stable security definer set search_path = ''
as $$
  select v.store_id from public.recon_work_items i join public.recon_vehicles v on v.id = i.vehicle_id where i.id = p_item;
$$;

-- Another approved user is Store Admin somewhere.
create or replace function private.user_is_store_admin(p_user uuid)
returns boolean
language sql stable security definer set search_path = ''
as $$
  select exists (
    select 1 from public.user_store_admins a
      join public.profiles p on p.id = a.user_id
     where a.user_id = p_user and p.status = 'approved' and p.role <> 'admin');
$$;

-- Which users a Store Admin may manage: not themselves, not a global Admin, not anyone who
-- is a Store Admin, and only people whose stores are all within the caller's Store Admin stores
-- (people with no store yet, such as pending requests, are included).
create or replace function private.store_admin_can_manage_user(p_user uuid)
returns boolean
language sql stable security definer set search_path = ''
as $$
  select coalesce(private.is_any_store_admin(), false)
     and p_user is distinct from (select auth.uid())
     and exists (select 1 from public.profiles t where t.id = p_user and t.role <> 'admin')
     and not exists (select 1 from public.user_store_admins a where a.user_id = p_user)
     and not exists (
       select 1 from public.user_stores us
        where us.user_id = p_user
          and us.store_id not in (select private.store_admin_store_ids()));
$$;

-- Store Admin stores of the signed-in user, for the page.
create or replace function public.my_store_admin_stores()
returns integer[]
language sql stable security definer set search_path = ''
as $$
  select coalesce(array_agg(s.id order by s.id), '{}'::integer[]) from private.store_admin_store_ids() s(id);
$$;

-- Global Admin only: replace the stores where this person is Store Admin.
-- Granting Store Admin at a store also gives them access to that store.
create or replace function private.admin_set_store_admins(p_user uuid, p_stores integer[])
returns integer[]
language plpgsql security definer set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
  clean integer[];
begin
  if uid is null or not private.is_admin() then
    raise exception 'Only an admin can choose Store Admins.' using errcode = '42501';
  end if;
  if not exists (select 1 from public.profiles where id = p_user) then
    raise exception 'User not found.';
  end if;
  select coalesce(array_agg(distinct x order by x), '{}') into clean
    from unnest(coalesce(p_stores, '{}')) as x;
  if exists (select 1 from unnest(clean) as x where not exists (select 1 from public.stores s where s.id = x)) then
    raise exception 'Unknown store.';
  end if;
  if cardinality(clean) > 0 and exists (select 1 from public.profiles where id = p_user and role = 'admin') then
    raise exception 'This person is already an Admin for every store.';
  end if;
  delete from public.user_store_admins where user_id = p_user and store_id <> all (clean);
  insert into public.user_store_admins (user_id, store_id, granted_by)
    select p_user, x, uid from unnest(clean) as x
    on conflict (user_id, store_id) do nothing;
  insert into public.user_stores (user_id, store_id, assigned_by)
    select p_user, x, uid from unnest(clean) as x
    on conflict (user_id, store_id) do nothing;
  return clean;
end;
$$;

create or replace function public.admin_set_store_admins(p_user uuid, p_stores integer[])
returns integer[]
language sql
set search_path = ''
as $$ select private.admin_set_store_admins(p_user, p_stores); $$;

-- Store Admin: approve, deny, or deactivate a user they manage.
create or replace function private.store_admin_set_status(p_user uuid, p_status text)
returns text
language plpgsql security definer set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
begin
  if uid is null or not coalesce(private.is_any_store_admin(), false) then
    raise exception 'Only a Store Admin can do this here.' using errcode = '42501';
  end if;
  if p_status is null or p_status not in ('approved', 'denied') then
    raise exception 'Choose approve or deactivate.' using errcode = '22023';
  end if;
  if not coalesce(private.store_admin_can_manage_user(p_user), false) then
    raise exception 'You can only manage users of your own stores.' using errcode = '42501';
  end if;
  update public.profiles
     set status = p_status,
         approved_at = case when p_status = 'approved' then coalesce(approved_at, now()) else approved_at end,
         approved_by = case when p_status = 'approved' and status <> 'approved' then uid else approved_by end
   where id = p_user;
  return p_status;
end;
$$;

create or replace function public.store_admin_set_status(p_user uuid, p_status text)
returns text
language sql
set search_path = ''
as $$ select private.store_admin_set_status(p_user, p_status); $$;

drop policy if exists user_store_admins_select on public.user_store_admins;
create policy user_store_admins_select on public.user_store_admins
  for select to authenticated
  using (user_id = (select auth.uid()) or (select private.is_admin()) or (select private.is_any_store_admin()));

CREATE OR REPLACE FUNCTION private.visible_store_ids()
 RETURNS SETOF integer
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select s.id
    from public.stores s
   where exists (
     select 1 from public.profiles p
      where p.id = (select auth.uid()) and p.status = 'approved'
        and (p.role = 'admin'
             or exists (select 1 from public.user_stores us where us.user_id = p.id and us.store_id = s.id)
             or exists (select 1 from public.user_store_admins a where a.user_id = p.id and a.store_id = s.id))
   );
$function$;

CREATE OR REPLACE FUNCTION private.is_recon_viewer()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select private.is_admin() or private.is_any_store_admin() or exists (
    select 1
    from public.user_roles r
    join public.profiles p on p.id = r.user_id
    where r.user_id = (select auth.uid())
      and p.status = 'approved'
  );
$function$;

CREATE OR REPLACE FUNCTION private.is_recon_staff()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select private.is_admin() or private.is_any_store_admin() or private.has_role('shop') or private.has_role('approver');
$function$;

CREATE OR REPLACE FUNCTION private.recon_vehicle_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  oi integer;
  ni integer;
  allow_override boolean := current_setting('recon.admin_override', true) = 'on'
                            and private.is_admin_at(new.store_id);
  allow_restore boolean := current_setting('recon.restore', true) = 'on';
  -- Set only inside recon_mark_wholesale, after it has checked the Approver role
  -- and required a reason. Lets an Approver send a vehicle to Wholesale from any
  -- active stage, even when some lines are not declined.
  allow_wholesale_any boolean := current_setting('recon.wholesale_any', true) = 'on'
                         and private.has_role_at('approver', new.store_id);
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
  if uid is null or not (private.is_admin() or private.is_any_store_admin()) then
    raise exception 'Only an admin can move a vehicle to any stage.' using errcode = '42501';
  end if;

  if reason is not null and length(reason) > 300 then
    raise exception 'Keep the reason under 300 characters.';
  end if;

  select * into v from public.recon_vehicles where id = p_vehicle for update;
  if not found then
    raise exception 'Vehicle not found.';
  end if;
  if not coalesce(private.is_admin_at(v.store_id), false) then
    raise exception 'Only an admin for this store can move a vehicle to any stage.' using errcode = '42501';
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

CREATE OR REPLACE FUNCTION private.recon_restore_vehicle(p_vehicle uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  uid uuid := (select auth.uid());
  v public.recon_vehicles%rowtype;
begin
  if uid is null or not (private.is_admin() or private.is_any_store_admin()) then
    raise exception 'Only an admin can restore a vehicle.' using errcode = '42501';
  end if;

  select * into v from public.recon_vehicles where id = p_vehicle for update;
  if not found then
    raise exception 'Vehicle not found.';
  end if;
  if not coalesce(private.is_admin_at(v.store_id), false) then
    raise exception 'Only an admin for this store can restore a vehicle.' using errcode = '42501';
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
$function$;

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
  if uid is null or not (private.has_role('shop') or private.is_any_store_admin()) then
    raise exception 'Only Shop users can add line items.' using errcode = '42501';
  end if;
  perform private.recon_check_item_input(p_description, p_kind, p_parts, p_labor);

  select * into v from public.recon_vehicles where id = p_vehicle for update;
  if not found then
    raise exception 'Vehicle not found.';
  end if;
  if not coalesce(private.has_role_at('shop', v.store_id), false) then
    raise exception 'Only Shop users can add line items.' using errcode = '42501';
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

CREATE OR REPLACE FUNCTION private.recon_add_item_note(p_item uuid, p_body text, p_mentions_cost boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  uid uuid := (select auth.uid());
  it public.recon_work_items%rowtype;
  body text := btrim(coalesce(p_body, ''));
  hide boolean;
  nid bigint;
begin
  if uid is null or not (private.has_role('shop') or private.has_role('approver') or private.is_any_store_admin()) then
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

  if not coalesce(private.has_role_at('shop', private.vehicle_store(it.vehicle_id))
                  or private.has_role_at('approver', private.vehicle_store(it.vehicle_id)), false) then
    raise exception 'Only Shop, Approvers, and Admins can add a line note.' using errcode = '42501';
  end if;
  hide := coalesce(p_mentions_cost, false) or private.note_mentions_cost(body);

  insert into public.recon_item_notes (item_id, vehicle_id, body, mentions_cost, author_id, author_name)
  values (it.id, it.vehicle_id, body, hide, uid, private.recon_actor_name())
  returning id into nid;

  return jsonb_build_object('id', nid, 'item_id', it.id, 'mentions_cost', hide);
end;
$function$;

CREATE OR REPLACE FUNCTION private.recon_add_vehicle(p_stock text, p_vin text DEFAULT NULL::text, p_year integer DEFAULT NULL::integer, p_make text DEFAULT NULL::text, p_model text DEFAULT NULL::text, p_trim text DEFAULT NULL::text, p_store integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  uid uuid := (select auth.uid());
  s text := upper(btrim(coalesce(p_stock, '')));
  sid integer := coalesce(p_store, private.public_store_id());
  new_id uuid;
begin
  if uid is null or not (private.has_role('shop') or private.is_any_store_admin()) then
    raise exception 'Only Shop users can add a vehicle.' using errcode = '42501';
  end if;
  if not private.can_see_store(sid) then
    raise exception 'You do not have access to this store.' using errcode = '42501';
  end if;
  if not coalesce(private.has_role_at('shop', sid), false) then
    raise exception 'Only Shop users can add a vehicle.' using errcode = '42501';
  end if;
  if s = '' then
    raise exception 'Enter a stock number.';
  end if;
  if exists (select 1 from public.recon_vehicles where stock = s and store_id = sid) then
    raise exception 'Stock % is already in the recon list.', s using errcode = '23505';
  end if;

  insert into public.recon_vehicles (store_id, stock, vin, year, make, model, trim_level, source, created_by)
  values (sid, s, nullif(btrim(coalesce(p_vin, '')), ''), p_year, nullif(btrim(coalesce(p_make, '')), ''),
          nullif(btrim(coalesce(p_model, '')), ''), nullif(btrim(coalesce(p_trim, '')), ''), 'manual', uid)
  returning id into new_id;

  insert into public.recon_stage_events (vehicle_id, event_type, from_stage, to_stage, actor_id, actor_name, note)
  values (new_id, 'arrival', null, 'New Arrival', uid, private.recon_actor_name(), 'Added manually');

  return jsonb_build_object('id', new_id, 'stock', s, 'store_id', sid);
end;
$function$;

CREATE OR REPLACE FUNCTION private.recon_complete_all(p_vehicle uuid)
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
begin
  if uid is null or not (private.has_role('shop') or private.is_any_store_admin()) then
    raise exception 'Only Shop users can complete work.' using errcode = '42501';
  end if;

  select * into v from public.recon_vehicles where id = p_vehicle for update;
  if not found then
    raise exception 'Vehicle not found.';
  end if;
  if not coalesce(private.has_role_at('shop', v.store_id), false) then
    raise exception 'Only Shop users can complete work.' using errcode = '42501';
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
$function$;

CREATE OR REPLACE FUNCTION private.recon_complete_item(p_item uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  uid uuid := (select auth.uid());
  it public.recon_work_items%rowtype;
  v public.recon_vehicles%rowtype;
begin
  if uid is null or not (private.has_role('shop') or private.is_any_store_admin()) then
    raise exception 'Only Shop users can complete work.' using errcode = '42501';
  end if;
  select * into it from public.recon_work_items where id = p_item for update;
  if not found then
    raise exception 'Line item not found.';
  end if;
  select * into v from public.recon_vehicles where id = it.vehicle_id for update;
  if not coalesce(private.has_role_at('shop', v.store_id), false) then
    raise exception 'Only Shop users can complete work.' using errcode = '42501';
  end if;
  if it.status <> 'approved' or v.stage <> 'CDJR Shop Approved' or v.archived_at is not null or v.exit_outcome is not null then
    raise exception 'Only an approved line on a vehicle in CDJR Shop Approved can be completed.' using errcode = '23514';
  end if;
  update public.recon_work_items
     set status = 'completed', completed_at = now(), completed_by = uid, completed_by_name = private.recon_actor_name()
   where id = it.id;
  return jsonb_build_object('id', it.id, 'status', 'completed');
end;
$function$;

CREATE OR REPLACE FUNCTION private.recon_editable_item(p_item uuid)
 RETURNS recon_work_items
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  it public.recon_work_items%rowtype;
  v public.recon_vehicles%rowtype;
begin
  if (select auth.uid()) is null or not (private.has_role('shop') or private.is_any_store_admin()) then
    raise exception 'Only Shop users can change line items.' using errcode = '42501';
  end if;
  select * into it from public.recon_work_items where id = p_item for update;
  if not found then
    raise exception 'Line item not found.';
  end if;
  select * into v from public.recon_vehicles where id = it.vehicle_id for update;
  if not coalesce(private.has_role_at('shop', v.store_id), false) then
    raise exception 'Only Shop users can change line items.' using errcode = '42501';
  end if;
  if it.status <> 'pending' or v.stage <> 'CDJR Shop' or v.archived_at is not null or v.exit_outcome is not null
     or not exists (select 1 from public.recon_work_requests r where r.id = it.request_id and r.status = 'open') then
    raise exception 'This line can no longer be changed.' using errcode = '23514';
  end if;
  return it;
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
  if uid is null or not (private.has_role('approver') or private.is_any_store_admin()) then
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
  if not coalesce(private.has_role_at('approver', v.store_id), false) then
    raise exception 'Only Approvers can approve or decline shop work.' using errcode = '42501';
  end if;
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
  if uid is null or not (private.has_role('approver') or private.is_any_store_admin()) then
    raise exception 'Only Approvers can approve or decline shop work.' using errcode = '42501';
  end if;
  if p_decision not in ('approved', 'declined') then
    raise exception 'Decision must be approved or declined.' using errcode = '22023';
  end if;

  select * into v from public.recon_vehicles where id = p_vehicle for update;
  if not found then
    raise exception 'Vehicle not found.';
  end if;
  if not coalesce(private.has_role_at('approver', v.store_id), false) then
    raise exception 'Only Approvers can approve or decline shop work.' using errcode = '42501';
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

CREATE OR REPLACE FUNCTION private.recon_mark_wholesale(p_vehicle uuid, p_note text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  uid uuid := (select auth.uid());
  v public.recon_vehicles%rowtype;
  reason text := nullif(btrim(coalesce(p_note, '')), '');
  classic boolean;
begin
  if uid is null or not (private.has_role('approver') or private.is_any_store_admin()) then
    raise exception 'Only Approvers can mark a vehicle Wholesale.' using errcode = '42501';
  end if;
  if reason is not null and length(reason) > 300 then
    raise exception 'Keep the reason under 300 characters.' using errcode = '22023';
  end if;

  select * into v from public.recon_vehicles where id = p_vehicle for update;
  if not found then
    raise exception 'Vehicle not found.';
  end if;
  if not coalesce(private.has_role_at('approver', v.store_id), false) then
    raise exception 'Only Approvers can mark a vehicle Wholesale.' using errcode = '42501';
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
$function$;

CREATE OR REPLACE FUNCTION private.recon_send_approval_request(p_vehicle uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  uid uuid := (select auth.uid());
  v public.recon_vehicles%rowtype;
  n integer;
  who text;
  sent_at timestamptz := clock_timestamp();
begin
  if uid is null or not (private.has_role('shop') or private.is_any_store_admin()) then
    raise exception 'Only Shop users can send an approval request.' using errcode = '42501';
  end if;

  select * into v from public.recon_vehicles where id = p_vehicle for update;
  if not found then
    raise exception 'Vehicle not found.';
  end if;
  if not coalesce(private.has_role_at('shop', v.store_id), false) then
    raise exception 'Only Shop users can send an approval request.' using errcode = '42501';
  end if;
  if v.archived_at is not null or v.exit_outcome is not null then
    raise exception 'This vehicle has left the recon process.';
  end if;

  who := coalesce(private.recon_actor_name(), 'Shop');
  update public.recon_work_items i
     set approval_sent_at = sent_at
   where i.vehicle_id = v.id and i.status = 'pending' and i.approval_sent_at is null
     and exists (select 1 from public.recon_work_requests r where r.id = i.request_id and r.status = 'open');
  get diagnostics n = row_count;
  if n = 0 then
    raise exception 'There are no new lines to send for approval.' using errcode = '23514';
  end if;

  update public.recon_work_requests
     set requested_by = uid, requested_by_name = who, requested_at = now()
   where vehicle_id = v.id and status = 'open';

  insert into public.recon_stage_events (vehicle_id, event_type, from_stage, to_stage, actor_id, actor_name, note, created_at)
  values (v.id, 'approval_resent', v.stage, 'Pending Approval', uid, who,
          'Approval request re-sent by ' || who || ' (' || n || ' new ' || case when n = 1 then 'line' else 'lines' end || ')', sent_at);

  return jsonb_build_object('id', v.id, 'sent', n, 'stage', v.stage);
end;
$function$;

CREATE OR REPLACE FUNCTION private.recon_set_ro_number(p_vehicle uuid, p_ro_number text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  uid uuid := (select auth.uid());
  v public.recon_vehicles%rowtype;
  clean text := nullif(regexp_replace(coalesce(p_ro_number, ''), '^\s+|\s+$', '', 'g'), '');
begin
  if uid is null or not (coalesce(private.has_role('shop'), false) or coalesce(private.is_any_store_admin(), false)) then
    raise exception 'Only Shop users and Admins can change the RO #.' using errcode = '42501';
  end if;

  select * into v from public.recon_vehicles where id = p_vehicle for update;
  if not found then
    raise exception 'Vehicle not found.';
  end if;
  if not coalesce(private.can_see_store(v.store_id), false) then
    raise exception 'You do not have access to this store.' using errcode = '42501';
  end if;
  if not coalesce(private.has_role_at('shop', v.store_id), false) then
    raise exception 'Only Shop users and Admins can change the RO #.' using errcode = '42501';
  end if;
  -- Same rule as adding shop lines: any active stage; not archived or Wholesale.
  if v.archived_at is not null or v.exit_outcome is not null then
    raise exception 'This vehicle has left the recon process, so the RO # cannot be changed.' using errcode = '23514';
  end if;
  if clean is not null and char_length(clean) > 30 then
    raise exception 'RO # can be at most 30 characters.' using errcode = '22001';
  end if;
  if clean is not null and clean ~ '[[:cntrl:]]' then
    raise exception 'RO # must be a single line.' using errcode = '22023';
  end if;

  if v.ro_number is distinct from clean then
    update public.recon_vehicles set ro_number = clean where id = v.id;
  end if;
  return jsonb_build_object('id', v.id, 'ro_number', clean);
end;
$function$;

CREATE OR REPLACE FUNCTION private.recon_return_from_wholesale(p_vehicle uuid, p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  uid uuid := (select auth.uid());
  v public.recon_vehicles%rowtype;
  reason text := nullif(btrim(coalesce(p_reason, '')), '');
begin
  if uid is null or not (private.has_role('approver') or private.is_any_store_admin()) then
    raise exception 'Only Approvers and Admins can put a Wholesale vehicle back in the process.' using errcode = '42501';
  end if;
  if reason is null then
    raise exception 'Add a short reason to put this vehicle back in the process.' using errcode = '22023';
  end if;
  if length(reason) > 300 then
    raise exception 'Keep the reason under 300 characters.' using errcode = '22023';
  end if;

  select * into v from public.recon_vehicles where id = p_vehicle for update;
  if not found then
    raise exception 'Vehicle not found.';
  end if;
  if (select auth.uid()) is not null and not private.can_see_store(v.store_id) then
    raise exception 'You do not have access to this store.' using errcode = '42501';
  end if;
  if not coalesce(private.has_role_at('approver', v.store_id), false) then
    raise exception 'Only Approvers and Admins can put a Wholesale vehicle back in the process.' using errcode = '42501';
  end if;
  if v.archived_at is not null then
    raise exception 'This vehicle is archived. An admin can restore it from the Archive.';
  end if;
  if v.exit_outcome is distinct from 'wholesale' then
    raise exception 'This vehicle is not Wholesale.';
  end if;

  perform set_config('recon.restore', 'on', true);
  update public.recon_vehicles
     set exit_outcome = null, exited_at = null, exited_by = null
   where id = v.id;
  perform set_config('recon.restore', 'off', true);

  -- to_stage stays null so this does not send a stage-entry alert.
  insert into public.recon_stage_events (vehicle_id, event_type, from_stage, to_stage, actor_id, actor_name, note)
  values (v.id, 'restore', v.stage, null, uid, private.recon_actor_name(), 'Back in the recon process from Wholesale: ' || reason);

  return jsonb_build_object('id', v.id, 'stock', v.stock, 'stage', v.stage);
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
  if not coalesce(private.can_see_store(v.store_id), false) then
    raise exception 'You do not have access to this store.' using errcode = '42501';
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
    if not private.has_role_at('shop', v.store_id) then
      raise exception 'Only Shop users can start shop work.' using errcode = '42501';
    end if;
  elsif oi = 2 and ni = 3 then
    if not private.has_role_at('shop', v.store_id) then
      raise exception 'Only Shop users can request approval.' using errcode = '42501';
    end if;
    if req.id is null or not (req.no_work or n_pending + n_approved + n_declined > 0) then
      raise exception 'Submit a work request (or a no-work request) first.' using errcode = '23514';
    end if;
  elsif oi = 3 and ni = 4 then
    if not private.has_role_at('approver', v.store_id) then
      raise exception 'Only Approvers can approve shop work.' using errcode = '42501';
    end if;
    if req.id is null or not (req.no_work or (n_pending = 0 and n_approved > 0)) then
      raise exception 'Every line must be decided, with at least one approved.' using errcode = '23514';
    end if;
  elsif oi = 3 and ni = 2 then
    if not private.has_role_at('approver', v.store_id) then
      raise exception 'Only Approvers can return work to the shop.' using errcode = '42501';
    end if;
    if req.id is null or req.no_work or n_pending > 0 or n_approved > 0 or n_declined = 0 then
      raise exception 'Work can return to the shop only when every line is declined.' using errcode = '23514';
    end if;
  elsif oi = 4 and ni = 5 then
    if not private.has_role_at('shop', v.store_id) then
      raise exception 'Only Shop users can finish work.' using errcode = '42501';
    end if;
    if exists (select 1 from public.recon_work_items where vehicle_id = v.id and status = 'approved') then
      raise exception 'Every approved line must be marked complete first.' using errcode = '23514';
    end if;
  elsif oi = 4 and ni = 3 then
    if not private.has_role_at('shop', v.store_id) then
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

CREATE OR REPLACE FUNCTION private.recon_change_vehicle_task(p_vehicle uuid, p_action text, p_task uuid DEFAULT NULL::uuid, p_description text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  uid uuid := (select auth.uid());
  v public.recon_vehicles%rowtype;
  t public.recon_vehicle_tasks%rowtype;
  can_manage boolean;
  can_complete boolean;
  clean text := regexp_replace(coalesce(p_description, ''), '^\s+|\s+$', '', 'g');
  actor text;
  previous text;
  recorded text;
begin
  if uid is null then
    raise exception 'Sign in to change additional tasks.' using errcode = '42501';
  end if;
  can_manage := coalesce(
    private.is_admin_at(private.vehicle_store(p_vehicle)) or private.has_role('approver') or private.has_role('manager'), false);
  can_complete := can_manage or coalesce(private.has_role_at('shop', private.vehicle_store(p_vehicle)), false);
  if p_action in ('add','edit','remove') then
    if not can_manage then
      raise exception 'Only Approvers and Admins can add, edit, or remove additional tasks.' using errcode = '42501';
    end if;
  elsif p_action in ('complete','reopen') then
    if not can_complete then
      raise exception 'Only Shop users, Approvers, and Admins can complete or reopen additional tasks.' using errcode = '42501';
    end if;
  else
    raise exception 'Unknown task action.' using errcode = '22023';
  end if;

  -- Lock the vehicle first so an archive or stage change cannot race with this write.
  select * into v from public.recon_vehicles where id = p_vehicle for share;
  if not found then
    raise exception 'Vehicle not found or you do not have access to it.' using errcode = '42501';
  end if;
  if not coalesce(private.can_see_store(v.store_id), false) then
    raise exception 'You do not have access to this store.' using errcode = '42501';
  end if;
  if v.archived_at is not null or v.exit_outcome is not null then
    raise exception 'This vehicle has left the recon process, so its additional tasks cannot be changed.' using errcode = '23514';
  end if;

  if p_action in ('add','edit') then
    if clean = '' then
      raise exception 'Write a task first.' using errcode = '22023';
    end if;
    if char_length(clean) > 200 then
      raise exception 'A task can be at most 200 characters.' using errcode = '22001';
    end if;
    if clean ~ '[[:cntrl:]]' then
      raise exception 'A task must be a single line.' using errcode = '22023';
    end if;
  end if;

  actor := private.recon_actor_name();
  if p_action = 'add' then
    insert into public.recon_vehicle_tasks (vehicle_id, store_id, description, created_by, created_by_name)
    values (v.id, v.store_id, clean, uid, actor)
    returning * into t;
    recorded := 'added';
  else
    select * into t from public.recon_vehicle_tasks
      where id = p_task and vehicle_id = v.id and removed_at is null
      for update;
    if not found then
      raise exception 'Task not found. It may have been removed.' using errcode = 'P0002';
    end if;

    if p_action = 'edit' then
      if t.description = clean then
        return jsonb_build_object('id', t.id, 'vehicle_id', v.id);
      end if;
      previous := t.description;
      update public.recon_vehicle_tasks
        set description = clean, updated_by = uid, updated_by_name = actor, updated_at = now()
        where id = t.id returning * into t;
      recorded := 'edited';
    elsif p_action = 'remove' then
      update public.recon_vehicle_tasks
        set removed_by = uid, removed_at = now()
        where id = t.id returning * into t;
      recorded := 'removed';
    elsif p_action = 'complete' then
      if t.completed_at is not null then
        return jsonb_build_object('id', t.id, 'vehicle_id', v.id);
      end if;
      update public.recon_vehicle_tasks
        set completed_by = uid, completed_by_name = actor, completed_at = now()
        where id = t.id returning * into t;
      recorded := 'completed';
    elsif p_action = 'reopen' then
      if t.completed_at is null then
        return jsonb_build_object('id', t.id, 'vehicle_id', v.id);
      end if;
      update public.recon_vehicle_tasks
        set completed_by = null, completed_by_name = null, completed_at = null
        where id = t.id returning * into t;
      recorded := 'reopened';
    end if;
  end if;

  insert into public.recon_vehicle_task_events
    (task_id, vehicle_id, store_id, action, description, previous_description, actor_id, actor_name)
  values (t.id, v.id, v.store_id, recorded, t.description, previous, uid, actor);

  return jsonb_build_object('id', t.id, 'vehicle_id', v.id);
end;
$function$;

CREATE OR REPLACE FUNCTION private.recon_metrics(p_days integer DEFAULT 30, p_store integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  days integer := greatest(coalesce(p_days, 30), 1);
  window_start timestamptz := now() - make_interval(days => days);
  metrics_start timestamptz := private.recon_metrics_start();
  result jsonb;
begin
  if not (private.has_role('approver') or private.is_any_store_admin()) then
    raise exception 'Only Approvers can view shop time.' using errcode = '42501';
  end if;

  with
  vids as (
    select v.id from public.recon_vehicles v
     where v.store_id in (select private.visible_store_ids())
       and (p_store is null or v.store_id = p_store)
       and (private.has_role('approver') or private.is_store_admin_at(v.store_id))
  ),
  stays as (
    select s.vehicle_id,
           s.stage,
           greatest(s.started_at, metrics_start) as started_at,
           s.ended_at,
           s.ended_at - greatest(s.started_at, metrics_start) as duration,
           s.ended
      from private.recon_stage_stays() s
     where s.ended
       and s.vehicle_id in (select id from vids)
       and s.ended_at >= window_start
       and s.ended_at >= metrics_start
       and s.ended_at > greatest(s.started_at, metrics_start)
  ),
  stage_per_vehicle as (
    select s.vehicle_id, s.stage, sum(s.duration) as total
      from stays s
     where s.stage in ('New Arrival', 'CDJR Shop', 'Pending Approval', 'CDJR Shop Approved', 'Frontline Ready')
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
       and e.vehicle_id in (select id from vids)
     order by e.vehicle_id, e.created_at, e.id
  ),
  first_arrival as (
    select distinct on (e.vehicle_id) e.vehicle_id, e.created_at as arrived_at
      from public.recon_stage_events e
     where e.event_type = 'arrival'
       and e.vehicle_id in (select id from vids)
     order by e.vehicle_id, e.created_at, e.id
  ),
  overall as (
    select extract(epoch from avg(r.ready_at - greatest(a.arrived_at, metrics_start))) as avg_seconds,
           count(*)::integer as units
      from first_ready r
      join first_arrival a on a.vehicle_id = r.vehicle_id
      join public.recon_vehicles v on v.id = r.vehicle_id
     where r.ready_at >= window_start
       and r.ready_at >= metrics_start
       and r.ready_at > greatest(a.arrived_at, metrics_start)
       and v.exit_outcome is distinct from 'wholesale'
  ),
  wholesale as (
    select extract(epoch from avg(w.created_at - greatest(a.arrived_at, metrics_start))) as avg_seconds,
           count(*)::integer as units
      from public.recon_stage_events w
      join first_arrival a on a.vehicle_id = w.vehicle_id
     where w.event_type = 'wholesale'
       and w.vehicle_id in (select id from vids)
       and w.created_at >= window_start
       and w.created_at >= metrics_start
       and w.created_at > greatest(a.arrived_at, metrics_start)
  )
  select jsonb_build_object(
    'days', days,
    'since', window_start,
    'until', now(),
    'metrics_start', metrics_start,
    'overall', jsonb_build_object(
      'avg_seconds', (select avg_seconds from overall),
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
$function$;

CREATE OR REPLACE FUNCTION private.recon_spend_report(p_days integer DEFAULT 30, p_store integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_days integer := greatest(coalesce(p_days, 30), 1);
  v_window_start timestamptz := now() - make_interval(days => v_days);
  v_metrics_start timestamptz := private.recon_metrics_start();
  v_result jsonb;
begin
  if not (coalesce(private.has_role('approver'), false) or coalesce(private.is_any_store_admin(), false))
     or not coalesce(private.is_recon_staff(), false) then
    raise exception 'Only Approvers can view spend reports.' using errcode = '42501';
  end if;

  with
  vids as (
    select v.id, v.store_id, s.code as store_code, v.stock, v.vin, v.year
      from public.recon_vehicles v
      join public.stores s on s.id = v.store_id
     where v.store_id in (select private.visible_store_ids())
       and (p_store is null or v.store_id = p_store)
       and (private.has_role('approver') or private.is_store_admin_at(v.store_id))
       and v.exit_outcome is distinct from 'wholesale'
  ),
  first_ready as (
    select distinct on (e.vehicle_id) e.vehicle_id, e.created_at as ready_at
      from public.recon_stage_events e
     where e.event_type = 'move' and e.to_stage = 'Frontline Ready'
       and e.vehicle_id in (select id from vids)
     order by e.vehicle_id, e.created_at, e.id
  ),
  first_arrival as (
    select distinct on (e.vehicle_id) e.vehicle_id, e.created_at as arrived_at
      from public.recon_stage_events e
     where e.event_type = 'arrival'
       and e.vehicle_id in (select id from vids)
     order by e.vehicle_id, e.created_at, e.id
  ),
  completed as (
    select v.*
      from first_ready r
      join first_arrival a on a.vehicle_id = r.vehicle_id
      join vids v on v.id = r.vehicle_id
     where r.ready_at >= v_window_start
       and r.ready_at >= v_metrics_start
       and r.ready_at > greatest(a.arrived_at, v_metrics_start)
  ),
  decided as (
    select c.id, c.store_id, c.store_code, c.stock, c.vin, c.year, o.odometer,
           sum(case when i.status in ('approved', 'completed')
                    then coalesce(i.parts_cost, 0) + coalesce(i.labor_cost, 0)
                    else 0 end) as approved_cost
      from completed c
      join public.recon_work_items i on i.vehicle_id = c.id
      left join private.recon_vehicle_odometers o on o.vehicle_id = c.id
     where i.status in ('approved', 'completed', 'declined')
     group by c.id, c.store_id, c.store_code, c.stock, c.vin, c.year, o.odometer
  )
  select jsonb_build_object(
    'days', v_days,
    'since', v_window_start,
    'until', now(),
    'metrics_start', v_metrics_start,
    'completed_units', (select count(*) from completed),
    'vehicles', coalesce((select jsonb_agg(to_jsonb(d) order by d.store_id, d.stock) from decided d), '[]'::jsonb)
  ) into v_result;
  return v_result;
end;
$function$;

CREATE OR REPLACE FUNCTION private.recon_completion_distribution(p_days integer DEFAULT 30, p_store integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_days integer := greatest(coalesce(p_days, 30), 1);
  v_window_start timestamptz := now() - make_interval(days => v_days);
  v_metrics_start timestamptz := private.recon_metrics_start();
  v_result jsonb;
begin
  if not (private.has_role('approver') or private.is_any_store_admin()) then
    raise exception 'Only Approvers can view shop time.' using errcode = '42501';
  end if;

  with
  allowed as (
    select st.id, st.code, st.name, st.short_name, st.active
      from public.stores st
     where st.id in (select private.visible_store_ids())
       and (p_store is null or st.id = p_store)
       and (private.has_role('approver') or private.is_store_admin_at(st.id))
  ),
  vids as (
    select v.id, v.store_id
      from public.recon_vehicles v
     where v.store_id in (select id from allowed)
       and v.exit_outcome is distinct from 'wholesale'
  ),
  first_ready as (
    select distinct on (e.vehicle_id) e.vehicle_id, e.created_at as ready_at
      from public.recon_stage_events e
     where e.event_type = 'move' and e.to_stage = 'Frontline Ready'
       and e.vehicle_id in (select id from vids)
     order by e.vehicle_id, e.created_at, e.id
  ),
  first_arrival as (
    select distinct on (e.vehicle_id) e.vehicle_id, e.created_at as arrived_at
      from public.recon_stage_events e
     where e.event_type = 'arrival'
       and e.vehicle_id in (select id from vids)
     order by e.vehicle_id, e.created_at, e.id
  ),
  completed as (
    select v.store_id,
           extract(epoch from (r.ready_at - greatest(a.arrived_at, v_metrics_start))) as seconds
      from first_ready r
      join first_arrival a on a.vehicle_id = r.vehicle_id
      join vids v on v.id = r.vehicle_id
     where r.ready_at >= v_window_start
       and r.ready_at >= v_metrics_start
       and r.ready_at > greatest(a.arrived_at, v_metrics_start)
  ),
  counts as (
    select al.id,
           count(c.store_id)::integer as units,
           jsonb_build_array(
             count(*) filter (where c.store_id is not null and c.seconds <= 5 * 86400),
             count(*) filter (where c.seconds > 5 * 86400 and c.seconds <= 10 * 86400),
             count(*) filter (where c.seconds > 10 * 86400 and c.seconds <= 15 * 86400),
             count(*) filter (where c.seconds > 15 * 86400 and c.seconds <= 20 * 86400),
             count(*) filter (where c.seconds > 20 * 86400 and c.seconds <= 25 * 86400),
             count(*) filter (where c.seconds > 25 * 86400)
           ) as buckets
      from allowed al
      left join completed c on c.store_id = al.id
     group by al.id
  )
  select jsonb_build_object(
    'days', v_days,
    'since', v_window_start,
    'until', now(),
    'metrics_start', v_metrics_start,
    'stores', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', al.id,
               'code', al.code,
               'name', al.name,
               'short_name', al.short_name,
               'active', al.active,
               'units', ct.units,
               'buckets', ct.buckets
             ) order by al.id)
        from allowed al join counts ct on ct.id = al.id
    ), '[]'::jsonb)
  ) into v_result;

  return v_result;
end;
$function$;

CREATE OR REPLACE FUNCTION private.admin_set_roles(p_user uuid, p_roles text[])
 RETURNS text[]
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  uid uuid := (select auth.uid());
  clean text[];
  caller_admin boolean := coalesce(private.is_admin(), false);
begin
  if uid is null or not (caller_admin or coalesce(private.is_any_store_admin(), false)) then
    raise exception 'Only an admin can change roles.' using errcode = '42501';
  end if;
  if not exists (select 1 from public.profiles where id = p_user) then
    raise exception 'User not found.';
  end if;

  select coalesce(array_agg(distinct x order by x), '{}')
    into clean
    from unnest(coalesce(p_roles, '{}')) as x;

  if exists (select 1 from unnest(clean) as x where x not in ('shop', 'approver', 'sales', 'admin')) then
    raise exception 'Unknown role.';
  end if;
  if not caller_admin then
    if 'admin' = any (clean) then
      raise exception 'Only an Admin for every store can give the Admin role.' using errcode = '42501';
    end if;
    if not coalesce(private.store_admin_can_manage_user(p_user), false) then
      raise exception 'You can only change roles for users of your own stores.' using errcode = '42501';
    end if;
  end if;
  if p_user = uid and not ('admin' = any (clean)) then
    raise exception 'You cannot remove your own Admin role.';
  end if;

  delete from public.user_roles where user_id = p_user and role <> all (clean);
  insert into public.user_roles (user_id, role, granted_by)
    select p_user, x, uid from unnest(clean) as x
    on conflict (user_id, role) do nothing;

  update public.profiles
     set role = case when 'admin' = any (clean) then 'admin' else 'staff' end
   where id = p_user
     and role is distinct from (case when 'admin' = any (clean) then 'admin' else 'staff' end);

  return clean;
end;
$function$;

CREATE OR REPLACE FUNCTION private.admin_set_stores(p_user uuid, p_stores integer[])
 RETURNS integer[]
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  uid uuid := (select auth.uid());
  clean integer[];
  caller_admin boolean := coalesce(private.is_admin(), false);
begin
  if uid is null or not (caller_admin or coalesce(private.is_any_store_admin(), false)) then
    raise exception 'Only an admin can assign stores.' using errcode = '42501';
  end if;
  if not exists (select 1 from public.profiles where id = p_user) then
    raise exception 'User not found.';
  end if;
  select coalesce(array_agg(distinct x order by x), '{}') into clean
    from unnest(coalesce(p_stores, '{}')) as x;
  if exists (select 1 from unnest(clean) as x where not exists (select 1 from public.stores s where s.id = x)) then
    raise exception 'Unknown store.';
  end if;
  if not caller_admin then
    if not coalesce(private.store_admin_can_manage_user(p_user), false) then
      raise exception 'You can only assign stores for users of your own stores.' using errcode = '42501';
    end if;
    if exists (select 1 from unnest(clean) as x where x not in (select private.store_admin_store_ids())) then
      raise exception 'You can only assign your own stores.' using errcode = '42501';
    end if;
  end if;
  delete from public.user_stores where user_id = p_user and store_id <> all (clean);
  -- Store Admin at a store needs access to that store; removing the store removes it.
  delete from public.user_store_admins where user_id = p_user and store_id <> all (clean);
  insert into public.user_stores (user_id, store_id, assigned_by)
    select p_user, x, uid from unnest(clean) as x
    on conflict (user_id, store_id) do nothing;
  return clean;
end;
$function$;

CREATE OR REPLACE FUNCTION private.protect_profile_privileges()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if not private.is_admin() then
    new.role := old.role;
    -- A Store Admin may change the status of a user they manage, never their own.
    if not (new.id is distinct from (select auth.uid()) and coalesce(private.store_admin_can_manage_user(new.id), false)) then
      new.status := old.status;
      new.approved_at := old.approved_at;
      new.approved_by := old.approved_by;
    end if;
  end if;
  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION private.recon_get_notify_prefs()
 RETURNS TABLE(user_id uuid, shop_stage boolean, approval_request boolean)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select p.id,
         private.notify_pref_shop(p.id),
         private.notify_pref_approval(p.id)
    from public.profiles p
   where p.status = 'approved'
     and (p.id = (select auth.uid()) or private.is_admin() or coalesce(private.store_admin_can_manage_user(p.id), false))
   order by p.full_name, p.email;
$function$;

CREATE OR REPLACE FUNCTION private.recon_set_notify_prefs(p_user uuid, p_shop boolean, p_approval boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor uuid := (select auth.uid());
begin
  if actor is null then
    raise exception 'Not signed in' using errcode = '42501';
  end if;
  if p_shop is null or p_approval is null or p_user is null then
    raise exception 'Both notification toggles are required' using errcode = '22023';
  end if;
  if p_user is distinct from actor and not private.is_admin() and not coalesce(private.store_admin_can_manage_user(p_user), false) then
    raise exception 'Only an admin can change another user''s notification preferences' using errcode = '42501';
  end if;
  if not exists (select 1 from public.profiles where id = p_user) then
    raise exception 'Unknown user' using errcode = '22023';
  end if;
  if p_user = actor and not exists (
    select 1 from public.profiles where id = actor and status = 'approved'
  ) then
    raise exception 'Only approved staff can set notification preferences' using errcode = '42501';
  end if;

  insert into public.recon_notify_prefs (user_id, shop_stage, approval_request, updated_at, updated_by)
  values (p_user, p_shop, p_approval, now(), actor)
  on conflict (user_id) do update
    set shop_stage = excluded.shop_stage,
        approval_request = excluded.approval_request,
        updated_at = now(),
        updated_by = actor;

  return jsonb_build_object(
    'user_id', p_user,
    'shop_stage', p_shop,
    'approval_request', p_approval
  );
end;
$function$;

CREATE OR REPLACE FUNCTION private.notify_pref_approval(p_user uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select coalesce(
    (select n.approval_request from public.recon_notify_prefs n where n.user_id = p_user),
    private.user_has_explicit_role(p_user, 'approver') or private.user_is_admin(p_user)
    or exists (select 1 from public.user_store_admins a join public.profiles sp on sp.id = a.user_id
                where a.user_id = p_user and sp.status = 'approved')
  );
$function$;

CREATE OR REPLACE FUNCTION private.recon_approver_emails(p_store integer DEFAULT NULL::integer)
 RETURNS text[]
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select coalesce(array_agg(distinct lower(p.email) order by lower(p.email)), '{}'::text[])
    from public.profiles p
   where p.status = 'approved'
     and coalesce(btrim(p.email), '') <> ''
     and (private.user_has_explicit_role(p.id, 'approver') or private.user_is_admin(p.id) or private.user_is_store_admin(p.id))
     and (p_store is null or private.user_is_admin(p.id)
          or exists (select 1 from public.user_stores us where us.user_id = p.id and us.store_id = p_store)
          or exists (select 1 from public.user_store_admins a where a.user_id = p.id and a.store_id = p_store))
     and private.notify_pref_approval(p.id);
$function$;

CREATE OR REPLACE FUNCTION private.recon_shop_emails(p_store integer DEFAULT NULL::integer)
 RETURNS text[]
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select coalesce(array_agg(distinct lower(p.email) order by lower(p.email)), '{}'::text[])
    from public.profiles p
   where p.status = 'approved'
     and coalesce(btrim(p.email), '') <> ''
     and (private.user_has_explicit_role(p.id, 'shop') or private.user_is_admin(p.id))
     and (p_store is null or private.user_is_admin(p.id)
          or exists (select 1 from public.user_stores us where us.user_id = p.id and us.store_id = p_store)
          or exists (select 1 from public.user_store_admins a where a.user_id = p.id and a.store_id = p_store))
     and private.notify_pref_shop(p.id);
$function$;


-- Profiles: a Store Admin can see every profile (to manage their stores' users) and update
-- the ones they manage. The trigger above keeps role changes out of their hands.
drop policy if exists profiles_select_own on public.profiles;
create policy profiles_select_own on public.profiles
  for select to authenticated
  using (id = (select auth.uid()) or (select private.is_admin()) or (select private.is_any_store_admin()));

drop policy if exists profiles_update_own on public.profiles;
create policy profiles_update_own on public.profiles
  for update to authenticated
  using (id = (select auth.uid()) or (select private.is_admin()) or (select private.store_admin_can_manage_user(id)))
  with check (id = (select auth.uid()) or (select private.is_admin()) or (select private.store_admin_can_manage_user(id)));

drop policy if exists user_roles_select_own_or_admin on public.user_roles;
create policy user_roles_select_own_or_admin on public.user_roles
  for select to authenticated
  using (user_id = (select auth.uid()) or (select private.is_admin()) or (select private.is_any_store_admin()));

drop policy if exists user_stores_select_own_or_admin on public.user_stores;
create policy user_stores_select_own_or_admin on public.user_stores
  for select to authenticated
  using (user_id = (select auth.uid()) or (select private.is_admin()) or (select private.is_any_store_admin()));

-- Saved items are shared by every store. A Store Admin who is not Shop cannot change them,
-- and only a global Admin can delete them (unchanged). Store Admins can read them.
drop policy if exists recon_saved_items_select on public.recon_saved_items;
create policy recon_saved_items_select on public.recon_saved_items
  for select to authenticated
  using ((select private.is_recon_staff()));

do $$
declare f text;
begin
  foreach f in array array[
    'private.store_admin_store_ids()', 'private.is_any_store_admin()', 'private.is_store_admin_at(integer)',
    'private.is_admin_at(integer)', 'private.has_role_at(text, integer)', 'private.vehicle_store(uuid)',
    'private.item_store(uuid)', 'private.user_is_store_admin(uuid)', 'private.store_admin_can_manage_user(uuid)',
    'private.admin_set_store_admins(uuid, integer[])', 'private.store_admin_set_status(uuid, text)'
  ] loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
  end loop;
  -- Helpers used inside RLS policies must be executable by signed-in users.
  foreach f in array array[
    'private.is_any_store_admin()', 'private.store_admin_can_manage_user(uuid)', 'private.store_admin_store_ids()'
  ] loop
    execute format('grant execute on function %s to authenticated, service_role', f);
  end loop;
  -- The public wrappers run as the caller, like the other admin wrappers.
  foreach f in array array['private.admin_set_store_admins(uuid, integer[])', 'private.store_admin_set_status(uuid, text)'] loop
    execute format('grant execute on function %s to authenticated, service_role', f);
  end loop;
  foreach f in array array['public.my_store_admin_stores()', 'public.admin_set_store_admins(uuid, integer[])', 'public.store_admin_set_status(uuid, text)'] loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated, service_role', f);
  end loop;
end $$;

-- The public wrappers run as the caller, so the private targets need execute too.
grant execute on function private.admin_set_store_admins(uuid, integer[]) to authenticated, service_role;
grant execute on function private.store_admin_set_status(uuid, text) to authenticated, service_role;
