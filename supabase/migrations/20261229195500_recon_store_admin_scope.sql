-- Tighten Store Admin user management and visibility.
-- A Store Admin manages only users who have at least one store, all within the caller's
-- Store Admin stores. A new pending signup with no store can only be approved together
-- with an assignment to one or more of the caller's stores.
-- Additive: no existing rows are changed by this migration.

CREATE OR REPLACE FUNCTION private.store_admin_can_manage_user(p_user uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select coalesce(private.is_any_store_admin(), false)
     and p_user is distinct from (select auth.uid())
     and exists (select 1 from public.profiles t where t.id = p_user and t.role <> 'admin')
     and not exists (select 1 from public.user_store_admins a where a.user_id = p_user)
     and exists (select 1 from public.user_stores us where us.user_id = p_user)
     and not exists (
       select 1 from public.user_stores us
        where us.user_id = p_user
          and us.store_id not in (select private.store_admin_store_ids()));
$function$;

-- A genuinely new signup: still pending, never approved, no roles, no stores.
create or replace function private.store_admin_is_new_signup(p_user uuid)
returns boolean
language sql stable security definer set search_path = ''
as $$
  select coalesce(private.is_any_store_admin(), false)
     and p_user is distinct from (select auth.uid())
     and exists (
       select 1 from public.profiles t
        where t.id = p_user and t.status = 'pending' and t.role = 'staff'
          and t.approved_at is null and t.approved_by is null)
     and not exists (select 1 from public.user_stores us where us.user_id = p_user)
     and not exists (select 1 from public.user_store_admins a where a.user_id = p_user)
     and not exists (select 1 from public.user_roles r where r.user_id = p_user);
$$;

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
    if cardinality(clean) = 0 then
      raise exception 'A user must keep at least one store. An Admin for every store can remove the last store.' using errcode = '42501';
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

create or replace function private.store_admin_approve_signup(p_user uuid, p_stores integer[])
returns text
language plpgsql security definer set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
  clean integer[];
begin
  if uid is null or not coalesce(private.is_any_store_admin(), false) then
    raise exception 'Only a Store Admin can do this here.' using errcode = '42501';
  end if;
  select coalesce(array_agg(distinct x order by x), '{}') into clean
    from unnest(coalesce(p_stores, '{}')) as x;
  if cardinality(clean) = 0 then
    raise exception 'Choose at least one of your stores to approve this request.' using errcode = '22023';
  end if;
  if array_position(clean, null) is not null
     or exists (select 1 from unnest(clean) as x where x not in (select private.store_admin_store_ids())) then
    raise exception 'You can only assign your own stores.' using errcode = '42501';
  end if;

  perform 1 from public.profiles where id = p_user for update;
  if not coalesce(private.store_admin_is_new_signup(p_user), false) then
    raise exception 'This is not a new pending request without a store.' using errcode = '42501';
  end if;

  insert into public.user_stores (user_id, store_id, assigned_by)
    select p_user, x, uid from unnest(clean) as x;

  update public.profiles
     set status = 'approved', approved_at = now(), approved_by = uid
   where id = p_user;
  return 'approved';
end;
$$;

create or replace function public.store_admin_approve_signup(p_user uuid, p_stores integer[])
returns text
language sql
set search_path = ''
as $$ select private.store_admin_approve_signup(p_user, p_stores); $$;

CREATE OR REPLACE FUNCTION private.protect_profile_privileges()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if not private.is_admin() then
    -- Store Admins change only the status of someone they manage, not their identity.
    if (select auth.uid()) is not null and old.id is distinct from (select auth.uid()) then
      new.id := old.id;
      new.full_name := old.full_name;
      new.email := old.email;
      new.phone := old.phone;
      new.created_at := old.created_at;
    end if;
    new.role := old.role;
    -- A Store Admin may change the status of a user they manage, never their own.
    if not (old.id is distinct from (select auth.uid()) and coalesce(private.store_admin_can_manage_user(old.id), false)) then
      new.status := old.status;
      new.approved_at := old.approved_at;
      new.approved_by := old.approved_by;
    end if;
  end if;
  return new;
end;
$function$;

-- Reading other users: own record, users within the caller's Store Admin stores, and
-- (profiles only) new pending signups that the Store Admin may approve.
alter policy profiles_select_own on public.profiles
  using (
    id = (select auth.uid())
    or (select private.is_admin())
    or ((select private.is_any_store_admin()) and (
         private.store_admin_can_manage_user(id) or private.store_admin_is_new_signup(id)))
  );

alter policy user_roles_select_own_or_admin on public.user_roles
  using (
    user_id = (select auth.uid())
    or (select private.is_admin())
    or ((select private.is_any_store_admin()) and private.store_admin_can_manage_user(user_id))
  );

alter policy user_stores_select_own_or_admin on public.user_stores
  using (
    user_id = (select auth.uid())
    or (select private.is_admin())
    or ((select private.is_any_store_admin()) and private.store_admin_can_manage_user(user_id))
  );

alter policy user_store_admins_select on public.user_store_admins
  using (user_id = (select auth.uid()) or (select private.is_admin()));

-- Costs, line items, and task details: Store Admin rights apply only at the stores
-- where the person is Store Admin. Other stores keep the person's normal roles.
create or replace function private.is_recon_staff_at(p_store integer)
returns boolean
language sql stable security definer set search_path = ''
as $$
  select coalesce(private.is_admin(), false)
      or coalesce(private.has_role('shop'), false)
      or coalesce(private.has_role('approver'), false)
      or coalesce(private.is_store_admin_at(p_store), false);
$$;

alter policy recon_work_requests_select on public.recon_work_requests
  using ((select private.is_recon_staff()) and store_id in (select private.visible_store_ids()) and private.is_recon_staff_at(store_id));
alter policy recon_work_items_select on public.recon_work_items
  using ((select private.is_recon_staff()) and store_id in (select private.visible_store_ids()) and private.is_recon_staff_at(store_id));
alter policy recon_approvals_select on public.recon_approvals
  using ((select private.is_recon_staff()) and store_id in (select private.visible_store_ids()) and private.is_recon_staff_at(store_id));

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
         case when show_costs and private.is_recon_staff_at(v.store_id) then (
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
         case when sales_view or not private.is_recon_staff_at(n.store_id) then private.mask_costs(n.body) else n.body end,
         false,
         n.author_name, n.created_at
    from public.recon_item_notes n
   where n.vehicle_id = p_vehicle
     and n.store_id in (select private.visible_store_ids())
   order by n.created_at, n.id;
end;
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

  show_details := show_details and private.is_recon_staff_at(v.store_id);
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

CREATE OR REPLACE FUNCTION private.recon_list_vehicle_tasks(p_vehicle uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v public.recon_vehicles%rowtype;
  hide boolean;
  result jsonb;
begin
  if (select auth.uid()) is null or not coalesce(private.is_recon_viewer(), false) then
    raise exception 'Not allowed.' using errcode = '42501';
  end if;
  select * into v from public.recon_vehicles where id = p_vehicle;
  if not found or not coalesce(private.can_see_store(v.store_id), false) then
    raise exception 'Vehicle not found or you do not have access to it.' using errcode = '42501';
  end if;
  hide := not coalesce(private.is_recon_staff_at(v.store_id) or private.has_role('manager'), false);

  select jsonb_build_object(
    'tasks', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', t.id,
        'vehicle_id', t.vehicle_id,
        'description', case when hide then private.mask_costs(t.description) else t.description end,
        'created_by_name', t.created_by_name,
        'created_at', t.created_at,
        'updated_by_name', t.updated_by_name,
        'updated_at', t.updated_at,
        'completed_by_name', t.completed_by_name,
        'completed_at', t.completed_at
      ) order by (t.completed_at is not null), t.created_at, t.id)
      from public.recon_vehicle_tasks t
      where t.vehicle_id = v.id and t.store_id = v.store_id and t.removed_at is null
    ), '[]'::jsonb),
    'events', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', e.id,
        'action', e.action,
        'description', case when hide then private.mask_costs(e.description) else e.description end,
        'previous_description', case
          when e.previous_description is null then null
          when hide then private.mask_costs(e.previous_description)
          else e.previous_description end,
        'actor_name', e.actor_name,
        'created_at', e.created_at
      ) order by e.id desc)
      from (
        select * from public.recon_vehicle_task_events
        where vehicle_id = v.id and store_id = v.store_id
        order by id desc limit 100
      ) e
    ), '[]'::jsonb)
  ) into result;
  return result;
end;
$function$;

revoke all on function private.store_admin_is_new_signup(uuid) from public, anon, authenticated;
revoke all on function private.is_recon_staff_at(integer) from public, anon, authenticated;
revoke all on function private.store_admin_approve_signup(uuid, integer[]) from public, anon, authenticated;
revoke all on function public.store_admin_approve_signup(uuid, integer[]) from public, anon, authenticated;
grant execute on function private.store_admin_is_new_signup(uuid) to authenticated, service_role;
grant execute on function private.is_recon_staff_at(integer) to authenticated, service_role;
grant execute on function private.store_admin_approve_signup(uuid, integer[]) to authenticated, service_role;
grant execute on function public.store_admin_approve_signup(uuid, integer[]) to authenticated, service_role;
