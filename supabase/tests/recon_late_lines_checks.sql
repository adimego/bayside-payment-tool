-- Lines added later and re-sent approval requests.
-- Runs in ONE DO block and always ends by raising an exception that carries the results,
-- so everything it does (including queued notification requests) is rolled back. Safe to re-run.
do $do$
declare
  adm uuid; ua uuid; ub uuid; uc uuid; ud uuid;
  vfr uuid; vpa uuid; vws uuid; vsh uuid; vford uuid;
  i1 uuid; i2 uuid; i3 uuid; iold uuid;
  q0 bigint; q1 bigint; s text; body jsonb;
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
  insert into public.user_roles (user_id, role) values (ua, 'shop'), (ua, 'approver'), (ub, 'approver'), (uc, 'sales'), (ud, 'shop');
  delete from public.user_stores where user_id in (ua, ub, uc, ud);
  insert into public.user_stores (user_id, store_id) values (ua, 1), (ub, 1), (ub, 2), (uc, 2), (ud, 2);

  -- Vehicles: Frontline Ready, Pending Approval, Wholesale, CDJR Shop (CDJR VA), and a Ford Frontline unit.
  vfr := pg_temp.val('authenticated', ua, $q$select public.recon_add_vehicle('LL-FR')->>'id'$q$)::uuid;
  vpa := pg_temp.val('authenticated', ua, $q$select public.recon_add_vehicle('LL-PA')->>'id'$q$)::uuid;
  vws := pg_temp.val('authenticated', ua, $q$select public.recon_add_vehicle('LL-WS')->>'id'$q$)::uuid;
  vsh := pg_temp.val('authenticated', ua, $q$select public.recon_add_vehicle('LL-SH')->>'id'$q$)::uuid;
  vford := pg_temp.val('authenticated', ud, $q$select public.recon_add_vehicle('LL-FORD', null, null, null, null, null, 2)->>'id'$q$)::uuid;

  perform pg_temp.try('authenticated', ua, format('select public.recon_move_stage(%L,%L)', vfr, 'CDJR Shop'));
  perform pg_temp.try('authenticated', ua, format('select public.recon_add_item(%L,%L,%L,100,50)', vfr, 'Brakes', 'required'));
  perform pg_temp.try('authenticated', ua, format('select public.recon_move_stage(%L,%L)', vfr, 'Pending Approval'));
  perform pg_temp.try('authenticated', ub, format('select public.recon_decide_all(%L,%L)', vfr, 'approved'));
  perform pg_temp.try('authenticated', ua, format('select public.recon_complete_all(%L)', vfr));
  perform pg_temp.try('authenticated', ua, format('select public.recon_move_stage(%L,%L)', vfr, 'Frontline Ready'));

  perform pg_temp.try('authenticated', ua, format('select public.recon_move_stage(%L,%L)', vpa, 'CDJR Shop'));
  perform pg_temp.try('authenticated', ua, format('select public.recon_add_item(%L,%L,%L,10,10)', vpa, 'Oil change', 'recommended'));
  perform pg_temp.try('authenticated', ua, format('select public.recon_move_stage(%L,%L)', vpa, 'Pending Approval'));

  perform pg_temp.try('authenticated', ua, format('select public.recon_move_stage(%L,%L)', vsh, 'CDJR Shop'));
  perform pg_temp.try('authenticated', adm, format('select public.recon_admin_move(%L,%L,%L)', vws, 'Wholesale', 'Test'));

  insert into res (label, expect, outcome) values
    ('Setup: LL-FR is Frontline Ready', 'Frontline Ready', (select stage from public.recon_vehicles where id = vfr)),
    ('Setup: the original Frontline line was sent for approval earlier', 'true', (select bool_and(approval_sent_at is not null and not added_later)::text from public.recon_work_items where vehicle_id = vfr));

  -- Who and where --------------------------------------------------------------------------
  insert into res (label, expect, outcome) values
    ('Shop adds a line to a Frontline Ready vehicle', 'true', pg_temp.val('authenticated', ua, format($q$select (public.recon_add_item(%L,'Cabin filter','recommended',200,100) ->> 'added_later')$q$, vfr)));
  insert into res (label, expect, outcome) values
    ('The new line is pending and marked Added later', 'pending/true/true', (select status || '/' || added_later || '/' || (approval_sent_at is null) from public.recon_work_items where vehicle_id = vfr and description = 'Cabin filter')),
    ('The vehicle stays Frontline Ready', 'Frontline Ready', (select stage from public.recon_vehicles where id = vfr)),
    ('History logs Line added by the Shop user', '1', (select count(*)::text from public.recon_stage_events where vehicle_id = vfr and event_type = 'line_added' and actor_id = ua and note = 'Cabin filter')),
    ('Sales cannot add a line', 'ERR 42501', pg_temp.try('authenticated', uc, format('select public.recon_add_item(%L,%L,%L,1,1)', vfr, 'Nope', 'recommended'))),
    ('A line cannot be added to a Wholesale vehicle', 'ERR 23514', pg_temp.try('authenticated', ua, format('select public.recon_add_item(%L,%L,%L,1,1)', vws, 'Nope', 'recommended'))),
    ('A CDJR VA Shop user cannot add a line to a Ford vehicle', 'ERR 42501', pg_temp.try('authenticated', ua, format('select public.recon_add_item(%L,%L,%L,1,1)', vford, 'Nope', 'recommended'))),
    ('A line added in CDJR Shop is not Added later', 'false', pg_temp.val('authenticated', ua, format($q$select (public.recon_add_item(%L,'Wipers','recommended',5,5) ->> 'added_later')$q$, vsh)));
  update public.recon_vehicles set archived_at = now() where id = vsh;
  insert into res (label, expect, outcome) values
    ('A line cannot be added to an archived vehicle', 'ERR 23514', pg_temp.try('authenticated', ua, format('select public.recon_add_item(%L,%L,%L,1,1)', vsh, 'Nope', 'recommended')));

  -- Two more lines, then one batched request ------------------------------------------------
  perform pg_temp.try('authenticated', ua, format('select public.recon_add_item(%L,%L,%L,20,30)', vfr, 'Wiper blades', 'recommended'));
  perform pg_temp.try('authenticated', ua, format('select public.recon_add_item(%L,%L,%L,0,40)', vfr, 'Alignment', 'recommended'));
  select count(*) into q0 from net.http_request_queue where url like '%notify-pending-approval';
  insert into res (label, expect, outcome) values
    ('Approver cannot send an approval request (Shop and Admin only)', 'ERR 42501', pg_temp.try('authenticated', ub, format('select public.recon_send_approval_request(%L)', vfr))),
    ('Sales cannot send an approval request', 'ERR 42501', pg_temp.try('authenticated', uc, format('select public.recon_send_approval_request(%L)', vfr))),
    ('An approver cannot decide a late line before it is sent', 'ERR 23514', pg_temp.try('authenticated', ub, format($q$select public.recon_decide_item((select id from public.recon_work_items where vehicle_id = %L and description = 'Alignment'), 'approved')$q$, vfr))),
    ('Shop sends one approval request for the three new lines', '3', pg_temp.val('authenticated', ua, format($q$select public.recon_send_approval_request(%L) ->> 'sent'$q$, vfr)));
  select count(*) into q1 from net.http_request_queue where url like '%notify-pending-approval';
  insert into res (label, expect, outcome) values
    ('Adding three lines and sending once queues one alert', '1', (q1 - q0)::text),
    ('The vehicle is still Frontline Ready after the request', 'Frontline Ready', (select stage from public.recon_vehicles where id = vfr)),
    ('History logs Approval request re-sent by the Shop user', '1', (select count(*)::text from public.recon_stage_events where vehicle_id = vfr and event_type = 'approval_resent' and actor_id = ua)),
    ('The three new lines are marked sent', '3', (select count(*)::text from public.recon_work_items where vehicle_id = vfr and added_later and approval_sent_at is not null)),
    ('Sending again with nothing new is refused', 'ERR 23514', pg_temp.try('authenticated', ua, format('select public.recon_send_approval_request(%L)', vfr)));

  select convert_from(r.body, 'UTF8')::jsonb into body from net.http_request_queue r
   where r.url like '%notify-pending-approval' order by r.id desc limit 1;
  insert into res (label, expect, outcome) values
    ('The alert says it is a re-sent request and lists the three new lines with amounts', 'true/3/390', (body ->> 'resent') || '/' || jsonb_array_length(body -> 'new_lines') || '/' || (select sum((x ->> 'amount')::numeric)::int from jsonb_array_elements(body -> 'new_lines') x)),
    ('The alert carries the unchanged current stage', 'Frontline Ready', body ->> 'current_stage'),
    ('The re-sent approval alert carries no texts list', 'false', (body ? 'texts')::text),
    ('The re-sent approval alert goes to email recipients only', 'true', (jsonb_array_length(coalesce(body -> 'emails', '[]'::jsonb)) > 0)::text),
    ('No queued recon alert contains a carrier gateway address', '0', (
      select count(*)::text from net.http_request_queue r
       where r.url like '%notify-pending-approval'
         and convert_from(r.body, 'utf8') ~* '@(vtext\.com|vzwpix\.com|tmomail\.net|txt\.att\.net|mms\.att\.net|messaging\.sprintpcs\.com|pm\.sprint\.com|email\.uscc\.net|mms\.cricketwireless\.net|msg\.fi\.google\.com|mymetropcs\.com)'));

  -- Decisions on late lines -----------------------------------------------------------------
  insert into res (label, expect, outcome) values
    ('An approver approves one late line while the vehicle stays Frontline Ready', 'approved', pg_temp.val('authenticated', ub, format($q$select public.recon_decide_item((select id from public.recon_work_items where vehicle_id = %L and description = 'Cabin filter'), 'approved') ->> 'status'$q$, vfr))),
    ('Deciding a late line does not move the vehicle', 'Frontline Ready', (select stage from public.recon_vehicles where id = vfr)),
    ('Approve all covers just the remaining pending late lines', '2', pg_temp.val('authenticated', ub, format($q$select public.recon_decide_all(%L, 'approved') ->> 'decided'$q$, vfr)));
  insert into res (label, expect, outcome) values
    ('The vehicle is still Frontline Ready after Approve all', 'Frontline Ready', (select stage from public.recon_vehicles where id = vfr)),
    ('Totals include the new lines (recommended 150 + 390)', '540', (select sum(parts_cost + labor_cost)::int::text from public.recon_work_items where vehicle_id = vfr)),
    ('Approved total includes the new approved lines', '540', (select sum(parts_cost + labor_cost)::int::text from public.recon_work_items where vehicle_id = vfr and status in ('approved', 'completed')));

  -- Lines added while the vehicle is in Pending Approval ------------------------------------
  insert into res (label, expect, outcome) values
    ('Shop adds a line while the vehicle is in Pending Approval', 'true', pg_temp.val('authenticated', ua, format($q$select (public.recon_add_item(%L,'Battery','required',80,20) ->> 'added_later')$q$, vpa)));
  insert into res (label, expect, outcome) values
    ('The Pending Approval line joins the open request', '2', (select count(*)::text from public.recon_work_items i join public.recon_work_requests r on r.id = i.request_id where i.vehicle_id = vpa and r.status = 'open')),
    ('Decline all declines every pending line, old and new', '2', pg_temp.val('authenticated', ub, format($q$select public.recon_decide_all(%L, 'declined') ->> 'decided'$q$, vpa)));

  update res set pass = case
    when expect = 'ERR' then outcome like 'ERR%'
    when expect like 'ERR %' then outcome like expect || '%'
    else outcome = expect end;

  raise exception 'RLS_RESULTS: % of % passed. Failures: %',
    (select count(*) filter (where pass) from res), (select count(*) from res),
    coalesce((select jsonb_agg(jsonb_build_object('n', seq, 'test', label, 'expect', expect, 'got', left(outcome, 160)) order by seq) from res where not pass), '[]'::jsonb);
end
$do$;
