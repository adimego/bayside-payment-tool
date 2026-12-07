-- Recon archive: keep vehicles, history, work, approvals, and saved quotes after
-- a unit leaves the inventory or is marked Wholesale. The inventory sync already
-- archives instead of deleting; this tightens that, auto-restores units that
-- return to the feed (including Wholesale), and adds read RPCs for the Archive
-- section plus quote matching by stock and/or VIN.

-- Quotes have no foreign key to recon vehicles, and nothing in the sync or
-- inventory jobs deletes them. Keep it that way, and block deleting a recon
-- vehicle so history, work, and approvals cannot be dropped either.

create or replace function private.recon_block_vehicle_delete()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  raise exception 'Recon vehicles cannot be deleted. Archive them so quotes, history, and work stay.'
    using errcode = '42501';
end;
$$;

drop trigger if exists recon_vehicles_no_delete on public.recon_vehicles;
create trigger recon_vehicles_no_delete
  before delete on public.recon_vehicles
  for each row
  execute function private.recon_block_vehicle_delete();

revoke all on function private.recon_block_vehicle_delete() from public, anon, authenticated;

create index if not exists quotes_stock_upper_idx
  on public.quotes (upper(btrim(stock)))
  where stock is not null and btrim(stock) <> '';

-- ---------------------------------------------------------------------------
-- Guard: allow a transaction-local restore flag (set only by private restore
-- and the inventory sync) to clear archive and Wholesale, keeping the stage.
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

-- ---------------------------------------------------------------------------
-- Quote matching and archive reads
-- ---------------------------------------------------------------------------

create or replace function private.quote_matches_vehicle(p_stock text, p_vin text, p_quote_stock text, p_quote_vehicle jsonb)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select
    (
      coalesce(btrim(p_quote_stock), '') <> ''
      and upper(btrim(p_quote_stock)) = upper(btrim(coalesce(p_stock, '')))
    )
    or (
      coalesce(btrim(p_vin), '') <> ''
      and coalesce(btrim(p_quote_vehicle ->> 'vin'), '') <> ''
      and upper(btrim(p_vin)) = upper(btrim(p_quote_vehicle ->> 'vin'))
    );
$$;

create or replace function private.recon_left_reason(p_exit text, p_archived_at timestamptz, p_stage text)
returns text
language sql
immutable
set search_path = ''
as $$
  select case
    when p_exit is not distinct from 'wholesale' then 'Wholesale'
    when p_archived_at is not null and p_stage = 'Frontline Ready' then 'Sold'
    when p_archived_at is not null then 'Left inventory'
    else null
  end;
$$;

create or replace function private.recon_archive_list()
returns table (
  id uuid,
  stock text,
  vin text,
  year integer,
  make text,
  model text,
  trim_level text,
  stage text,
  archived_at timestamptz,
  exit_outcome text,
  exited_at timestamptz,
  left_at timestamptz,
  left_reason text,
  approved_count integer,
  approved_total numeric,
  quote_count integer
)
language plpgsql
stable
security definer
set search_path = ''
as $$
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
            where private.quote_matches_vehicle(v.stock, v.vin, q.stock, q.vehicle)
         ), 0) as quote_count
    from public.recon_vehicles v
   where v.archived_at is not null or v.exit_outcome is not null
   order by coalesce(v.archived_at, v.exited_at) desc nulls last, v.stock;
end;
$$;

create or replace function private.recon_vehicle_quotes(p_vehicle uuid)
returns table (
  id uuid,
  created_at timestamptz,
  stock text,
  vehicle_title text,
  customer_name text,
  staff_name text,
  payment numeric,
  slug text,
  is_own boolean
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v public.recon_vehicles%rowtype;
  show_details boolean := private.is_recon_staff();
  uid uuid := (select auth.uid());
begin
  if not private.is_recon_viewer() then
    raise exception 'Not allowed.' using errcode = '42501';
  end if;
  select * into v from public.recon_vehicles where public.recon_vehicles.id = p_vehicle;
  if not found then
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
   where private.quote_matches_vehicle(v.stock, v.vin, q.stock, q.vehicle)
   order by q.created_at desc;
end;
$$;

create or replace function private.recon_restore_vehicle(p_vehicle uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
  v public.recon_vehicles%rowtype;
begin
  if uid is null or not private.is_admin() then
    raise exception 'Only an admin can restore a vehicle.' using errcode = '42501';
  end if;

  select * into v from public.recon_vehicles where id = p_vehicle for update;
  if not found then
    raise exception 'Vehicle not found.';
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
$$;

-- Inventory sync: still never deletes. Restore any archived or Wholesale unit
-- whose stock is back in the used feed, keeping history, work, and quotes.
create or replace function private.sync_recon_from_json(
  p_data jsonb,
  p_source text default 'vauto',
  p_min_vehicles integer default 20)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  arr jsonb := p_data -> 'vehicles';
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
    insert into public.recon_vehicles (stock, vin, year, make, model, trim_level, source)
    select stock, vin, year, make, model, trim_level, p_source from feed
    on conflict (stock) do nothing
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
   where archived_at is null and exit_outcome is null and source in ('vauto', 'backfill');

  -- Sanity guard: if the feed lost more than half of the active units, do not archive.
  if cardinality(used_stocks) * 2 < active_count then
    archive_skipped := true;
  else
    with a as (
      update public.recon_vehicles
         set archived_at = now()
       where archived_at is null and exit_outcome is null
         and source in ('vauto', 'backfill')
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
$$;

create or replace function public.recon_archive_list()
returns table (
  id uuid,
  stock text,
  vin text,
  year integer,
  make text,
  model text,
  trim_level text,
  stage text,
  archived_at timestamptz,
  exit_outcome text,
  exited_at timestamptz,
  left_at timestamptz,
  left_reason text,
  approved_count integer,
  approved_total numeric,
  quote_count integer
)
language sql
security invoker
set search_path = ''
as $$
  select * from private.recon_archive_list();
$$;

create or replace function public.recon_vehicle_quotes(p_vehicle uuid)
returns table (
  id uuid,
  created_at timestamptz,
  stock text,
  vehicle_title text,
  customer_name text,
  staff_name text,
  payment numeric,
  slug text,
  is_own boolean
)
language sql
security invoker
set search_path = ''
as $$
  select * from private.recon_vehicle_quotes(p_vehicle);
$$;

create or replace function public.recon_restore_vehicle(p_vehicle uuid)
returns jsonb
language sql
security invoker
set search_path = ''
as $$
  select private.recon_restore_vehicle(p_vehicle);
$$;

revoke all on function private.quote_matches_vehicle(text, text, text, jsonb) from public, anon, authenticated;
revoke all on function private.recon_left_reason(text, timestamptz, text) from public, anon, authenticated;
revoke all on function private.recon_archive_list() from public, anon;
revoke all on function private.recon_vehicle_quotes(uuid) from public, anon;
revoke all on function private.recon_restore_vehicle(uuid) from public, anon;
revoke all on function public.recon_archive_list() from public, anon;
revoke all on function public.recon_vehicle_quotes(uuid) from public, anon;
revoke all on function public.recon_restore_vehicle(uuid) from public, anon;
grant execute on function private.recon_archive_list() to authenticated;
grant execute on function private.recon_vehicle_quotes(uuid) to authenticated;
grant execute on function private.recon_restore_vehicle(uuid) to authenticated;
grant execute on function public.recon_archive_list() to authenticated;
grant execute on function public.recon_vehicle_quotes(uuid) to authenticated;
grant execute on function public.recon_restore_vehicle(uuid) to authenticated;

comment on function public.recon_archive_list() is
  'Vehicles that left recon: archived after leaving the inventory, Wholesale exits, and sold Frontline Ready units, with approved-work and quote counts. Quotes stay linked by stock and/or VIN.';
