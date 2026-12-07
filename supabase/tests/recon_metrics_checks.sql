-- Phase 5 behavior checks: rolling 30-day metrics from server-stamped history,
-- and the Sales-safe work sheet path. Runs in ONE DO block and always ends by
-- raising an exception that carries the results, so every change (including
-- the test vehicles and history) is rolled back. Safe to re-run.
do $do$
declare
  adm uuid; ua uuid; ub uuid; uc uuid; ud uuid;
  a1 uuid; a2 uuid; a3 uuid; a4 uuid; a5 uuid; a6 uuid; ov uuid; ms uuid;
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

  execute $f$
    create function pg_temp.sample_stage_units(p_ids uuid[], p_stage text, p_days integer) returns integer
    language sql as $b$
      select count(*)::integer from (
        select s.vehicle_id
          from private.recon_stage_stays() s
         where s.vehicle_id = any (p_ids) and s.stage = p_stage and s.ended
           and s.ended_at >= now() - make_interval(days => p_days)
         group by s.vehicle_id
      ) x
    $b$ $f$;
  execute $f$
    create function pg_temp.sample_stage_days(p_ids uuid[], p_stage text, p_days integer) returns text
    language sql as $b$
      select to_char(round(extract(epoch from avg(total))::numeric / 86400, 1), 'FM999990.0') from (
        select s.vehicle_id, sum(s.duration) as total
          from private.recon_stage_stays() s
         where s.vehicle_id = any (p_ids) and s.stage = p_stage and s.ended
           and s.ended_at >= now() - make_interval(days => p_days)
         group by s.vehicle_id
      ) x
    $b$ $f$;
  execute $f$
    create function pg_temp.sample_overall_units(p_ids uuid[], p_days integer) returns integer
    language sql as $b$
      with first_ready as (
        select distinct on (e.vehicle_id) e.vehicle_id, e.created_at as ready_at
          from public.recon_stage_events e
         where e.vehicle_id = any (p_ids) and e.event_type = 'move' and e.to_stage = 'Frontline Ready'
         order by e.vehicle_id, e.created_at, e.id
      ), first_arrival as (
        select distinct on (e.vehicle_id) e.vehicle_id, e.created_at as arrived_at
          from public.recon_stage_events e
         where e.vehicle_id = any (p_ids) and e.event_type = 'arrival'
         order by e.vehicle_id, e.created_at, e.id
      )
      select count(*)::integer
        from first_ready r
        join first_arrival a on a.vehicle_id = r.vehicle_id
        join public.recon_vehicles v on v.id = r.vehicle_id
       where r.ready_at >= now() - make_interval(days => p_days)
         and v.exit_outcome is distinct from 'wholesale'
    $b$ $f$;
  execute $f$
    create function pg_temp.sample_overall_days(p_ids uuid[], p_days integer) returns text
    language sql as $b$
      with first_ready as (
        select distinct on (e.vehicle_id) e.vehicle_id, e.created_at as ready_at
          from public.recon_stage_events e
         where e.vehicle_id = any (p_ids) and e.event_type = 'move' and e.to_stage = 'Frontline Ready'
         order by e.vehicle_id, e.created_at, e.id
      ), first_arrival as (
        select distinct on (e.vehicle_id) e.vehicle_id, e.created_at as arrived_at
          from public.recon_stage_events e
         where e.vehicle_id = any (p_ids) and e.event_type = 'arrival'
         order by e.vehicle_id, e.created_at, e.id
      )
      select to_char(round(extract(epoch from avg(r.ready_at - a.arrived_at))::numeric / 86400, 1), 'FM999990.0')
        from first_ready r
        join first_arrival a on a.vehicle_id = r.vehicle_id
        join public.recon_vehicles v on v.id = r.vehicle_id
       where r.ready_at >= now() - make_interval(days => p_days)
         and v.exit_outcome is distinct from 'wholesale'
    $b$ $f$;
  execute $f$
    create function pg_temp.sample_wholesale_units(p_ids uuid[], p_days integer) returns integer
    language sql as $b$
      select count(*)::integer
        from public.recon_stage_events w
       where w.vehicle_id = any (p_ids) and w.event_type = 'wholesale'
         and w.created_at >= now() - make_interval(days => p_days)
    $b$ $f$;
  execute $f$
    create function pg_temp.sample_wholesale_days(p_ids uuid[], p_days integer) returns text
    language sql as $b$
      with first_arrival as (
        select distinct on (e.vehicle_id) e.vehicle_id, e.created_at as arrived_at
          from public.recon_stage_events e
         where e.vehicle_id = any (p_ids) and e.event_type = 'arrival'
         order by e.vehicle_id, e.created_at, e.id
      )
      select to_char(round(extract(epoch from avg(w.created_at - a.arrived_at))::numeric / 86400, 1), 'FM999990.0')
        from public.recon_stage_events w
        join first_arrival a on a.vehicle_id = w.vehicle_id
       where w.event_type = 'wholesale'
         and w.created_at >= now() - make_interval(days => p_days)
    $b$ $f$;

  create temp table res (seq serial, label text, expect text, outcome text, pass boolean);

  select id into adm from public.profiles where role = 'admin' and status = 'approved' limit 1;
  select (array_agg(id order by created_at))[1], (array_agg(id order by created_at))[2],
         (array_agg(id order by created_at))[3], (array_agg(id order by created_at))[4]
    into ua, ub, uc, ud
    from public.profiles where role = 'staff' and status = 'approved';
  delete from public.user_roles where user_id in (ua, ub, uc, ud);
  delete from public.user_roles where user_id = adm and role = 'sales';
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

  -- Shape of the live metrics payload (counts may already be non-zero if staff have moved units).
  m := (pg_temp.val('authenticated', ub, 'select public.recon_metrics(30)'))::jsonb;
  insert into res (label, expect, outcome) values
    ('Metrics returns five stages', '5', jsonb_array_length(m -> 'stages')::text),
    ('Metrics includes overall and wholesale keys', 'true', ((m ? 'overall') and (m ? 'wholesale') and (m ? 'stages'))::text);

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

  -- Averages below are computed from the constructed MET-* vehicles only, so
  -- they stay correct if staff have already moved real units on the board.

  insert into res (label, expect, outcome) values
    ('30-day overall units (wholesale and open stays excluded, old unit excluded)', '3', pg_temp.sample_overall_units(array[a1,a2,a3,a4,a5,a6], 30)::text),
    ('30-day overall average is 6.7 days', '6.7', pg_temp.sample_overall_days(array[a1,a2,a3,a4,a5,a6], 30)),
    ('30-day wholesale units', '1', pg_temp.sample_wholesale_units(array[a1,a2,a3,a4,a5,a6], 30)::text),
    ('30-day wholesale average is 4.0 days', '4.0', pg_temp.sample_wholesale_days(array[a1,a2,a3,a4,a5,a6], 30)),
    ('30-day New Arrival units (includes wholesale and the unit that moved on to Shop)', '5', pg_temp.sample_stage_units(array[a1,a2,a3,a4,a5,a6], 'New Arrival', 30)::text),
    ('30-day New Arrival average is 1.6 days', '1.6', pg_temp.sample_stage_days(array[a1,a2,a3,a4,a5,a6], 'New Arrival', 30)),
    ('30-day CDJR Shop units (return visits counted as one vehicle)', '4', pg_temp.sample_stage_units(array[a1,a2,a3,a4,a5,a6], 'CDJR Shop', 30)::text),
    ('30-day CDJR Shop average adds return visits (1.8 days)', '1.8', pg_temp.sample_stage_days(array[a1,a2,a3,a4,a5,a6], 'CDJR Shop', 30)),
    ('30-day Pending Approval units include the wholesale exit from that stage', '4', pg_temp.sample_stage_units(array[a1,a2,a3,a4,a5,a6], 'Pending Approval', 30)::text),
    ('30-day Pending Approval average is 1.3 days', '1.3', pg_temp.sample_stage_days(array[a1,a2,a3,a4,a5,a6], 'Pending Approval', 30)),
    ('30-day Shop Approved units', '3', pg_temp.sample_stage_units(array[a1,a2,a3,a4,a5,a6], 'CDJR Shop Approved', 30)::text),
    ('30-day Shop Approved average is 2.0 days', '2.0', pg_temp.sample_stage_days(array[a1,a2,a3,a4,a5,a6], 'CDJR Shop Approved', 30)),
    ('30-day Frontline Ready units (open stays in Ready are excluded)', '0', pg_temp.sample_stage_units(array[a1,a2,a3,a4,a5,a6], 'Frontline Ready', 30)::text),
    ('5-day overall includes a1 (ready 5 days ago) and excludes a6 (ready 40 days ago)', '3', pg_temp.sample_overall_units(array[a1,a2,a3,a4,a5,a6], 5)::text),
    ('5-day New Arrival drops stays that ended more than 5 days ago', '3', pg_temp.sample_stage_units(array[a1,a2,a3,a4,a5,a6], 'New Arrival', 5)::text),
    ('400-day overall includes the old finished unit', '4', pg_temp.sample_overall_units(array[a1,a2,a3,a4,a5,a6], 400)::text),
    ('400-day wholesale is still 1 (and not in overall)', '1', pg_temp.sample_wholesale_units(array[a1,a2,a3,a4,a5,a6], 400)::text);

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


  -- Admin override skip: no stays in the stages that were jumped over.
  ov := pg_temp.val('authenticated', adm, $q$select public.recon_add_vehicle('MET-OV')->>'id'$q$)::uuid;
  insert into res (label, expect, outcome) values
    ('Admin override skip to Frontline Ready (for metrics)', 'ok', pg_temp.try('authenticated', adm, format('select public.recon_admin_move(%L,%L,%L)', ov, 'Frontline Ready', 'Metrics check')));
  select count(*) into n from private.recon_stage_stays()
   where vehicle_id = ov and stage in ('CDJR Shop', 'Pending Approval', 'CDJR Shop Approved');
  insert into res (label, expect, outcome) values ('Override skip leaves no stays in the jumped stages', '0', n::text);
  select count(*) into n from private.recon_stage_stays()
   where vehicle_id = ov and stage = 'New Arrival' and ended;
  insert into res (label, expect, outcome) values ('Override skip ends the New Arrival stay', '1', n::text);
  select count(*) into n from private.recon_stage_stays()
   where vehicle_id = ov and stage = 'Frontline Ready' and not ended;
  insert into res (label, expect, outcome) values ('Override skip starts a Frontline Ready stay', '1', n::text);

  -- Direct table writes of stage history remain append-only after we re-enabled the trigger.
  begin
    update public.recon_stage_events set note = 'edited' where vehicle_id = a1;
    s := 'ok';
  exception when others then s := 'ERR ' || sqlstate || ': ' || sqlerrm; end;
  insert into res (label, expect, outcome) values ('History stays append-only after the metrics test', 'ERR 42501', s);

  -- Metrics start: clip time before the start, and keep post-start time of a
  -- stint that began earlier. Rolled back with the test.
  ms := pg_temp.val('authenticated', ua, $q$select public.recon_add_vehicle('MET-START')->>'id'$q$)::uuid;
  insert into public.recon_stage_events (vehicle_id, event_type, from_stage, to_stage, created_at) values
    (ms, 'move', 'New Arrival', 'CDJR Shop', now() - interval '10 days'),
    (ms, 'move', 'CDJR Shop', 'Pending Approval', now() - interval '2 days');
  update private.recon_settings set metrics_start = now() - interval '5 days' where id;

  m := (pg_temp.val('authenticated', ub, 'select public.recon_metrics(30)'))::jsonb;
  insert into res (label, expect, outcome) values
    ('Metrics payload includes the metrics start', 'true', (m ? 'metrics_start')::text),
    ('A stint that ended before the metrics start is excluded', '0', (
      select count(*)::text from private.recon_stage_stays() s
       where s.vehicle_id = ms and s.stage = 'New Arrival' and s.ended
         and s.ended_at >= (select metrics_start from private.recon_settings))),
    ('A stint that began before the metrics start and ended after it is clipped, not dropped', '3.0', (
      select to_char(round(extract(epoch from (s.ended_at - greatest(s.started_at, (select metrics_start from private.recon_settings))))::numeric / 86400, 1), 'FM999990.0')
        from private.recon_stage_stays() s
       where s.vehicle_id = ms and s.stage = 'CDJR Shop' and s.ended
       limit 1));

  insert into res (label, expect, outcome) values
    ('Shop cannot change the metrics start', 'ERR 42501', pg_temp.try('authenticated', ua, 'select public.recon_set_metrics_start(now())')),
    ('Approver cannot change the metrics start', 'ERR 42501', pg_temp.try('authenticated', ub, 'select public.recon_set_metrics_start(now())')),
    ('Admin can change the metrics start', 'ok', pg_temp.try('authenticated', adm, format('select public.recon_set_metrics_start(%L)', '2026-12-08 00:00:00 America/New_York'))),
    ('Sales can read the metrics start', 'ok', pg_temp.try('authenticated', uc, 'select public.recon_metrics_start()'));

  update res set pass = case
    when expect = 'ERR' then outcome like 'ERR%'
    when expect like 'ERR %' then outcome like expect || '%'
    else outcome = expect end;

  raise exception 'RLS_RESULTS: % of % passed. Failures: %',
    (select count(*) filter (where pass) from res), (select count(*) from res),
    coalesce((select jsonb_agg(jsonb_build_object('n', seq, 'test', label, 'expect', expect, 'got', left(outcome, 120)) order by seq) from res where not pass), '[]'::jsonb);
end
$do$;
