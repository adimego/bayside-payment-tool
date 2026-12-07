-- Phase 3 and 4 behavior checks: line items, saved items, requests, approvals, completion,
-- the Sales read path, Admin-implies-Shop-and-Approver, and stage-entry email queues.
-- Runs in ONE DO block and always ends by raising an exception that carries the results,
-- so everything it does is rolled back (including the queued emails). Safe to re-run.
do $do$
declare
  adm uuid; ua uuid; ub uuid; uc uuid; ud uuid;
  w1 uuid; w2 uuid; w3 uuid; w4 uuid;
  ia uuid; ib uuid; ic uuid; ix uuid; iy uuid; iz uuid; iq uuid; isaved uuid;
  s text; n bigint; q0 bigint; q1 bigint; payload jsonb;
  a_by uuid; a_name text; a_at timestamptz; c_by uuid; c_at timestamptz; c_name text;
  q_shop bigint; q_appr bigint; q_ok bigint;
  ra uuid; ra_name text; ra_at timestamptz; sv_parts numeric;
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
    create function pg_temp.notify_count(p_stage text) returns bigint language sql as $b$
      select count(*) from net.http_request_queue r
       where r.url like '%notify-pending-approval'
         and convert_from(r.body, 'utf8')::jsonb ->> 'stage' is not distinct from p_stage
    $b$ $f$;
  execute $f$
    create function pg_temp.notify_last(p_stage text) returns jsonb language sql as $b$
      select convert_from(r.body, 'utf8')::jsonb
        from net.http_request_queue r
       where r.url like '%notify-pending-approval'
         and convert_from(r.body, 'utf8')::jsonb ->> 'stage' is not distinct from p_stage
       order by r.id desc
       limit 1
    $b$ $f$;
  create temp table res (seq serial, label text, expect text, outcome text, pass boolean);

  select id into adm from public.profiles where role = 'admin' and status = 'approved' limit 1;
  select (array_agg(id order by created_at))[1], (array_agg(id order by created_at))[2],
         (array_agg(id order by created_at))[3], (array_agg(id order by created_at))[4]
    into ua, ub, uc, ud
    from public.profiles where role = 'staff' and status = 'approved';
  delete from public.user_roles where user_id in (ua, ub, uc, ud);
  delete from public.user_roles where user_id = adm and role in ('sales', 'shop');
  insert into public.user_roles (user_id, role) values (ua, 'shop'), (ub, 'approver'), (uc, 'sales');

  -- Use dedicated vehicles so this does not depend on how many live units
  -- are still in New Arrival (or on Wholesale units that kept that stage).
  w1 := pg_temp.val('authenticated', ua, $q$select public.recon_add_vehicle('WF-1', null, 2024, 'Ram', '1500', 'Tradesman')->>'id'$q$)::uuid;
  w2 := pg_temp.val('authenticated', ua, $q$select public.recon_add_vehicle('WF-2', null, 2023, 'Jeep', 'Grand Cherokee', 'Laredo')->>'id'$q$)::uuid;
  w3 := pg_temp.val('authenticated', ua, $q$select public.recon_add_vehicle('WF-3', null, 2022, 'Dodge', 'Charger', 'SXT')->>'id'$q$)::uuid;
  w4 := pg_temp.val('authenticated', ua, $q$select public.recon_add_vehicle('WF-4', null, 2021, 'Chrysler', 'Pacifica', 'Touring')->>'id'$q$)::uuid;

  select count(*) into q0 from net.http_request_queue where url like '%notify-pending-approval';
  q_shop := pg_temp.notify_count('CDJR Shop');
  q_appr := pg_temp.notify_count('Pending Approval');
  q_ok := pg_temp.notify_count('CDJR Shop Approved');

  -- Admin implies Shop and Approver at the helper level (no user_roles rows for the admin)
  insert into res (label, expect, outcome) values
    ('Admin satisfies the Shop check', 'true', pg_temp.val('authenticated', adm, 'select private.has_role(''shop'')')),
    ('Admin satisfies the Approver check', 'true', pg_temp.val('authenticated', adm, 'select private.has_role(''approver'')')),
    ('Admin does not count as Sales', 'false', pg_temp.val('authenticated', adm, 'select private.has_role(''sales'')')),
    ('Shop does not satisfy the Approver check', 'false', pg_temp.val('authenticated', ua, 'select private.has_role(''approver'')')),
    ('Approver does not satisfy the Shop check', 'false', pg_temp.val('authenticated', ub, 'select private.has_role(''shop'')'));

  -- Line items: who may add, and when ------------------------------------------------
  insert into res (label, expect, outcome) values
    ('Shop moves w1 to CDJR Shop', 'ok', pg_temp.try('authenticated', ua, format('select public.recon_move_stage(%L,%L)', w1, 'CDJR Shop'))),
    ('Cannot add a line while the vehicle is in New Arrival', 'ERR 23514', pg_temp.try('authenticated', ua, format('select public.recon_add_item(%L,%L,%L,1,1)', w3, 'Early line', 'required'))),
    ('Sales cannot add a line', 'ERR 42501', pg_temp.try('authenticated', uc, format('select public.recon_add_item(%L,%L,%L,1,1)', w1, 'x', 'required'))),
    ('Approver cannot add a line', 'ERR 42501', pg_temp.try('authenticated', ub, format('select public.recon_add_item(%L,%L,%L,1,1)', w1, 'x', 'required'))),
    ('User with no role cannot add a line', 'ERR 42501', pg_temp.try('authenticated', ud, format('select public.recon_add_item(%L,%L,%L,1,1)', w1, 'x', 'required'))),
    ('Anonymous cannot add a line', 'ERR 42501', pg_temp.try('anon', null, format('select public.recon_add_item(%L,%L,%L,1,1)', w1, 'x', 'required'))),
    ('Empty description is rejected', 'ERR', pg_temp.try('authenticated', ua, format('select public.recon_add_item(%L,%L,%L,1,1)', w1, '   ', 'required'))),
    ('Negative cost is rejected', 'ERR', pg_temp.try('authenticated', ua, format('select public.recon_add_item(%L,%L,%L,-5,1)', w1, 'Bad', 'required'))),
    ('Unknown kind is rejected', 'ERR', pg_temp.try('authenticated', ua, format('select public.recon_add_item(%L,%L,%L,1,1)', w1, 'Bad', 'urgent'))),
    ('Cannot request approval with no lines', 'ERR 23514', pg_temp.try('authenticated', ua, format('select public.recon_move_stage(%L,%L)', w1, 'Pending Approval')));
  payload := pg_temp.notify_last('CDJR Shop');
  insert into res (label, expect, outcome) values
    ('Moving to CDJR Shop queues exactly one Shop email', '1', (pg_temp.notify_count('CDJR Shop') - q_shop)::text),
    ('Shop email goes to the Shop user', 'true', (payload -> 'emails' @> to_jsonb((select lower(email) from public.profiles where id = ua)))::text),
    ('Shop email does not go to the Approver', 'false', (payload -> 'emails' @> to_jsonb((select lower(email) from public.profiles where id = ub)))::text),
    ('Shop email does not go to Sales', 'false', (payload -> 'emails' @> to_jsonb((select lower(email) from public.profiles where id = uc)))::text),
    ('Shop email does not go to an Admin who has not opted in', 'false', (payload -> 'emails' @> to_jsonb((select lower(email) from public.profiles where id = adm)))::text),
    ('Shop email names the vehicle, stage, mover, and vehicle link', 'true', (
        (payload ->> 'stage') = 'CDJR Shop'
        and (payload ->> 'stock') = (select stock from public.recon_vehicles where id = w1)
        and (payload ->> 'moved_by') is not null
        and (payload ->> 'vehicle_url') like '%/#/recon/vehicle/%'
        and (payload ->> 'year') is not null
        and (payload ->> 'make') is not null
        and (payload ->> 'model') is not null
      )::text);

  ia := pg_temp.val('authenticated', ua, format('select public.recon_add_item(%L,%L,%L,285.10,200)->>''id''', w1, 'Front brake pads and rotors', 'required'))::uuid;
  ib := pg_temp.val('authenticated', ua, format('select public.recon_add_item(%L,%L,%L,720,200)->>''id''', w1, 'Four all-season tires', 'recommended'))::uuid;
  ic := pg_temp.val('authenticated', ua, format('select public.recon_add_item(%L,%L,%L,55,120)->>''id''', w1, 'Windshield chip repair', 'recommended'))::uuid;
  select count(*) into n from public.recon_work_items where vehicle_id = w1;
  insert into res (label, expect, outcome) values ('Shop added three lines', '3', n::text);
  select count(*) into n from public.recon_work_requests where vehicle_id = w1 and status = 'open';
  insert into res (label, expect, outcome) values ('The lines share one open request', '1', n::text);

  -- Edit and remove -----------------------------------------------------------------
  insert into res (label, expect, outcome) values
    ('Approver cannot edit a line', 'ERR 42501', pg_temp.try('authenticated', ub, format('select public.recon_update_item(%L,%L,%L,1,1)', ib, 'x', 'required'))),
    ('Sales cannot remove a line', 'ERR 42501', pg_temp.try('authenticated', uc, format('select public.recon_remove_item(%L)', ib))),
    ('Shop edits a line', 'ok', pg_temp.try('authenticated', ua, format('select public.recon_update_item(%L,%L,%L,700,180)', ib, 'Four all-season tires, mounted and balanced', 'recommended'))),
    ('Shop removes a line', 'ok', pg_temp.try('authenticated', ua, format('select public.recon_remove_item(%L)', ic)));
  select parts_cost + labor_cost into sv_parts from public.recon_work_items where id = ib;
  insert into res (label, expect, outcome) values ('Edited line shows the new cost', '880.00', sv_parts::text);
  select count(*) into n from public.recon_work_items where vehicle_id = w1;
  insert into res (label, expect, outcome) values ('Two lines remain after the removal', '2', n::text);

  -- Saved items: copy is independent, permissions ---------------------------------------------
  isaved := pg_temp.val('authenticated', ua, 'insert into public.recon_saved_items (description, kind, parts_cost, labor_cost) values (''Cabin air filter'', ''recommended'', 28, 25) returning id')::uuid;
  insert into res (label, expect, outcome) values
    ('Shop creates a saved item', 'true', (isaved is not null)::text),
    ('Sales cannot create a saved item', 'ERR 42501', pg_temp.try('authenticated', uc, 'insert into public.recon_saved_items (description) values (''x'')')),
    ('Approver can read saved items', '1', pg_temp.val('authenticated', ub, 'select count(*) from public.recon_saved_items')),
    ('Sales cannot read saved items', '0', pg_temp.val('authenticated', uc, 'select count(*) from public.recon_saved_items')),
    ('Shop edits a saved item', 'ok', pg_temp.try('authenticated', ua, format('update public.recon_saved_items set parts_cost = 30 where id = %L', isaved)));
  ix := pg_temp.val('authenticated', ua, format('select public.recon_add_item(%L,%L,%L,30,25)->>''id''', w1, 'Cabin air filter', 'recommended'))::uuid;
  perform pg_temp.try('authenticated', ua, format('select public.recon_update_item(%L,%L,%L,99,25)', ix, 'Cabin air filter', 'recommended'));
  select parts_cost into sv_parts from public.recon_saved_items where id = isaved;
  insert into res (label, expect, outcome) values ('Editing the copied line leaves the saved item unchanged', '30.00', sv_parts::text);
  perform pg_temp.try('authenticated', ua, format('select public.recon_remove_item(%L)', ix));
  perform pg_temp.try('authenticated', ua, format('delete from public.recon_saved_items where id = %L', isaved));
  select count(*) into n from public.recon_saved_items where id = isaved;
  insert into res (label, expect, outcome) values ('Shop cannot delete a saved item', '1', n::text);
  perform pg_temp.try('authenticated', adm, format('delete from public.recon_saved_items where id = %L', isaved));
  select count(*) into n from public.recon_saved_items where id = isaved;
  insert into res (label, expect, outcome) values ('Admin deletes a saved item', '0', n::text);

  -- Request approval + approver email ----------------------------------------------------
  insert into res (label, expect, outcome) values ('Starting shop work sends no approver email', '0', (pg_temp.notify_count('Pending Approval') - q_appr)::text);
  insert into res (label, expect, outcome) values
    ('Sales cannot request approval', 'ERR 42501', pg_temp.try('authenticated', uc, format('select public.recon_move_stage(%L,%L)', w1, 'Pending Approval'))),
    ('Shop requests approval', 'ok', pg_temp.try('authenticated', ua, format('select public.recon_move_stage(%L,%L)', w1, 'Pending Approval')));
  select requested_by, requested_by_name, requested_at into ra, ra_name, ra_at from public.recon_work_requests where vehicle_id = w1 and status = 'open';
  insert into res (label, expect, outcome) values
    ('Request stamps the requester from auth.uid()', 'true', (ra = ua)::text),
    ('Request time is stamped by the server', 'true', (ra_at = now())::text);
  payload := pg_temp.notify_last('Pending Approval');
  insert into res (label, expect, outcome) values
    ('Requesting approval queues exactly one approver email', '1', (pg_temp.notify_count('Pending Approval') - q_appr)::text),
    ('Email goes to the Approver', 'true', (payload -> 'emails' @> to_jsonb((select lower(email) from public.profiles where id = ub)))::text),
    ('Email goes to the Admin', 'true', (payload -> 'emails' @> to_jsonb((select lower(email) from public.profiles where id = adm)))::text),
    ('Email does not go to the Shop user', 'false', (payload -> 'emails' @> to_jsonb((select lower(email) from public.profiles where id = ua)))::text),
    ('Email does not go to Sales', 'false', (payload -> 'emails' @> to_jsonb((select lower(email) from public.profiles where id = uc)))::text),
    ('Email names the requester and the line count', 'true', ((payload ->> 'requested_by') is not null and (payload ->> 'line_count') = '2')::text),
    ('Approval email includes the stage and a vehicle link', 'true', ((payload ->> 'stage') = 'Pending Approval' and (payload ->> 'vehicle_url') like '%/#/recon/vehicle/%')::text);

  -- Locked once pending -----------------------------------------------------------------
  insert into res (label, expect, outcome) values
    ('Cannot add a line while Pending Approval', 'ERR 23514', pg_temp.try('authenticated', ua, format('select public.recon_add_item(%L,%L,%L,1,1)', w1, 'Late', 'required'))),
    ('Cannot edit a line while Pending Approval', 'ERR 23514', pg_temp.try('authenticated', ua, format('select public.recon_update_item(%L,%L,%L,1,1)', ia, 'x', 'required'))),
    ('Cannot remove a line while Pending Approval', 'ERR 23514', pg_temp.try('authenticated', ua, format('select public.recon_remove_item(%L)', ia))),
    ('Shop cannot approve', 'ERR 42501', pg_temp.try('authenticated', ua, format('select public.recon_decide_item(%L,%L)', ia, 'approved'))),
    ('Sales cannot approve', 'ERR 42501', pg_temp.try('authenticated', uc, format('select public.recon_decide_item(%L,%L)', ia, 'approved'))),
    ('Sales cannot read costs on a pending vehicle', '0', pg_temp.val('authenticated', uc, 'select count(*) from public.recon_work_items')),
    ('Sales sees no lines through the safe path while pending', '0', pg_temp.val('authenticated', uc, format('select count(*) from public.recon_vehicle_work(%L)', w1)));

  -- Approver decisions ----------------------------------------------------------------------
  insert into res (label, expect, outcome) values
    ('Approver approves a line with a note', 'ok', pg_temp.try('authenticated', ub, format('select public.recon_decide_item(%L,%L,%L)', ia, 'approved', 'Looks right')));
  select stage into s from public.recon_vehicles where id = w1;
  insert into res (label, expect, outcome) values ('Vehicle stays Pending while a line is undecided', 'Pending Approval', s);
  insert into res (label, expect, outcome) values
    ('Approver declines a line with no note (note is optional)', 'ok', pg_temp.try('authenticated', ub, format('select public.recon_decide_item(%L,%L)', ib, 'declined')));
  select stage into s from public.recon_vehicles where id = w1;
  insert into res (label, expect, outcome) values ('With no lines pending the vehicle moves to Shop Approved', 'CDJR Shop Approved', s);
  select decided_by, decided_by_name, decided_at into a_by, a_name, a_at from public.recon_approvals where item_id = ia;
  insert into res (label, expect, outcome) values
    ('Approval records the approver from auth.uid()', 'true', (a_by = ub)::text),
    ('Approval records the approver name', 'true', (a_name is not null and length(a_name) > 0)::text),
    ('Approval time is stamped by the server', 'true', (a_at = now())::text);
  select notes into s from public.recon_approvals where item_id = ia;
  insert into res (label, expect, outcome) values ('Approval note is kept', 'Looks right', s);
  insert into res (label, expect, outcome) values
    ('A decided line cannot be decided twice', 'ERR 23514', pg_temp.try('authenticated', ub, format('select public.recon_decide_item(%L,%L)', ia, 'declined'))),
    ('Wholesale is blocked once a line is approved', 'ERR 23514', pg_temp.try('authenticated', ub, format('select public.recon_mark_wholesale(%L)', w1)));

  -- Completion and Frontline Ready ---------------------------------------------------------------
  insert into res (label, expect, outcome) values
    ('Cannot go to Frontline Ready with an approved line open', 'ERR 23514', pg_temp.try('authenticated', ua, format('select public.recon_move_stage(%L,%L)', w1, 'Frontline Ready'))),
    ('Cannot complete a declined line', 'ERR 23514', pg_temp.try('authenticated', ua, format('select public.recon_complete_item(%L)', ib))),
    ('Approver cannot complete a line', 'ERR 42501', pg_temp.try('authenticated', ub, format('select public.recon_complete_item(%L)', ia))),
    ('Sales cannot complete a line', 'ERR 42501', pg_temp.try('authenticated', uc, format('select public.recon_complete_item(%L)', ia))),
    ('Shop marks the approved line completed', 'ok', pg_temp.try('authenticated', ua, format('select public.recon_complete_item(%L)', ia))),
    ('A completed line cannot be completed again', 'ERR 23514', pg_temp.try('authenticated', ua, format('select public.recon_complete_item(%L)', ia)));
  select completed_by, completed_at, completed_by_name into c_by, c_at, c_name from public.recon_work_items where id = ia;
  insert into res (label, expect, outcome) values
    ('Completion records who from auth.uid()', 'true', (c_by = ua and c_name is not null)::text),
    ('Completion time is stamped by the server', 'true', (c_at = now())::text);
  insert into res (label, expect, outcome) values
    ('Sales sees the completed line through the safe path', '1', pg_temp.val('authenticated', uc, format('select count(*) from public.recon_vehicle_work(%L)', w1))),
    ('Sales sees the Required flag and status, nothing else', 'requiredcompleted', pg_temp.val('authenticated', uc, format('select kind || status from public.recon_vehicle_work(%L)', w1))),
    ('The declined line is hidden from Sales', '0', pg_temp.val('authenticated', uc, format('select count(*) from public.recon_vehicle_work(%L) where description like %L', w1, '%tires%'))),
    ('User with no role gets nothing from the safe path', '0', pg_temp.val('authenticated', ud, format('select count(*) from public.recon_vehicle_work(%L)', w1))),
    ('Anonymous cannot use the safe path', 'ERR 42501', pg_temp.try('anon', null, format('select * from public.recon_vehicle_work(%L)', w1))),
    ('Shop moves the vehicle to Frontline Ready', 'ok', pg_temp.try('authenticated', ua, format('select public.recon_move_stage(%L,%L)', w1, 'Frontline Ready')));
  select stage into s from public.recon_vehicles where id = w1;
  insert into res (label, expect, outcome) values ('Vehicle is Frontline Ready', 'Frontline Ready', s);
  insert into res (label, expect, outcome) values
    ('Sales safe path returns no cost columns', 'TABLE(id uuid, description text, kind text, status text, completed_at timestamp with time zone)', pg_get_function_result('public.recon_vehicle_work(uuid)'::regprocedure));

  -- Admin acts as Shop and Approver, still with no skips ------------------------------------------------
  insert into res (label, expect, outcome) values
    ('The regular move still blocks an admin from skipping New Arrival to Frontline Ready', 'ERR 23514', pg_temp.try('authenticated', adm, format('select public.recon_move_stage(%L,%L)', w2, 'Frontline Ready'))),
    ('Admin cannot request approval from New Arrival', 'ERR 23514', pg_temp.try('authenticated', adm, format('select public.recon_move_stage(%L,%L)', w2, 'Pending Approval'))),
    ('Admin starts shop work', 'ok', pg_temp.try('authenticated', adm, format('select public.recon_move_stage(%L,%L)', w2, 'CDJR Shop')));
  ix := pg_temp.val('authenticated', adm, format('select public.recon_add_item(%L,%L,%L,10,20)->>''id''', w2, 'Admin line X', 'required'))::uuid;
  iy := pg_temp.val('authenticated', adm, format('select public.recon_add_item(%L,%L,%L,30,40)->>''id''', w2, 'Admin line Y', 'recommended'))::uuid;
  insert into res (label, expect, outcome) values
    ('Admin adds line items', 'true', (ix is not null and iy is not null)::text),
    ('Admin requests approval', 'ok', pg_temp.try('authenticated', adm, format('select public.recon_move_stage(%L,%L)', w2, 'Pending Approval'))),
    ('Admin declines a line', 'ok', pg_temp.try('authenticated', adm, format('select public.recon_decide_item(%L,%L,%L)', ix, 'declined', 'Not needed'))),
    ('Wholesale blocked while one line is still pending, even for Admin', 'ERR 23514', pg_temp.try('authenticated', adm, format('select public.recon_mark_wholesale(%L)', w2))),
    ('Admin declines the last line', 'ok', pg_temp.try('authenticated', adm, format('select public.recon_decide_item(%L,%L)', iy, 'declined')));
  select stage into s from public.recon_vehicles where id = w2;
  insert into res (label, expect, outcome) values ('All lines declined: the vehicle stays in Pending Approval', 'Pending Approval', s);
  insert into res (label, expect, outcome) values
    ('Shop cannot mark Wholesale', 'ERR 42501', pg_temp.try('authenticated', ua, format('select public.recon_mark_wholesale(%L)', w2))),
    ('Admin marks Wholesale when every line is declined', 'ok', pg_temp.try('authenticated', adm, format('select public.recon_mark_wholesale(%L)', w2)));
  select exit_outcome || '/' || (exited_by = adm)::text into s from public.recon_vehicles where id = w2;
  insert into res (label, expect, outcome) values ('Wholesale recorded with who marked it', 'wholesale/true', s);

  -- Return to the shop, then a new request: earlier declined lines must not unlock Wholesale ------------------------
  perform pg_temp.try('authenticated', ua, format('select public.recon_move_stage(%L,%L)', w3, 'CDJR Shop'));
  iz := pg_temp.val('authenticated', ua, format('select public.recon_add_item(%L,%L,%L,5,5)->>''id''', w3, 'Line Z', 'recommended'))::uuid;
  perform pg_temp.try('authenticated', ua, format('select public.recon_move_stage(%L,%L)', w3, 'Pending Approval'));
  insert into res (label, expect, outcome) values
    ('Approver declines the only line', 'ok', pg_temp.try('authenticated', ub, format('select public.recon_decide_item(%L,%L,%L)', iz, 'declined', 'No')));
  select stage into s from public.recon_vehicles where id = w3;
  insert into res (label, expect, outcome) values ('Declining every line does not advance the vehicle', 'Pending Approval', s);
  insert into res (label, expect, outcome) values
    ('Shop cannot send a vehicle back (Approver only)', 'ERR 42501', pg_temp.try('authenticated', ua, format('select public.recon_move_stage(%L,%L)', w3, 'CDJR Shop'))),
    ('Approver sends the vehicle back to the shop', 'ok', pg_temp.try('authenticated', ub, format('select public.recon_move_stage(%L,%L)', w3, 'CDJR Shop')));
  iq := pg_temp.val('authenticated', ua, format('select public.recon_add_item(%L,%L,%L,7,7)->>''id''', w3, 'Line Q', 'required'))::uuid;
  select count(*) into n from public.recon_work_requests where vehicle_id = w3 and status = 'open';
  insert into res (label, expect, outcome) values ('A new line after a send-back opens a fresh request', '1', n::text);
  perform pg_temp.try('authenticated', ua, format('select public.recon_move_stage(%L,%L)', w3, 'Pending Approval'));
  insert into res (label, expect, outcome) values
    ('Old declined lines do not unlock Wholesale for the new request', 'ERR 23514', pg_temp.try('authenticated', ub, format('select public.recon_mark_wholesale(%L)', w3)));
  insert into res (label, expect, outcome) values
    ('Each request to Pending Approval queues one email (4 requests)', '4', (pg_temp.notify_count('Pending Approval') - q_appr)::text);


  -- Admin override (w4 stays in New Arrival until now) ---------------------------------
  insert into res (label, expect, outcome) values
    ('Shop cannot skip with the admin override', 'ERR 42501', pg_temp.try('authenticated', ua, format('select public.recon_admin_move(%L,%L)', w4, 'Frontline Ready'))),
    ('Approver cannot skip with the admin override', 'ERR 42501', pg_temp.try('authenticated', ub, format('select public.recon_admin_move(%L,%L)', w4, 'CDJR Shop Approved'))),
    ('Admin override skips New Arrival to CDJR Shop Approved', 'ok', pg_temp.try('authenticated', adm, format('select public.recon_admin_move(%L,%L,%L)', w4, 'CDJR Shop Approved', 'Fast-track')));
  select stage into s from public.recon_vehicles where id = w4;
  insert into res (label, expect, outcome) values ('Override left the vehicle in CDJR Shop Approved', 'CDJR Shop Approved', s);
  select count(*) into n from private.recon_stage_stays()
   where vehicle_id = w4 and stage in ('CDJR Shop', 'Pending Approval');
  insert into res (label, expect, outcome) values ('Skipped Shop and Pending have no stays', '0', n::text);
  payload := pg_temp.notify_last('CDJR Shop Approved');
  insert into res (label, expect, outcome) values
    ('An admin override into CDJR Shop Approved queues a Shop email', 'true', (
        (payload ->> 'stage') = 'CDJR Shop Approved'
        and (payload ->> 'stock') = (select stock from public.recon_vehicles where id = w4)
        and payload -> 'emails' @> to_jsonb((select lower(email) from public.profiles where id = ua))
      )::text);

  -- Notification preferences (defaults and opt-outs). Checked via recipient
  -- functions so later list changes do not send a live email.
  insert into res (label, expect, outcome) values
    ('Default Shop recipients include the Shop user', 'true', (private.recon_shop_emails() @> array[(select lower(email) from public.profiles where id = ua)])::text),
    ('Default Shop recipients exclude an Admin without the Shop toggle', 'false', (private.recon_shop_emails() @> array[(select lower(email) from public.profiles where id = adm)])::text),
    ('Default approval recipients include the Approver and Admin', 'true', (private.recon_approver_emails() @> array[(select lower(email) from public.profiles where id = ub), (select lower(email) from public.profiles where id = adm)])::text),
    ('Shop can save their own notification preferences', 'ok', pg_temp.try('authenticated', ua, format('select public.recon_set_notify_prefs(%L, false, true)', ua))),
    ('Shop cannot change another user''s notification preferences', 'ERR 42501', pg_temp.try('authenticated', ua, format('select public.recon_set_notify_prefs(%L, true, true)', ub))),
    ('Sales cannot change another user''s notification preferences', 'ERR 42501', pg_temp.try('authenticated', uc, format('select public.recon_set_notify_prefs(%L, true, true)', ua))),
    ('Anonymous cannot change notification preferences', 'ERR 42501', pg_temp.try('anon', null, format('select public.recon_set_notify_prefs(%L, true, true)', ua)));
  insert into res (label, expect, outcome) values
    ('An opted-out Shop user is left out of Shop emails', 'false', (private.recon_shop_emails() @> array[(select lower(email) from public.profiles where id = ua)])::text),
    ('Admin can opt a user into Shop emails and out of approval emails', 'ok', pg_temp.try('authenticated', adm, format('select public.recon_set_notify_prefs(%L, true, false)', adm)));
  insert into res (label, expect, outcome) values
    ('An Admin who opts into Shop emails is included', 'true', (private.recon_shop_emails() @> array[(select lower(email) from public.profiles where id = adm)])::text);
  perform pg_temp.try('authenticated', adm, format('select public.recon_set_notify_prefs(%L, true, false)', ub));
  insert into res (label, expect, outcome) values
    ('An opted-out Approver is left out of approval emails', 'false', (private.recon_approver_emails() @> array[(select lower(email) from public.profiles where id = ub)])::text),
    ('Opting the Admin out of approval emails leaves them out', 'false', (private.recon_approver_emails() @> array[(select lower(email) from public.profiles where id = adm)])::text),
    ('Shop reads only their own notification preferences', '1', pg_temp.val('authenticated', ua, 'select count(*) from public.recon_get_notify_prefs()')),
    ('Admin reads every approved user''s notification preferences', 'true', (pg_temp.val('authenticated', adm, 'select count(*) from public.recon_get_notify_prefs()')::int >= 4)::text);

  -- A broken email setup can never block a stage move (the trigger swallows errors) ---------------------------------
  insert into res (label, expect, outcome) values
    ('Clients cannot call the approver email functions', 'ERR 42501', pg_temp.try('authenticated', ua, 'select private.recon_approver_emails()')),
    ('Clients cannot call the Shop email function', 'ERR 42501', pg_temp.try('authenticated', ua, 'select private.recon_shop_emails()'));

  update res set pass = case
    when expect = 'ERR' then outcome like 'ERR%'
    when expect like 'ERR %' then outcome like expect || '%'
    else outcome = expect end;

  -- Summary first, then only the failures (set to all rows by removing the filter on pass).
  raise exception 'RLS_RESULTS: % of % passed. Failures: %',
    (select count(*) filter (where pass) from res), (select count(*) from res),
    coalesce((select jsonb_agg(jsonb_build_object('n', seq, 'test', label, 'expect', expect, 'got', left(outcome, 120)) order by seq) from res where not pass), '[]'::jsonb);
end
$do$;
