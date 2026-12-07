-- Recon portal roles: a user can hold several of shop, approver, sales, admin.
-- Admin stays driven by profiles.role = 'admin' (existing logic, unchanged);
-- the user_roles 'admin' row mirrors it so the Admin page shows one list.
-- All writes go through admin_set_roles(); clients only read.

create table public.user_roles (
  user_id uuid not null references public.profiles (id) on delete cascade,
  role text not null check (role in ('shop', 'approver', 'sales', 'admin')),
  granted_by uuid references public.profiles (id) on delete set null,
  granted_at timestamptz not null default now(),
  primary key (user_id, role)
);

create index user_roles_granted_by_idx on public.user_roles (granted_by);

comment on table public.user_roles is
  'Recon portal roles. One row per role per user. Written only by admin_set_roles(); admin is mirrored from profiles.role.';

alter table public.user_roles enable row level security;
revoke all on table public.user_roles from public, anon, authenticated;
grant select on table public.user_roles to authenticated;

create policy user_roles_select_own_or_admin
  on public.user_roles
  for select
  to authenticated
  using (user_id = (select auth.uid()) or (select private.is_admin()));

-- Helpers (SECURITY DEFINER, empty search_path, same pattern as is_admin/is_approved)
create or replace function private.has_role(p_role text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select case
    when p_role = 'admin' then private.is_admin()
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

-- Anyone approved who holds at least one recon role (or is an admin) may read the board.
create or replace function private.is_recon_viewer()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select private.is_admin() or exists (
    select 1
    from public.user_roles r
    join public.profiles p on p.id = r.user_id
    where r.user_id = (select auth.uid())
      and p.status = 'approved'
  );
$$;

-- Shop, Approver, or Admin: may read internal costs and line items (Sales may not).
create or replace function private.is_recon_staff()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select private.is_admin() or private.has_role('shop') or private.has_role('approver');
$$;

create or replace function private.recon_actor_name()
returns text
language sql
stable
security definer
set search_path = ''
as $$
  select full_name from public.profiles where id = (select auth.uid());
$$;

revoke all on function private.has_role(text) from public, anon;
revoke all on function private.is_recon_viewer() from public, anon;
revoke all on function private.is_recon_staff() from public, anon;
revoke all on function private.recon_actor_name() from public, anon;
grant execute on function private.has_role(text) to authenticated;
grant execute on function private.is_recon_viewer() to authenticated;
grant execute on function private.is_recon_staff() to authenticated;
grant execute on function private.recon_actor_name() to authenticated;

-- Replace one user's roles. Admin only. Mirrors Admin into profiles.role so the
-- existing admin checks keep working, and refuses to remove your own Admin role.
create or replace function private.admin_set_roles(p_user uuid, p_roles text[])
returns text[]
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
  clean text[];
begin
  if uid is null or not private.is_admin() then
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
$$;

revoke all on function private.admin_set_roles(uuid, text[]) from public, anon;
grant execute on function private.admin_set_roles(uuid, text[]) to authenticated;

-- Thin API wrapper. SECURITY INVOKER, so it is not a definer function in the exposed schema.
create or replace function public.admin_set_roles(p_user uuid, p_roles text[])
returns text[]
language sql
security invoker
set search_path = ''
as $$
  select private.admin_set_roles(p_user, p_roles);
$$;

revoke all on function public.admin_set_roles(uuid, text[]) from public, anon;
grant execute on function public.admin_set_roles(uuid, text[]) to authenticated;

-- Seed: every existing approved admin keeps Admin in the new table.
insert into public.user_roles (user_id, role, granted_by)
select id, 'admin', id
from public.profiles
where role = 'admin' and status = 'approved'
on conflict (user_id, role) do nothing;
