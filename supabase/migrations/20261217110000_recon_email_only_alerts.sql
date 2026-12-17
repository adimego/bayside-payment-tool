-- Recon alerts are email only. Text alerts (carrier email-to-text gateways such as
-- vtext.com) are removed: Verizon is ending email-to-text and gateway addresses bounce.
-- The notify-pending-approval Edge Function (v5) already ignores text recipients.

-- 1. The stage alert trigger no longer builds text recipients or sends a "texts" list.
--    Email recipients, content, and the re-sent approval request payload are unchanged.
create or replace function private.notify_recon_stage()
 returns trigger
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  hook_secret text;
  v public.recon_vehicles%rowtype;
  emails text[];
  n_lines integer := 0;
  total numeric := 0;
  title text;
  vehicle_url text;
  payload jsonb;
  new_lines jsonb;
begin
  if new.to_stage not in ('CDJR Shop', 'CDJR Shop Approved', 'Pending Approval') then
    return new;
  end if;

  select * into v from public.recon_vehicles where id = new.vehicle_id;
  if not found then
    return new;
  end if;

  emails := case
    when new.to_stage = 'Pending Approval' then private.recon_approver_emails(v.store_id)
    else private.recon_shop_emails(v.store_id)
  end;
  if coalesce(array_length(emails, 1), 0) = 0 then
    raise warning 'notify_recon_stage: no recipients for %', new.to_stage;
    return new;
  end if;

  select dec.decrypted_secret into hook_secret
    from vault.decrypted_secrets as dec
   where dec.name = 'notify_pending_staff_secret'
   limit 1;
  if hook_secret is null or btrim(hook_secret) = '' then
    raise warning 'notify_recon_stage: vault secret notify_pending_staff_secret is missing';
    return new;
  end if;

  title := btrim(concat_ws(' ', v.year, v.make, v.model, v.trim_level));
  vehicle_url := 'https://adimego.github.io/bayside-payment-tool/#/recon/vehicle/'
    || replace(replace(replace(coalesce(v.stock, ''), '%', '%25'), '#', '%23'), ' ', '%20')
    || case when v.store_id <> private.public_store_id()
         then '?store=' || (select s.code from public.stores s where s.id = v.store_id)
         else '' end;

  payload := jsonb_build_object(
    'vehicle_id', v.id,
    'stock', v.stock,
    'year', v.year,
    'make', v.make,
    'model', v.model,
    'title', title,
    'stage', new.to_stage,
    'moved_by', new.actor_name,
    'moved_at', new.created_at,
    'requested_by', new.actor_name,
    'requested_at', new.created_at,
    'vehicle_url', vehicle_url,
    'store_name', (select s.name from public.stores s where s.id = v.store_id),
    'emails', to_jsonb(coalesce(emails, '{}'::text[]))
  );

  if new.to_stage = 'Pending Approval' then
    select count(*), coalesce(sum(i.parts_cost + i.labor_cost), 0)
      into n_lines, total
      from public.recon_work_items i
      join public.recon_work_requests r on r.id = i.request_id
     where r.vehicle_id = new.vehicle_id and r.status = 'open';
    payload := payload || jsonb_build_object('line_count', n_lines, 'total', total);
  end if;

  -- A re-sent approval request lists only the lines sent with it.
  if new.event_type = 'approval_resent' then
    select coalesce(jsonb_agg(jsonb_build_object(
             'description', i.description,
             'amount', round(i.parts_cost + i.labor_cost, 2)) order by i.created_at, i.id), '[]'::jsonb)
      into new_lines
      from public.recon_work_items i
     where i.vehicle_id = new.vehicle_id and i.approval_sent_at = new.created_at;
    payload := payload || jsonb_build_object('resent', true, 'new_lines', new_lines,
                                             'current_stage', v.stage);
  end if;

  perform net.http_post(
    url := 'https://ilvebrdfrtlmvizwrgdy.supabase.co/functions/v1/notify-pending-approval',
    body := payload,
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-notify-secret', hook_secret),
    timeout_milliseconds := 30000
  );
  return new;
exception
  when others then
    raise warning 'notify_recon_stage: %', sqlerrm;
    return new;
end;
$function$;

-- 2. Drop the text recipient builder and the RPCs that saved phone, carrier, and text alerts.
drop function if exists private.recon_stage_texts(text, integer);
drop function if exists public.recon_set_text_prefs(uuid, text, text, boolean);
drop function if exists private.recon_set_text_prefs(uuid, text, text, boolean);
drop function if exists public.recon_sms_carriers();
drop function if exists private.recon_sms_carriers();
drop function if exists private.normalize_mobile(text);

-- 3. Notification prefs now return only the email switches.
drop function if exists public.recon_get_notify_prefs();
drop function if exists private.recon_get_notify_prefs();

create function private.recon_get_notify_prefs()
 returns table(user_id uuid, shop_stage boolean, approval_request boolean)
 language sql
 stable security definer
 set search_path to ''
as $function$
  select p.id,
         private.notify_pref_shop(p.id),
         private.notify_pref_approval(p.id)
    from public.profiles p
   where p.status = 'approved'
     and (p.id = (select auth.uid()) or private.is_admin())
   order by p.full_name, p.email;
$function$;

create function public.recon_get_notify_prefs()
 returns table(user_id uuid, shop_stage boolean, approval_request boolean)
 language sql
 set search_path to ''
as $function$
  select * from private.recon_get_notify_prefs();
$function$;

revoke all on function private.recon_get_notify_prefs() from public, anon;
revoke all on function public.recon_get_notify_prefs() from public, anon;
grant execute on function private.recon_get_notify_prefs() to authenticated, service_role;
grant execute on function public.recon_get_notify_prefs() to authenticated, service_role;

-- 4. Drop the stored phone numbers, carriers, text switches, and the carrier list.
alter table public.recon_notify_prefs
  drop column if exists text_alerts,
  drop column if exists mobile_phone,
  drop column if exists sms_carrier;
drop table if exists private.sms_carriers;
