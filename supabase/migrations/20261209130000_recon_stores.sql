-- Multi-store recon, phase 1: stores, store assignments, store_id on every recon table,
-- store-scoped row security and server functions. Every existing row belongs to
-- Bayside CDJR VA (store 1). The vAuto inventory file and the hourly recon sync keep
-- feeding store 1; per-store feeds come later.

create table public.stores (
  id integer generated always as identity primary key,
  code text not null unique check (code ~ '^[a-z0-9]+(-[a-z0-9]+)*$'),
  name text not null,
  short_name text not null,
  address text,
  phone text,
  website text,
  logo_path text,
  active boolean not null default true,
  created_at timestamptz not null default now()
);

-- Row 1 must be the current King George store: all existing data and the public
-- inventory belong to it.
insert into public.stores (code, name, short_name, address, phone, website) values
  ('cdjr-va', 'Bayside CDJR VA', 'CDJR VA', E'16045 James Madison Pkwy\nKing George, VA 22485', '(540) 775-2277', 'baysidecdjrva.com'),
  ('ford', 'Bayside Ford', 'Ford', null, null, null),
  ('kia', 'Bayside KIA', 'KIA', null, null, null),
  ('prince-frederick', 'Bayside Prince Frederick', 'Prince Frederick', null, null, null),
  ('cdjr-md', 'Bayside CDJR MD', 'CDJR MD', null, null, null);

create table public.user_stores (
  user_id uuid not null references public.profiles (id) on delete cascade,
  store_id integer not null references public.stores (id) on delete cascade,
  assigned_by uuid references public.profiles (id) on delete set null,
  assigned_at timestamptz not null default now(),
  primary key (user_id, store_id)
);
create index user_stores_store_idx on public.user_stores (store_id);
create index user_stores_assigned_by_idx on public.user_stores (assigned_by);

-- Backfill: every current user keeps access to the King George store.
insert into public.user_stores (user_id, store_id)
select p.id, 1 from public.profiles p
on conflict do nothing;

alter table public.stores enable row level security;
alter table public.user_stores enable row level security;
revoke all on table public.stores from public, anon, authenticated;
revoke all on table public.user_stores from public, anon, authenticated;
grant select on table public.stores to authenticated;
grant select on table public.user_stores to authenticated;

-- ---------------------------------------------------------------------------
-- Helpers. Admins see every store; everyone else sees the stores assigned to them.
create or replace function private.visible_store_ids()
returns setof integer
language sql
stable
security definer
set search_path = ''
as $$
  select s.id
    from public.stores s
   where exists (
     select 1 from public.profiles p
      where p.id = (select auth.uid()) and p.status = 'approved'
        and (p.role = 'admin'
             or exists (select 1 from public.user_stores us where us.user_id = p.id and us.store_id = s.id))
   );
$$;

create or replace function private.can_see_store(p_store integer)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from private.visible_store_ids() v(id) where v.id = p_store);
$$;

-- The store behind the public inventory, quotes, and the hourly sync (cdjr-va).
create or replace function private.public_store_id()
returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select id from public.stores where code = 'cdjr-va';
$$;

revoke all on function private.visible_store_ids() from public, anon;
revoke all on function private.can_see_store(integer) from public, anon;
revoke all on function private.public_store_id() from public, anon;
grant execute on function private.visible_store_ids() to authenticated;
grant execute on function private.can_see_store(integer) to authenticated;
grant execute on function private.public_store_id() to authenticated;

create policy stores_select on public.stores
  for select to authenticated using (id in (select private.visible_store_ids()));
create policy user_stores_select_own_or_admin on public.user_stores
  for select to authenticated using (user_id = (select auth.uid()) or (select private.is_admin()));

-- ---------------------------------------------------------------------------
-- store_id on every recon table. Existing rows are filled with store 1 by the
-- column default (a metadata change, so the append-only triggers are not touched).
alter table public.recon_vehicles add column store_id integer not null default 1 references public.stores (id);
alter table public.recon_stage_events add column store_id integer not null default 1 references public.stores (id);
alter table public.recon_work_requests add column store_id integer not null default 1 references public.stores (id);
alter table public.recon_work_items add column store_id integer not null default 1 references public.stores (id);
alter table public.recon_approvals add column store_id integer not null default 1 references public.stores (id);
alter table public.recon_item_notes add column store_id integer not null default 1 references public.stores (id);
-- Child rows take their store from the vehicle (trigger below). Only vehicles keep a
-- default, so the sync and the manual add still work for store 1 until stores are passed in.
alter table public.recon_stage_events alter column store_id drop default;
alter table public.recon_work_requests alter column store_id drop default;
alter table public.recon_work_items alter column store_id drop default;
alter table public.recon_approvals alter column store_id drop default;
alter table public.recon_item_notes alter column store_id drop default;

create index recon_stage_events_store_idx on public.recon_stage_events (store_id);
create index recon_work_requests_store_idx on public.recon_work_requests (store_id);
create index recon_work_items_store_idx on public.recon_work_items (store_id);
create index recon_approvals_store_idx on public.recon_approvals (store_id);
create index recon_item_notes_store_idx on public.recon_item_notes (store_id);

-- Stock numbers are unique per store, not across the group.
alter table public.recon_vehicles drop constraint recon_vehicles_stock_key;
alter table public.recon_vehicles add constraint recon_vehicles_store_stock_key unique (store_id, stock);

-- ---------------------------------------------------------------------------
-- Write guards. Server functions run as the owner and skip row security, so the store
-- check lives on the tables: a signed-in user can only write rows in their own stores.
-- Cron and the sync have no signed-in user (auth.uid() is null) and are not blocked.
create or replace function private.recon_store_guard_vehicle()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' and new.store_id is distinct from old.store_id then
    raise exception 'A vehicle cannot change stores.' using errcode = '23514';
  end if;
  if (select auth.uid()) is not null and not private.can_see_store(new.store_id) then
    raise exception 'You do not have access to this store.' using errcode = '42501';
  end if;
  return new;
end;
$$;

create or replace function private.recon_store_stamp()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  vid uuid := case when tg_op = 'DELETE' then old.vehicle_id else new.vehicle_id end;
  sid integer;
begin
  select v.store_id into sid from public.recon_vehicles v where v.id = vid;
  if sid is null then
    raise exception 'Vehicle not found.' using errcode = '23503';
  end if;
  if (select auth.uid()) is not null and not private.can_see_store(sid) then
    raise exception 'You do not have access to this store.' using errcode = '42501';
  end if;
  if tg_op = 'DELETE' then
    return old;
  end if;
  new.store_id := sid;
  return new;
end;
$$;

create trigger recon_vehicles_store_guard before insert or update on public.recon_vehicles
  for each row execute function private.recon_store_guard_vehicle();
create trigger recon_stage_events_store_stamp before insert on public.recon_stage_events
  for each row execute function private.recon_store_stamp();
create trigger recon_approvals_store_stamp before insert on public.recon_approvals
  for each row execute function private.recon_store_stamp();
create trigger recon_item_notes_store_stamp before insert on public.recon_item_notes
  for each row execute function private.recon_store_stamp();
create trigger recon_work_requests_store_stamp before insert or update or delete on public.recon_work_requests
  for each row execute function private.recon_store_stamp();
create trigger recon_work_items_store_stamp before insert or update or delete on public.recon_work_items
  for each row execute function private.recon_store_stamp();

revoke all on function private.recon_store_guard_vehicle() from public, anon, authenticated;
revoke all on function private.recon_store_stamp() from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- Row security: roles say what you can do, stores say where.
drop policy recon_vehicles_select on public.recon_vehicles;
create policy recon_vehicles_select on public.recon_vehicles
  for select to authenticated
  using ((select private.is_recon_viewer()) and store_id in (select private.visible_store_ids()));
drop policy recon_stage_events_select on public.recon_stage_events;
create policy recon_stage_events_select on public.recon_stage_events
  for select to authenticated
  using ((select private.is_recon_viewer()) and store_id in (select private.visible_store_ids()));
drop policy recon_work_requests_select on public.recon_work_requests;
create policy recon_work_requests_select on public.recon_work_requests
  for select to authenticated
  using ((select private.is_recon_staff()) and store_id in (select private.visible_store_ids()));
drop policy recon_work_items_select on public.recon_work_items;
create policy recon_work_items_select on public.recon_work_items
  for select to authenticated
  using ((select private.is_recon_staff()) and store_id in (select private.visible_store_ids()));
drop policy recon_approvals_select on public.recon_approvals;
create policy recon_approvals_select on public.recon_approvals
  for select to authenticated
  using ((select private.is_recon_staff()) and store_id in (select private.visible_store_ids()));

-- ---------------------------------------------------------------------------
-- Admin: assign stores to a user (one or more). Admins need no rows; they see all stores.
create or replace function private.admin_set_stores(p_user uuid, p_stores integer[])
returns integer[]
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
  clean integer[];
begin
  if uid is null or not private.is_admin() then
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
  delete from public.user_stores where user_id = p_user and store_id <> all (clean);
  insert into public.user_stores (user_id, store_id, assigned_by)
    select p_user, x, uid from unnest(clean) as x
    on conflict (user_id, store_id) do nothing;
  return clean;
end;
$$;

create or replace function public.admin_set_stores(p_user uuid, p_stores integer[])
returns integer[]
language sql
set search_path = ''
as $$ select private.admin_set_stores(p_user, p_stores); $$;

revoke all on function private.admin_set_stores(uuid, integer[]) from public, anon;
revoke all on function public.admin_set_stores(uuid, integer[]) from public, anon;
grant execute on function private.admin_set_stores(uuid, integer[]) to authenticated;
grant execute on function public.admin_set_stores(uuid, integer[]) to authenticated;

-- ---------------------------------------------------------------------------
-- Add a vehicle by hand to a store (defaults to store 1).
drop function public.recon_add_vehicle(text, text, integer, text, text, text);
drop function private.recon_add_vehicle(text, text, integer, text, text, text);

create or replace function private.recon_add_vehicle(
  p_stock text, p_vin text default null, p_year integer default null, p_make text default null,
  p_model text default null, p_trim text default null, p_store integer default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
  s text := upper(btrim(coalesce(p_stock, '')));
  sid integer := coalesce(p_store, private.public_store_id());
  new_id uuid;
begin
  if uid is null or not private.has_role('shop') then
    raise exception 'Only Shop users can add a vehicle.' using errcode = '42501';
  end if;
  if not private.can_see_store(sid) then
    raise exception 'You do not have access to this store.' using errcode = '42501';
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
$$;

create or replace function public.recon_add_vehicle(
  p_stock text, p_vin text default null, p_year integer default null, p_make text default null,
  p_model text default null, p_trim text default null, p_store integer default null)
returns jsonb
language sql
set search_path = ''
as $$ select private.recon_add_vehicle(p_stock, p_vin, p_year, p_make, p_model, p_trim, p_store); $$;

revoke all on function private.recon_add_vehicle(text, text, integer, text, text, text, integer) from public, anon;
revoke all on function public.recon_add_vehicle(text, text, integer, text, text, text, integer) from public, anon;
grant execute on function private.recon_add_vehicle(text, text, integer, text, text, text, integer) to authenticated;
grant execute on function public.recon_add_vehicle(text, text, integer, text, text, text, integer) to authenticated;

CREATE OR REPLACE FUNCTION private.recon_list_item_notes(p_vehicle uuid)
 RETURNS TABLE(id bigint, item_id uuid, body text, mentions_cost boolean, author_name text, created_at timestamp with time zone)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
     and n.store_id in (select private.visible_store_ids())
   order by n.created_at, n.id;
end;
$function$;

CREATE OR REPLACE FUNCTION private.recon_vehicle_work(p_vehicle uuid)
 RETURNS TABLE(id uuid, description text, kind text, status text, completed_at timestamp with time zone)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select i.id, i.description, i.kind, i.status, i.completed_at
    from public.recon_work_items i
   where i.vehicle_id = p_vehicle
     and i.status in ('approved', 'completed')
     and private.is_recon_viewer()
     and i.store_id in (select private.visible_store_ids())
   order by i.created_at, i.id;
$function$;

CREATE OR REPLACE FUNCTION private.recon_vehicle_quotes(p_vehicle uuid)
 RETURNS TABLE(id uuid, created_at timestamp with time zone, stock text, vehicle_title text, customer_name text, staff_name text, payment numeric, slug text, is_own boolean)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v public.recon_vehicles%rowtype;
  show_details boolean := private.is_recon_staff();
  uid uuid := (select auth.uid());
begin
  if not private.is_recon_viewer() then
    raise exception 'Not allowed.' using errcode = '42501';
  end if;
  select * into v from public.recon_vehicles where public.recon_vehicles.id = p_vehicle;
  if not found or not private.can_see_store(v.store_id) then
    raise exception 'Vehicle not found.';
  end if;

  return query
  select q.id,
         q.created_at,
         q.stock,
         nullif(btrim(coalesce(q.vehicle ->> 'name', concat_ws(' ', q.vehicle ->> 'year', q.vehicle ->> 'make', q.vehicle ->> 'model'))), '') as vehicle_title,
         case
           when show_details or q.staff_id = uid then q.customer_name
           else null
         end as customer_name,
         case
           when show_details or q.staff_id = uid then p.full_name
           else null
         end as staff_name,
         case
           when show_details or q.staff_id = uid then nullif(q.results ->> 'payment', '')::numeric
           else null
         end as payment,
         case
           when q.staff_id = uid or private.is_admin() then q.slug
           else null
         end as slug,
         (q.staff_id = uid) as is_own
    from public.quotes q
    left join public.profiles p on p.id = q.staff_id
   where v.store_id = private.public_store_id()
     and private.quote_matches_vehicle(v.stock, v.vin, q.stock, q.vehicle)
   order by q.created_at desc;
end;
$function$;

drop function public.recon_archive_list();
drop function private.recon_archive_list();

CREATE OR REPLACE FUNCTION private.recon_archive_list()
 RETURNS TABLE(id uuid, stock text, vin text, year integer, make text, model text, trim_level text, stage text, archived_at timestamp with time zone, exit_outcome text, exited_at timestamp with time zone, left_at timestamp with time zone, left_reason text, approved_count integer, approved_total numeric, quote_count integer, store_id integer)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  show_costs boolean := private.is_recon_staff();
begin
  if not private.is_recon_viewer() then
    raise exception 'Not allowed.' using errcode = '42501';
  end if;

  return query
  select v.id,
         v.stock,
         v.vin,
         v.year,
         v.make,
         v.model,
         v.trim_level,
         v.stage,
         v.archived_at,
         v.exit_outcome,
         v.exited_at,
         coalesce(v.archived_at, v.exited_at) as left_at,
         private.recon_left_reason(v.exit_outcome, v.archived_at, v.stage) as left_reason,
         coalesce((
           select count(*)::integer
             from public.recon_work_items i
            where i.vehicle_id = v.id and i.status in ('approved', 'completed')
         ), 0) as approved_count,
         case when show_costs then (
           select coalesce(sum(i.parts_cost + i.labor_cost), 0)
             from public.recon_work_items i
            where i.vehicle_id = v.id and i.status in ('approved', 'completed')
         ) else null end as approved_total,
         coalesce((
           select count(*)::integer
             from public.quotes q
            where v.store_id = private.public_store_id()
              and private.quote_matches_vehicle(v.stock, v.vin, q.stock, q.vehicle)
         ), 0) as quote_count,
         v.store_id
    from public.recon_vehicles v
   where (v.archived_at is not null or v.exit_outcome is not null)
     and v.store_id in (select private.visible_store_ids())
   order by coalesce(v.archived_at, v.exited_at) desc nulls last, v.stock;
end;
$function$;

create or replace function public.recon_archive_list()
returns table (
  id uuid, stock text, vin text, year integer, make text, model text, trim_level text, stage text,
  archived_at timestamptz, exit_outcome text, exited_at timestamptz, left_at timestamptz, left_reason text,
  approved_count integer, approved_total numeric, quote_count integer, store_id integer)
language sql
set search_path = ''
as $$ select * from private.recon_archive_list(); $$;
revoke all on function private.recon_archive_list() from public, anon;
revoke all on function public.recon_archive_list() from public, anon;
grant execute on function private.recon_archive_list() to authenticated;
grant execute on function public.recon_archive_list() to authenticated;

drop function public.recon_metrics(integer);
drop function private.recon_metrics(integer);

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
  if not private.has_role('approver') then
    raise exception 'Only Approvers can view shop time.' using errcode = '42501';
  end if;

  with
  vids as (
    select v.id from public.recon_vehicles v
     where v.store_id in (select private.visible_store_ids())
       and (p_store is null or v.store_id = p_store)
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

create or replace function public.recon_metrics(p_days integer default 30, p_store integer default null)
returns jsonb
language sql
stable
set search_path = ''
as $$ select private.recon_metrics(p_days, p_store); $$;
revoke all on function private.recon_metrics(integer, integer) from public, anon;
revoke all on function public.recon_metrics(integer, integer) from public, anon;
grant execute on function private.recon_metrics(integer, integer) to authenticated;
grant execute on function public.recon_metrics(integer, integer) to authenticated;

drop function private.recon_approver_emails();
drop function private.recon_shop_emails();
drop function private.recon_stage_texts(text);

create or replace function private.recon_approver_emails(p_store integer default null)
returns text[]
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(array_agg(distinct lower(p.email) order by lower(p.email)), '{}'::text[])
    from public.profiles p
   where p.status = 'approved'
     and coalesce(btrim(p.email), '') <> ''
     and (private.user_has_explicit_role(p.id, 'approver') or private.user_is_admin(p.id))
     and (p_store is null or private.user_is_admin(p.id)
          or exists (select 1 from public.user_stores us where us.user_id = p.id and us.store_id = p_store))
     and private.notify_pref_approval(p.id);
$$;

create or replace function private.recon_shop_emails(p_store integer default null)
returns text[]
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(array_agg(distinct lower(p.email) order by lower(p.email)), '{}'::text[])
    from public.profiles p
   where p.status = 'approved'
     and coalesce(btrim(p.email), '') <> ''
     and (private.user_has_explicit_role(p.id, 'shop') or private.user_is_admin(p.id))
     and (p_store is null or private.user_is_admin(p.id)
          or exists (select 1 from public.user_stores us where us.user_id = p.id and us.store_id = p_store))
     and private.notify_pref_shop(p.id);
$$;

CREATE OR REPLACE FUNCTION private.recon_stage_texts(p_stage text, p_store integer DEFAULT NULL::integer)
 RETURNS text[]
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select coalesce(array_agg(distinct (n.mobile_phone || '@' || c.gateway_domain) order by (n.mobile_phone || '@' || c.gateway_domain)), '{}'::text[])
    from public.profiles p
    join public.recon_notify_prefs n on n.user_id = p.id
    join private.sms_carriers c on c.id = n.sms_carrier
   where p.status = 'approved'
     and n.text_alerts
     and n.mobile_phone ~ '^[0-9]{10}$'
     and c.enabled
     and c.gateway_domain is not null
     and (p_store is null or private.user_is_admin(p.id)
          or exists (select 1 from public.user_stores us where us.user_id = p.id and us.store_id = p_store))
     and case
       when p_stage = 'Pending Approval' then
         (private.user_has_explicit_role(p.id, 'approver') or private.user_is_admin(p.id))
         and private.notify_pref_approval(p.id)
       when p_stage in ('CDJR Shop', 'CDJR Shop Approved') then
         (private.user_has_explicit_role(p.id, 'shop') or private.user_is_admin(p.id))
         and private.notify_pref_shop(p.id)
       else false
     end;
$function$;

revoke all on function private.recon_approver_emails(integer) from public, anon, authenticated;
revoke all on function private.recon_shop_emails(integer) from public, anon, authenticated;
revoke all on function private.recon_stage_texts(text, integer) from public, anon, authenticated;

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

drop function private.sync_recon_from_json(jsonb, text, integer);

CREATE OR REPLACE FUNCTION private.sync_recon_from_json(p_data jsonb, p_source text DEFAULT 'vauto'::text, p_min_vehicles integer DEFAULT 20, p_store integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  arr jsonb := p_data -> 'vehicles';
  sid integer := coalesce(p_store, private.public_store_id());
  used_stocks text[];
  active_count integer;
  n_added integer := 0;
  n_restored integer := 0;
  n_archived integer := 0;
  archive_skipped boolean := false;
begin
  if p_source not in ('vauto', 'backfill') then
    raise exception 'Unknown sync source.';
  end if;
  if arr is null or jsonb_typeof(arr) <> 'array' or jsonb_array_length(arr) < p_min_vehicles then
    raise exception 'Inventory feed looks empty or malformed; nothing changed.';
  end if;

  select coalesce(array_agg(distinct upper(btrim(x ->> 'stock'))), '{}')
    into used_stocks
    from jsonb_array_elements(arr) as x
   where x ->> 'condition' = 'Used' and btrim(coalesce(x ->> 'stock', '')) <> '';
  if cardinality(used_stocks) = 0 then
    raise exception 'Inventory feed has no used vehicles; nothing changed.';
  end if;

  with feed as (
    select distinct on (upper(btrim(x ->> 'stock')))
           upper(btrim(x ->> 'stock')) as stock,
           nullif(btrim(x ->> 'vin'), '') as vin,
           nullif(x ->> 'year', '')::integer as year,
           nullif(btrim(x ->> 'make'), '') as make,
           nullif(btrim(x ->> 'model'), '') as model,
           nullif(btrim(x ->> 'trim'), '') as trim_level
      from jsonb_array_elements(arr) as x
     where x ->> 'condition' = 'Used' and btrim(coalesce(x ->> 'stock', '')) <> ''
  ), ins as (
    insert into public.recon_vehicles (store_id, stock, vin, year, make, model, trim_level, source)
    select sid, stock, vin, year, make, model, trim_level, p_source from feed
    on conflict (store_id, stock) do nothing
    returning id
  ), ev as (
    insert into public.recon_stage_events (vehicle_id, event_type, from_stage, to_stage, note)
    select id, 'arrival', null, 'New Arrival', 'Added from the vAuto inventory' from ins
    returning 1
  )
  select count(*) into n_added from ev;

  perform set_config('recon.restore', 'on', true);
  with r as (
    update public.recon_vehicles
       set archived_at = null,
           exit_outcome = null,
           exited_at = null,
           exited_by = null
     where (archived_at is not null or exit_outcome is not null)
       and store_id = sid
       and stock = any (used_stocks)
    returning id, stage
  ), ev as (
    insert into public.recon_stage_events (vehicle_id, event_type, from_stage, to_stage, note)
    select id, 'restore', stage, stage, 'Back in the vAuto inventory' from r
    returning 1
  )
  select count(*) into n_restored from ev;
  perform set_config('recon.restore', 'off', true);

  select count(*) into active_count
    from public.recon_vehicles
   where archived_at is null and exit_outcome is null and source in ('vauto', 'backfill')
     and store_id = sid;

  -- Sanity guard: if the feed lost more than half of the active units, do not archive.
  if cardinality(used_stocks) * 2 < active_count then
    archive_skipped := true;
  else
    with a as (
      update public.recon_vehicles
         set archived_at = now()
       where archived_at is null and exit_outcome is null
         and source in ('vauto', 'backfill')
         and store_id = sid
         and stock <> all (used_stocks)
      returning id
    ), ev as (
      insert into public.recon_stage_events (vehicle_id, event_type, note)
      select id, 'archive', 'Left the vAuto inventory' from a
      returning 1
    )
    select count(*) into n_archived from ev;
  end if;

  return jsonb_build_object(
    'used_in_feed', cardinality(used_stocks),
    'added', n_added,
    'restored', n_restored,
    'archived', n_archived,
    'archive_skipped', archive_skipped
  );
end;
$function$;

revoke all on function private.sync_recon_from_json(jsonb, text, integer, integer) from public, anon, authenticated;
