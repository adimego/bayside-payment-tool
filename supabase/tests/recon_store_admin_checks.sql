-- Store Admin checks: per-store admin grants (including one person at several stores),
-- in-store admin actions allowed, cross-store actions refused, and escalation attempts refused.
-- Runs in ONE DO block and always ends by raising an exception that carries the results,
-- so everything it does is rolled back. Safe to re-run.
do $do$
declare
  adm uuid; adm2 uuid; ua uuid; ub uuid; uc uuid; ud uuid;
  v1 uuid; v2 uuid; v3 uuid; v2b uuid; i2 uuid; sid uuid;
  n bigint;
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

  select (array_agg(id order by created_at))[1], (array_agg(id order by created_at))[2] into adm, adm2
    from public.profiles where role = 'admin' and status = 'approved';
  select (array_agg(id order by created_at))[1], (array_agg(id order by created_at))[2],
         (array_agg(id order by created_at))[3], (array_agg(id order by created_at))[4]
    into ua, ub, uc, ud
    from public.profiles where role = 'staff' and status = 'approved';

  delete from public.user_store_admins;
  delete from public.user_roles where user_id in (ua, ub, uc, ud);
  insert into public.user_roles (user_id, role) values (ua, 'shop'), (ub, 'approver'), (uc, 'sales');
  -- ua: Shop at store 1. ub: Approver at stores 1 and 2. uc: Sales at stores 1 and 2.
  -- ud: Store Admin at stores 2 (Ford) and 3 (KIA), and also has plain access to store 1.
  delete from public.user_stores where user_id in (ua, ub, uc, ud);
  insert into public.user_stores (user_id, store_id) values (ua, 1), (ub, 1), (ub, 2), (uc, 2), (ud, 1);

  insert into res (label, expect, outcome) values
    ('A non-admin cannot grant Store Admin', 'ERR 42501', pg_temp.try('authenticated', ua, format('select public.admin_set_store_admins(%L, %L::integer[])', ud, '{2}'))),
    ('Anonymous cannot grant Store Admin', 'ERR 42501', pg_temp.try('anon', null, format('select public.admin_set_store_admins(%L, %L::integer[])', ud, '{2}'))),
    ('Global Admin grants Store Admin at Ford and KIA', '{2,3}', pg_temp.val('authenticated', adm, format('select public.admin_set_store_admins(%L, %L::integer[])::text', ud, '{3,2}')));
  insert into res (label, expect, outcome) values
    ('Granting Store Admin also gives access to those stores', '1,2,3', (select string_agg(store_id::text, ',' order by store_id) from public.user_stores where user_id = ud));
  insert into res (label, expect, outcome) values
    ('Unknown store is refused', 'ERR P0001', pg_temp.try('authenticated', adm, format('select public.admin_set_store_admins(%L, %L::integer[])', ud, '{99}'))),
    ('A global Admin cannot also be made Store Admin', 'ERR P0001', pg_temp.try('authenticated', adm, format('select public.admin_set_store_admins(%L, %L::integer[])', adm2, '{2}'))),
    ('Store Admin reports their Store Admin stores', '{2,3}', pg_temp.val('authenticated', ud, 'select public.my_store_admin_stores()::text')),
    ('A Shop user has no Store Admin stores', '{}', pg_temp.val('authenticated', ua, 'select public.my_store_admin_stores()::text')),
    ('Store Admin sees the stores they manage plus store 1', '3', pg_temp.val('authenticated', ud, 'select count(*) from public.stores')),
    ('Clients cannot write Store Admin grants directly', 'ERR 42501', pg_temp.try('authenticated', ud, format('insert into public.user_store_admins (user_id, store_id) values (%L, 1)', ud))),
    ('Clients cannot delete Store Admin grants directly', 'ERR 42501', pg_temp.try('authenticated', ud, 'delete from public.user_store_admins')),
    ('profiles.role stays staff for a Store Admin', 'staff', (select role from public.profiles where id = ud));

  -- Vehicles: store 1 (CDJR VA), store 2 (Ford), store 3 (KIA)
  v1 := pg_temp.val('authenticated', adm, $q$select public.recon_add_vehicle('SA-VA', null, 2022, 'Ram', '1500', 'Tradesman', 1)->>'id'$q$)::uuid;
  v2 := pg_temp.val('authenticated', adm, $q$select public.recon_add_vehicle('SA-FORD', null, 2022, 'Ford', 'F-150', 'XLT', 2)->>'id'$q$)::uuid;
  v2b := pg_temp.val('authenticated', adm, $q$select public.recon_add_vehicle('SA-FORD2', null, 2022, 'Ford', 'Edge', 'SEL', 2)->>'id'$q$)::uuid;
  v3 := pg_temp.val('authenticated', adm, $q$select public.recon_add_vehicle('SA-KIA', null, 2022, 'Kia', 'Sorento', 'LX', 3)->>'id'$q$)::uuid;

  insert into res (label, expect, outcome) values
    ('Store Admin adds a vehicle at Ford', 'ok', pg_temp.try('authenticated', ud, $q$select public.recon_add_vehicle('SA-FORD3', null, 2021, 'Ford', 'Escape', 'SE', 2)$q$)),
    ('Store Admin adds a vehicle at KIA', 'ok', pg_temp.try('authenticated', ud, $q$select public.recon_add_vehicle('SA-KIA2', null, 2021, 'Kia', 'Soul', 'S', 3)$q$)),
    ('Store Admin cannot add a vehicle at CDJR VA, where they only have plain access', 'ERR 42501', pg_temp.try('authenticated', ud, $q$select public.recon_add_vehicle('SA-VA2', null, 2021, 'Ram', '1500', 'Tradesman', 1)$q$)),
    ('Store Admin moves a Ford vehicle to CDJR Shop', 'ok', pg_temp.try('authenticated', ud, format('select public.recon_move_stage(%L,%L)', v2, 'CDJR Shop'))),
    ('Store Admin cannot move a CDJR VA vehicle', 'ERR 42501', pg_temp.try('authenticated', ud, format('select public.recon_move_stage(%L,%L)', v1, 'CDJR Shop'))),
    ('Store Admin sets the RO # at Ford', 'ok', pg_temp.try('authenticated', ud, format($q$select public.recon_set_ro_number(%L, 'RO-77')$q$, v2))),
    ('Store Admin cannot set the RO # at CDJR VA', 'ERR 42501', pg_temp.try('authenticated', ud, format($q$select public.recon_set_ro_number(%L, 'RO-77')$q$, v1)));

  i2 := pg_temp.val('authenticated', ud, format($q$select public.recon_add_item(%L, 'Ford brakes', 'required', 100, 50)->>'id'$q$, v2))::uuid;
  insert into res (label, expect, outcome) values
    ('Store Admin adds a line at Ford', 'true', (i2 is not null)::text),
    ('Store Admin edits a line at Ford', 'ok', pg_temp.try('authenticated', ud, format($q$select public.recon_update_item(%L, 'Ford brakes and rotors', 'required', 120, 60)$q$, i2))),
    ('Store Admin adds a line note at Ford', 'ok', pg_temp.try('authenticated', ud, format($q$select public.recon_add_item_note(%L, 'Checked')$q$, i2))),
    ('Store Admin moves the Ford vehicle to Pending Approval', 'ok', pg_temp.try('authenticated', ud, format('select public.recon_move_stage(%L,%L)', v2, 'Pending Approval'))),
    ('Store Admin approves a line at Ford', 'ok', pg_temp.try('authenticated', ud, format($q$select public.recon_decide_item(%L, 'approved', null)$q$, i2))),
    ('Store Admin uses an Admin move to any stage at KIA', 'ok', pg_temp.try('authenticated', ud, format($q$select public.recon_admin_move(%L, 'Frontline Ready', 'Store admin move')$q$, v3)));
  insert into res (label, expect, outcome) values
    ('Approving the last line leaves the Ford vehicle decided', 'approved', (select status from public.recon_work_items where id = i2));
  insert into res (label, expect, outcome) values
    ('The Admin move at KIA is recorded as an override', 'true', (select (v.stage = 'Frontline Ready' and exists (select 1 from public.recon_stage_events e where e.vehicle_id = v.id and e.is_override and e.to_stage = 'Frontline Ready'))::text from public.recon_vehicles v where v.id = v3));
  insert into res (label, expect, outcome) values
    ('Store Admin uses an Admin move to Wholesale at Ford', 'ok', pg_temp.try('authenticated', ud, format($q$select public.recon_admin_move(%L, 'Wholesale', 'Store admin')$q$, v2b))),
    ('Store Admin cannot use an Admin move at CDJR VA', 'ERR 42501', pg_temp.try('authenticated', ud, format($q$select public.recon_admin_move(%L, 'Frontline Ready', 'Nope')$q$, v1))),
    ('The CDJR VA vehicle did not move', 'New Arrival', (select stage from public.recon_vehicles where id = v1)),
    ('Store Admin puts a Wholesale vehicle back at Ford', 'ok', pg_temp.try('authenticated', ud, format($q$select public.recon_return_from_wholesale(%L, 'Back to retail')$q$, v2b))),
    ('Store Admin adds an additional task at KIA', 'ok', pg_temp.try('authenticated', ud, format($q$select public.recon_change_vehicle_task(%L, 'add', null, 'Detail')$q$, v3))),
    ('Store Admin cannot add an additional task at CDJR VA', 'ERR 42501', pg_temp.try('authenticated', ud, format($q$select public.recon_change_vehicle_task(%L, 'add', null, 'Detail')$q$, v1))),
    ('Store Admin sees Ford and KIA line items', 'true', (pg_temp.val('authenticated', ud, format('select count(*) from public.recon_work_items where vehicle_id = %L', v2))::int >= 1)::text),
    ('A CDJR VA Shop user still cannot Admin-move', 'ERR 42501', pg_temp.try('authenticated', ua, format($q$select public.recon_admin_move(%L, 'Frontline Ready', 'Nope')$q$, v1))),
    ('A Ford Approver still cannot Admin-move', 'ERR 42501', pg_temp.try('authenticated', ub, format($q$select public.recon_admin_move(%L, 'Frontline Ready', 'Nope')$q$, v2))),
    ('Global Admin can still Admin-move at CDJR VA', 'ok', pg_temp.try('authenticated', adm, format($q$select public.recon_admin_move(%L, 'CDJR Shop', 'Admin')$q$, v1)));

  -- Archive and restore
  perform set_config('request.jwt.claims', '', true);
  update public.recon_vehicles set archived_at = now() where id in (v3, v1);
  insert into res (label, expect, outcome) values
    ('Store Admin restores an archived KIA vehicle', 'ok', pg_temp.try('authenticated', ud, format('select public.recon_restore_vehicle(%L)', v3))),
    ('Store Admin cannot restore an archived CDJR VA vehicle', 'ERR 42501', pg_temp.try('authenticated', ud, format('select public.recon_restore_vehicle(%L)', v1))),
    ('Global Admin can still restore at CDJR VA', 'ok', pg_temp.try('authenticated', adm, format('select public.recon_restore_vehicle(%L)', v1)));

  -- Reports and global settings
  insert into res (label, expect, outcome) values
    ('Store Admin can open shop time reports', 'true', (pg_temp.val('authenticated', ud, 'select public.recon_metrics(30, null) is not null'))),
    ('Store Admin reports cover only their Store Admin stores', '2', pg_temp.val('authenticated', ud, $q$select jsonb_array_length(public.recon_completion_distribution(30, null)->'stores')$q$)),
    ('Store Admin can open the spend report', 'true', (pg_temp.val('authenticated', ud, 'select public.recon_spend_report(30, null) is not null'))),
    ('Store Admin cannot change the global metrics start', 'ERR 42501', pg_temp.try('authenticated', ud, 'select public.recon_set_metrics_start(now())')),
    ('Store Admin cannot delete shared saved items', '0', pg_temp.val('authenticated', ud, 'with d as (delete from public.recon_saved_items returning 1) select count(*) from d')),
    ('Store Admin cannot read other people''s saved quotes', '0', pg_temp.val('authenticated', ud, format('select count(*) from public.quotes where staff_id <> %L', ud))),
    ('Sales still cannot open shop time reports', 'ERR 42501', pg_temp.try('authenticated', uc, 'select public.recon_metrics(30, null)'));

  -- User management
  insert into res (label, expect, outcome) values
    ('Store Admin can read profiles of users in their stores', '1', pg_temp.val('authenticated', ud, format('select count(*) from public.profiles where id = %L', uc))),
    ('Store Admin cannot read profiles of users outside their stores', '0', pg_temp.val('authenticated', ud, format('select count(*) from public.profiles where id in (%L, %L, %L)', ua, ub, adm))),
    ('Store Admin gives Sales the Shop role at their stores', 'ok', pg_temp.try('authenticated', ud, format($q$select public.admin_set_roles(%L, %L::text[])$q$, uc, '{sales,shop}'))),
    ('Store Admin cannot give the global Admin role', 'ERR 42501', pg_temp.try('authenticated', ud, format($q$select public.admin_set_roles(%L, %L::text[])$q$, uc, '{admin}'))),
    ('Store Admin cannot change a global Admin''s roles', 'ERR 42501', pg_temp.try('authenticated', ud, format($q$select public.admin_set_roles(%L, %L::text[])$q$, adm2, '{shop}'))),
    ('Store Admin cannot change their own roles', 'ERR 42501', pg_temp.try('authenticated', ud, format($q$select public.admin_set_roles(%L, %L::text[])$q$, ud, '{shop,approver}'))),
    ('Store Admin cannot change roles of a user at CDJR VA only', 'ERR 42501', pg_temp.try('authenticated', ud, format($q$select public.admin_set_roles(%L, %L::text[])$q$, ua, '{shop,approver}'))),
    ('Store Admin cannot change roles of a user who also belongs to CDJR VA', 'ERR 42501', pg_temp.try('authenticated', ud, format($q$select public.admin_set_roles(%L, %L::text[])$q$, ub, '{shop}'))),
    ('Store Admin assigns their user to KIA', '{2,3}', pg_temp.val('authenticated', ud, format('select public.admin_set_stores(%L, %L::integer[])::text', uc, '{2,3}'))),
    ('Store Admin cannot assign a store they do not manage', 'ERR 42501', pg_temp.try('authenticated', ud, format('select public.admin_set_stores(%L, %L::integer[])', uc, '{1,2}'))),
    ('Store Admin cannot widen their own stores', 'ERR 42501', pg_temp.try('authenticated', ud, format('select public.admin_set_stores(%L, %L::integer[])', ud, '{1,2,3,4}'))),
    ('Store Admin cannot grant Store Admin', 'ERR 42501', pg_temp.try('authenticated', ud, format('select public.admin_set_store_admins(%L, %L::integer[])', uc, '{2}'))),
    ('Store Admin cannot make themselves Store Admin elsewhere', 'ERR 42501', pg_temp.try('authenticated', ud, format('select public.admin_set_store_admins(%L, %L::integer[])', ud, '{1,2,3}'))),
    ('Store Admin cannot make themselves a global Admin directly', 'ok', pg_temp.try('authenticated', ud, format($q$update public.profiles set role = 'admin' where id = %L$q$, ud))),
    ('profiles.role is still staff after that attempt', 'staff', (select role from public.profiles where id = ud)),
    ('Store Admin cannot approve themselves or change own status', 'ok', pg_temp.try('authenticated', ud, format($q$update public.profiles set status = 'denied' where id = %L$q$, ud))),
    ('Own status is unchanged', 'approved', (select status from public.profiles where id = ud)),
    ('Store Admin deactivates a user of their stores', 'denied', pg_temp.val('authenticated', ud, format($q$select public.store_admin_set_status(%L, 'denied')$q$, uc))),
    ('Store Admin reactivates that user', 'approved', pg_temp.val('authenticated', ud, format($q$select public.store_admin_set_status(%L, 'approved')$q$, uc))),
    ('Store Admin cannot deactivate a global Admin', 'ERR 42501', pg_temp.val('authenticated', ud, format($q$select public.store_admin_set_status(%L, 'denied')$q$, adm2))),
    ('Store Admin cannot deactivate a CDJR VA user', 'ERR 42501', pg_temp.val('authenticated', ud, format($q$select public.store_admin_set_status(%L, 'denied')$q$, ua))),
    ('A Shop user cannot use the Store Admin status function', 'ERR 42501', pg_temp.val('authenticated', ua, format($q$select public.store_admin_set_status(%L, 'denied')$q$, uc))),
    ('Direct status change of a global Admin by a Store Admin changes nothing', 'approved', (select status from public.profiles where id = adm2)),
    ('Store Admin cannot update a global Admin profile directly', '0', pg_temp.val('authenticated', ud, format($q$with u as (update public.profiles set status = 'denied' where id = %L returning 1) select count(*) from u$q$, adm2))),
    ('Store Admin sees notification settings of users they manage', 'true', (pg_temp.val('authenticated', ud, format('select count(*) from public.recon_get_notify_prefs() where user_id = %L', uc)) = '1')::text),
    ('Store Admin does not see notification settings of CDJR VA users', '0', pg_temp.val('authenticated', ud, format('select count(*) from public.recon_get_notify_prefs() where user_id = %L', ua))),
    ('Store Admin changes notification settings of a user they manage', 'ok', pg_temp.try('authenticated', ud, format('select public.recon_set_notify_prefs(%L, false, false)', uc))),
    ('Store Admin cannot change notification settings of a CDJR VA user', 'ERR 42501', pg_temp.try('authenticated', ud, format('select public.recon_set_notify_prefs(%L, false, false)', ua)));

  -- Another Store Admin cannot be edited by a Store Admin
  perform pg_temp.try('authenticated', adm, format('select public.admin_set_store_admins(%L, %L::integer[])', uc, '{2}'));
  insert into res (label, expect, outcome) values
    ('Store Admin cannot change another Store Admin''s roles', 'ERR 42501', pg_temp.try('authenticated', ud, format($q$select public.admin_set_roles(%L, %L::text[])$q$, uc, '{sales}'))),
    ('Store Admin cannot change another Store Admin''s stores', 'ERR 42501', pg_temp.try('authenticated', ud, format('select public.admin_set_stores(%L, %L::integer[])', uc, '{2}')));
  perform pg_temp.try('authenticated', adm, format('select public.admin_set_store_admins(%L, %L::integer[])', uc, '{}'));

  -- Removing a store removes Store Admin there; deactivation turns it off
  insert into res (label, expect, outcome) values
    ('Global Admin removes KIA access from the Store Admin', 'ok', pg_temp.try('authenticated', adm, format('select public.admin_set_stores(%L, %L::integer[])', ud, '{1,2}')));
  insert into res (label, expect, outcome) values
    ('Store Admin at KIA is removed with the store', '2', (select string_agg(store_id::text, ',' order by store_id) from public.user_store_admins where user_id = ud));
  insert into res (label, expect, outcome) values
    ('Former KIA Store Admin cannot Admin-move at KIA', 'ERR 42501', pg_temp.try('authenticated', ud, format($q$select public.recon_admin_move(%L, 'CDJR Shop', 'Nope')$q$, v3))),
    ('Still Store Admin at Ford', 'ok', pg_temp.try('authenticated', ud, format($q$select public.recon_admin_move(%L, 'Frontline Ready', 'Still')$q$, v2b)));
  perform set_config('request.jwt.claims', json_build_object('sub', adm, 'role', 'authenticated')::text, true);
  update public.profiles set status = 'denied' where id = ud;
  perform set_config('request.jwt.claims', '', true);
  insert into res (label, expect, outcome) values
    ('A deactivated Store Admin has no Store Admin stores', '{}', pg_temp.val('authenticated', ud, 'select public.my_store_admin_stores()::text')),
    ('A deactivated Store Admin cannot Admin-move at Ford', 'ERR 42501', pg_temp.try('authenticated', ud, format($q$select public.recon_admin_move(%L, 'CDJR Shop', 'Nope')$q$, v2b)));
  perform set_config('request.jwt.claims', json_build_object('sub', adm, 'role', 'authenticated')::text, true);
  update public.profiles set status = 'approved' where id = ud;
  perform set_config('request.jwt.claims', '', true);

  -- Global Admin promotes the Store Admin to global Admin: global rights everywhere
  perform pg_temp.try('authenticated', adm, format($q$select public.admin_set_roles(%L, %L::text[])$q$, ud, '{admin}'));
  insert into res (label, expect, outcome) values
    ('A promoted global Admin can Admin-move at CDJR VA', 'ok', pg_temp.try('authenticated', ud, format($q$select public.recon_admin_move(%L, 'Pending Approval', 'Admin')$q$, v1)));

  update res set pass = case
    when expect = 'ERR' then outcome like 'ERR%'
    when expect like 'ERR %' then outcome like expect || '%'
    else outcome = expect end;

  raise exception 'RLS_RESULTS: %', (select case when bool_and(coalesce(pass, false))
    then count(*) || ' of ' || count(*) || ' passed. Failures: []'
    else (select jsonb_agg(jsonb_build_object('n', seq, 'test', label, 'expect', expect, 'got', left(outcome, 160))) from res where not coalesce(pass, false)) :: text end from res);
end
$do$;
