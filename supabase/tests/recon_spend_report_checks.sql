-- Spend report checks. Always ends with an exception so every change rolls back.
-- Only arrival and Frontline Ready events are used; no notifications are sent.
do $do$
declare
 adm uuid; ap uuid; sales uuid; sh uuid;
 sa integer; sb integer;
 v uuid; req uuid; d jsonb; m jsonb;
 c record;
 failures jsonb; checks integer;
begin
 create temp table spend_results(seq serial, label text, expect text, outcome text);
 execute $f$
 create function pg_temp.spend_call(p_role text,p_uid uuid,p_sql text) returns text language plpgsql as $b$
 declare res text;
 begin
  perform set_config('request.jwt.claims',json_build_object('sub',p_uid,'role',p_role)::text,true);
  execute format('set local role %I',p_role);
  begin
   execute p_sql into res;
  exception when others then res := 'ERR '||sqlstate;
  end;
  reset role;
  perform set_config('request.jwt.claims','',true);
  return res;
 end $b$ $f$;

 select id into adm from public.profiles where role='admin' and status='approved' order by created_at limit 1;
 select (array_agg(id order by created_at))[1],(array_agg(id order by created_at))[2],
        (array_agg(id order by created_at))[3]
   into ap,sales,sh from public.profiles where role='staff' and status='approved';

 insert into public.stores(code,name,short_name) values('spend-test-a','Spend test A','Spend A') returning id into sa;
 insert into public.stores(code,name,short_name) values('spend-test-b','Spend test B','Spend B') returning id into sb;
 delete from public.user_roles where user_id in(ap,sales,sh);
 insert into public.user_roles(user_id,role) values(ap,'approver'),(sales,'sales'),(sh,'shop');
 delete from public.user_stores where user_id in(ap,sales,sh);
 insert into public.user_stores(user_id,store_id) values(ap,sa),(sales,sa),(sales,sb),(sh,sa);

 update private.recon_settings set metrics_start=now()-interval '100 days' where id;

 -- Each vehicle gets an approved line across two requests where noted below.
 for c in select * from (values
   (1,sa,2,'decided'),
   (2,sa,2,'declined'),
   (3,sa,2,'pending'),
   (4,sa,2,'none'),
   (5,sa,2,'open'),
   (6,sa,40,'decided'),
   (7,sa,2,'wholesale'),
   (8,sb,2,'decided'),
   (9,sa,10,'decided'),
   (10,sa,2,'archived')
 ) as t(n,sid,age,kind)
 loop
   insert into public.recon_vehicles(stock,vin,year,make,model,source,store_id,archived_at)
   values('SPEND-'||c.n,'SPENDVIN'||c.n,case when c.n=2 then null else 2020 end,'Test','Car','manual',
          c.sid,case when c.kind='archived' then now() end)
   returning id into v;

   insert into public.recon_stage_events(vehicle_id,event_type,from_stage,to_stage,created_at)
   values(v,'arrival',null,'New Arrival',now()-make_interval(days=>c.age+3));
   if c.kind<>'open' then
     insert into public.recon_stage_events(vehicle_id,event_type,from_stage,to_stage,created_at)
     values(v,'move','New Arrival','Frontline Ready',now()-make_interval(days=>c.age));
   end if;
   if c.kind='wholesale' then
     alter table public.recon_vehicles disable trigger recon_vehicles_guard;
     update public.recon_vehicles set exit_outcome='wholesale',exited_at=now() where id=v;
     alter table public.recon_vehicles enable trigger recon_vehicles_guard;
   end if;
   if c.kind<>'none' then
     insert into public.recon_work_requests(vehicle_id,status) values(v,'closed') returning id into req;
     if c.kind='pending' then
       insert into public.recon_work_items(vehicle_id,request_id,description,kind,parts_cost,labor_cost,status)
       values(v,req,'Pending','recommended',900,900,'pending');
     elsif c.kind='declined' then
       insert into public.recon_work_items(vehicle_id,request_id,description,kind,parts_cost,labor_cost,status)
       values(v,req,'Declined','recommended',900,900,'declined');
     else
       insert into public.recon_work_items(vehicle_id,request_id,description,kind,parts_cost,labor_cost,status)
       values(v,req,'Approved','recommended',100,25.50,'approved'),
             (v,req,'Declined','recommended',900,900,'declined'),
             (v,req,'Pending','recommended',800,800,'pending');
       insert into public.recon_work_requests(vehicle_id) values(v) returning id into req;
       insert into public.recon_work_items(vehicle_id,request_id,description,kind,parts_cost,labor_cost,status)
       values(v,req,'Completed','required',10.25,20,'completed');
     end if;
   end if;
 end loop;

 perform private.save_recon_odometers(sa,jsonb_build_object('vehicles',jsonb_build_array(
   jsonb_build_object('stock','SPEND-1','vin','SPENDVIN1','condition','Used','odometer',15000),
   jsonb_build_object('stock','SPEND-2','vin','DIFFERENT','condition','Used','odometer',99999),
   jsonb_build_object('stock','RENAMED','vin','SPENDVIN10','condition','Used','odometer',0),
   jsonb_build_object('stock','SPEND-9','vin','SPENDVIN9','condition','New','odometer',100)
 )));
 -- A vehicle leaving inventory, or missing an odometer, retains its last reading.
 perform private.save_recon_odometers(sa,jsonb_build_object('vehicles',jsonb_build_array(
   jsonb_build_object('stock','SPEND-1','vin','SPENDVIN1','condition','Used','odometer',null)
 )));

 d:=pg_temp.spend_call('authenticated',ap,'select public.recon_spend_report(30)')::jsonb;
 insert into spend_results(label,expect,outcome) values
 ('Only decided, completed, non-wholesale vehicles in accessible stores',
  'SPEND-1,SPEND-10,SPEND-2,SPEND-9',
  (select string_agg(x->>'stock',',' order by x->>'stock') from jsonb_array_elements(d->'vehicles') x)),
 ('Approved and completed parts and labor across requests', '155.75',
  (select (x->>'approved_cost')::numeric(12,2)::text from jsonb_array_elements(d->'vehicles') x where x->>'stock'='SPEND-1')),
 ('All declined counts as zero','0.00',
  (select (x->>'approved_cost')::numeric(12,2)::text from jsonb_array_elements(d->'vehicles') x where x->>'stock'='SPEND-2')),
 ('Saved odometer survives leaving inventory','15000',
  (select x->>'odometer' from jsonb_array_elements(d->'vehicles') x where x->>'stock'='SPEND-1')),
 ('Different VIN does not borrow mileage',null,
  (select x->>'odometer' from jsonb_array_elements(d->'vehicles') x where x->>'stock'='SPEND-2')),
 ('VIN match and zero odometer','0',
  (select x->>'odometer' from jsonb_array_elements(d->'vehicles') x where x->>'stock'='SPEND-10')),
 ('New vehicle feed entry is ignored',null,
  (select x->>'odometer' from jsonb_array_elements(d->'vehicles') x where x->>'stock'='SPEND-9')),
 ('Missing model year stays missing',null,
  (select x->>'year' from jsonb_array_elements(d->'vehicles') x where x->>'stock'='SPEND-2'));
 insert into spend_results(label,expect,outcome) values
 ('Unassigned store filter','[]',
  pg_temp.spend_call('authenticated',ap,format('select public.recon_spend_report(30,%s)',sb))::jsonb->>'vehicles'),
 ('Assigned store filter returns its vehicles','4',
  jsonb_array_length(pg_temp.spend_call('authenticated',ap,format('select public.recon_spend_report(30,%s)',sa))::jsonb->'vehicles')::text),
 ('Admin can read the other store','SPEND-8',
  pg_temp.spend_call('authenticated',adm,format('select public.recon_spend_report(30,%s)',sb))::jsonb->'vehicles'->0->>'stock');

 m:=pg_temp.spend_call('authenticated',ap,'select public.recon_metrics(30)')::jsonb;
 insert into spend_results(label,expect,outcome) values
 ('Completed population matches overall recon time',m->'overall'->>'units',d->>'completed_units');

 d:=pg_temp.spend_call('authenticated',ap,'select public.recon_spend_report(60)')::jsonb;
 insert into spend_results(label,expect,outcome) values
 ('Longer window includes older vehicle','5',jsonb_array_length(d->'vehicles')::text);

 update private.recon_settings set metrics_start=now()-interval '5 days' where id;
 d:=pg_temp.spend_call('authenticated',ap,'select public.recon_spend_report(30)')::jsonb;
 insert into spend_results(label,expect,outcome) values
 ('Metrics start excludes earlier completions','SPEND-1,SPEND-10,SPEND-2',
  (select string_agg(x->>'stock',',' order by x->>'stock') from jsonb_array_elements(d->'vehicles') x));

 insert into spend_results(label,expect,outcome) values
 ('Sales denied public spend report','ERR 42501',pg_temp.spend_call('authenticated',sales,'select public.recon_spend_report()')),
 ('Sales denied private spend report','ERR 42501',pg_temp.spend_call('authenticated',sales,'select private.recon_spend_report()')),
 ('Shop denied spend report','ERR 42501',pg_temp.spend_call('authenticated',sh,'select public.recon_spend_report()')),
 ('Anonymous denied spend report','ERR 42501',pg_temp.spend_call('anon',null,'select public.recon_spend_report()')),
 ('Sales denied stored odometers','ERR 42501',pg_temp.spend_call('authenticated',sales,'select count(*) from private.recon_vehicle_odometers')),
 ('Approver cannot write odometers','ERR 42501',pg_temp.spend_call('authenticated',ap,format('select private.save_recon_odometers(%s,''{}''::jsonb)',sa))),
 ('Approver cannot run odometer sync','ERR 42501',pg_temp.spend_call('authenticated',ap,'select private.sync_recon_odometers()')),
 ('Spend report is read-only','s',(select provolatile::text from pg_proc where oid='private.recon_spend_report(integer,integer)'::regprocedure));

 -- A user with no access after approval is revoked.
 delete from public.user_roles where user_id=ap;
 insert into spend_results(label,expect,outcome) values
 ('User without roles denied','ERR 42501',pg_temp.spend_call('authenticated',ap,'select public.recon_spend_report()'));

 select count(*),coalesce(jsonb_agg(jsonb_build_object('test',label,'expect',expect,'got',outcome) order by seq)
   filter(where outcome is distinct from expect),'[]'::jsonb)
 into checks,failures from spend_results;
 raise exception 'RLS_RESULTS: % checks. Failures: %',checks,failures;
end
$do$;
