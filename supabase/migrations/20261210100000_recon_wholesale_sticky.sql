-- Wholesale stays Wholesale through the vAuto sync.
-- Bug: the sync's restore step cleared exit_outcome for any vehicle back in the feed,
-- so FFD11475 (moved to Wholesale Dec 9, 5:47 PM ET) was put back on the board by the
-- Dec 10, 6:10 AM ET sync. Now only archived (left-inventory / sold) units are restored
-- automatically. Also adds an explicit "return from Wholesale" action for Approvers and
-- Admins, with a required reason, stamped server-side.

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
     -- Wholesale is sticky: the sync never takes a Wholesale vehicle back out.
     -- Only a person (return from Wholesale, or an Admin move) can do that.
     where archived_at is not null
       and exit_outcome is null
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

-- ---------------------------------------------------------------------------
-- Put a Wholesale vehicle back into the recon process, in its last stage.
-- Approvers and Admins only. A short reason is required and recorded in the history.
create or replace function private.recon_return_from_wholesale(p_vehicle uuid, p_reason text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
  v public.recon_vehicles%rowtype;
  reason text := nullif(btrim(coalesce(p_reason, '')), '');
begin
  if uid is null or not private.has_role('approver') then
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
$$;

create or replace function public.recon_return_from_wholesale(p_vehicle uuid, p_reason text)
returns jsonb
language sql
set search_path = ''
as $$ select private.recon_return_from_wholesale(p_vehicle, p_reason); $$;

revoke all on function private.recon_return_from_wholesale(uuid, text) from public, anon;
revoke all on function public.recon_return_from_wholesale(uuid, text) from public, anon;
grant execute on function private.recon_return_from_wholesale(uuid, text) to authenticated;
grant execute on function public.recon_return_from_wholesale(uuid, text) to authenticated;
