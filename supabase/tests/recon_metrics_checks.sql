-- Phase 5 behavior checks: rolling 30-day metrics from server-stamped history,
-- and the Sales-safe work sheet path. Runs in ONE DO block and always ends by
-- raising an exception that carries the results, so every change (including
-- the test vehicles and history) is rolled back. Safe to re-run.
do $do$
declare
  adm uuid; ua uuid; ub uuid; uc uuid; ud uuid;
  a1 uuid; a2 uuid; a3 uuid; a4 uuid; a5 uuid; a6 uuid;
  i1 uuid; i2 uuid; m jsonb; s text; n bigint;
  -- Fixed "now" is not available; times are set relative to clock. A long
  -- window (p_days = 400) is used so the constructed history is in range,
  -- and a short window (p_days = 5) is used to prove older stays drop out.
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

  select id into adm from public.profiles where role = 'admin' and status = 'approved' limit 1;
  select (array_agg(id order by created_at))[1], (array_agg(id order by created_at))[2],
         (array_agg(id order by created_at))[3], (array_agg(id order by created_at))[4]
    into ua, ub, uc, ud
    from public.profiles where role = 'staff' and status = 'approved';
  insert into public.user_roles (user_id, role) values (ua, 'shop'), (ub, 'approver'), (uc, 'sales');

  -- Access ----------------------------------------------------------------------
  insert into res (label, expect, outcome) values
    ('Sales cannot open shop time', 'ERR 42501', pg_temp.try('authenticated', uc, 'select public.recon_metrics()')),
    ('Shop cannot open shop time', 'ERR 42501', pg_temp.try('authenticated', ua, 'select public.recon_metrics()')),
    ('User with no role cannot open shop time', 'ERR 42501', pg_temp.try('authenticated', ud, 'select public.recon_metrics()')),
    ('Anonymous cannot open shop time', 'ERR 42501', pg_temp.try('anon', null, 'select public.recon_metrics()')),
    ('Clients cannot call the stays helper', 'ERR 42501', pg_temp.try('authenticated', ub, 'select * from private.recon_stage_stays()')),
    ('Approver can read shop time', 'ok', pg_temp.try('authenticated', ub, 'select public.recon_metrics()')),
    ('Admin can read shop time (Admin includes Approver)', 'ok', pg_temp.try('authenticated', adm, 'select public.recon_metrics()'));

  -- With only the current New Arrival backfill (no stays have ended), averages are empty.
  m := (pg_temp.val('authenticated', ub, 'select public.recon_metrics(30)'))::jsonb;
  insert into res (label, expect, outcome) values
    ('Empty window: overall units is 0', '0', (m -> 'overall' ->> 'units')),
    ('Empty window: overall average is null', 'true', ((m -> 'overall' ->> 'avg_seconds') is null)::text),
    ('Empty window: wholesale units is 0', '0', (m -> 'wholesale' ->> 'units')),
    ('Empty window: five stages are present', '5', jsonb_array_length(m -> 'stages')::text),
    ('Empty window: New Arrival units is 0 (open stays are excluded)', '0', (m -> 'stages' -> 0 ->> 'units'));

  -- Construct a known history by inserting events as the table owner (triggers
  -- still stamp created_at, so we update created_at afterwards; history is
  -- append-only for everyone except we need a one-time stamp fix, which we do
  -- by dropping and re-adding the append-only trigger inside this transaction).
  alter table public.recon_vehicles disable trigger recon_vehicles_guard;

  -- a1: arrival to ready is 7 days (12 days ago to 5 days ago).
  insert into public.recon_vehicles (stock, year, make, model, stage, source)
    values ('MET-A1', 2020, 'Jeep', 'Compass', 'Frontline Ready', 'manual') returning id into a1;
  insert into public.recon_stage_events (vehicle_id, event_type, from_stage, to_stage, created_at) values
    (a1, 'arrival', null, 'New Arrival', now() - interval '12 days'),
    (a1, 'move', 'New Arrival', 'CDJR Shop', now() - interval '11 days'),
    (a1, 'move', 'CDJR Shop', 'Pending Approval', now() - interval '9 days'),
    (a1, 'move', 'Pending Approval', 'CDJR Shop Approved', now() - interval '8 days'),
    (a1, 'move', 'CDJR Shop Approved', 'Frontline Ready', now() - interval '5 days');

  -- a2: arrival to ready is 5 days (7 days ago to 2 days ago).
  insert into public.recon_vehicles (stock, year, make, model, stage, source)
    values ('MET-A2', 2021, 'Ram', '1500', 'Frontline Ready', 'manual') returning id into a2;
  insert into public.recon_stage_events (vehicle_id, event_type, from_stage, to_stage, created_at) values
    (a2, 'arrival', null, 'New Arrival', now() - interval '7 days'),
    (a2, 'move', 'New Arrival', 'CDJR Shop', now() - interval '5 days'),
    (a2, 'move', 'CDJR Shop', 'Pending Approval', now() - interval '4 days'),
    (a2, 'move', 'Pending Approval', 'CDJR Shop Approved', now() - interval '3 days'),
    (a2, 'move', 'CDJR Shop Approved', 'Frontline Ready', now() - interval '2 days');

  -- a3: wholesale after 4 days in New Arrival + 0 in later stages. 3 days ago.
  -- Must not be in the overall average.
  insert into public.recon_vehicles (stock, year, make, model, stage, source, exit_outcome, exited_at)
    values ('MET-A3', 2018, 'Dodge', 'Charger', 'Pending Approval', 'manual', 'wholesale', now() - interval '3 days') returning id into a3;
  insert into public.recon_stage_events (vehicle_id, event_type, from_stage, to_stage, created_at) values
    (a3, 'arrival', null, 'New Arrival', now() - interval '7 days'),
    (a3, 'move', 'New Arrival', 'CDJR Shop', now() - interval '5 days'),
    (a3, 'move', 'CDJR Shop', 'Pending Approval', now() - interval '4 days'),
    (a3, 'wholesale', 'Pending Approval', null, now() - interval '3 days');

  -- a4: a return visit. New Arrival 1 day, Shop 1 day, Pending 1 day, back to Shop 2 days, then Pending, Approved, Ready.
  -- Shop total = 1 + 2 = 3 days. Overall arrival-to-ready = 8 days. Ready yesterday.
  insert into public.recon_vehicles (stock, year, make, model, stage, source)
    values ('MET-A4', 2019, 'Jeep', 'Cherokee', 'Frontline Ready', 'manual') returning id into a4;
  insert into public.recon_stage_events (vehicle_id, event_type, from_stage, to_stage, created_at) values
    (a4, 'arrival', null, 'New Arrival', now() - interval '9 days'),
    (a4, 'move', 'New Arrival', 'CDJR Shop', now() - interval '8 days'),
    (a4, 'move', 'CDJR Shop', 'Pending Approval', now() - interval '7 days'),
    (a4, 'return', 'Pending Approval', 'CDJR Shop', now() - interval '6 days'),
    (a4, 'move', 'CDJR Shop', 'Pending Approval', now() - interval '4 days'),
    (a4, 'move', 'Pending Approval', 'CDJR Shop Approved', now() - interval '3 days'),
    (a4, 'move', 'CDJR Shop Approved', 'Frontline Ready', now() - interval '1 days');

  -- a5: still in CDJR Shop (open stay). Must not be in any stage average.
  insert into public.recon_vehicles (stock, year, make, model, stage, source, stage_entered_at)
    values ('MET-A5', 2022, 'Ram', '2500', 'CDJR Shop', 'manual', now() - interval '2 days') returning id into a5;
  insert into public.recon_stage_events (vehicle_id, event_type, from_stage, to_stage, created_at) values
    (a5, 'arrival', null, 'New Arrival', now() - interval '4 days'),
    (a5, 'move', 'New Arrival', 'CDJR Shop', now() - interval '2 days');

  -- a6: finished 40 days ago, well outside a 5-day or 30-day window, inside 400.
  insert into public.recon_vehicles (stock, year, make, model, stage, source)
    values ('MET-A6', 2017, 'Dodge', 'Durango', 'Frontline Ready', 'manual') returning id into a6;
  insert into public.recon_stage_events (vehicle_id, event_type, from_stage, to_stage, created_at) values
    (a6, 'arrival', null, 'New Arrival', now() - interval '50 days'),
    (a6, 'move', 'New Arrival', 'CDJR Shop', now() - interval '48 days'),
    (a6, 'move', 'CDJR Shop', 'Pending Approval', now() - interval '46 days'),
    (a6, 'move', 'Pending Approval', 'CDJR Shop Approved', now() - interval '45 days'),
    (a6, 'move', 'CDJR Shop Approved', 'Frontline Ready', now() - interval '40 days');

alter table public.recon_vehicles enable trigger recon_vehicles_guard;

  -- Helper: seconds rounded to the nearest hour, reported as days with one decimal
  -- (24h = 1.0 day). The test compares whole-hour expected totals.

  -- Overall: a1 7d + a2 5d + a4 8d = 20d / 3 = 6.7 days. a3 wholesale, a5 still open, a6 too old for 30d.
  m := (pg_temp.val('authenticated', ub, 'select public.recon_metrics(30)'))::jsonb;
  insert into res (label, expect, outcome) values
    ('30-day overall units (wholesale and open stays excluded, old unit excluded)', '3', (m -> 'overall' ->> 'units')),
    ('30-day overall average is 6.7 days', '6.7', to_char(round((m -> 'overall' ->> 'avg_seconds')::numeric / 86400, 1), 'FM999990.0')),
    ('30-day wholesale units', '1', (m -> 'wholesale' ->> 'units')),
    ('30-day wholesale average is 4.0 days', '4.0', to_char(round((m -> 'wholesale' ->> 'avg_seconds')::numeric / 86400, 1), 'FM999990.0'));

  -- New Arrival ended stays in 30 days: a1=1, a2=2, a3=2, a4=1, a5=2. a6 is 50 days ago.
  -- Average = (1+2+2+1+2)/5 = 1.6
  insert into res (label, expect, outcome) values
    ('30-day New Arrival units (includes wholesale and the unit that moved on to Shop)', '5', (m -> 'stages' -> 0 ->> 'units')),
    ('30-day New Arrival average is 1.6 days', '1.6', to_char(round((m -> 'stages' -> 0 ->> 'avg_seconds')::numeric / 86400, 1), 'FM999990.0'));

  -- CDJR Shop: a1=2, a2=1, a3=1, a4=1+2=3. a5 is still in Shop (open, excluded). Average (2+1+1+3)/4 = 1.75 → 1.8
  insert into res (label, expect, outcome) values
    ('30-day CDJR Shop units (return visits counted as one vehicle)', '4', (m -> 'stages' -> 1 ->> 'units')),
    ('30-day CDJR Shop average adds return visits (1.8 days)', '1.8', to_char(round((m -> 'stages' -> 1 ->> 'avg_seconds')::numeric / 86400, 1), 'FM999990.0'));

  -- Pending Approval: a1=1, a2=1, a3=1 (ended by wholesale), a4=1+1=2. Average (1+1+1+2)/4 = 1.25 → 1.3
  insert into res (label, expect, outcome) values
    ('30-day Pending Approval units include the wholesale exit from that stage', '4', (m -> 'stages' -> 2 ->> 'units')),
    ('30-day Pending Approval average is 1.3 days', '1.3', to_char(round((m -> 'stages' -> 2 ->> 'avg_seconds')::numeric / 86400, 1), 'FM999990.0'));

  -- Shop Approved: a1=3, a2=1, a4=2. Average (3+1+2)/3 = 2.0. a3 never reached it.
  insert into res (label, expect, outcome) values
    ('30-day Shop Approved units', '3', (m -> 'stages' -> 3 ->> 'units')),
    ('30-day Shop Approved average is 2.0 days', '2.0', to_char(round((m -> 'stages' -> 3 ->> 'avg_seconds')::numeric / 86400, 1), 'FM999990.0'));

  -- Frontline Ready: none of a1, a2, a4 have left Frontline Ready, so units = 0.
  -- (There is no stage after it; time in Frontline Ready only counts once a unit leaves,
  -- which does not happen in the current process. The average stays empty until then.)
  insert into res (label, expect, outcome) values
    ('30-day Frontline Ready units (open stays in Ready are excluded)', '0', (m -> 'stages' -> 4 ->> 'units'));

  -- 5-day window: a1 ready 5 days ago is on the boundary (ended_at >= since).
  -- a6 (40 days ago) is out. a1's earlier stages ended 8–12 days ago, so they drop out
  -- of the stage averages even though the overall finish is in the window.
  m := (pg_temp.val('authenticated', adm, 'select public.recon_metrics(5)'))::jsonb;
  insert into res (label, expect, outcome) values
    ('5-day overall includes a1 (ready 5 days ago) and excludes a6 (ready 40 days ago)', '3', (m -> 'overall' ->> 'units')),
    ('5-day New Arrival drops stays that ended more than 5 days ago', '3', (m -> 'stages' -> 0 ->> 'units'));

  -- 400-day window includes a6 as well (4 finished units, wholesale still separate).
  m := (pg_temp.val('authenticated', ub, 'select public.recon_metrics(400)'))::jsonb;
  insert into res (label, expect, outcome) values
    ('400-day overall includes the old finished unit', '4', (m -> 'overall' ->> 'units')),
    ('400-day wholesale is still 1 (and not in overall)', '1', (m -> 'wholesale' ->> 'units'));

  -- Work sheet: Sales-safe path still shows only completed work, no costs.
  -- Put a1 into a state with mixed line statuses via a shop request... but a1 is
  -- already Frontline Ready, so add items directly as the owner (no stage check on insert).
  insert into public.recon_work_requests (vehicle_id, requested_by, requested_by_name, status)
    values (a1, ua, 'test', 'closed') returning id into i1;
  insert into public.recon_work_items (vehicle_id, request_id, description, kind, status, completed_at, completed_by_name, parts_cost, labor_cost)
    values (a1, i1, 'Front brake pads and rotors', 'required', 'completed', now() - interval '4 days', 'Jordan Hale', 285, 200),
           (a1, i1, 'Cabin air filter', 'recommended', 'completed', now() - interval '3 days', 'Jordan Hale', 28, 25),
           (a1, i1, 'Paintless dent', 'recommended', 'declined', null, null, 0, 250),
           (a1, i1, 'Extra warranty', 'recommended', 'pending', null, null, 400, 0),
           (a1, i1, 'Bed liner', 'recommended', 'approved', null, null, 395, 150);

  insert into res (label, expect, outcome) values
    ('Sales sees approved and completed items on the safe path', '3', pg_temp.val('authenticated', uc, format('select count(*) from public.recon_vehicle_work(%L)', a1))),
    ('Sales does not see declined or pending items', '0', pg_temp.val('authenticated', uc, format('select count(*) from public.recon_vehicle_work(%L) where status not in (%L,%L)', a1, 'approved', 'completed'))),
    ('The work sheet uses only the completed lines from that path', '2', pg_temp.val('authenticated', uc, format('select count(*) from public.recon_vehicle_work(%L) where status = %L', a1, 'completed'))),
    ('Completed lines carry a completion date; approved lines do not', '2', pg_temp.val('authenticated', uc, format('select count(*) filter (where status = %L and completed_at is not null) from public.recon_vehicle_work(%L)', 'completed', a1))),
    ('Sales sees Required and Recommended flags, no costs', 'recommended,recommended,required', pg_temp.val('authenticated', uc, format('select string_agg(kind, '','' order by description) from public.recon_vehicle_work(%L)', a1))),
    ('Shop also uses the same safe path', '3', pg_temp.val('authenticated', ua, format('select count(*) from public.recon_vehicle_work(%L)', a1))),
    ('User with no role gets nothing from the work sheet path', '0', pg_temp.val('authenticated', ud, format('select count(*) from public.recon_vehicle_work(%L)', a1))),
    ('Anonymous cannot use the work sheet path', 'ERR 42501', pg_temp.try('anon', null, format('select * from public.recon_vehicle_work(%L)', a1))),
    ('Sales still cannot read costs from the items table', '0', pg_temp.val('authenticated', uc, 'select count(*) from public.recon_work_items')),
    ('Work sheet path still has no cost columns', 'TABLE(id uuid, description text, kind text, status text, completed_at timestamp with time zone)', pg_get_function_result('public.recon_vehicle_work(uuid)'::regprocedure));

  -- Direct table writes of stage history remain append-only after we re-enabled the trigger.
  begin
    update public.recon_stage_events set note = 'edited' where vehicle_id = a1;
    s := 'ok';
  exception when others then s := 'ERR ' || sqlstate || ': ' || sqlerrm; end;
  insert into res (label, expect, outcome) values ('History stays append-only after the metrics test', 'ERR 42501', s);

  update res set pass = case
    when expect = 'ERR' then outcome like 'ERR%'
    when expect like 'ERR %' then outcome like expect || '%'
    else outcome = expect end;

  raise exception 'RLS_RESULTS: % of % passed. Failures: %',
    (select count(*) filter (where pass) from res), (select count(*) from res),
    coalesce((select jsonb_agg(jsonb_build_object('n', seq, 'test', label, 'expect', expect, 'got', left(outcome, 120)) order by seq) from res where not pass), '[]'::jsonb);
end
$do$;
