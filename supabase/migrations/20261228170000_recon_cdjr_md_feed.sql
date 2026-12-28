-- CDJR MD recon feed: sync the CDJR MD store from
-- data/inventory-cdjr-md.json, on the same hourly schedule as CDJR VA, Ford, and Prince Frederick.
insert into private.recon_store_feeds (store_id, json_path)
select s.id, 'data/inventory-cdjr-md.json'
  from public.stores s
 where s.code = 'cdjr-md'
on conflict (store_id) do update set json_path = excluded.json_path, enabled = true;
