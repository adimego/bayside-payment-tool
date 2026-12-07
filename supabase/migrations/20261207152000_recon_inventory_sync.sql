-- Automatic New Arrival intake and launch backfill from the daily vAuto inventory.
-- The database pulls the public data/inventory.json from GitHub Pages on a schedule,
-- so no GitHub secret and no service key is needed. The sync is idempotent:
--   * Used units not yet in recon_vehicles are inserted into New Arrival
--   * New-condition units are ignored
--   * Used units that left the feed are archived (history stays), and restored if they return
--   * a malformed or tiny feed changes nothing

create extension if not exists http with schema extensions;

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

  with r as (
    update public.recon_vehicles
       set archived_at = null
     where archived_at is not null and exit_outcome is null and stock = any (used_stocks)
    returning id
  ), ev as (
    insert into public.recon_stage_events (vehicle_id, event_type, note)
    select id, 'restore', 'Back in the vAuto inventory' from r
    returning 1
  )
  select count(*) into n_restored from ev;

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

create or replace function private.sync_recon_inventory(p_source text default 'vauto')
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  resp extensions.http_response;
begin
  select * into resp
    from extensions.http_get(
      'https://adimego.github.io/bayside-payment-tool/data/inventory.json?sync=' || extract(epoch from now())::bigint::text
    );
  if resp.status <> 200 then
    raise exception 'Inventory fetch failed with HTTP %.', resp.status;
  end if;
  return private.sync_recon_from_json(resp.content::jsonb, p_source);
end;
$$;

-- Server-side only: never callable by clients.
revoke all on function private.sync_recon_from_json(jsonb, text, integer) from public, anon, authenticated;
revoke all on function private.sync_recon_inventory(text) from public, anon, authenticated;

-- Hourly, 6:10 AM to 4:10 PM EST (11:10 to 21:10 UTC). Idempotent, so extra runs are harmless.
create extension if not exists pg_cron;
select cron.schedule('recon-sync-inventory', '10 11-21 * * *', 'select private.sync_recon_inventory()');
