-- Store Admin scope: unassigned accounts, new signups, last-store removal, and read limits.
-- Runs in ONE DO block and always ends by raising an exception, so everything is rolled back.
do $do$
declare
  adm uuid;
  sa uuid := gen_random_uuid();
  inside_user uuid := gen_random_uuid();
  outside_user uuid := gen_random_uuid();
  mixed_user uuid := gen_random_uuid();
  unassigned uuid := gen_random_uuid();
  denied_user uuid := gen_random_uuid();
  pending_user uuid := gen_random_uuid();
  pending_outside uuid := gen_random_uuid();
  other_sa uuid := gen_random_uuid();
  former uuid := gen_random_uuid();
  u uuid;
  v_in uuid; v_out uuid;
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

  select id into adm from public.profiles where role = 'admin' and status = 'approved' order by created_at limit 1;
  -- Do not send access-request emails for test accounts. Rolled back with the test.
  alter table public.profiles disable trigger profiles_notify_pending_staff;
  foreach u in array array[sa, inside_user, outside_user, mixed_user, unassigned, denied_user, pending_user, pending_outside, other_sa, former] loop
    insert into auth.users(id, email) values (u, 'scope-test-' || u::text || '@example.invalid');
  end loop;

  perform set_config('request.jwt.claims', json_build_object('sub', adm, 'role', 'authenticated')::text, true);
  update public.profiles set status = 'approved', approved_at = now(), approved_by = adm
   where id in (sa, inside_user, outside_user, mixed_user, unassigned, other_sa);
  update public.profiles set status = 'denied' where id = denied_user;
  update public.profiles set approved_at = now(), approved_by = adm where id = former;
  insert into public.user_stores(user_id, store_id) values
    (sa,1),(sa,2),(sa,3),(inside_user,2),(outside_user,1),(mixed_user,1),(mixed_user,2),(pending_outside,1),(other_sa,3);
  insert into public.user_store_admins(user_id, store_id) values (sa,2),(sa,3),(other_sa,3);
  insert into public.user_roles(user_id, role) values (inside_user,'sales'),(outside_user,'shop'),(mixed_user,'sales'),(unassigned,'sales');
  perform set_config('request.jwt.claims', '', true);

  insert into res(label,expect,outcome) values ('Store Admin reads their own profile', '1', (pg_temp.val('authenticated', sa, format('select count(*) from public.profiles where id = %L',sa)))::text);
  insert into res(label,expect,outcome) values ('Store Admin reads a user in their store', '1', (pg_temp.val('authenticated', sa, format('select count(*) from public.profiles where id = %L',inside_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin reads a new pending signup', '1', (pg_temp.val('authenticated', sa, format('select count(*) from public.profiles where id = %L',pending_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot read profiles outside their scope', '0', (pg_temp.val('authenticated', sa, format('select count(*) from public.profiles where id in (%L,%L,%L,%L,%L,%L,%L,%L)',outside_user,mixed_user,unassigned,denied_user,pending_outside,other_sa,former,adm)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot read roles outside their scope', '0', (pg_temp.val('authenticated', sa, format('select count(*) from public.user_roles where user_id in (%L,%L,%L)',outside_user,mixed_user,unassigned)))::text);
  insert into res(label,expect,outcome) values ('Store Admin reads roles of a user in their store', '1', (pg_temp.val('authenticated', sa, format('select count(*) from public.user_roles where user_id = %L',inside_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot read store assignments outside their scope', '0', (pg_temp.val('authenticated', sa, format('select count(*) from public.user_stores where user_id in (%L,%L,%L,%L)',outside_user,mixed_user,pending_outside,other_sa)))::text);
  insert into res(label,expect,outcome) values ('Store Admin reads store assignments of a user in their store', '1', (pg_temp.val('authenticated', sa, format('select count(*) from public.user_stores where user_id = %L',inside_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot read other users'' Store Admin grants', '0', (pg_temp.val('authenticated', sa, format('select count(*) from public.user_store_admins where user_id <> %L',sa)))::text);
  insert into res(label,expect,outcome) values ('Store Admin still reads their own Store Admin grants', '2', (pg_temp.val('authenticated', sa, format('select count(*) from public.user_store_admins where user_id = %L',sa)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot read notification settings outside their scope', '0', (pg_temp.val('authenticated', sa, format('select count(*) from public.recon_get_notify_prefs() where user_id not in (%L,%L)',sa,inside_user)))::text);
  insert into res(label,expect,outcome) values ('Normal staff read only their own profile', '1', (pg_temp.val('authenticated', outside_user, 'select count(*) from public.profiles'))::text);
  insert into res(label,expect,outcome) values ('Global Admin still reads every test profile', '10', (pg_temp.val('authenticated', adm, format('select count(*) from public.profiles where id in (%L,%L,%L,%L,%L,%L,%L,%L,%L,%L)',sa,inside_user,outside_user,mixed_user,unassigned,denied_user,pending_user,pending_outside,other_sa,former)))::text);
  insert into res(label,expect,outcome) values ('Global Admin still reads every test Store Admin grant', '3', (pg_temp.val('authenticated', adm, format('select count(*) from public.user_store_admins where user_id in (%L,%L)',sa,other_sa)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot set unassigned to approved', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.store_admin_set_status(%L, ''approved'')',unassigned)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot set unassigned to denied', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.store_admin_set_status(%L, ''denied'')',unassigned)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot change roles of unassigned', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.admin_set_roles(%L, array[''shop''])',unassigned)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot assign stores to unassigned', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.admin_set_stores(%L, array[2])',unassigned)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot update unassigned directly', '0', (pg_temp.val('authenticated', sa, format('with x as (update public.profiles set status=''approved'' where id=%L returning 1) select count(*) from x',unassigned)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot change notifications of unassigned', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.recon_set_notify_prefs(%L, true, true)',unassigned)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot set denied_user to approved', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.store_admin_set_status(%L, ''approved'')',denied_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot set denied_user to denied', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.store_admin_set_status(%L, ''denied'')',denied_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot change roles of denied_user', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.admin_set_roles(%L, array[''shop''])',denied_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot assign stores to denied_user', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.admin_set_stores(%L, array[2])',denied_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot update denied_user directly', '0', (pg_temp.val('authenticated', sa, format('with x as (update public.profiles set status=''approved'' where id=%L returning 1) select count(*) from x',denied_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot change notifications of denied_user', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.recon_set_notify_prefs(%L, true, true)',denied_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot set pending_user to approved', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.store_admin_set_status(%L, ''approved'')',pending_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot set pending_user to denied', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.store_admin_set_status(%L, ''denied'')',pending_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot change roles of pending_user', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.admin_set_roles(%L, array[''shop''])',pending_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot assign stores to pending_user', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.admin_set_stores(%L, array[2])',pending_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot update pending_user directly', '0', (pg_temp.val('authenticated', sa, format('with x as (update public.profiles set status=''approved'' where id=%L returning 1) select count(*) from x',pending_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot change notifications of pending_user', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.recon_set_notify_prefs(%L, true, true)',pending_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot set former to approved', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.store_admin_set_status(%L, ''approved'')',former)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot set former to denied', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.store_admin_set_status(%L, ''denied'')',former)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot change roles of former', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.admin_set_roles(%L, array[''shop''])',former)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot assign stores to former', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.admin_set_stores(%L, array[2])',former)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot update former directly', '0', (pg_temp.val('authenticated', sa, format('with x as (update public.profiles set status=''approved'' where id=%L returning 1) select count(*) from x',former)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot change notifications of former', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.recon_set_notify_prefs(%L, true, true)',former)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot set outside_user to approved', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.store_admin_set_status(%L, ''approved'')',outside_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot set outside_user to denied', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.store_admin_set_status(%L, ''denied'')',outside_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot change roles of outside_user', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.admin_set_roles(%L, array[''shop''])',outside_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot assign stores to outside_user', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.admin_set_stores(%L, array[2])',outside_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot update outside_user directly', '0', (pg_temp.val('authenticated', sa, format('with x as (update public.profiles set status=''approved'' where id=%L returning 1) select count(*) from x',outside_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot change notifications of outside_user', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.recon_set_notify_prefs(%L, true, true)',outside_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot set mixed_user to approved', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.store_admin_set_status(%L, ''approved'')',mixed_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot set mixed_user to denied', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.store_admin_set_status(%L, ''denied'')',mixed_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot change roles of mixed_user', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.admin_set_roles(%L, array[''shop''])',mixed_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot assign stores to mixed_user', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.admin_set_stores(%L, array[2])',mixed_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot update mixed_user directly', '0', (pg_temp.val('authenticated', sa, format('with x as (update public.profiles set status=''approved'' where id=%L returning 1) select count(*) from x',mixed_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot change notifications of mixed_user', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.recon_set_notify_prefs(%L, true, true)',mixed_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot set pending_outside to approved', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.store_admin_set_status(%L, ''approved'')',pending_outside)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot set pending_outside to denied', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.store_admin_set_status(%L, ''denied'')',pending_outside)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot change roles of pending_outside', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.admin_set_roles(%L, array[''shop''])',pending_outside)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot assign stores to pending_outside', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.admin_set_stores(%L, array[2])',pending_outside)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot update pending_outside directly', '0', (pg_temp.val('authenticated', sa, format('with x as (update public.profiles set status=''approved'' where id=%L returning 1) select count(*) from x',pending_outside)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot change notifications of pending_outside', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.recon_set_notify_prefs(%L, true, true)',pending_outside)))::text);
  insert into res(label,expect,outcome) values ('Signup approval refuses unassigned', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.store_admin_approve_signup(%L, array[2])',unassigned)))::text);
  insert into res(label,expect,outcome) values ('Signup approval refuses denied_user', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.store_admin_approve_signup(%L, array[2])',denied_user)))::text);
  insert into res(label,expect,outcome) values ('Signup approval refuses former', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.store_admin_approve_signup(%L, array[2])',former)))::text);
  insert into res(label,expect,outcome) values ('Signup approval refuses outside_user', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.store_admin_approve_signup(%L, array[2])',outside_user)))::text);
  insert into res(label,expect,outcome) values ('Signup approval refuses mixed_user', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.store_admin_approve_signup(%L, array[2])',mixed_user)))::text);
  insert into res(label,expect,outcome) values ('Signup approval refuses pending_outside', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.store_admin_approve_signup(%L, array[2])',pending_outside)))::text);
  insert into res(label,expect,outcome) values ('Signup approval refuses inside_user', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.store_admin_approve_signup(%L, array[2])',inside_user)))::text);
  insert into res(label,expect,outcome) values ('Signup approval refuses sa', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.store_admin_approve_signup(%L, array[2])',sa)))::text);
  insert into res(label,expect,outcome) values ('Signup approval refuses adm', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.store_admin_approve_signup(%L, array[2])',adm)))::text);
  insert into res(label,expect,outcome) values ('Signup approval needs at least one store', 'ERR 22023', (pg_temp.try('authenticated', sa, format('select public.store_admin_approve_signup(%L, array[]::integer[])',pending_user)))::text);
  insert into res(label,expect,outcome) values ('Signup approval refuses null stores', 'ERR 22023', (pg_temp.try('authenticated', sa, format('select public.store_admin_approve_signup(%L, null)',pending_user)))::text);
  insert into res(label,expect,outcome) values ('Signup approval refuses a store outside the caller''s admin stores', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.store_admin_approve_signup(%L, array[1])',pending_user)))::text);
  insert into res(label,expect,outcome) values ('Signup approval refuses a mix with another store', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.store_admin_approve_signup(%L, array[2,1])',pending_user)))::text);
  insert into res(label,expect,outcome) values ('Normal staff cannot approve a signup', 'ERR 42501', (pg_temp.try('authenticated', outside_user, format('select public.store_admin_approve_signup(%L, array[1])',pending_user)))::text);
  insert into res(label,expect,outcome) values ('Anonymous cannot approve a signup', 'ERR 42501', (pg_temp.try('anon', null, format('select public.store_admin_approve_signup(%L, array[2])',pending_user)))::text);
  insert into res(label,expect,outcome) values ('Refused signup approvals leave the request pending and unassigned', 'pending/0', (select status || '/' || (select count(*) from public.user_stores where user_id=pending_user) from public.profiles where id=pending_user)::text);
  insert into res(label,expect,outcome) values ('Store Admin approves a new signup and assigns Ford and KIA together', 'ok', (pg_temp.try('authenticated', sa, format('select public.store_admin_approve_signup(%L, array[2,3])',pending_user)))::text);
  insert into res(label,expect,outcome) values ('The signup is approved by the Store Admin', 'true', (select status='approved' and approved_by=sa and approved_at is not null from public.profiles where id=pending_user)::text);
  insert into res(label,expect,outcome) values ('The signup belongs to Ford and KIA', '2,3', (select string_agg(store_id::text,',' order by store_id) from public.user_stores where user_id=pending_user)::text);
  insert into res(label,expect,outcome) values ('The approved signup gains no roles', '0', (select count(*) from public.user_roles where user_id=pending_user)::text);
  insert into res(label,expect,outcome) values ('The same signup cannot be approved twice', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.store_admin_approve_signup(%L, array[2,3])',pending_user)))::text);
  insert into res(label,expect,outcome) values ('After approval the Store Admin can set the new user''s roles', 'ok', (pg_temp.try('authenticated', sa, format('select public.admin_set_roles(%L, array[''sales''])',pending_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot remove a user''s last store', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.admin_set_stores(%L, array[]::integer[])',inside_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot remove all stores with null', 'ERR 42501', (pg_temp.try('authenticated', sa, format('select public.admin_set_stores(%L, null)',inside_user)))::text);
  insert into res(label,expect,outcome) values ('The user keeps their last store', '1', (select count(*) from public.user_stores where user_id=inside_user)::text);
  insert into res(label,expect,outcome) values ('Store Admin can move a user to another of their stores', 'ok', (pg_temp.try('authenticated', sa, format('select public.admin_set_stores(%L, array[3])',pending_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin can deactivate an in-scope user', 'ok', (pg_temp.try('authenticated', sa, format('select public.store_admin_set_status(%L, ''denied'')',inside_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin can reactivate an in-scope user', 'ok', (pg_temp.try('authenticated', sa, format('select public.store_admin_set_status(%L, ''approved'')',inside_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin direct update of an in-scope user', 'ok', (pg_temp.try('authenticated', sa, format('update public.profiles set email=''changed@example.invalid'' where id=%L',inside_user)))::text);
  insert into res(label,expect,outcome) values ('Store Admin cannot change another user''s email', 'true', (select email <> 'changed@example.invalid' from public.profiles where id=inside_user)::text);
  v_in := (pg_temp.val('authenticated', adm, 'select public.recon_add_vehicle(''SCOPE-IN'', null, 2022, ''Ford'', ''F-150'', ''XLT'', 2)->>''id'''))::uuid;
  v_out := (pg_temp.val('authenticated', adm, 'select public.recon_add_vehicle(''SCOPE-OUT'', null, 2022, ''Ram'', ''1500'', ''Tradesman'', 1)->>''id'''))::uuid;
  perform pg_temp.try('authenticated', adm, format('select public.recon_add_item(%L, ''Scope test brakes'', ''required'', 100, 50)',v_in));
  perform pg_temp.try('authenticated', adm, format('select public.recon_change_vehicle_task(%L, ''add'', null, ''Detail'')',v_in));
  perform pg_temp.try('authenticated', adm, format('select public.recon_add_item(%L, ''Scope test brakes'', ''required'', 100, 50)',v_out));
  perform pg_temp.try('authenticated', adm, format('select public.recon_change_vehicle_task(%L, ''add'', null, ''Detail'')',v_out));
  insert into res(label,expect,outcome) values ('Store Admin reads line items at their Store Admin store', '1', (pg_temp.val('authenticated', sa, format('select count(*) from public.recon_work_items where vehicle_id=%L',v_in)))::text);
  insert into res(label,expect,outcome) values ('Store Admin does not read line items where they only have plain access', '0', (pg_temp.val('authenticated', sa, format('select count(*) from public.recon_work_items where vehicle_id=%L',v_out)))::text);
  insert into res(label,expect,outcome) values ('Store Admin does not read work requests where they only have plain access', '0', (pg_temp.val('authenticated', sa, format('select count(*) from public.recon_work_requests where vehicle_id=%L',v_out)))::text);
  insert into res(label,expect,outcome) values ('Store Admin may still open the other visible vehicle''s tasks', 'ok', (pg_temp.try('authenticated', sa, format('select public.recon_list_vehicle_tasks(%L)',v_out)))::text);
  perform set_config('request.jwt.claims', json_build_object('sub', adm, 'role', 'authenticated')::text, true);
  update public.recon_vehicles set archived_at = now() where id in (v_in, v_out);
  perform set_config('request.jwt.claims', '', true);
  insert into res(label,expect,outcome) values ('Archive shows costs at the Store Admin store', 'true', (pg_temp.val('authenticated', sa, format('select approved_total is not null from public.recon_archive_list() where id=%L',v_in)))::text);
  insert into res(label,expect,outcome) values ('Archive hides costs where the Store Admin only has plain access', 'true', (pg_temp.val('authenticated', sa, format('select approved_total is null from public.recon_archive_list() where id=%L',v_out)))::text);
  insert into res(label,expect,outcome) values ('Shop user still sees archive costs at their own store', 'true', (pg_temp.val('authenticated', outside_user, format('select approved_total is not null from public.recon_archive_list() where id=%L',v_out)))::text);
  insert into res(label,expect,outcome) values ('Global Admin can remove a user''s last store', 'ok', (pg_temp.try('authenticated', adm, format('select public.admin_set_stores(%L, array[]::integer[])',inside_user)))::text);
  insert into res(label,expect,outcome) values ('A user left without stores is no longer visible to the Store Admin', '0', (pg_temp.val('authenticated', sa, format('select count(*) from public.profiles where id=%L',inside_user)))::text);
  insert into res(label,expect,outcome) values ('Global Admin can still deny a request', 'ok', (pg_temp.try('authenticated', adm, format('update public.profiles set status=''denied'' where id=%L',pending_outside)))::text);
  update res set pass = case
    when expect = 'ERR' then outcome like 'ERR%'
    when expect like 'ERR %' then outcome like expect || '%'
    else outcome = expect end;

  raise exception 'RLS_RESULTS: %', (select case when bool_and(coalesce(pass, false))
    then count(*) || ' of ' || count(*) || ' passed. Failures: []'
    else (select jsonb_agg(jsonb_build_object('n', seq, 'test', label, 'expect', expect, 'got', left(outcome, 160))) from res where not coalesce(pass, false)) :: text end from res);
end
$do$;
