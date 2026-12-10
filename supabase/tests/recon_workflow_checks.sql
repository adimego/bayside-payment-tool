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
  ar1 uuid; ar2 uuid; ar3 uuid; evn bigint; qn bigint; sync jsonb;
  nw1 uuid; ni1 uuid;
  bk1 uuid; bk2 uuid; bi1 uuid; bi2 uuid; bi3 uuid; bj1 uuid; bj2 uuid;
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
  -- Live notification choices must not decide these checks. Rolled back with the test.
  delete from public.recon_notify_prefs;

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
    ('Shop can add a line while the vehicle is in New Arrival (lines added later)', 'ok', pg_temp.try('authenticated', ua, format('select public.recon_add_item(%L,%L,%L,1,1)', w3, 'Early line', 'required'))),
    ('Sales cannot add a line', 'ERR 42501', pg_temp.try('authenticated', uc, format('select public.recon_add_item(%L,%L,%L,1,1)', w1, 'x', 'required'))),
    ('Approver cannot add a line', 'ERR 42501', pg_temp.try('authenticated', ub, format('select public.recon_add_item(%L,%L,%L,1,1)', w1, 'x', 'required'))),
    ('User with no role cannot add a line', 'ERR 42501', pg_temp.try('authenticated', ud, format('select public.recon_add_item(%L,%L,%L,1,1)', w1, 'x', 'required'))),
    ('Anonymous cannot add a line', 'ERR 42501', pg_temp.try('anon', null, format('select public.recon_add_item(%L,%L,%L,1,1)', w1, 'x', 'required'))),
    ('Empty description is rejected', 'ERR', pg_temp.try('authenticated', ua, format('select public.recon_add_item(%L,%L,%L,1,1)', w1, '   ', 'required'))),
    ('Negative cost is rejected', 'ERR', pg_temp.try('authenticated', ua, format('select public.recon_add_item(%L,%L,%L,-5,1)', w1, 'Bad', 'required'))),
    ('Unknown kind is rejected', 'ERR', pg_temp.try('authenticated', ua, format('select public.recon_add_item(%L,%L,%L,1,1)', w1, 'Bad', 'urgent'))),
    ('Cannot request approval with no lines', 'ERR 23514', pg_temp.try('authenticated', ua, format('select public.recon_move_stage(%L,%L)', w1, 'Pending Approval')));
  -- Undo the early line (and its fresh request) so the later w3 checks see the old state.
  delete from public.recon_work_items where vehicle_id = w3 and description = 'Early line';
  delete from public.recon_work_requests r where r.vehicle_id = w3 and not exists (select 1 from public.recon_work_items i where i.request_id = r.id);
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
    ('Shop can add a line while Pending Approval (lines added later)', 'ok', pg_temp.try('authenticated', ua, format('select public.recon_add_item(%L,%L,%L,1,1)', w1, 'Late', 'required'))),
    ('Cannot edit a line while Pending Approval', 'ERR 23514', pg_temp.try('authenticated', ua, format('select public.recon_update_item(%L,%L,%L,1,1)', ia, 'x', 'required'))),
    ('Cannot remove a line while Pending Approval', 'ERR 23514', pg_temp.try('authenticated', ua, format('select public.recon_remove_item(%L)', ia))),
    ('Shop cannot approve', 'ERR 42501', pg_temp.try('authenticated', ua, format('select public.recon_decide_item(%L,%L)', ia, 'approved'))),
    ('Sales cannot approve', 'ERR 42501', pg_temp.try('authenticated', uc, format('select public.recon_decide_item(%L,%L)', ia, 'approved'))),
    ('Sales cannot read costs on a pending vehicle', '0', pg_temp.val('authenticated', uc, 'select count(*) from public.recon_work_items')),
    ('Sales sees no lines through the safe path while pending', '0', pg_temp.val('authenticated', uc, format('select count(*) from public.recon_vehicle_work(%L)', w1)));
  -- Undo the late line so the later w1 checks see the old state.
  delete from public.recon_work_items where vehicle_id = w1 and description = 'Late';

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
    ('Wholesale with an approved line needs a reason', 'ERR 22023', pg_temp.try('authenticated', ub, format('select public.recon_mark_wholesale(%L)', w1)));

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
    ('Wholesale with a pending line needs a reason, even for Admin', 'ERR 22023', pg_temp.try('authenticated', adm, format('select public.recon_mark_wholesale(%L)', w2))),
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
    ('Old declined lines do not unlock Wholesale without a reason', 'ERR 22023', pg_temp.try('authenticated', ub, format('select public.recon_mark_wholesale(%L)', w3)));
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

  -- Text alerts. Recipient checks call recon_stage_texts only; nothing is sent.
  insert into res (label, expect, outcome) values
    ('Text alerts default off', '0', (select count(*)::text from public.recon_notify_prefs where text_alerts)),
    ('A short phone number is rejected', 'ERR 22023', pg_temp.try('authenticated', ua, format('select public.recon_set_text_prefs(%L, %L, %L, false)', ua, '555-0123', 'verizon'))),
    ('AT&T cannot be chosen for text alerts', 'ERR 22023', pg_temp.try('authenticated', ua, format('select public.recon_set_text_prefs(%L, %L, %L, false)', ua, '5405550101', 'att'))),
    ('Text alerts cannot be turned on without a number and carrier', 'ERR 22023', pg_temp.try('authenticated', ua, format('select public.recon_set_text_prefs(%L, %L, %L, true)', ua, '', ''))),
    ('Shop can save their own mobile number and carrier', 'ok', pg_temp.try('authenticated', ua, format('select public.recon_set_text_prefs(%L, %L, %L, true)', ua, '(540) 555-0101', 'verizon'))),
    ('Shop cannot save another user''s text alerts', 'ERR 42501', pg_temp.try('authenticated', ua, format('select public.recon_set_text_prefs(%L, %L, %L, true)', ub, '5405550102', 'tmobile'))),
    ('Sales cannot save another user''s text alerts', 'ERR 42501', pg_temp.try('authenticated', uc, format('select public.recon_set_text_prefs(%L, %L, %L, true)', ua, '5405550103', 'verizon'))),
    ('Admin can save another user''s text alerts', 'ok', pg_temp.try('authenticated', adm, format('select public.recon_set_text_prefs(%L, %L, %L, true)', ub, '5405550102', 'tmobile')));

  insert into res (label, expect, outcome) values
    ('Saved mobile is stored as 10 digits', '5405550101', (select mobile_phone from public.recon_notify_prefs where user_id = ua)),
    ('Shop sees only their own number', '1', pg_temp.val('authenticated', ua, 'select count(*) from public.recon_get_notify_prefs() where mobile_phone is not null')),
    ('Sales sees only their own number, which is unset', '0', pg_temp.val('authenticated', uc, 'select count(*) from public.recon_get_notify_prefs() where mobile_phone is not null')),
    ('Admin sees the saved mobile numbers', '2', pg_temp.val('authenticated', adm, 'select count(*) from public.recon_get_notify_prefs() where mobile_phone is not null')),
    ('Direct reads of notification preferences are denied', 'ERR 42501', pg_temp.try('authenticated', adm, 'select mobile_phone from public.recon_notify_prefs')),
    ('The carrier list does not expose gateway domains', '0', pg_temp.val('authenticated', ua, $q$select count(*) from information_schema.columns where table_schema = 'public' and table_name = 'recon_sms_carriers'$q$));

  -- ua opted out of Shop emails earlier, so a text must not go either.
  insert into res (label, expect, outcome) values
    ('A Shop user opted out of Shop emails is left out of Shop texts', 'false', (private.recon_stage_texts('CDJR Shop') @> array['5405550101@vtext.com'])::text);
  perform pg_temp.try('authenticated', ua, format('select public.recon_set_notify_prefs(%L, true, true)', ua));
  insert into res (label, expect, outcome) values
    ('A Shop user with text alerts and the Shop email switch on gets a Shop text', 'true', (private.recon_stage_texts('CDJR Shop') @> array['5405550101@vtext.com'])::text),
    ('The same Shop user gets a CDJR Shop Approved text', 'true', (private.recon_stage_texts('CDJR Shop Approved') @> array['5405550101@vtext.com'])::text),
    ('A Shop user is not texted for Pending Approval', 'false', (private.recon_stage_texts('Pending Approval') @> array['5405550101@vtext.com'])::text);

  -- ub is an Approver whose approval email switch was turned off earlier.
  insert into res (label, expect, outcome) values
    ('An Approver opted out of approval emails is left out of approval texts', 'false', (private.recon_stage_texts('Pending Approval') @> array['5405550102@tmomail.net'])::text);
  perform pg_temp.try('authenticated', adm, format('select public.recon_set_notify_prefs(%L, false, true)', ub));
  insert into res (label, expect, outcome) values
    ('An Approver with text alerts and the approval email switch on gets an approval text', 'true', (private.recon_stage_texts('Pending Approval') @> array['5405550102@tmomail.net'])::text);

  perform pg_temp.try('authenticated', ua, format('select public.recon_set_text_prefs(%L, %L, %L, false)', ua, '5405550101', 'verizon'));
  insert into res (label, expect, outcome) values
    ('Turning text alerts off stops the Shop text', 'false', (private.recon_stage_texts('CDJR Shop') @> array['5405550101@vtext.com'])::text);


  -- Archive, saved quotes, and inventory sync ---------------------------------
  ar1 := pg_temp.val('authenticated', ua, $q$select public.recon_add_vehicle('AR-SOLD', '1C4ARSOLD00000001', 2022, 'Jeep', 'Grand Cherokee', 'Limited')->>'id'$q$)::uuid;
  ar2 := pg_temp.val('authenticated', ua, $q$select public.recon_add_vehicle('AR-WS', '1C4ARWS0000000002', 2021, 'Ram', '1500', 'Tradesman')->>'id'$q$)::uuid;
  ar3 := pg_temp.val('authenticated', ua, $q$select public.recon_add_vehicle('AR-FEED', '1C4ARFEED00000003', 2020, 'Dodge', 'Charger', 'SXT')->>'id'$q$)::uuid;
  update public.recon_vehicles set source = 'vauto' where id in (ar1, ar2, ar3);

  insert into public.quotes (slug, staff_id, customer_name, stock, vehicle, deal, results)
  values
    ('arquote-stock', ua, 'Pat Buyer', 'ar-sold', jsonb_build_object('year', 2022, 'make', 'Jeep', 'model', 'Grand Cherokee', 'vin', 'OTHERVIN'), '{}'::jsonb, jsonb_build_object('payment', 499)),
    ('arquote-vin', ua, 'Casey Buyer', null, jsonb_build_object('year', 2021, 'make', 'Ram', 'model', '1500', 'vin', '1c4arws0000000002'), '{}'::jsonb, jsonb_build_object('payment', 399)),
    ('arquote-custom', ua, 'Custom Buyer', null, jsonb_build_object('custom', true, 'name', 'One-off build'), '{}'::jsonb, jsonb_build_object('payment', 199));

  perform pg_temp.try('authenticated', ua, format('select public.recon_move_stage(%L,%L)', ar1, 'CDJR Shop'));
  perform pg_temp.try('authenticated', ua, format('select public.recon_add_item(%L,%L,%L,100,50)', ar1, 'Brakes', 'required'));
  perform pg_temp.try('authenticated', ua, format('select public.recon_move_stage(%L,%L)', ar1, 'Pending Approval'));
  perform pg_temp.try('authenticated', ub, format(
    'select public.recon_decide_item((select id from public.recon_work_items where vehicle_id = %L limit 1), %L)', ar1, 'approved'));
  -- Now in Shop Approved; skip ahead so an inventory leave is labeled Sold.
  perform pg_temp.try('authenticated', adm, format('select public.recon_admin_move(%L,%L,%L)', ar1, 'Frontline Ready', 'Test sold'));
  update public.recon_vehicles set archived_at = now() where id = ar1;
  insert into public.recon_stage_events (vehicle_id, event_type, note) values (ar1, 'archive', 'Left the vAuto inventory');

  perform pg_temp.try('authenticated', adm, format('select public.recon_admin_move(%L,%L,%L)', ar2, 'Wholesale', 'Test wholesale'));

  select count(*) into evn from public.recon_stage_events where vehicle_id = ar1;
  select count(*) into qn from public.quotes where slug like 'arquote-%';

  insert into res (label, expect, outcome) values
    ('A Sold unit (Frontline Ready, then archived) is in the archive', 'Sold', pg_temp.val('authenticated', ua, format('select left_reason from public.recon_archive_list() where id = %L', ar1))),
    ('A Wholesale exit is in the archive', 'Wholesale', pg_temp.val('authenticated', ub, format('select left_reason from public.recon_archive_list() where id = %L', ar2))),
    ('Sales can see the archive but not approved-work totals', 'true', (pg_temp.val('authenticated', uc, format('select (left_reason = %L and approved_total is null and quote_count = 1)::text from public.recon_archive_list() where id = %L', 'Sold', ar1)))),
    ('Approvers see approved-work totals on a Sold unit', '150', pg_temp.val('authenticated', ub, format('select trunc(approved_total)::text from public.recon_archive_list() where id = %L', ar1))),
    ('A quote matches a vehicle by stock, ignoring case', '1', pg_temp.val('authenticated', ua, format('select count(*) from public.recon_vehicle_quotes(%L) where stock = %L', ar1, 'ar-sold'))),
    ('A quote with no stock still matches by VIN', '1', pg_temp.val('authenticated', ua, format('select count(*) from public.recon_vehicle_quotes(%L)', ar2))),
    ('A custom quote with no stock or VIN is not attached to a vehicle', '0', (select count(*)::text from public.quotes q where q.slug = 'arquote-custom' and exists (select 1 from public.recon_vehicles v where private.quote_matches_vehicle(v.stock, v.vin, q.stock, q.vehicle)))),
    ('Sales do not see another person''s payment or customer name on a linked quote', 'true', pg_temp.val('authenticated', uc, format('select (count(*) = 1 and bool_and(payment is null and customer_name is null and slug is null))::text from public.recon_vehicle_quotes(%L)', ar1))),
    ('Shop cannot restore an archived vehicle', 'ERR 42501', pg_temp.try('authenticated', ua, format('select public.recon_restore_vehicle(%L)', ar1))),
    ('Admin can restore an archived vehicle', 'ok', pg_temp.try('authenticated', adm, format('select public.recon_restore_vehicle(%L)', ar1)));
  select stage || '/' || coalesce(exit_outcome, 'none') || '/' || (archived_at is null)::text into s from public.recon_vehicles where id = ar1;
  insert into res (label, expect, outcome) values
    ('Restore brings a Sold unit back in Frontline Ready with the exit cleared', 'Frontline Ready/none/true', s),
    ('History is still there after a restore', 'true', ((select count(*) from public.recon_stage_events where vehicle_id = ar1) >= evn + 1)::text);
  -- Re-archive ar1 so the sync can restore it from the feed, and leave ar3 active so the sync will archive it.
  update public.recon_vehicles set archived_at = now() where id = ar1;
  insert into public.recon_stage_events (vehicle_id, event_type, note) values (ar1, 'archive', 'Left the vAuto inventory');

  sync := private.sync_recon_from_json(jsonb_build_object('vehicles', jsonb_build_array(
    jsonb_build_object('condition', 'Used', 'stock', 'AR-SOLD', 'vin', '1C4ARSOLD00000001', 'year', '2022', 'make', 'Jeep', 'model', 'Grand Cherokee', 'trim', 'Limited'),
    jsonb_build_object('condition', 'Used', 'stock', 'AR-WS', 'vin', '1C4ARWS0000000002', 'year', '2021', 'make', 'Ram', 'model', '1500', 'trim', 'Tradesman')
  )), 'vauto', 1);

  insert into res (label, expect, outcome) values
    ('Sync restores an archived unit that returned to the feed, but not a Wholesale unit', '1', (sync ->> 'restored')),
    ('Sync does not delete saved quotes when it archives or restores', qn::text, (select count(*)::text from public.quotes where slug like 'arquote-%')),
    ('The sold unit is back on the board after the sync restore', 'Frontline Ready/none', (select stage || '/' || coalesce(exit_outcome, 'none') from public.recon_vehicles where id = ar1)),
    ('The Wholesale unit stays Wholesale when it is still in the feed, with history kept', 'true', ((select exit_outcome = 'wholesale' and archived_at is null from public.recon_vehicles where id = ar2)
      and exists (select 1 from public.recon_stage_events where vehicle_id = ar2 and event_type = 'wholesale')
      and not exists (select 1 from public.recon_stage_events where vehicle_id = ar2 and event_type = 'restore'))::text),
    ('The sync does not add a second record for the Wholesale stock', '1', (select count(*)::text from public.recon_vehicles where stock = 'AR-WS'));
  -- A small test feed will not archive live units (the half-lot safety guard).
  -- Archive AR-FEED directly the same way the sync does, to prove nothing is deleted.
  update public.recon_vehicles set archived_at = now() where id = ar3;
  insert into public.recon_stage_events (vehicle_id, event_type, note) values (ar3, 'archive', 'Left the vAuto inventory');
  insert into res (label, expect, outcome) values
    ('A used unit that left the feed is archived, not deleted', 'Left inventory', pg_temp.val('authenticated', ua, format('select left_reason from public.recon_archive_list() where id = %L', ar3))),
    ('A recon vehicle cannot be deleted after it is archived', 'ERR 42501', pg_temp.try('authenticated', adm, format('delete from public.recon_vehicles where id = %L', ar3)));

  -- A broken email setup can never block a stage move (the trigger swallows errors) ---------------------------------
  insert into res (label, expect, outcome) values
    ('Clients cannot call the approver email functions', 'ERR 42501', pg_temp.try('authenticated', ua, 'select private.recon_approver_emails()')),
    ('Clients cannot call the Shop email function', 'ERR 42501', pg_temp.try('authenticated', ua, 'select private.recon_shop_emails()'));

  -- Line-item notes and Approver Wholesale from any stage --------------------
  nw1 := pg_temp.val('authenticated', ua, $q$select public.recon_add_vehicle('NOTE-1', null, 2020, 'Ram', '1500', 'Big Horn')->>'id'$q$)::uuid;
  perform pg_temp.try('authenticated', ua, format('select public.recon_move_stage(%L,%L)', nw1, 'CDJR Shop'));
  ni1 := pg_temp.val('authenticated', ua, format('select public.recon_add_item(%L,%L,%L,100,50)->>''id''', nw1, 'Note line', 'required'))::uuid;

  insert into res (label, expect, outcome) values
    ('Shop can add a line note', 'ok', pg_temp.try('authenticated', ua, format('select public.recon_add_item_note(%L,%L,false)', ni1, 'Waiting on the part'))),
    ('Approver can add a line note', 'ok', pg_temp.try('authenticated', ub, format('select public.recon_add_item_note(%L,%L,false)', ni1, 'Please check the price'))),
    ('Admin can add a line note', 'ok', pg_temp.try('authenticated', adm, format('select public.recon_add_item_note(%L,%L,true)', ni1, 'Quoted at the counter'))),
    ('Sales cannot add a line note', 'ERR 42501', pg_temp.try('authenticated', uc, format('select public.recon_add_item_note(%L,%L,false)', ni1, 'Sales note'))),
    ('An empty line note is rejected', 'ERR 22023', pg_temp.try('authenticated', ua, format('select public.recon_add_item_note(%L,%L,false)', ni1, '   ')));

  insert into res (label, expect, outcome) values
    ('Notes are stamped with the author and time', '3', (select count(*)::text from public.recon_item_notes where item_id = ni1 and author_id is not null and author_name is not null and created_at is not null)),
    ('Shop sees the note thread', '3', pg_temp.val('authenticated', ua, format('select count(*) from public.recon_list_item_notes(%L)', nw1))),
    ('Sales sees every note, including one marked as mentioning costs', '3', pg_temp.val('authenticated', uc, format('select count(*) from public.recon_list_item_notes(%L)', nw1))),
    ('Direct reads of line notes are denied', 'ERR 42501', pg_temp.try('authenticated', adm, 'select body from public.recon_item_notes')),
    ('Line notes cannot be edited', 'ERR 42501', pg_temp.try('authenticated', adm, format('update public.recon_item_notes set body = %L where item_id = %L', 'changed', ni1))),
    ('Line notes cannot be deleted', 'ERR 42501', pg_temp.try('authenticated', adm, format('delete from public.recon_item_notes where item_id = %L', ni1)));

  perform pg_temp.try('authenticated', ua, format('select public.recon_add_item_note(%L,%L,false)', ni1, 'Customer wants this, about $450'));
  insert into res (label, expect, outcome) values
    ('Sales sees the note that has a dollar amount', '4', pg_temp.val('authenticated', uc, format('select count(*) from public.recon_list_item_notes(%L)', nw1))),
    ('Dollar amounts in notes are masked for Sales', 'Customer wants this, about [cost hidden]', pg_temp.val('authenticated', uc, format('select body from public.recon_list_item_notes(%L) where body like %L', nw1, 'Customer wants%'))),
    ('Shop sees the dollar amount in the note', 'Customer wants this, about $450', pg_temp.val('authenticated', ua, format('select body from public.recon_list_item_notes(%L) where body like %L', nw1, 'Customer wants%'))),
    ('Shop still sees the dollar-amount note', '4', pg_temp.val('authenticated', ua, format('select count(*) from public.recon_list_item_notes(%L)', nw1)));

  -- nw1 is in CDJR Shop with a pending line.
  insert into res (label, expect, outcome) values
    ('Shop cannot move a vehicle to Wholesale from CDJR Shop', 'ERR 42501', pg_temp.try('authenticated', ua, format('select public.recon_mark_wholesale(%L,%L)', nw1, 'Sold at auction'))),
    ('Sales cannot move a vehicle to Wholesale', 'ERR 42501', pg_temp.try('authenticated', uc, format('select public.recon_mark_wholesale(%L,%L)', nw1, 'Sold at auction'))),
    ('Approver Wholesale from CDJR Shop needs a reason', 'ERR 22023', pg_temp.try('authenticated', ub, format('select public.recon_mark_wholesale(%L)', nw1))),
    ('Approver moves a CDJR Shop vehicle to Wholesale with a reason', 'ok', pg_temp.try('authenticated', ub, format('select public.recon_mark_wholesale(%L,%L)', nw1, 'Sold at auction')));
  select exit_outcome || '/' || (exited_by = ub)::text into s from public.recon_vehicles where id = nw1;
  insert into res (label, expect, outcome) values
    ('The anytime Wholesale exit is recorded with the approver', 'wholesale/true', s),
    ('The history has Moved to Wholesale with the reason', '1', (select count(*)::text from public.recon_stage_events where vehicle_id = nw1 and event_type = 'wholesale' and actor_id = ub and note = 'Sold at auction')),
    ('Pending lines stay pending after an anytime Wholesale', 'pending', (select status from public.recon_work_items where id = ni1)),
    ('The open request is closed after Wholesale', '0', (select count(*)::text from public.recon_work_requests where vehicle_id = nw1 and status = 'open')),
    ('The Wholesale unit is in the archive', 'Wholesale', pg_temp.val('authenticated', ua, format('select left_reason from public.recon_archive_list() where id = %L', nw1)));

  -- Bulk approve/decline and bulk completion --------------------------------
  bk1 := pg_temp.val('authenticated', ua, $q$select public.recon_add_vehicle('BULK-1')->>'id'$q$)::uuid;
  perform pg_temp.try('authenticated', ua, format('select public.recon_move_stage(%L,%L)', bk1, 'CDJR Shop'));
  bi1 := pg_temp.val('authenticated', ua, format('select public.recon_add_item(%L,%L,%L,10,10)->>''id''', bk1, 'Bulk A', 'required'))::uuid;
  bi2 := pg_temp.val('authenticated', ua, format('select public.recon_add_item(%L,%L,%L,10,10)->>''id''', bk1, 'Bulk B', 'required'))::uuid;
  bi3 := pg_temp.val('authenticated', ua, format('select public.recon_add_item(%L,%L,%L,10,10)->>''id''', bk1, 'Bulk C', 'recommended'))::uuid;
  perform pg_temp.try('authenticated', ua, format('select public.recon_move_stage(%L,%L)', bk1, 'Pending Approval'));
  perform pg_temp.try('authenticated', ub, format('select public.recon_decide_item(%L,%L)', bi3, 'approved'));

  insert into res (label, expect, outcome) values
    ('Shop cannot approve all', 'ERR 42501', pg_temp.try('authenticated', ua, format('select public.recon_decide_all(%L,%L)', bk1, 'approved'))),
    ('Sales cannot decline all', 'ERR 42501', pg_temp.try('authenticated', uc, format('select public.recon_decide_all(%L,%L)', bk1, 'declined'))),
    ('Approver approves all undecided lines', 'ok', pg_temp.try('authenticated', ub, format('select public.recon_decide_all(%L,%L)', bk1, 'approved')));
  insert into res (label, expect, outcome) values
    ('Approve all writes one approval row per newly decided line', '2', (select count(*)::text from public.recon_approvals where item_id in (bi1, bi2) and decision = 'approved' and decided_by = ub and decided_at is not null)),
    ('Approve all does not re-decide a line that was already approved', '1', (select count(*)::text from public.recon_approvals where item_id = bi3)),
    ('Approve all advances the vehicle to CDJR Shop Approved like single approvals', 'CDJR Shop Approved', (select stage from public.recon_vehicles where id = bk1)),
    ('Approver cannot complete all', 'ERR 42501', pg_temp.try('authenticated', ub, format('select public.recon_complete_all(%L)', bk1))),
    ('Shop marks all approved lines completed', 'ok', pg_temp.try('authenticated', ua, format('select public.recon_complete_all(%L)', bk1)));
  insert into res (label, expect, outcome) values
    ('Mark all completed stamps who and when on each line', '3', (select count(*)::text from public.recon_work_items where vehicle_id = bk1 and status = 'completed' and completed_by = ua and completed_at is not null)),
    ('Mark all completed does not advance the stage', 'CDJR Shop Approved', (select stage from public.recon_vehicles where id = bk1)),
    ('Mark all completed with nothing left to complete is refused', 'ERR 23514', pg_temp.try('authenticated', ua, format('select public.recon_complete_all(%L)', bk1)));

  bk2 := pg_temp.val('authenticated', ua, $q$select public.recon_add_vehicle('BULK-2')->>'id'$q$)::uuid;
  perform pg_temp.try('authenticated', ua, format('select public.recon_move_stage(%L,%L)', bk2, 'CDJR Shop'));
  bj1 := pg_temp.val('authenticated', ua, format('select public.recon_add_item(%L,%L,%L,5,5)->>''id''', bk2, 'Decline A', 'required'))::uuid;
  bj2 := pg_temp.val('authenticated', ua, format('select public.recon_add_item(%L,%L,%L,5,5)->>''id''', bk2, 'Decline B', 'required'))::uuid;
  perform pg_temp.try('authenticated', ua, format('select public.recon_move_stage(%L,%L)', bk2, 'Pending Approval'));
  insert into res (label, expect, outcome) values
    ('Approver declines all with a note', 'ok', pg_temp.try('authenticated', ub, format('select public.recon_decide_all(%L,%L,%L)', bk2, 'declined', 'Not worth it')));
  insert into res (label, expect, outcome) values
    ('Decline all stores the note on each approval row', '2', (select count(*)::text from public.recon_approvals where item_id in (bj1, bj2) and decision = 'declined' and notes = 'Not worth it' and decided_by = ub)),
    ('Decline all leaves the vehicle in Pending Approval', 'Pending Approval', (select stage from public.recon_vehicles where id = bk2)),
    ('After decline all, the all-declined Wholesale path works without a reason', 'ok', pg_temp.try('authenticated', ub, format('select public.recon_mark_wholesale(%L)', bk2)));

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
