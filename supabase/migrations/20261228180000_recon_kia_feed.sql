-- KIA recon feed: sync the KIA store from
-- data/inventory-kia.json, on the same hourly schedule as CDJR VA, Ford, Prince Frederick, and CDJR MD.
insert into private.recon_store_feeds (store_id, json_path)
select s.id, 'data/inventory-kia.json'
  from public.stores s
 where s.code = 'kia'
on conflict (store_id) do update set json_path = excluded.json_path, enabled = true;
