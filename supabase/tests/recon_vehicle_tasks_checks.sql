-- Additional tasks: permissions by role and store, validation, history, archive and restore.
-- Runs in ONE DO block and always ends by raising an exception carrying the results,
-- so everything it does (including queued notification requests) is rolled back.
do $do$
declare
  adm uuid; shop uuid; appr uuid; sales uuid; other uuid;
  v1 uuid; v2 uuid; ford uuid;
  tid uuid; fid uuid; st text; act text; who uuid;
  before_v jsonb; metrics_before text; metrics_after text; snapshot jsonb;
  feed jsonb;
begin
  create temp table res (seq serial, label text, expect text, outcome text, pass boolean);
  execute $f$
    create function pg_temp.val(p_role text, p_uid uuid, p_sql text) returns text language plpgsql as $b$
    declare result text;
    begin
      perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', p_role)::text, true);
      execute format('set local role %I', p_role);
      begin
        execute p_sql into result;
      exception when others then
        result := 'ERR ' || sqlstate || ': ' || sqlerrm;
      end;
      reset role;
      return result;
    end $b$ $f$;

  execute $f$
    create function pg_temp.check(p_label text, p_expect text, p_outcome text) returns void language plpgsql as $b$
    begin
      insert into pg_temp.res(label, expect, outcome) values (p_label, p_expect, p_outcome);
    end $b$ $f$;

  execute $f$
    create function pg_temp.act(p_uid uuid, p_vehicle uuid, p_action text, p_task uuid default null, p_description text default null)
    returns text language plpgsql as $b$
    declare result text;
    begin
      result := pg_temp.val(case when p_uid is null then 'anon' else 'authenticated' end, p_uid,
        format('select public.recon_change_vehicle_task(%L,%L,%L,%L)', p_vehicle, p_action, p_task, p_description));
      if result like 'ERR%' then return result; end if;
      return 'ok';
    end $b$ $f$;

  select id into adm from public.profiles where role = 'admin' and status = 'approved' limit 1;
  select (array_agg(id order by created_at))[1], (array_agg(id order by created_at))[2],
         (array_agg(id order by created_at))[3], (array_agg(id order by created_at))[4]
    into shop, appr, sales, other
    from public.profiles where role = 'staff' and status = 'approved';
  delete from public.user_roles where user_id in (shop, appr, sales, other);
  insert into public.user_roles (user_id, role) values
    (shop, 'shop'), (appr, 'approver'), (sales, 'sales'), (other, 'approver');
  delete from public.user_stores where user_id in (shop, appr, sales, other);
  insert into public.user_stores (user_id, store_id) values (shop, 1), (appr, 1), (sales, 1), (other, 2);

  insert into public.recon_vehicles (store_id, stock, source) values (1, 'TASKTEST-1', 'vauto') returning id into v1;
  insert into public.recon_vehicles (store_id, stock, source) values (1, 'TASKTEST-2', 'manual') returning id into v2;
  insert into public.recon_vehicles (store_id, stock, source) values (2, 'TASKTEST-1', 'manual') returning id into ford;
  select to_jsonb(v) into before_v from public.recon_vehicles v where id = v1;

  perform pg_temp.check('RLS is enabled on tasks and task history', '2',
    (select count(*)::text from pg_class where oid in ('public.recon_vehicle_tasks'::regclass,'public.recon_vehicle_task_events'::regclass) and relrowsecurity));

  perform pg_temp.check('Approver adds a task', 'ok', pg_temp.act(appr, v1, 'add', null, E'  Check the spare key \n'));
  select id into tid from public.recon_vehicle_tasks where vehicle_id = v1;
  perform pg_temp.check('Creator, time, store and trimmed text are recorded', 'true',
    (select (description = 'Check the spare key' and created_by = appr
      and created_by_name is not distinct from (select full_name from public.profiles where id = appr)
      and created_at is not null and store_id = 1 and completed_at is null)::text
     from public.recon_vehicle_tasks where id = tid));
  perform pg_temp.check('Admin adds a task at another store', 'ok', pg_temp.act(adm, ford, 'add', null, 'Ford task'));
  select id into fid from public.recon_vehicle_tasks where vehicle_id = ford;

  -- Everyone who can see the vehicle can read its tasks.
  perform pg_temp.check('Shop reads tasks', '1', pg_temp.val('authenticated', shop, format('select jsonb_array_length(public.recon_list_vehicle_tasks(%L)->''tasks'')', v1)));
  perform pg_temp.check('Approver reads tasks', '1', pg_temp.val('authenticated', appr, format('select jsonb_array_length(public.recon_list_vehicle_tasks(%L)->''tasks'')', v1)));
  perform pg_temp.check('Sales reads tasks', '1', pg_temp.val('authenticated', sales, format('select jsonb_array_length(public.recon_list_vehicle_tasks(%L)->''tasks'')', v1)));
  perform pg_temp.check('Admin reads tasks at any store', '1', pg_temp.val('authenticated', adm, format('select jsonb_array_length(public.recon_list_vehicle_tasks(%L)->''tasks'')', ford)));
  perform pg_temp.check('Another store cannot read tasks or history', 'ERR 42501', pg_temp.val('authenticated', other, format('select public.recon_list_vehicle_tasks(%L)', v1)));
  perform pg_temp.check('Private read function also enforces stores', 'ERR 42501', pg_temp.val('authenticated', other, format('select private.recon_list_vehicle_tasks(%L)', v1)));
  perform pg_temp.check('Anonymous cannot read tasks', 'ERR 42501', pg_temp.val('anon', null, format('select public.recon_list_vehicle_tasks(%L)', v1)));
  perform pg_temp.check('Anonymous cannot read board counts', 'ERR 42501', pg_temp.val('anon', null, 'select count(*) from public.recon_open_task_counts()'));
  perform pg_temp.check('Board counts include own store', '1', pg_temp.val('authenticated', shop, format('select coalesce(sum(open_count),0) from public.recon_open_task_counts() where vehicle_id = %L', v1)));
  perform pg_temp.check('Board counts exclude other stores', '0', pg_temp.val('authenticated', other, format('select coalesce(sum(open_count),0) from public.recon_open_task_counts() where vehicle_id = %L', v1)));

  foreach act in array array['add','edit','remove','complete','reopen'] loop
    perform pg_temp.check('Sales cannot ' || act, 'ERR 42501', pg_temp.act(sales, v1, act, tid, 'Changed'));
    perform pg_temp.check('Another store Approver cannot ' || act, 'ERR 42501', pg_temp.act(other, v1, act, tid, 'Changed'));
    perform pg_temp.check('Anonymous cannot ' || act, 'ERR 42501', pg_temp.act(null, v1, act, tid, 'Changed'));
    if act <> 'add' then
      perform pg_temp.check('Cannot ' || act || ' a task through a different vehicle', 'ERR P0002', pg_temp.act(adm, ford, act, tid, 'Changed'));
    end if;
  end loop;
  foreach act in array array['add','edit','remove'] loop
    perform pg_temp.check('Shop cannot ' || act, 'ERR 42501', pg_temp.act(shop, v1, act, tid, 'Changed'));
  end loop;
  perform pg_temp.check('Private write function also enforces roles', 'ERR 42501',
    pg_temp.val('authenticated', sales, format('select private.recon_change_vehicle_task(%L,''add'',null,''X'')', v1)));
  perform pg_temp.check('Private write function also enforces stores', 'ERR 42501',
    pg_temp.val('authenticated', other, format('select private.recon_change_vehicle_task(%L,''add'',null,''X'')', v1)));

  foreach act in array array['recon_vehicle_tasks','recon_vehicle_task_events'] loop
    perform pg_temp.check('No direct read of ' || act, 'ERR 42501', pg_temp.val('authenticated', appr, 'select count(*) from public.' || act));
    perform pg_temp.check('No anonymous direct read of ' || act, 'ERR 42501', pg_temp.val('anon', null, 'select count(*) from public.' || act));
    perform pg_temp.check('No direct insert into ' || act, 'ERR 42501', pg_temp.val('authenticated', appr, 'insert into public.' || act || ' default values returning id'));
    perform pg_temp.check('No direct update of ' || act, 'ERR 42501', pg_temp.val('authenticated', appr, 'update public.' || act || ' set description = ''X'' returning id'));
    perform pg_temp.check('No direct delete from ' || act, 'ERR 42501', pg_temp.val('authenticated', appr, 'delete from public.' || act || ' returning id'));
  end loop;

  perform pg_temp.check('Blank task is refused', 'ERR 22023', pg_temp.act(appr, v1, 'add', null, '   '));
  perform pg_temp.check('Null task is refused', 'ERR 22023', pg_temp.act(appr, v1, 'add', null, null));
  perform pg_temp.check('201 characters are refused', 'ERR 22001', pg_temp.act(appr, v1, 'add', null, repeat('A',201)));
  perform pg_temp.check('Multiple lines are refused', 'ERR 22023', pg_temp.act(appr, v1, 'add', null, E'one\ntwo'));
  perform pg_temp.check('Unknown action is refused', 'ERR 22023', pg_temp.act(appr, v1, 'unknown', tid, 'X'));
  perform pg_temp.check('200 characters are allowed', 'ok', pg_temp.act(appr, v2, 'add', null, repeat('A',200)));

  perform pg_temp.check('Approver edits a task', 'ok', pg_temp.act(appr, v1, 'edit', tid, 'Check both keys and $50'));
  perform pg_temp.check('Editor and time are recorded', 'true',
    (select (updated_by = appr and updated_at is not null and created_by = appr)::text from public.recon_vehicle_tasks where id = tid));
  perform pg_temp.check('Costs written into a task are hidden from Sales', 'Check both keys and [cost hidden]',
    pg_temp.val('authenticated', sales, format('select public.recon_list_vehicle_tasks(%L)->''tasks''->0->>''description''', v1)));
  perform pg_temp.check('Costs in task history are hidden from Sales', 'Check both keys and [cost hidden]',
    pg_temp.val('authenticated', sales, format('select public.recon_list_vehicle_tasks(%L)->''events''->0->>''description''', v1)));

  perform pg_temp.check('Shop completes a task', 'ok', pg_temp.act(shop, v1, 'complete', tid));
  perform pg_temp.check('Completer and time are recorded', 'true',
    (select (completed_by = shop and completed_at is not null
      and completed_by_name is not distinct from (select full_name from public.profiles where id = shop))::text
     from public.recon_vehicle_tasks where id = tid));
  perform pg_temp.check('Completing again is harmless', 'ok', pg_temp.act(appr, v1, 'complete', tid));
  perform pg_temp.check('Original completer is kept', shop::text, (select completed_by::text from public.recon_vehicle_tasks where id = tid));
  perform pg_temp.check('Completed tasks leave board counts', '0', pg_temp.val('authenticated', shop, format('select coalesce(sum(open_count),0) from public.recon_open_task_counts() where vehicle_id = %L', v1)));
  perform pg_temp.check('Shop reopens a task', 'ok', pg_temp.act(shop, v1, 'reopen', tid));
  perform pg_temp.check('Reopening clears current completion', 'true',
    (select (completed_by is null and completed_at is null)::text from public.recon_vehicle_tasks where id = tid));
  perform pg_temp.check('Approver completes a task', 'ok', pg_temp.act(appr, v1, 'complete', tid));
  perform pg_temp.check('Admin reopens a task', 'ok', pg_temp.act(adm, v1, 'reopen', tid));

  perform pg_temp.check('Tasks do not change the vehicle', 'true', (select (to_jsonb(v) = before_v)::text from public.recon_vehicles v where id = v1));
  perform pg_temp.check('Tasks create no shop bill lines', '0', (select count(*)::text from public.recon_work_items where vehicle_id in (v1,v2,ford)));
  perform pg_temp.check('Tasks create no approvals', '0', (select count(*)::text from public.recon_approvals where vehicle_id in (v1,v2,ford)));
  perform pg_temp.check('Tasks create no stage or notification events', '0', (select count(*)::text from public.recon_stage_events where vehicle_id in (v1,v2,ford) and event_type <> 'arrival'));

  perform pg_temp.val('authenticated', shop, format('select public.recon_move_stage(%L,''CDJR Shop'',null)', v1));
  perform pg_temp.check('Open tasks do not block moving to the next stage', 'CDJR Shop',
    (select stage from public.recon_vehicles where id = v1));

  foreach st in array array['New Arrival','CDJR Shop','Pending Approval','CDJR Shop Approved','Frontline Ready'] loop
    if (select stage from public.recon_vehicles where id = v1) <> st then
      perform pg_temp.val('authenticated', adm, format('select public.recon_admin_move(%L,%L,%L)', v1, st, 'Test'));
    end if;
    perform pg_temp.check('Approver adds a task in ' || st, st || '/ok',
      (select stage from public.recon_vehicles where id = v1) || '/' || pg_temp.act(appr, v1, 'add', null, 'Stage ' || st));
  end loop;

  -- Pending accounts, users without roles, and removed store assignments lose access.
  perform set_config('request.jwt.claims', json_build_object('sub', adm, 'role', 'authenticated')::text, true);
  update public.profiles set status = 'pending' where id = appr;
  perform pg_temp.check('Test account is unapproved', 'pending', (select status from public.profiles where id = appr));
  perform pg_temp.check('Unapproved account cannot add', 'ERR 42501', pg_temp.act(appr, v1, 'add', null, 'X'));
  perform pg_temp.check('Unapproved account cannot read', 'ERR 42501', pg_temp.val('authenticated', appr, format('select public.recon_list_vehicle_tasks(%L)', v1)));
  perform set_config('request.jwt.claims', json_build_object('sub', adm, 'role', 'authenticated')::text, true);
  update public.profiles set status = 'approved' where id = appr;

  delete from public.user_roles where user_id = appr;
  perform pg_temp.check('Account without a role cannot read', 'ERR 42501', pg_temp.val('authenticated', appr, format('select public.recon_list_vehicle_tasks(%L)', v1)));
  perform pg_temp.check('Account without a role cannot complete', 'ERR 42501', pg_temp.act(appr, v1, 'complete', tid));
  insert into public.user_roles(user_id, role) values (appr, 'approver');

  delete from public.user_stores where user_id = appr;
  perform pg_temp.check('Unassigned Approver cannot edit', 'ERR 42501', pg_temp.act(appr, v1, 'edit', tid, 'X'));
  perform pg_temp.check('Unassigned Approver sees no board counts', '0', pg_temp.val('authenticated', appr, 'select count(*) from public.recon_open_task_counts()'));
  insert into public.user_stores(user_id, store_id) values (appr, 1);

  -- Archive and restore keep every task.
  select jsonb_agg(to_jsonb(t) order by t.id) into snapshot from public.recon_vehicle_tasks t where vehicle_id = v1;
  perform set_config('request.jwt.claims', '', true);
  select jsonb_build_object('vehicles', coalesce(jsonb_agg(jsonb_build_object('stock', stock, 'condition', 'Used')), '[]'::jsonb))
    into feed from public.recon_vehicles where store_id = 1 and archived_at is null and stock <> 'TASKTEST-1';
  perform private.sync_recon_from_json(feed, 'vauto', 1, 1);
  perform pg_temp.check('Vehicle is archived', 'true', (select (archived_at is not null)::text from public.recon_vehicles where id = v1));
  perform pg_temp.check('Archive keeps tasks', 'true', (select (jsonb_agg(to_jsonb(t) order by t.id) = snapshot)::text from public.recon_vehicle_tasks t where vehicle_id = v1));
  perform pg_temp.check('Archived tasks remain readable', jsonb_array_length(snapshot)::text,
    pg_temp.val('authenticated', shop, format('select jsonb_array_length(public.recon_list_vehicle_tasks(%L)->''tasks'')', v1)));
  foreach act in array array['add','edit','remove','complete','reopen'] loop
    perform pg_temp.check('Archived vehicle refuses ' || act, 'ERR 23514', pg_temp.act(adm, v1, act, tid, 'Changed'));
  end loop;

  perform pg_temp.val('authenticated', adm, format('select public.recon_restore_vehicle(%L)', v1));
  perform pg_temp.check('Restore keeps tasks', 'true',
    (select (jsonb_agg(to_jsonb(t) order by t.id) = snapshot)::text from public.recon_vehicle_tasks t where vehicle_id = v1));
  perform pg_temp.check('Restored vehicle accepts task changes', 'ok', pg_temp.act(shop, v1, 'complete', tid));

  perform pg_temp.val('authenticated', adm, format('select public.recon_admin_move(%L,%L,%L)', v1, 'Wholesale', 'Test'));
  perform pg_temp.check('Wholesale refuses task changes', 'ERR 23514', pg_temp.act(appr, v1, 'reopen', tid));
  perform pg_temp.check('Wholesale keeps tasks', jsonb_array_length(snapshot)::text,
    (select count(*)::text from public.recon_vehicle_tasks where vehicle_id = v1 and removed_at is null));

  perform pg_temp.check('Admin edits another store task', 'ok', pg_temp.act(adm, ford, 'edit', fid, 'Ford task edited'));
  perform pg_temp.check('Other store Approver removes own task', 'ok', pg_temp.act(other, ford, 'remove', fid));
  perform pg_temp.check('Removed task disappears from the list', '0',
    pg_temp.val('authenticated', other, format('select jsonb_array_length(public.recon_list_vehicle_tasks(%L)->''tasks'')', ford)));
  perform pg_temp.check('Removed task cannot be completed', 'ERR P0002', pg_temp.act(other, ford, 'complete', fid));
  perform pg_temp.check('Removal is recorded', 'removed',
    pg_temp.val('authenticated', other, format('select public.recon_list_vehicle_tasks(%L)->''events''->0->>''action''', ford)));
  perform pg_temp.check('Task history records every change in order', 'added,edited,completed,reopened,completed,reopened,completed',
    (select string_agg(action, ',' order by id) from public.recon_vehicle_task_events where task_id = tid));

  update res set pass = coalesce(case
    when expect like 'ERR %' then outcome like expect || '%'
    else outcome = expect end, false);

  raise exception 'RLS_RESULTS: % of % passed. Failures: %',
    (select count(*) filter (where pass) from res), (select count(*) from res),
    coalesce((select jsonb_agg(jsonb_build_object('n', seq, 'test', label, 'expect', expect, 'got', left(outcome, 160)) order by seq) from res where not pass), '[]'::jsonb);
end
$do$;
