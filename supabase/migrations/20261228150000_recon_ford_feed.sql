-- Bayside Ford recon syncs from its own vAuto feed, data/inventory-ford.json,
-- on the same hourly schedule as CDJR VA. CDJR VA keeps reading data/inventory.json.
-- Each store feed is listed in private.recon_store_feeds, so KIA, Prince Frederick,
-- and CDJR MD can be added later by inserting a row.

create table if not exists private.recon_store_feeds (
  store_id integer primary key references public.stores(id),
  json_path text not null,
  enabled boolean not null default true
);

revoke all on table private.recon_store_feeds from public, anon, authenticated;

insert into private.recon_store_feeds (store_id, json_path)
select s.id, f.json_path
  from (values ('cdjr-va', 'data/inventory.json'), ('ford', 'data/inventory-ford.json')) as f(code, json_path)
  join public.stores s on s.code = f.code
on conflict (store_id) do update set json_path = excluded.json_path;

-- Syncs every enabled store feed. One store's fetch or parse failure is logged
-- and does not stop the other stores. The per-store sync itself is unchanged,
-- so Wholesale stays sticky and archived units return only within their store.
create or replace function private.sync_recon_inventory(p_source text default 'vauto'::text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  feed record;
  resp extensions.http_response;
  results jsonb := '{}'::jsonb;
begin
  for feed in
    select f.store_id, s.code, f.json_path
      from private.recon_store_feeds f
      join public.stores s on s.id = f.store_id
     where f.enabled and s.active
     order by f.store_id
  loop
    begin
      select * into resp
        from extensions.http_get(
          'https://adimego.github.io/bayside-payment-tool/' || feed.json_path
            || '?sync=' || extract(epoch from now())::bigint::text
        );
      if resp.status <> 200 then
        raise exception 'Inventory fetch failed with HTTP %.', resp.status;
      end if;
      results := results || jsonb_build_object(
        feed.code,
        private.sync_recon_from_json(resp.content::jsonb, p_source, 20, feed.store_id)
      );
    exception
      when others then
        raise warning 'sync_recon_inventory: % (%): %', feed.code, feed.json_path, sqlerrm;
        results := results || jsonb_build_object(feed.code, jsonb_build_object('error', sqlerrm));
    end;
  end loop;
  return results;
end;
$function$;

revoke all on function private.sync_recon_inventory(text) from public, anon, authenticated;
