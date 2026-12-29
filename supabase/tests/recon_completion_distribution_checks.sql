-- Completion-time distribution checks. One DO block that always ends by raising
-- an exception, so every test row and access change is rolled back.
-- Uses only arrival -> Frontline Ready history, which sends no notifications.
do $do$
declare
  adm uuid; ap uuid; sh uuid;
  sa integer; sb integer; empty_store integer; hidden_store integer;
  v uuid; d jsonb; m jsonb; one jsonb;
  failures jsonb := '[]'::jsonb;
  checks integer := 0;
  c record;
  out_text text;
  fn text;
begin
  create temp table dist_results (seq serial, label text, expect text, outcome text);
  execute $f$
    create function pg_temp.dist_call(p_role text, p_uid uuid, p_sql text) returns text language plpgsql as $b$
    declare res text;
    begin
      perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', p_role)::text, true);
      execute format('set local role %I', p_role);
      begin
        execute p_sql into res;
      exception when others then
        res := 'ERR ' || sqlstate;
      end;
      reset role;
      perform set_config('request.jwt.claims', '', true);
      return res;
    end $b$ $f$;

  select id into adm from public.profiles where role = 'admin' and status = 'approved' order by created_at limit 1;
  select (array_agg(id order by created_at))[1], (array_agg(id order by created_at))[2]
    into ap, sh from public.profiles where role = 'staff' and status = 'approved';

  -- Live data: every store and the combined total agree with the existing average.
  d := pg_temp.dist_call('authenticated', adm, 'select public.recon_completion_distribution(30)')::jsonb;
  for c in select * from jsonb_array_elements(d -> 'stores') as x(store) loop
    m := pg_temp.dist_call('authenticated', adm, format('select public.recon_metrics(30, %s)', c.store ->> 'id'))::jsonb;
    insert into dist_results(label, expect, outcome) values
      ('Live store ' || (c.store ->> 'code') || ' matches overall recon time', m -> 'overall' ->> 'units', c.store ->> 'units');
  end loop;
  m := pg_temp.dist_call('authenticated', adm, 'select public.recon_metrics(30)')::jsonb;
  insert into dist_results(label, expect, outcome)
    select 'Live total matches overall recon time', m -> 'overall' ->> 'units',
           coalesce(sum((x ->> 'units')::integer), 0)::text
      from jsonb_array_elements(d -> 'stores') x;

  insert into public.stores(code, name, short_name) values ('dist-test-a', 'Dist test A', 'Dist A') returning id into sa;
  insert into public.stores(code, name, short_name) values ('dist-test-b', 'Dist test B', 'Dist B') returning id into sb;
  insert into public.stores(code, name, short_name) values ('dist-test-empty', 'Dist test empty', 'Dist empty') returning id into empty_store;
  insert into public.stores(code, name, short_name) values ('dist-test-hidden', 'Dist test hidden', 'Dist hidden') returning id into hidden_store;

  delete from public.user_roles where user_id in (ap, sh);
  insert into public.user_roles(user_id, role) values (ap, 'approver'), (sh, 'shop');
  delete from public.user_stores where user_id in (ap, sh);
  insert into public.user_stores(user_id, store_id) values (ap, sa), (ap, sb), (ap, empty_store), (sh, sa);

  update private.recon_settings set metrics_start = now() - interval '100 days' where id;

  create temp table dist_cases (
    n serial, store_id integer, arrived timestamptz, ready timestamptz,
    wholesale boolean default false, archived boolean default false, missing_arrival boolean default false
  );
  -- Boundary values and just over each boundary, all in store A.
  insert into dist_cases(store_id, arrived, ready)
    select sa, now() - interval '1 day' - make_interval(secs => x.secs), now() - interval '1 day'
      from unnest(array[
        60, 5*86400, 5*86400+1, 10*86400, 10*86400+1, 15*86400,
        15*86400+1, 20*86400, 20*86400+1, 25*86400, 25*86400+1
      ]::double precision[]) as x(secs);
  -- A is buckets: 2, 2, 2, 2, 2, 1 = 11.

  -- Archived (sold) vehicles remain counted, as in the overall average.
  insert into dist_cases(store_id, arrived, ready, archived)
    values (sb, now() - interval '4 days', now() - interval '2 days', true);
  -- Inclusive lower edge of the 30-day window.
  insert into dist_cases(store_id, arrived, ready)
    values (sb, now() - interval '57 days', now() - interval '30 days');

  -- Excluded vehicles.
  insert into dist_cases(store_id, arrived, ready, wholesale)
    values (sa, now() - interval '4 days', now() - interval '2 days', true);
  insert into dist_cases(store_id, arrived, ready)
    values (sa, now() - interval '33 days', now() - interval '30 days 1 second'),
           (sa, now() - interval '3 days', null),
           (sa, now() - interval '2 days', now() - interval '2 days');
  insert into dist_cases(store_id, arrived, ready, missing_arrival)
    values (sa, now() - interval '4 days', now() - interval '2 days', true);
  -- A hidden store must never be returned or counted for the approver.
  insert into dist_cases(store_id, arrived, ready)
    values (hidden_store, now() - interval '4 days', now() - interval '2 days');

  for c in select * from pg_temp.dist_cases order by n loop
    insert into public.recon_vehicles(stock, year, make, model, source, store_id, archived_at)
      values ('DIST-' || c.n, 2020, 'Test', 'Car', 'manual', c.store_id, case when c.archived then now() end)
      returning id into v;
    if not c.missing_arrival then
      insert into public.recon_stage_events(vehicle_id, event_type, from_stage, to_stage, created_at)
        values (v, 'arrival', null, 'New Arrival', c.arrived);
    end if;
    if c.ready is not null then
      insert into public.recon_stage_events(vehicle_id, event_type, from_stage, to_stage, created_at)
        values (v, 'move', 'New Arrival', 'Frontline Ready', c.ready);
    end if;
    if c.wholesale then
      alter table public.recon_vehicles disable trigger recon_vehicles_guard;
      update public.recon_vehicles set exit_outcome = 'wholesale', exited_at = now() where id = v;
      alter table public.recon_vehicles enable trigger recon_vehicles_guard;
    end if;
    -- Repeated Frontline Ready moves count once; the first move decides.
    if c.n = 2 or c.n = 15 then
      insert into public.recon_stage_events(vehicle_id, event_type, from_stage, to_stage, created_at)
        values (v, 'move', 'CDJR Shop Approved', 'Frontline Ready', now() - interval '12 hours');
    end if;
  end loop;

  d := pg_temp.dist_call('authenticated', ap, 'select public.recon_completion_distribution(30)')::jsonb;
  insert into dist_results(label, expect, outcome) values
    ('Approver sees only assigned stores', array[sa, sb, empty_store]::text,
      (select string_agg(x ->> 'id', ',' order by ord) from jsonb_array_elements(d -> 'stores') with ordinality t(x, ord)));
  -- Normalize the array text above to a comma-separated list.
  update dist_results set expect = concat_ws(',', sa, sb, empty_store) where label = 'Approver sees only assigned stores';

  select x into one from jsonb_array_elements(d -> 'stores') x where (x ->> 'id')::integer = sa;
  insert into dist_results(label, expect, outcome) values
    ('Exact boundaries and fractional days', '[2, 2, 2, 2, 2, 1]', (one -> 'buckets')::text),
    ('Store A count', '11', one ->> 'units');
  select x into one from jsonb_array_elements(d -> 'stores') x where (x ->> 'id')::integer = sb;
  insert into dist_results(label, expect, outcome) values
    ('Archived vehicle and exact window start are included', '[1, 0, 0, 0, 0, 1]', (one -> 'buckets')::text);
  select x into one from jsonb_array_elements(d -> 'stores') x where (x ->> 'id')::integer = empty_store;
  insert into dist_results(label, expect, outcome) values
    ('Empty store returns zeroes', '[0, 0, 0, 0, 0, 0]', (one -> 'buckets')::text),
    ('Empty store count', '0', one ->> 'units'),
    ('Unassigned store filter returns nothing', '[]',
      pg_temp.dist_call('authenticated', ap, format('select public.recon_completion_distribution(30, %s)', hidden_store)::text)::jsonb ->> 'stores');

  -- Correct JSON spacing isn't important; compare through jsonb text.
  update dist_results set outcome = (outcome::jsonb)::text
   where label = 'Unassigned store filter returns nothing';

  for c in select unnest(array[sa, sb, empty_store, hidden_store]) as sid loop
    m := pg_temp.dist_call('authenticated', ap, format('select public.recon_metrics(30, %s)', c.sid))::jsonb;
    d := pg_temp.dist_call('authenticated', ap, format('select public.recon_completion_distribution(30, %s)', c.sid))::jsonb;
    insert into dist_results(label, expect, outcome)
      select 'Filtered store ' || c.sid || ' matches overall recon time', m -> 'overall' ->> 'units',
             coalesce(sum((x ->> 'units')::integer), 0)::text
        from jsonb_array_elements(d -> 'stores') x;
  end loop;

  -- Longer window includes the vehicle completed just before 30 days.
  d := pg_temp.dist_call('authenticated', ap, format('select public.recon_completion_distribution(60, %s)', sa))::jsonb;
  insert into dist_results(label, expect, outcome) values
    ('60-day window includes older completion', '12', d -> 'stores' -> 0 ->> 'units');

  -- Metrics start clips earlier arrivals and excludes earlier completions.
  update private.recon_settings set metrics_start = now() - interval '3 days' where id;
  d := pg_temp.dist_call('authenticated', ap, 'select public.recon_completion_distribution(30)')::jsonb;
  m := pg_temp.dist_call('authenticated', ap, 'select public.recon_metrics(30)')::jsonb;
  select x into one from jsonb_array_elements(d -> 'stores') x where (x ->> 'id')::integer = sa;
  insert into dist_results(label, expect, outcome) values
    ('Metrics start clips durations to two days', '[11, 0, 0, 0, 0, 0]', (one -> 'buckets')::text),
    ('Clipped total matches overall recon time', m -> 'overall' ->> 'units',
      (select coalesce(sum((x ->> 'units')::integer), 0)::text from jsonb_array_elements(d -> 'stores') x));
  select x into one from jsonb_array_elements(d -> 'stores') x where (x ->> 'id')::integer = sb;
  insert into dist_results(label, expect, outcome) values
    ('Only completion after metrics start remains', '[1, 0, 0, 0, 0, 0]', (one -> 'buckets')::text);

  update private.recon_settings set metrics_start = now() where id;
  d := pg_temp.dist_call('authenticated', ap, 'select public.recon_completion_distribution(30)')::jsonb;
  insert into dist_results(label, expect, outcome)
    select 'Reset metrics start leaves no completions', '0', coalesce(sum((x ->> 'units')::integer), 0)::text
      from jsonb_array_elements(d -> 'stores') x;

  -- Single-store user and user with no stores.
  delete from public.user_stores where user_id = ap and store_id <> sb;
  d := pg_temp.dist_call('authenticated', ap, 'select public.recon_completion_distribution(30)')::jsonb;
  insert into dist_results(label, expect, outcome) values
    ('Single-store approver gets one store', sb::text,
      (select string_agg(x ->> 'id', ',') from jsonb_array_elements(d -> 'stores') x));
  delete from public.user_stores where user_id = ap;
  insert into dist_results(label, expect, outcome) values
    ('Approver without stores gets no stores', '[]',
      pg_temp.dist_call('authenticated', ap, 'select public.recon_completion_distribution(30)')::jsonb ->> 'stores');

  foreach fn in array array['public', 'private'] loop
    insert into dist_results(label, expect, outcome) values
      (fn || ': shop is denied', 'ERR 42501', pg_temp.dist_call('authenticated', sh, format('select %I.recon_completion_distribution(30)', fn))),
      (fn || ': anonymous is denied', 'ERR 42501', pg_temp.dist_call('anon', null, format('select %I.recon_completion_distribution(30)', fn))),
      (fn || ': function is read-only', 's', (select p.provolatile::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = fn and p.proname = 'recon_completion_distribution'));
  end loop;

  select count(*), coalesce(jsonb_agg(jsonb_build_object('test', label, 'expect', expect, 'got', outcome) order by seq)
         filter (where outcome is distinct from expect), '[]'::jsonb)
    into checks, failures from dist_results;
  raise exception 'RLS_RESULTS: % checks. Failures: %', checks, failures;
end
$do$;
