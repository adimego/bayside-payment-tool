-- Multi-store checks: store assignments, store-scoped row security and server functions,
-- per-store stock numbers, store-scoped notifications and the sync.
-- Runs in ONE DO block and always ends by raising an exception that carries the results,
-- so everything it does is rolled back. Safe to re-run.
do $do$
declare
  adm uuid; ua uuid; ub uuid; uc uuid; ud uuid;
  va1 uuid; vdup1 uuid; vf1 uuid; vdup2 uuid; vf2 uuid;
  fi uuid; fi2 uuid; isaved uuid; vf3 uuid;
  n bigint; s text; m jsonb; payload jsonb; before_va bigint; after_va bigint; before_s3 bigint;
  ea text; eb text; ed text; feed jsonb;
begin
  execute $f$
    create function pg_temp.try(p_role text, p_uid uuid, p_sql text) returns text language plpgsql as $b$
    declare res text;
    begin
      perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', p_role)::text, true);
      execute format('set local role %I', p_role);
      begin
        execute p_sql;
        res := 'ok';
      exception when others then
        res := 'ERR ' || sqlstate || ': ' || sqlerrm;
      end;
      reset role;
      return res;
    end $b$ $f$;
  execute $f$
    create function pg_temp.val(p_role text, p_uid uuid, p_sql text) returns text language plpgsql as $b$
    declare res text;
    begin
      perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', p_role)::text, true);
      execute format('set local role %I', p_role);
      begin
        execute p_sql into res;
      exception when others then
        res := 'ERR ' || sqlstate || ': ' || sqlerrm;
      end;
      reset role;
      return res;
    end $b$ $f$;

  create temp table res (seq serial, label text, expect text, outcome text, pass boolean);
  execute $f$
    create function pg_temp.try_owner(p_uid uuid, p_sql text) returns text language plpgsql as $b$
    declare res text;
    begin
      perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', 'authenticated')::text, true);
      begin
        execute p_sql;
        res := 'ok';
      exception when others then
        res := 'ERR ' || sqlstate || ': ' || sqlerrm;
      end;
      perform set_config('request.jwt.claims', '', true);
      return res;
    end $b$ $f$;

  select id into adm from public.profiles where role = 'admin' and status = 'approved' limit 1;
  select (array_agg(id order by created_at))[1], (array_agg(id order by created_at))[2],
         (array_agg(id order by created_at))[3], (array_agg(id order by created_at))[4]
    into ua, ub, uc, ud
    from public.profiles where role = 'staff' and status = 'approved';
  select lower(email) into ea from public.profiles where id = ua;
  select lower(email) into eb from public.profiles where id = ub;
  select lower(email) into ed from public.profiles where id = ud;

  delete from public.user_roles where user_id in (ua, ub, uc, ud);
  delete from public.user_roles where user_id = adm and role in ('sales', 'shop', 'approver');
  insert into public.user_roles (user_id, role) values (ua, 'shop'), (ua, 'approver'), (ub, 'approver'), (uc, 'sales'), (ud, 'shop');
  delete from public.recon_notify_prefs;
  -- ua: Shop + Approver at store 1 only. ub: Approver at stores 1 and 2. uc: Sales at store 2 (Ford).
  -- ud: Shop at store 2 only.
  delete from public.user_stores where user_id in (ua, ub, uc, ud);
  insert into public.user_stores (user_id, store_id) values (ua, 1), (ub, 1), (ub, 2), (uc, 2), (ud, 2);

  -- Setup ------------------------------------------------------------------------
  insert into res (label, expect, outcome) values
    ('Five stores exist with CDJR VA first', 'cdjr-va/5', (select (select code from public.stores order by id limit 1) || '/' || count(*) from public.stores)),
    ('Recon vehicles outside CDJR VA belong to a store with its own feed (Ford)', '0', (select count(*)::text from public.recon_vehicles where store_id <> 1 and store_id not in (select store_id from private.recon_store_feeds) and stock not like 'ST-%' and stock not like 'FORD-%')),
    ('Store feeds are set up for CDJR VA, Ford, KIA, Prince Frederick, and CDJR MD', 'cdjr-va=data/inventory.json,ford=data/inventory-ford.json,kia=data/inventory-kia.json,prince-frederick=data/inventory-prince-frederick.json,cdjr-md=data/inventory-cdjr-md.json', (select string_agg(s.code || '=' || f.json_path, ',' order by f.store_id) from private.recon_store_feeds f join public.stores s on s.id = f.store_id)),
    ('Every profile was backfilled with CDJR VA access', '0', (select count(*)::text from public.profiles p where not exists (select 1 from public.user_stores us where us.user_id = p.id and us.store_id = 1) and p.id not in (ua, ub, uc, ud)));

  va1 := pg_temp.val('authenticated', ua, $q$select public.recon_add_vehicle('ST-VA', null, 2024, 'Ram', '1500', 'Tradesman')->>'id'$q$)::uuid;
  vdup1 := pg_temp.val('authenticated', ua, $q$select public.recon_add_vehicle('ST-DUP', null, 2023, 'Jeep', 'Wrangler', 'Sport')->>'id'$q$)::uuid;
  vf1 := pg_temp.val('authenticated', ud, $q$select public.recon_add_vehicle('FORD-1', null, 2022, 'Ford', 'F-150', 'XLT', 2)->>'id'$q$)::uuid;
  vdup2 := pg_temp.val('authenticated', ud, $q$select public.recon_add_vehicle('ST-DUP', null, 2021, 'Ford', 'Escape', 'SE', 2)->>'id'$q$)::uuid;
  vf2 := pg_temp.val('authenticated', ud, $q$select public.recon_add_vehicle('FORD-2', null, 2020, 'Ford', 'Edge', 'SEL', 2)->>'id'$q$)::uuid;

  insert into res (label, expect, outcome) values
    ('Shop adds a vehicle to their own store', 'true', (va1 is not null and vf1 is not null)::text),
    ('The same stock number can exist in two stores', '2', (select count(*)::text from public.recon_vehicles where stock = 'ST-DUP')),
    ('The duplicate lives in each store', '1/1', (select count(*) filter (where store_id = 1) || '/' || count(*) filter (where store_id = 2) from public.recon_vehicles where stock = 'ST-DUP')),
    ('A duplicate stock in the same store is refused', 'ERR 23505', pg_temp.try('authenticated', ud, $q$select public.recon_add_vehicle('FORD-1', null, 2022, 'Ford', 'F-150', 'XLT', 2)$q$)),
    ('A Shop user cannot add a vehicle to another store', 'ERR 42501', pg_temp.try('authenticated', ua, $q$select public.recon_add_vehicle('ST-NOPE', null, 2022, 'Ford', 'F-150', 'XLT', 2)$q$)),
    ('A Ford Shop user cannot add a vehicle to CDJR VA', 'ERR 42501', pg_temp.try('authenticated', ud, $q$select public.recon_add_vehicle('ST-NOPE2', null, 2022, 'Ram', '1500', 'Tradesman', 1)$q$)),
    ('Adding with no store goes to CDJR VA', '1', (select store_id::text from public.recon_vehicles where id = va1));

  -- Reads: stores ------------------------------------------------------------------
  insert into res (label, expect, outcome) values
    ('Shop at CDJR VA sees only CDJR VA vehicles', '2', pg_temp.val('authenticated', ua, $q$select count(*) from public.recon_vehicles where stock in ('ST-VA','ST-DUP','FORD-1','FORD-2')$q$)),
    ('Shop at Ford sees only Ford vehicles', '3', pg_temp.val('authenticated', ud, $q$select count(*) from public.recon_vehicles where stock in ('ST-VA','ST-DUP','FORD-1','FORD-2')$q$)),
    ('Sales at Ford sees only Ford vehicles', '3', pg_temp.val('authenticated', uc, $q$select count(*) from public.recon_vehicles where stock in ('ST-VA','ST-DUP','FORD-1','FORD-2')$q$)),
    ('An Approver with two stores sees both', '5', pg_temp.val('authenticated', ub, $q$select count(*) from public.recon_vehicles where stock in ('ST-VA','ST-DUP','FORD-1','FORD-2')$q$)),
    ('Admin sees every store', '5', pg_temp.val('authenticated', adm, $q$select count(*) from public.recon_vehicles where stock in ('ST-VA','ST-DUP','FORD-1','FORD-2')$q$)),
    ('Shop at CDJR VA sees one store in the list', '1', pg_temp.val('authenticated', ua, 'select count(*) from public.stores')),
    ('Approver with two stores sees two in the list', '2', pg_temp.val('authenticated', ub, 'select count(*) from public.stores')),
    ('Admin sees all five stores in the list', '5', pg_temp.val('authenticated', adm, 'select count(*) from public.stores')),
    ('A user can read only their own store assignments', '1', pg_temp.val('authenticated', ua, 'select count(*) from public.user_stores')),
    ('Admin can read every store assignment', 'true', (pg_temp.val('authenticated', adm, 'select count(*) from public.user_stores')::int >= 5)::text),
    ('Anonymous cannot read stores', 'ERR 42501', pg_temp.val('anon', null, 'select count(*) from public.stores')),
    ('Anonymous cannot read store assignments', 'ERR 42501', pg_temp.val('anon', null, 'select count(*) from public.user_stores')),
    ('Clients cannot write stores directly', 'ERR 42501', pg_temp.try('authenticated', adm, $q$update public.stores set name = 'x' where id = 1$q$)),
    ('Clients cannot write store assignments directly', 'ERR 42501', pg_temp.try('authenticated', adm, format('insert into public.user_stores (user_id, store_id) values (%L, 3)', ua)));

  -- A role without a store sees nothing -------------------------------------------
  delete from public.user_stores where user_id = ua and store_id = 1;
  insert into res (label, expect, outcome) values
    ('A Shop user with no stores sees no vehicles', '0', pg_temp.val('authenticated', ua, 'select count(*) from public.recon_vehicles')),
    ('A Shop user with no stores sees no stores', '0', pg_temp.val('authenticated', ua, 'select count(*) from public.stores')),
    ('A Shop user with no stores cannot add a vehicle', 'ERR 42501', pg_temp.try('authenticated', ua, $q$select public.recon_add_vehicle('ST-NOSTORE', null, 2022, 'Ram', '1500', 'Tradesman')$q$));
  insert into public.user_stores (user_id, store_id) values (ua, 1);

  -- Ford flow: shop works, a CDJR VA approver cannot act on it ---------------------
  perform pg_temp.try('authenticated', ud, format('select public.recon_move_stage(%L,%L)', vf1, 'CDJR Shop'));
  fi := pg_temp.val('authenticated', ud, format($q$select public.recon_add_item(%L, 'Ford brake job', 'required', 100, 50)->>'id'$q$, vf1))::uuid;
  fi2 := pg_temp.val('authenticated', ud, format($q$select public.recon_add_item(%L, 'Ford wipers', 'recommended', 20, 10)->>'id'$q$, vf1))::uuid;
  insert into res (label, expect, outcome) values
    ('A CDJR VA Shop user cannot add a line to a Ford vehicle', 'ERR 42501', pg_temp.try('authenticated', ua, format($q$select public.recon_add_item(%L, 'Sneaky', 'required', 1, 1)$q$, vf1))),
    ('A CDJR VA Shop user cannot move a Ford vehicle', 'ERR 42501', pg_temp.try('authenticated', ua, format('select public.recon_move_stage(%L,%L)', vf2, 'CDJR Shop'))),
    ('A CDJR VA user cannot see Ford line items', '0', pg_temp.val('authenticated', ua, format('select count(*) from public.recon_work_items where vehicle_id = %L', vf1))),
    ('A Ford Shop user sees their line items', '2', pg_temp.val('authenticated', ud, format('select count(*) from public.recon_work_items where vehicle_id = %L', vf1))),
    ('A CDJR VA user cannot see Ford history', '0', pg_temp.val('authenticated', ua, format('select count(*) from public.recon_stage_events where vehicle_id = %L', vf1))),
    ('Sales at Ford see the Ford history', 'true', (pg_temp.val('authenticated', uc, format('select count(*) from public.recon_stage_events where vehicle_id = %L', vf1))::int >= 2)::text),
    ('Sales still cannot read line items or costs', '0', pg_temp.val('authenticated', uc, format('select count(*) from public.recon_work_items where vehicle_id = %L', vf1)));

  perform pg_temp.try('authenticated', ud, format('select public.recon_move_stage(%L,%L)', vf1, 'Pending Approval'));
  select convert_from(r.body, 'utf8')::jsonb into payload
    from net.http_request_queue r
   where r.url like '%notify-pending-approval' and convert_from(r.body, 'utf8')::jsonb ->> 'stock' = 'FORD-1'
   order by r.id desc limit 1;
  insert into res (label, expect, outcome) values
    ('Ford approval alert links to the Ford store', 'true', coalesce((payload ->> 'vehicle_url') like '%?store=ford', false)::text),
    ('Ford approval alert names the store', 'Bayside Ford', coalesce(payload ->> 'store_name', 'missing')),
    ('Ford approval alert goes to the Ford approver', 'true', coalesce(payload -> 'emails' @> to_jsonb(eb), false)::text),
    ('Ford approval alert skips the CDJR VA-only approver', 'false', coalesce(payload -> 'emails' @> to_jsonb(ea), true)::text),
    ('A CDJR VA approver cannot approve a Ford line', 'ERR 42501', pg_temp.try('authenticated', ua, format('select public.recon_decide_item(%L, %L)', fi, 'approved'))),
    ('A CDJR VA approver cannot approve all on a Ford vehicle', 'ERR 42501', pg_temp.try('authenticated', ua, format('select public.recon_decide_all(%L, %L)', vf1, 'approved'))),
    ('No approval row was written by the blocked attempts', '0', (select count(*)::text from public.recon_approvals where vehicle_id = vf1));

  insert into res (label, expect, outcome) values
    ('An Approver with both stores approves a Ford line', 'ok', pg_temp.try('authenticated', ub, format('select public.recon_decide_item(%L, %L)', fi, 'approved'))),
    ('The same Approver declines the other Ford line', 'ok', pg_temp.try('authenticated', ub, format('select public.recon_decide_item(%L, %L)', fi2, 'declined')));
  insert into res (label, expect, outcome) values
    ('Deciding the last Ford line advances the Ford vehicle', 'CDJR Shop Approved', (select stage from public.recon_vehicles where id = vf1)),
    ('The approval row carries the Ford store', '2', (select store_id::text from public.recon_approvals where item_id = fi)),
    ('A CDJR VA user cannot see the Ford approvals', '0', pg_temp.val('authenticated', ua, format('select count(*) from public.recon_approvals where vehicle_id = %L', vf1))),
    ('A CDJR VA Shop user cannot complete a Ford line', 'ERR 42501', pg_temp.try('authenticated', ua, format('select public.recon_complete_item(%L)', fi))),
    ('A CDJR VA Shop user cannot complete all on a Ford vehicle', 'ERR 42501', pg_temp.try('authenticated', ua, format('select public.recon_complete_all(%L)', vf1))),
    ('Ford Shop completes the approved Ford line', 'ok', pg_temp.try('authenticated', ud, format('select public.recon_complete_item(%L)', fi)));

  -- Notes, Sales work list, quotes -----------------------------------------------------
  insert into res (label, expect, outcome) values
    ('A CDJR VA user cannot add a note to a Ford line', 'ERR 42501', pg_temp.try('authenticated', ua, format($q$select public.recon_add_item_note(%L, 'hello', false)$q$, fi))),
    ('A Ford Shop user adds a note', 'ok', pg_temp.try('authenticated', ud, format($q$select public.recon_add_item_note(%L, 'Ford note', false)$q$, fi))),
    ('Sales at Ford read the Ford notes', '1', pg_temp.val('authenticated', uc, format('select count(*) from public.recon_list_item_notes(%L)', vf1))),
    ('A CDJR VA user gets no Ford notes', '0', pg_temp.val('authenticated', ua, format('select count(*) from public.recon_list_item_notes(%L)', vf1))),
    ('Sales at Ford see the completed Ford work', '1', pg_temp.val('authenticated', uc, format('select count(*) from public.recon_vehicle_work(%L)', vf1))),
    ('A CDJR VA user gets no Ford work list', '0', pg_temp.val('authenticated', ua, format('select count(*) from public.recon_vehicle_work(%L)', vf1))),
    ('A CDJR VA user cannot list quotes on a Ford vehicle', 'ERR P0001', pg_temp.val('authenticated', ua, format('select count(*) from public.recon_vehicle_quotes(%L)', vf1))),
    ('Ford vehicles never match public quotes', '0', pg_temp.val('authenticated', ud, format('select count(*) from public.recon_vehicle_quotes(%L)', vf1)));

  -- Archive and Wholesale ---------------------------------------------------------------
  perform pg_temp.try('authenticated', adm, format('select public.recon_admin_move(%L,%L,%L)', vf2, 'Wholesale', 'Test'));
  insert into res (label, expect, outcome) values
    ('Admin sends a Ford vehicle to Wholesale', 'wholesale', (select exit_outcome from public.recon_vehicles where id = vf2)),
    ('A Ford user sees it in the archive list', '1', pg_temp.val('authenticated', ud, $q$select count(*) from public.recon_archive_list() where stock = 'FORD-2'$q$)),
    ('A CDJR VA user does not see it in the archive list', '0', pg_temp.val('authenticated', ua, $q$select count(*) from public.recon_archive_list() where stock = 'FORD-2'$q$)),
    ('Admin sees it in the archive list with its store', '2', pg_temp.val('authenticated', adm, $q$select store_id from public.recon_archive_list() where stock = 'FORD-2'$q$)),
    ('A CDJR VA Approver cannot mark a Ford vehicle Wholesale', 'ERR 42501', pg_temp.try('authenticated', ua, format('select public.recon_mark_wholesale(%L, %L)', vdup2, 'nope'))),
    ('A vehicle cannot change stores', 'ERR 23514', pg_temp.try_owner(adm, format('update public.recon_vehicles set store_id = 3 where id = %L', vf1))),
    ('The table guard blocks a CDJR VA user writing a Ford vehicle', 'ERR 42501', pg_temp.try_owner(ua, format('update public.recon_vehicles set vin = %L where id = %L', 'X', vf1))),
    ('The table guard blocks a CDJR VA user writing a Ford line', 'ERR 42501', pg_temp.try_owner(ua, format('update public.recon_work_items set description = %L where id = %L', 'X', fi))),
    ('The table guard blocks a CDJR VA user adding history to Ford', 'ERR 42501', pg_temp.try_owner(ua, format($q$insert into public.recon_stage_events (vehicle_id, event_type, note) values (%L, 'note', 'x')$q$, vf1))),
    ('Ford vehicles never count as CDJR VA quotes', '0', pg_temp.val('authenticated', adm, $q$select coalesce(max(quote_count), 0) from public.recon_archive_list() where stock = 'FORD-2'$q$));

  -- Metrics ------------------------------------------------------------------------------
  -- A Ford unit with real, back-dated stays (everything in this test runs at one instant).
  perform set_config('request.jwt.claims', '', true);
  insert into public.recon_vehicles (store_id, stock, source) values (2, 'FORD-3', 'manual') returning id into vf3;
  insert into public.recon_stage_events (vehicle_id, event_type, from_stage, to_stage, created_at) values
    (vf3, 'arrival', null, 'New Arrival', now() - interval '3 days'),
    (vf3, 'move', 'New Arrival', 'CDJR Shop', now() - interval '2 days'),
    (vf3, 'move', 'CDJR Shop', 'Pending Approval', now() - interval '1 day');
  insert into res (label, expect, outcome) values
    ('Ford shop time shows for a Ford-assigned Approver', 'true', (coalesce((pg_temp.val('authenticated', ub, 'select (public.recon_metrics(30, 2) -> ''stages'' -> 1 ->> ''units'')'))::int, 0) >= 1)::text),
    ('A CDJR VA Approver sees no Ford shop time', '0', pg_temp.val('authenticated', ua, 'select (public.recon_metrics(30, 2) -> ''stages'' -> 1 ->> ''units'')')),
    ('Combined metrics only count the user''s stores', 'true', (coalesce((pg_temp.val('authenticated', ua, 'select (public.recon_metrics(30) -> ''stages'' -> 1 ->> ''units'')'))::int, 0) <= coalesce((pg_temp.val('authenticated', adm, 'select (public.recon_metrics(30) -> ''stages'' -> 1 ->> ''units'')'))::int, 0))::text);

  -- Notifications by store ----------------------------------------------------------------
  insert into res (label, expect, outcome) values
    ('Approver emails for Ford include the Ford Approver', 'true', (eb = any (private.recon_approver_emails(2)))::text),
    ('Approver emails for Ford skip the CDJR VA-only Approver', 'false', (ea = any (private.recon_approver_emails(2)))::text),
    ('Approver emails for CDJR VA include the CDJR VA Approver', 'true', (ea = any (private.recon_approver_emails(1)))::text),
    ('Approver emails with no store keep the old behavior', 'true', (ea = any (private.recon_approver_emails()) and eb = any (private.recon_approver_emails()))::text),
    ('Shop emails for Ford include the Ford Shop user only', 'true/false', ((ed = any (private.recon_shop_emails(2)))::text || '/' || (ea = any (private.recon_shop_emails(2)))::text)),
    ('Shop emails for CDJR VA skip the Ford Shop user', 'false', (ed = any (private.recon_shop_emails(1)))::text);

  -- Assigning stores ------------------------------------------------------------------------
  insert into res (label, expect, outcome) values
    ('A non-admin cannot assign stores', 'ERR 42501', pg_temp.try('authenticated', ub, format('select public.admin_set_stores(%L, array[1,2,3])', ud))),
    ('Admin assigns two stores', 'ok', pg_temp.try('authenticated', adm, format('select public.admin_set_stores(%L, array[2,3])', ud)));
  insert into res (label, expect, outcome) values
    ('The assignment is stored with who assigned it', '2/true', (select count(*) || '/' || bool_and(assigned_by = adm) from public.user_stores where user_id = ud)),
    ('The user now sees two stores', '2', pg_temp.val('authenticated', ud, 'select count(*) from public.stores')),
    ('An unknown store is refused', 'ERR P0001', pg_temp.try('authenticated', adm, format('select public.admin_set_stores(%L, array[99])', ud))),
    ('Admin can clear store assignments', 'ok', pg_temp.try('authenticated', adm, format('select public.admin_set_stores(%L, array[]::integer[])', ud))),
    ('A cleared user sees no stores', '0', pg_temp.val('authenticated', ud, 'select count(*) from public.stores')),
    ('Anonymous cannot assign stores', 'ERR 42501', pg_temp.try('anon', null, format('select public.admin_set_stores(%L, array[1])', ud)));
  perform pg_temp.try('authenticated', adm, format('select public.admin_set_stores(%L, array[2])', ud));

  -- Saved items stay shared ---------------------------------------------------------------------
  isaved := pg_temp.val('authenticated', ua, $q$insert into public.recon_saved_items (description, kind, parts_cost, labor_cost) values ('ST shared item', 'recommended', 1, 1) returning id$q$)::uuid;
  insert into res (label, expect, outcome) values
    ('A Shop user at CDJR VA creates a saved item', 'true', (isaved is not null)::text),
    ('A Shop user at Ford sees the same saved item', '1', pg_temp.val('authenticated', ud, $q$select count(*) from public.recon_saved_items where description = 'ST shared item'$q$));

  -- The sync works per store --------------------------------------------------------------------
  perform set_config('request.jwt.claims', '', true);
  select count(*) into before_va from public.recon_vehicles where store_id = 1;
  -- Store 3 (KIA) now has live vehicles, so compare against its count before the test sync.
  select count(*) into before_s3 from public.recon_vehicles where store_id = 3;
  select jsonb_build_object('vehicles', jsonb_agg(jsonb_build_object('stock', 'SYNC-' || g, 'condition', 'Used', 'vin', 'VIN' || g, 'year', 2020, 'make', 'Ford', 'model', 'Edge', 'trim', 'SE')
                                        || case when g = 1 then jsonb_build_object('stock', 'ST-VA') else '{}'::jsonb end))
    into feed from generate_series(1, 22) g;
  m := private.sync_recon_from_json(feed, 'vauto', 20, 3);
  select count(*) into after_va from public.recon_vehicles where store_id = 1;
  insert into res (label, expect, outcome) values
    ('A sync for store 3 adds its units to store 3', '22', (select (count(*) - before_s3)::text from public.recon_vehicles where store_id = 3)),
    ('A sync for store 3 does not touch CDJR VA', 'true', (before_va = after_va)::text),
    ('A feed stock matching another store''s stock is a separate vehicle', '2', (select count(*)::text from public.recon_vehicles where stock = 'ST-VA')),
    ('The CDJR VA vehicle with that stock was not changed', 'New Arrival/1', (select stage || '/' || store_id from public.recon_vehicles where id = va1)),
    ('A feed with no store given is not applied to store 3', 'true', (select count(*) = before_s3 + 22 from public.recon_vehicles where store_id = 3));
  m := private.sync_recon_from_json(feed, 'vauto');
  insert into res (label, expect, outcome) values
    ('The default sync still feeds CDJR VA', '21', (select count(*)::text from public.recon_vehicles where store_id = 1 and stock like 'SYNC-%')),
    ('Store 3 units stay in store 3 after the CDJR VA sync', '22', (select (count(*) - before_s3)::text from public.recon_vehicles where store_id = 3)),
    ('The CDJR VA sync leaves Ford vehicles alone', 'true', (select bool_and(archived_at is null) from public.recon_vehicles where store_id = 2)::text);

  -- Wholesale is sticky -------------------------------------------------------------------
  -- vf2 (FORD-2) is Wholesale. Put it in the Ford feed and sync Ford twice.
  perform set_config('request.jwt.claims', '', true);
  perform pg_temp.try_owner(null, $q$update public.recon_vehicles set source = 'vauto' where store_id = 2$q$);
  select jsonb_build_object('vehicles', jsonb_agg(jsonb_build_object('stock', stk, 'condition', 'Used')))
    into feed from (select 'FORD-2' as stk union all select 'FSYNC-' || g from generate_series(1, 21) g) x;
  m := private.sync_recon_from_json(feed, 'vauto', 20, 2);
  m := private.sync_recon_from_json(feed, 'vauto', 20, 2);
  insert into res (label, expect, outcome) values
    ('The sync leaves a Wholesale vehicle Wholesale even when it is in the feed', 'wholesale/true', (select coalesce(exit_outcome, 'none') || '/' || (archived_at is null) from public.recon_vehicles where id = vf2)),
    ('The sync writes no restore event for the Wholesale vehicle', '0', (select count(*)::text from public.recon_stage_events where vehicle_id = vf2 and event_type = 'restore')),
    ('The sync does not create a second record for the Wholesale stock in that store', '1', (select count(*)::text from public.recon_vehicles where store_id = 2 and stock = 'FORD-2'));

  insert into res (label, expect, outcome) values
    ('Shop cannot return a Wholesale vehicle to the process', 'ERR 42501', pg_temp.try('authenticated', ud, format('select public.recon_return_from_wholesale(%L, %L)', vf2, 'Back to retail'))),
    ('Sales cannot return a Wholesale vehicle to the process', 'ERR 42501', pg_temp.try('authenticated', uc, format('select public.recon_return_from_wholesale(%L, %L)', vf2, 'Back to retail'))),
    ('Anonymous cannot return a Wholesale vehicle to the process', 'ERR 42501', pg_temp.try('anon', null, format('select public.recon_return_from_wholesale(%L, %L)', vf2, 'Back to retail'))),
    ('A CDJR VA Approver cannot return a Ford Wholesale vehicle', 'ERR 42501', pg_temp.try('authenticated', ua, format('select public.recon_return_from_wholesale(%L, %L)', vf2, 'Back to retail'))),
    ('Returning from Wholesale needs a reason', 'ERR 22023', pg_temp.try('authenticated', ub, format('select public.recon_return_from_wholesale(%L, %L)', vf2, '   '))),
    ('A Ford Approver returns the Wholesale vehicle with a reason', 'ok', pg_temp.try('authenticated', ub, format('select public.recon_return_from_wholesale(%L, %L)', vf2, 'Back to retail')));
  insert into res (label, expect, outcome) values
    ('The vehicle is back in the process in its last stage', 'true', (select (exit_outcome is null and archived_at is null and stage = (select from_stage from public.recon_stage_events where vehicle_id = vf2 and event_type = 'wholesale' order by id desc limit 1))::text from public.recon_vehicles where id = vf2)),
    ('The return is recorded with who did it and the reason', '1', (select count(*)::text from public.recon_stage_events where vehicle_id = vf2 and event_type = 'restore' and actor_id = ub and note = 'Back in the recon process from Wholesale: Back to retail' and to_stage is null)),
    ('Returning a vehicle that is not Wholesale is refused', 'ERR P0001', pg_temp.try('authenticated', adm, format('select public.recon_return_from_wholesale(%L, %L)', vf2, 'Again')));

  update res set pass = case
    when expect = 'ERR' then outcome like 'ERR%'
    when expect like 'ERR %' then outcome like expect || '%'
    else outcome = expect end;

  raise exception 'RLS_RESULTS: %', (select case when bool_and(coalesce(pass, false))
    then count(*) || ' of ' || count(*) || ' passed. Failures: []'
    else (select jsonb_agg(jsonb_build_object('n', seq, 'test', label, 'expect', expect, 'got', left(outcome, 120))) from res where not coalesce(pass, false)) :: text end from res);
end
$do$;
