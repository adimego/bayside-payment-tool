-- RO # (repair order number): save, read, clear, permissions, stages, and inventory sync.
-- Runs in ONE DO block and always ends by raising an exception that carries the results,
-- so everything it does (including queued notification requests) is rolled back. Safe to re-run.
do $do$
declare
  adm uuid; ua uuid; ub uuid; uc uuid; ud uuid;
  v1 uuid; v2 uuid; v3 uuid; ford uuid;
  feed jsonb; st text; s text;
begin
  create temp table res (seq serial, label text, expect text, outcome text, pass boolean);
  execute $f$
    create function pg_temp.try(p_role text, p_uid uuid, p_sql text) returns text language plpgsql as $b$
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

  select id into adm from public.profiles where role = 'admin' and status = 'approved' limit 1;
  select (array_agg(id order by created_at))[1], (array_agg(id order by created_at))[2],
         (array_agg(id order by created_at))[3], (array_agg(id order by created_at))[4]
    into ua, ub, uc, ud
    from public.profiles where role = 'staff' and status = 'approved';
  delete from public.user_roles where user_id in (ua, ub, uc, ud);
  insert into public.user_roles (user_id, role) values (ua, 'shop'), (ub, 'approver'), (uc, 'sales'), (ud, 'shop');
  delete from public.user_stores where user_id in (ua, ub, uc, ud);
  insert into public.user_stores (user_id, store_id) values (ua, 1), (ub, 1), (uc, 1), (ud, 2);

  insert into public.recon_vehicles (store_id, stock, source) values (1, 'ROTEST-1', 'manual') returning id into v1;
  insert into public.recon_vehicles (store_id, stock, source) values (1, 'ROTEST-2', 'manual') returning id into v2;
  insert into public.recon_vehicles (store_id, stock, source) values (1, 'ROTEST-3', 'vauto') returning id into v3;
  insert into public.recon_vehicles (store_id, stock, source) values (2, 'ROTEST-1', 'manual') returning id into ford;

  insert into res (label, expect, outcome) values
    ('RO # is optional and starts empty', 'true', (select (ro_number is null)::text from public.recon_vehicles where id = v1)),
    ('RO # is stored as text', 'text', (select data_type::text from information_schema.columns where table_schema='public' and table_name='recon_vehicles' and column_name='ro_number')),
    ('Shop saves an RO #, trimming outer spaces and keeping letters and leading zeros', '00AB-12', pg_temp.val('authenticated', ua, format($q$select public.recon_set_ro_number(%L, %L) ->> 'ro_number'$q$, v1, '  00AB-12  ')));
  insert into res (label, expect, outcome) values
    ('The RO # is saved', '00AB-12', (select ro_number from public.recon_vehicles where id = v1)),
    ('The same stock at another store is untouched', 'true', (select (ro_number is null)::text from public.recon_vehicles where id = ford)),
    ('Shop can read the RO #', '00AB-12', pg_temp.val('authenticated', ua, format('select ro_number from public.recon_vehicles where id = %L', v1))),
    ('Approver can read the RO #', '00AB-12', pg_temp.val('authenticated', ub, format('select ro_number from public.recon_vehicles where id = %L', v1))),
    ('Sales can read the RO #', '00AB-12', pg_temp.val('authenticated', uc, format('select ro_number from public.recon_vehicles where id = %L', v1))),
    ('Admin can read the RO #', '00AB-12', pg_temp.val('authenticated', adm, format('select ro_number from public.recon_vehicles where id = %L', v1))),
    ('Another store''s user cannot read the RO #', '0', pg_temp.val('authenticated', ud, format('select count(*) from public.recon_vehicles where id = %L', v1))),
    ('Anonymous cannot read the RO #', 'ERR 42501', pg_temp.try('anon', null, format('select ro_number from public.recon_vehicles where id = %L', v1))),
    ('Approver cannot change the RO #', 'ERR 42501', pg_temp.try('authenticated', ub, format('select public.recon_set_ro_number(%L, %L)', v1, 'X1'))),
    ('Sales cannot change the RO #', 'ERR 42501', pg_temp.try('authenticated', uc, format('select public.recon_set_ro_number(%L, %L)', v1, 'X1'))),
    ('Another store''s Shop user cannot change the RO #', 'ERR 42501', pg_temp.try('authenticated', ud, format('select public.recon_set_ro_number(%L, %L)', v1, 'X1'))),
    ('Another store''s user cannot use the private function either', 'ERR 42501', pg_temp.try('authenticated', ud, format('select private.recon_set_ro_number(%L, %L)', v1, 'X1'))),
    ('Anonymous cannot change the RO #', 'ERR 42501', pg_temp.try('anon', null, format('select public.recon_set_ro_number(%L, %L)', v1, 'X1'))),
    ('Shop cannot write the RO # directly', 'ERR 42501', pg_temp.try('authenticated', ua, format('update public.recon_vehicles set ro_number = %L where id = %L returning ro_number', 'X1', v1)));
  insert into res (label, expect, outcome) values
    ('Refused changes leave the RO # as it was', '00AB-12', (select ro_number from public.recon_vehicles where id = v1)),
    ('Shop edits the RO #', '00123', pg_temp.val('authenticated', ua, format($q$select public.recon_set_ro_number(%L, %L) ->> 'ro_number'$q$, v1, '00123'))),
    ('Admin edits the RO # at any store', 'F-9', pg_temp.val('authenticated', adm, format($q$select public.recon_set_ro_number(%L, %L) ->> 'ro_number'$q$, ford, 'F-9'))),
    ('The other store''s Shop user edits its own vehicle', 'F-10', pg_temp.val('authenticated', ud, format($q$select public.recon_set_ro_number(%L, %L) ->> 'ro_number'$q$, ford, 'F-10'))),
    ('30 characters are allowed', repeat('A',30), pg_temp.val('authenticated', ua, format($q$select public.recon_set_ro_number(%L, %L) ->> 'ro_number'$q$, v1, repeat('A',30)))),
    ('31 characters are refused', 'ERR 22001', pg_temp.try('authenticated', ua, format('select public.recon_set_ro_number(%L, %L)', v1, repeat('A',31)))),
    ('A line break is refused', 'ERR 22023', pg_temp.try('authenticated', ua, format('select public.recon_set_ro_number(%L, %L)', v1, '12' || chr(10) || '34'))),
    ('Saving an empty value clears the RO #', 'true', pg_temp.val('authenticated', ua, format($q$select (public.recon_set_ro_number(%L, %L) ->> 'ro_number') is null$q$, v1, '   ')));
  insert into res (label, expect, outcome) values
    ('The cleared RO # is stored as null', 'true', (select (ro_number is null)::text from public.recon_vehicles where id = v1));
  perform pg_temp.val('authenticated', ua, format('select public.recon_set_ro_number(%L, %L)', v1, '77'));
  insert into res (label, expect, outcome) values
    ('Saving null clears the RO #', 'true', pg_temp.val('authenticated', adm, format($q$select (public.recon_set_ro_number(%L, null) ->> 'ro_number') is null$q$, v1)));

  -- Every active stage, like adding a shop line.
  for st in select unnest(array['New Arrival','CDJR Shop','Pending Approval','CDJR Shop Approved','Frontline Ready']) loop
    if st <> 'New Arrival' then
      perform pg_temp.try('authenticated', adm, format('select public.recon_admin_move(%L,%L,%L)', v1, st, 'Test'));
    end if;
    perform pg_temp.val('authenticated', ua, format('select public.recon_set_ro_number(%L, %L)', v1, 'S-' || length(st)));
    insert into res (label, expect, outcome) values
      ('Shop can edit the RO # in ' || st, st || '/S-' || length(st), (select stage || '/' || coalesce(ro_number, '') from public.recon_vehicles where id = v1));
  end loop;

  perform pg_temp.val('authenticated', ua, format('select public.recon_set_ro_number(%L, %L)', v2, 'WS-01'));
  perform pg_temp.try('authenticated', adm, format('select public.recon_admin_move(%L,%L,%L)', v2, 'Wholesale', 'Test'));
  s := pg_temp.try('authenticated', ua, format('select public.recon_set_ro_number(%L,%L)', v2, 'X'));
  insert into res (label, expect, outcome) values
    ('Wholesale RO # is read-only', 'wholesale/ERR 23514', (select coalesce(exit_outcome,'none') from public.recon_vehicles where id = v2) || '/' || left(s, 9)),
    ('Wholesale keeps its RO #', 'WS-01', (select ro_number from public.recon_vehicles where id = v2));

  -- Inventory sync: the RO # survives a sync, archiving, and coming back.
  perform pg_temp.val('authenticated', ua, format('select public.recon_set_ro_number(%L, %L)', v3, 'SYNC-001'));
  perform pg_temp.val('authenticated', ua, format('select public.recon_set_ro_number(%L, %L)', v1, 'MAN-001'));
  perform set_config('request.jwt.claims', '', true);
  select jsonb_build_object('vehicles', jsonb_agg(jsonb_build_object('stock', stock, 'condition', 'Used')))
    into feed from public.recon_vehicles where store_id = 1 and archived_at is null;
  perform private.sync_recon_from_json(feed, 'vauto', 1, 1);
  insert into res (label, expect, outcome) values
    ('Inventory sync keeps the RO #', 'SYNC-001', (select ro_number from public.recon_vehicles where id = v3));

  select jsonb_build_object('vehicles', jsonb_agg(x)) into feed
    from jsonb_array_elements(feed -> 'vehicles') x where x ->> 'stock' <> 'ROTEST-3';
  perform private.sync_recon_from_json(feed, 'vauto', 1, 1);
  s := pg_temp.try('authenticated', ua, format('select public.recon_set_ro_number(%L,%L)', v3, 'X'));
  insert into res (label, expect, outcome) values
    ('Archived vehicle keeps its RO #', 'true/SYNC-001', (select (archived_at is not null)::text || '/' || coalesce(ro_number,'') from public.recon_vehicles where id = v3)),
    ('Archived RO # is read-only', 'ERR 23514', s);
  perform set_config('request.jwt.claims', '', true);
  feed := jsonb_build_object('vehicles', (feed -> 'vehicles') || jsonb_build_array(jsonb_build_object('stock','ROTEST-3','condition','Used')));
  perform private.sync_recon_from_json(feed, 'vauto', 1, 1);
  insert into res (label, expect, outcome) values
    ('A vehicle that comes back keeps its RO #', 'true/SYNC-001', (select (archived_at is null)::text || '/' || coalesce(ro_number,'') from public.recon_vehicles where id = v3)),
    ('Manual vehicle keeps its RO # after syncs', 'MAN-001', (select ro_number from public.recon_vehicles where id = v1)),
    ('Wholesale vehicle keeps its RO # after syncs', 'WS-01', (select ro_number from public.recon_vehicles where id = v2));

  update res set pass = coalesce(case
    when expect = 'ERR' then outcome like 'ERR%'
    when expect like 'ERR %' then outcome like expect || '%'
    else outcome = expect end, false);

  raise exception 'RLS_RESULTS: % of % passed. Failures: %',
    (select count(*) filter (where pass) from res), (select count(*) from res),
    coalesce((select jsonb_agg(jsonb_build_object('n', seq, 'test', label, 'expect', expect, 'got', left(outcome, 160)) order by seq) from res where not pass), '[]'::jsonb);
end
$do$;
