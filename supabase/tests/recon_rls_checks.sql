-- Behavior checks for the recon portal. Runs inside ONE DO block and always ends
-- by raising an exception that carries the results, so every change it makes
-- (roles, test vehicles, requests, approvals) is rolled back. Safe to re-run.
-- It impersonates existing approved staff by setting the JWT claims for a role,
-- exactly how PostgREST does it. No emails or secrets are read or printed.
do $do$
declare
  adm uuid; ua uuid; ub uuid; uc uuid; ud uuid;
  v1 uuid; v2 uuid; v3 uuid; v4 uuid; v5 uuid; isaved uuid;
  r2 uuid; r3 uuid; i1 uuid; i2 uuid; i3 uuid; i4 uuid;
  s text; n bigint; a_by uuid; a_at timestamptz; sync jsonb; roles_after text[]; prole text;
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

  delete from public.user_roles where user_id in (ua, ub, uc, ud);
  delete from public.user_roles where user_id = adm and role = 'sales';
  insert into public.user_roles (user_id, role) values (ua, 'shop'), (ub, 'approver'), (uc, 'sales');

  v1 := pg_temp.val('authenticated', ua, $q$select public.recon_add_vehicle('RLS-1', null, 2024, 'Ram', '1500', 'Tradesman')->>'id'$q$)::uuid;
  v2 := pg_temp.val('authenticated', ua, $q$select public.recon_add_vehicle('RLS-2', null, 2023, 'Jeep', 'Wrangler', 'Sport')->>'id'$q$)::uuid;
  v3 := pg_temp.val('authenticated', ua, $q$select public.recon_add_vehicle('RLS-3', null, 2022, 'Dodge', 'Durango', 'SXT')->>'id'$q$)::uuid;
  v4 := pg_temp.val('authenticated', ua, $q$select public.recon_add_vehicle('RLS-4', null, 2021, 'Chrysler', '300', 'Touring')->>'id'$q$)::uuid;

  -- v2: Pending Approval with two pending lines. v3: Pending Approval with every line declined.
  update public.recon_vehicles set stage = 'CDJR Shop' where id in (v2, v3);
  update public.recon_vehicles set stage = 'Pending Approval' where id in (v2, v3);
  insert into public.recon_work_requests (vehicle_id, requested_by, requested_by_name) values (v2, ua, 'test') returning id into r2;
  insert into public.recon_work_requests (vehicle_id, requested_by, requested_by_name) values (v3, ua, 'test') returning id into r3;
  insert into public.recon_work_items (vehicle_id, request_id, description, kind, parts_cost, labor_cost)
    values (v2, r2, 'Test brakes', 'required', 100, 50) returning id into i1;
  insert into public.recon_work_items (vehicle_id, request_id, description, kind, parts_cost, labor_cost)
    values (v2, r2, 'Test tires', 'recommended', 400, 80) returning id into i2;
  insert into public.recon_work_items (vehicle_id, request_id, description, kind, status)
    values (v3, r3, 'Test dent', 'recommended', 'declined') returning id into i3;
  insert into public.recon_work_items (vehicle_id, request_id, description, kind, status)
    values (v3, r3, 'Test paint', 'recommended', 'declined') returning id into i4;

  -- Reads ------------------------------------------------------------------
  insert into res (label, expect, outcome) values
    ('Sales can read the board', 'true', (pg_temp.val('authenticated', uc, format('select count(*) from public.recon_vehicles where id in (%L,%L,%L,%L)', v1, v2, v3, v4)) = '4')::text),
    ('User with no recon role sees no vehicles', '0', pg_temp.val('authenticated', ud, 'select count(*) from public.recon_vehicles')),
    ('Anonymous sees no vehicles', 'ERR', pg_temp.val('anon', null, 'select count(*) from public.recon_vehicles')),
    ('Sales cannot read line items or costs', '0', pg_temp.val('authenticated', uc, 'select count(*) from public.recon_work_items')),
    ('Shop can read the test line items', '4', pg_temp.val('authenticated', ua, format('select count(*) from public.recon_work_items where vehicle_id in (%L,%L)', v2, v3)));

  -- Sales is read-only ----------------------------------------------------------
  insert into res (label, expect, outcome) values
    ('Sales cannot move a stage', 'ERR 42501', pg_temp.try('authenticated', uc, format('select public.recon_move_stage(%L,%L)', v1, 'CDJR Shop'))),
    ('Sales cannot update a vehicle directly', 'ERR 42501', pg_temp.try('authenticated', uc, format('update public.recon_vehicles set stage = %L where id = %L', 'CDJR Shop', v1))),
    ('Sales cannot add a vehicle', 'ERR 42501', pg_temp.try('authenticated', uc, 'select public.recon_add_vehicle(''ZZ1'')')),
    ('Sales cannot write stage history', 'ERR 42501', pg_temp.try('authenticated', uc, format('insert into public.recon_stage_events (vehicle_id, event_type) values (%L, %L)', v1, 'move')));

  -- Shop ----------------------------------------------------------------------
  insert into res (label, expect, outcome) values
    ('Shop moves New Arrival to CDJR Shop', 'ok', pg_temp.try('authenticated', ua, format('select public.recon_move_stage(%L,%L)', v1, 'CDJR Shop'))),
    ('Shop cannot skip CDJR Shop to Shop Approved', 'ERR 23514', pg_temp.try('authenticated', ua, format('select public.recon_move_stage(%L,%L)', v1, 'CDJR Shop Approved'))),
    ('Shop cannot skip CDJR Shop to Frontline Ready', 'ERR 23514', pg_temp.try('authenticated', ua, format('select public.recon_move_stage(%L,%L)', v1, 'Frontline Ready'))),
    ('Shop cannot skip New Arrival to Pending Approval', 'ERR 23514', pg_temp.try('authenticated', ua, format('select public.recon_move_stage(%L,%L)', v4, 'Pending Approval'))),
    ('Shop cannot approve a line', 'ERR 42501', pg_temp.try('authenticated', ua, format('select public.recon_decide_item(%L,%L)', i1, 'approved'))),
    ('Shop cannot mark Wholesale', 'ERR 42501', pg_temp.try('authenticated', ua, format('select public.recon_mark_wholesale(%L)', v3))),
    ('Shop cannot move Pending Approval to Shop Approved', 'ERR 42501', pg_temp.try('authenticated', ua, format('select public.recon_move_stage(%L,%L)', v2, 'CDJR Shop Approved'))),
    ('Shop cannot write approvals directly', 'ERR 42501', pg_temp.try('authenticated', ua, format('insert into public.recon_approvals (item_id, vehicle_id, request_id, decision, decided_by, decided_by_name) values (%L,%L,%L,%L,%L,%L)', i1, v2, r2, 'approved', ua, 'x'))),
    ('Shop can add a vehicle by hand', 'ok', pg_temp.try('authenticated', ua, 'select public.recon_add_vehicle(''TEST-MANUAL'', null, 2019, ''Ford'', ''F-150'', ''XL'')'));

  select stage into s from public.recon_vehicles where id = v1;
  insert into res (label, expect, outcome) values ('Moved vehicle is now in CDJR Shop', 'CDJR Shop', s);
  select count(*) into n from public.recon_stage_events where vehicle_id = v1 and event_type = 'move' and actor_id = ua and actor_name is not null and created_at <= now();
  insert into res (label, expect, outcome) values ('Stage move stamped with the actor and time by the server', '1', n::text);

  -- Admin: no bypass ----------------------------------------------------------
  insert into res (label, expect, outcome) values
    ('The regular move still blocks an admin from skipping a stage', 'ERR 23514', pg_temp.try('authenticated', adm, format('select public.recon_move_stage(%L,%L)', v4, 'Frontline Ready'))),
    ('Admin counts as Shop: can start shop work without an explicit Shop role', 'ok', pg_temp.try('authenticated', adm, format('select public.recon_move_stage(%L,%L)', v4, 'CDJR Shop')));
  begin
    update public.recon_vehicles set stage = 'Frontline Ready' where id = v4;
    s := 'ok';
  exception when others then s := 'ERR ' || sqlstate || ': ' || sqlerrm;
  end;
  insert into res (label, expect, outcome) values ('Even the table owner cannot skip a stage', 'ERR 23514', s);

  -- Approver ------------------------------------------------------------------
  insert into res (label, expect, outcome) values
    ('Approver cannot request approval (Shop only)', 'ERR 42501', pg_temp.try('authenticated', ub, format('select public.recon_move_stage(%L,%L)', v4, 'Pending Approval'))),
    ('Wholesale outside the all-declined path needs a reason', 'ERR 22023', pg_temp.try('authenticated', ub, format('select public.recon_mark_wholesale(%L)', v2))),
    ('Approver approves a line', 'ok', pg_temp.try('authenticated', ub, format('select public.recon_decide_item(%L,%L)', i1, 'approved'))),
    ('A decided line cannot be decided again', 'ERR 23514', pg_temp.try('authenticated', ub, format('select public.recon_decide_item(%L,%L,%L)', i1, 'declined', 'changed my mind'))),
    ('Cannot approve the vehicle while a line is pending', 'ERR 23514', pg_temp.try('authenticated', ub, format('select public.recon_move_stage(%L,%L)', v2, 'CDJR Shop Approved')));

  select decided_by, decided_at into a_by, a_at from public.recon_approvals where item_id = i1;
  insert into res (label, expect, outcome) values
    ('Approval stores the approver from auth.uid()', 'true', (a_by = ub)::text),
    ('Approval timestamp is stamped by the server', 'true', (a_at is not null and a_at = now())::text);

  insert into res (label, expect, outcome) values
    ('Approver declines the other line with a note', 'ok', pg_temp.try('authenticated', ub, format('select public.recon_decide_item(%L,%L,%L)', i2, 'declined', 'Not needed'))),
    ('Explicit move after the last line is decided fails (already moved)', 'ERR 23514', pg_temp.try('authenticated', ub, format('select public.recon_move_stage(%L,%L)', v2, 'CDJR Shop Approved')));
  select stage into s from public.recon_vehicles where id = v2;
  insert into res (label, expect, outcome) values ('Deciding the last pending line moves the vehicle to Shop Approved by itself', 'CDJR Shop Approved', s);

  -- Wholesale -----------------------------------------------------------------
  insert into res (label, expect, outcome) values
    ('Wholesale outside Pending Approval needs a reason', 'ERR 22023', pg_temp.try('authenticated', ub, format('select public.recon_mark_wholesale(%L)', v1))),
    ('Wholesale allowed when every line is declined', 'ok', pg_temp.try('authenticated', ub, format('select public.recon_mark_wholesale(%L,%L)', v3, 'Not worth fixing')));
  select stage || '/' || coalesce(exit_outcome, 'none') || '/' || (exited_by = ub)::text into s from public.recon_vehicles where id = v3;
  insert into res (label, expect, outcome) values ('Wholesale vehicle records outcome and who marked it', 'Pending Approval/wholesale/true', s);
  select count(*) into n from public.recon_stage_events where vehicle_id = v3 and event_type = 'wholesale' and actor_id = ub;
  insert into res (label, expect, outcome) values ('Wholesale is in the audit trail', '1', n::text);
  begin
    update public.recon_vehicles set stage = 'CDJR Shop' where id = v3;
    s := 'ok';
  exception when others then s := 'ERR ' || sqlstate || ': ' || sqlerrm;
  end;
  insert into res (label, expect, outcome) values ('A Wholesale vehicle cannot re-enter the process', 'ERR 23514', s);

  -- Wholesale blocked by the database even for a direct write when a line is not declined
  begin
    update public.recon_vehicles set exit_outcome = 'wholesale', exited_at = now() where id = v2;
    s := 'ok';
  exception when others then s := 'ERR ' || sqlstate || ': ' || sqlerrm;
  end;
  insert into res (label, expect, outcome) values ('Database blocks a direct Wholesale write unless all lines are declined', 'ERR 23514', s);

  -- Append-only ---------------------------------------------------------------
  begin delete from public.recon_approvals where item_id = i1; s := 'ok';
  exception when others then s := 'ERR ' || sqlstate || ': ' || sqlerrm; end;
  insert into res (label, expect, outcome) values ('Approvals cannot be deleted (even by the owner)', 'ERR 42501', s);
  begin update public.recon_approvals set notes = 'edited' where item_id = i1; s := 'ok';
  exception when others then s := 'ERR ' || sqlstate || ': ' || sqlerrm; end;
  insert into res (label, expect, outcome) values ('Approvals cannot be edited (even by the owner)', 'ERR 42501', s);
  begin update public.recon_stage_events set note = 'edited' where vehicle_id = v1; s := 'ok';
  exception when others then s := 'ERR ' || sqlstate || ': ' || sqlerrm; end;
  insert into res (label, expect, outcome) values ('Stage history cannot be edited (even by the owner)', 'ERR 42501', s);
  begin delete from public.recon_stage_events where vehicle_id = v1; s := 'ok';
  exception when others then s := 'ERR ' || sqlstate || ': ' || sqlerrm; end;
  insert into res (label, expect, outcome) values ('Stage history cannot be deleted (even by the owner)', 'ERR 42501', s);
  begin truncate public.recon_stage_events; s := 'ok';
  exception when others then s := 'ERR ' || sqlstate || ': ' || sqlerrm; end;
  insert into res (label, expect, outcome) values ('Stage history cannot be truncated', 'ERR 42501', s);
  insert into res (label, expect, outcome) values
    ('Shop cannot edit approvals directly', 'ERR 42501', pg_temp.try('authenticated', ua, 'update public.recon_approvals set notes = ''x'''));

  -- Saved items: Shop and Admin create, only Admin deletes ------------------------------
  insert into res (label, expect, outcome) values
    ('Sales cannot create a saved item', 'ERR 42501', pg_temp.try('authenticated', uc, 'insert into public.recon_saved_items (description) values (''Nope'')')),
    ('Shop can create a saved item', 'ok', pg_temp.try('authenticated', ua, 'insert into public.recon_saved_items (description, kind, parts_cost, labor_cost, created_by) values (''Cabin filter'', ''recommended'', 28, 25, ''00000000-0000-0000-0000-000000000000'')'));
  isaved := (select id from public.recon_saved_items where description = 'Cabin filter' and created_by = ua order by created_at desc limit 1);
  insert into res (label, expect, outcome) values
    ('Shop delete does nothing', 'ok', pg_temp.try('authenticated', ua, format('delete from public.recon_saved_items where id = %L', isaved)));
  select count(*) into n from public.recon_saved_items where id = isaved;
  insert into res (label, expect, outcome) values ('Saved item survives a Shop delete', '1', n::text);
  select (created_by = ua)::text into s from public.recon_saved_items where id = isaved;
  insert into res (label, expect, outcome) values ('Saved item creator is stamped by the server (client value ignored)', 'true', s);
  insert into res (label, expect, outcome) values ('Admin can delete a saved item', 'ok', pg_temp.try('authenticated', adm, format('delete from public.recon_saved_items where id = %L', isaved)));
  select count(*) into n from public.recon_saved_items where id = isaved;
  insert into res (label, expect, outcome) values ('Saved item is gone after an Admin delete', '0', n::text);

  -- Roles ---------------------------------------------------------------------
  insert into res (label, expect, outcome) values
    ('Non-admin cannot change roles', 'ERR 42501', pg_temp.try('authenticated', ua, format('select public.admin_set_roles(%L, array[''admin''])', ub))),
    ('Admin cannot remove their own Admin role', 'ERR', pg_temp.try('authenticated', adm, format('select public.admin_set_roles(%L, array[''shop''])', adm))),
    ('Unknown role is rejected', 'ERR', pg_temp.try('authenticated', adm, format('select public.admin_set_roles(%L, array[''boss''])', ud))),
    ('Admin gives a user two roles', 'ok', pg_temp.try('authenticated', adm, format('select public.admin_set_roles(%L, array[''shop'',''approver''])', ud)));
  select array_agg(role order by role) into roles_after from public.user_roles where user_id = ud;
  insert into res (label, expect, outcome) values ('User now holds Shop and Approver', '{approver,shop}', roles_after::text);
  perform pg_temp.try('authenticated', adm, format('select public.admin_set_roles(%L, array[''admin''])', ud));
  select role into prole from public.profiles where id = ud;
  insert into res (label, expect, outcome) values ('Granting Admin keeps the existing admin logic working (profiles.role)', 'admin', prole);
  perform pg_temp.try('authenticated', adm, format('select public.admin_set_roles(%L, array[''sales''])', ud));
  select role into prole from public.profiles where id = ud;
  insert into res (label, expect, outcome) values ('Removing Admin drops profiles.role back to staff', 'staff', prole);


  -- Admin override: skips are allowed only through recon_admin_move, and they are stamped.
  v5 := pg_temp.val('authenticated', ua, $q$select public.recon_add_vehicle('RLS-5', null, 2020, 'Ram', '2500', 'Tradesman')->>'id'$q$)::uuid;
  insert into res (label, expect, outcome) values
    ('Shop cannot use the admin override', 'ERR 42501', pg_temp.try('authenticated', ua, format('select public.recon_admin_move(%L,%L)', v5, 'Frontline Ready'))),
    ('Approver cannot use the admin override', 'ERR 42501', pg_temp.try('authenticated', ub, format('select public.recon_admin_move(%L,%L)', v5, 'Frontline Ready'))),
    ('Sales cannot use the admin override', 'ERR 42501', pg_temp.try('authenticated', uc, format('select public.recon_admin_move(%L,%L)', v5, 'Frontline Ready'))),
    ('Anonymous cannot use the admin override', 'ERR 42501', pg_temp.try('anon', null, format('select public.recon_admin_move(%L,%L)', v5, 'Frontline Ready'))),
    ('Shop still cannot skip a stage on the regular path', 'ERR 23514', pg_temp.try('authenticated', ua, format('select public.recon_move_stage(%L,%L)', v5, 'Frontline Ready'))),
    ('Approver still cannot skip a stage on the regular path', 'ERR 23514', pg_temp.try('authenticated', ub, format('select public.recon_move_stage(%L,%L)', v5, 'Frontline Ready'))),
    ('Admin override can skip New Arrival to Frontline Ready', 'ok', pg_temp.try('authenticated', adm, format('select public.recon_admin_move(%L,%L,%L)', v5, 'Frontline Ready', 'Needed on the lot today')));
  select stage || '/' || coalesce(exit_outcome, 'none') into s from public.recon_vehicles where id = v5;
  insert into res (label, expect, outcome) values ('Override put the vehicle in Frontline Ready', 'Frontline Ready/none', s);
  select count(*) into n from public.recon_stage_events
   where vehicle_id = v5 and is_override and event_type = 'move' and to_stage = 'Frontline Ready'
     and actor_id = adm and actor_name is not null and note = 'Needed on the lot today';
  insert into res (label, expect, outcome) values ('Override is in the history with the admin, time, flag, and reason', '1', n::text);
  select count(*) into n from private.recon_stage_stays()
   where vehicle_id = v5 and stage in ('CDJR Shop', 'Pending Approval', 'CDJR Shop Approved');
  insert into res (label, expect, outcome) values ('A skipped stage has no stay in the metrics', '0', n::text);
  select count(*) into n from private.recon_stage_stays()
   where vehicle_id = v5 and stage = 'New Arrival' and ended;
  insert into res (label, expect, outcome) values ('The stay in New Arrival ended at the override', '1', n::text);

  insert into res (label, expect, outcome) values
    ('Admin override can mark Wholesale from CDJR Shop, bypassing the usual rule', 'ok', pg_temp.try('authenticated', adm, format('select public.recon_admin_move(%L,%L,%L)', v4, 'Wholesale', 'Not a keeper')));
  select coalesce(exit_outcome, 'none') || '/' || (exited_by = adm)::text into s from public.recon_vehicles where id = v4;
  insert into res (label, expect, outcome) values ('Override Wholesale records the outcome and the admin', 'wholesale/true', s);
  insert into res (label, expect, outcome) values
    ('Shop cannot bring a Wholesale vehicle back', 'ERR 42501', pg_temp.try('authenticated', ua, format('select public.recon_admin_move(%L,%L)', v4, 'CDJR Shop'))),
    ('A regular move cannot bring a Wholesale vehicle back', 'ERR', pg_temp.try('authenticated', ua, format('select public.recon_move_stage(%L,%L)', v4, 'Pending Approval'))),
    ('Admin override brings a Wholesale vehicle back to CDJR Shop', 'ok', pg_temp.try('authenticated', adm, format('select public.recon_admin_move(%L,%L,%L)', v4, 'CDJR Shop', 'Reconsidered')));
  select stage || '/' || coalesce(exit_outcome, 'none') into s from public.recon_vehicles where id = v4;
  insert into res (label, expect, outcome) values ('The vehicle is back in CDJR Shop with the exit cleared', 'CDJR Shop/none', s);
  select count(*) into n from public.recon_stage_events
   where vehicle_id = v4 and is_override and event_type = 'move' and to_stage = 'CDJR Shop' and actor_id = adm;
  insert into res (label, expect, outcome) values ('The return from Wholesale is in the history as an override', '1', n::text);

  -- Sync and archive access --------------------------------------------------------------
  insert into res (label, expect, outcome) values
    ('Clients cannot call the inventory sync', 'ERR 42501', pg_temp.try('authenticated', ua, 'select private.sync_recon_inventory()')),
    ('Anonymous cannot call a recon RPC', 'ERR 42501', pg_temp.try('anon', null, format('select public.recon_move_stage(%L,%L)', v1, 'Pending Approval'))),
    ('A recon vehicle cannot be deleted', 'ERR 42501', pg_temp.try('authenticated', adm, format('delete from public.recon_vehicles where id = %L', v1))),
    ('Anonymous cannot read the archive', 'ERR 42501', pg_temp.try('anon', null, 'select * from public.recon_archive_list()'));
  perform pg_temp.try('authenticated', adm, format('select public.admin_set_roles(%L, array[]::text[])', ud));
  insert into res (label, expect, outcome) values
    ('A user with no role cannot read the archive', 'ERR 42501', pg_temp.try('authenticated', ud, 'select * from public.recon_archive_list()')),
    ('Shop cannot restore a vehicle', 'ERR 42501', pg_temp.try('authenticated', ua, format('select public.recon_restore_vehicle(%L)', v1))),
    ('Sales cannot restore a vehicle', 'ERR 42501', pg_temp.try('authenticated', uc, format('select public.recon_restore_vehicle(%L)', v1)));

  -- Totals are computed client-side from recon_work_items, which Sales cannot read.
  insert into res (label, expect, outcome) values
    ('Sales get no rows to build totals from', '0', pg_temp.val('authenticated', uc, 'select count(*) from public.recon_work_items')),
    ('Anonymous cannot read line costs for totals', 'ERR 42501', pg_temp.val('anon', null, 'select count(*) from public.recon_work_items'));

  update res set pass = case
    when expect = 'ERR' then outcome like 'ERR%'
    when expect like 'ERR %' then outcome like expect || '%'
    else outcome = expect end;

  raise exception 'RLS_RESULTS: %', (select jsonb_agg(jsonb_build_object('n', seq, 'pass', pass, 'test', label, 'expect', expect, 'got', left(outcome, 90)) order by seq) from res);
end
$do$;
