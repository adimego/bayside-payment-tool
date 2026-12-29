-- Additional tasks: a separate checklist assigned by Approvers and Admins.
-- Additive only. No cost, approval step, notifications, or effect on metrics or stages.
-- Tasks stay attached to the same vehicle through archive and restore.
set local lock_timeout = '5s';

create table public.recon_vehicle_tasks (
  id uuid primary key default gen_random_uuid(),
  vehicle_id uuid not null references public.recon_vehicles(id) on delete restrict,
  store_id integer not null references public.stores(id),
  description text not null check (
    char_length(description) between 1 and 200
    and description = btrim(description)
    and description !~ '[[:cntrl:]]'
  ),
  created_by uuid not null,
  created_by_name text,
  created_at timestamptz not null default now(),
  updated_by uuid,
  updated_by_name text,
  updated_at timestamptz,
  completed_by uuid,
  completed_by_name text,
  completed_at timestamptz,
  removed_by uuid,
  removed_at timestamptz,
  check ((completed_by is null) = (completed_at is null))
);
create index recon_vehicle_tasks_vehicle_idx on public.recon_vehicle_tasks (vehicle_id, created_at);
create index recon_vehicle_tasks_store_idx on public.recon_vehicle_tasks (store_id);

create table public.recon_vehicle_task_events (
  id bigint generated always as identity primary key,
  task_id uuid not null references public.recon_vehicle_tasks(id) on delete restrict,
  vehicle_id uuid not null references public.recon_vehicles(id) on delete restrict,
  store_id integer not null references public.stores(id),
  action text not null check (action in ('added','edited','removed','completed','reopened')),
  description text not null,
  previous_description text,
  actor_id uuid not null,
  actor_name text,
  created_at timestamptz not null default clock_timestamp()
);
create index recon_vehicle_task_events_task_idx on public.recon_vehicle_task_events (task_id);
create index recon_vehicle_task_events_vehicle_idx on public.recon_vehicle_task_events (vehicle_id, id);
create index recon_vehicle_task_events_store_idx on public.recon_vehicle_task_events (store_id);

alter table public.recon_vehicle_tasks enable row level security;
alter table public.recon_vehicle_task_events enable row level security;

-- All reads and writes go through functions. Like line notes, costs are masked for Sales there.
revoke all on public.recon_vehicle_tasks, public.recon_vehicle_task_events from public, anon, authenticated;
grant all on public.recon_vehicle_tasks, public.recon_vehicle_task_events to service_role;
revoke all on sequence public.recon_vehicle_task_events_id_seq from public, anon, authenticated;

create policy recon_vehicle_tasks_no_direct on public.recon_vehicle_tasks
  for all to authenticated using (false) with check (false);
create policy recon_vehicle_task_events_no_direct on public.recon_vehicle_task_events
  for all to authenticated using (false) with check (false);

create function private.recon_change_vehicle_task(
  p_vehicle uuid, p_action text, p_task uuid default null, p_description text default null
) returns jsonb
language plpgsql security definer set search_path to ''
as $function$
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
    private.is_admin() or private.has_role('approver') or private.has_role('manager'), false);
  can_complete := can_manage or coalesce(private.has_role('shop'), false);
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

create function private.recon_list_vehicle_tasks(p_vehicle uuid)
returns jsonb
language plpgsql stable security definer set search_path to ''
as $function$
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
  hide := not coalesce(private.is_recon_staff() or private.has_role('manager'), false);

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

create function private.recon_open_task_counts()
returns table (vehicle_id uuid, open_count integer)
language plpgsql stable security definer set search_path to ''
as $function$
begin
  if (select auth.uid()) is null or not coalesce(private.is_recon_viewer(), false) then
    raise exception 'Not allowed.' using errcode = '42501';
  end if;
  return query
    select t.vehicle_id, count(*)::integer
    from public.recon_vehicle_tasks t
    join public.recon_vehicles v on v.id = t.vehicle_id and v.store_id = t.store_id
    where t.completed_at is null and t.removed_at is null
      and v.archived_at is null and v.exit_outcome is null
      and v.store_id in (select private.visible_store_ids())
    group by t.vehicle_id;
end;
$function$;

create function public.recon_change_vehicle_task(
  p_vehicle uuid, p_action text, p_task uuid default null, p_description text default null
) returns jsonb language sql set search_path to ''
as $function$ select private.recon_change_vehicle_task(p_vehicle, p_action, p_task, p_description); $function$;

create function public.recon_list_vehicle_tasks(p_vehicle uuid)
returns jsonb language sql stable set search_path to ''
as $function$ select private.recon_list_vehicle_tasks(p_vehicle); $function$;

create function public.recon_open_task_counts()
returns table (vehicle_id uuid, open_count integer)
language sql stable set search_path to ''
as $function$ select * from private.recon_open_task_counts(); $function$;

do $permissions$
declare f text; s text;
begin
  foreach f in array array[
    'recon_change_vehicle_task(uuid,text,uuid,text)',
    'recon_list_vehicle_tasks(uuid)',
    'recon_open_task_counts()'
  ] loop
    foreach s in array array['private','public'] loop
      execute format('revoke all on function %I.%s from public, anon, authenticated', s, f);
      execute format('grant execute on function %I.%s to authenticated, service_role', s, f);
    end loop;
  end loop;
end
$permissions$;

notify pgrst, 'reload schema';
