-- Bayside Prince Frederick recon syncs from its own vAuto feed,
-- data/inventory-prince-frederick.json, on the same hourly schedule as CDJR VA and Ford.
-- Only Used (pre-owned) vehicles are added, by private.sync_recon_from_json.

insert into private.recon_store_feeds (store_id, json_path)
select s.id, 'data/inventory-prince-frederick.json'
  from public.stores s
 where s.code = 'prince-frederick'
on conflict (store_id) do update set json_path = excluded.json_path, enabled = true;
