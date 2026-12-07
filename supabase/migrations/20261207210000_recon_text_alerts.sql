-- Text alerts alongside stage emails, via free carrier email-to-SMS gateways
-- sent by the existing notify-pending-approval Edge Function (Gmail app password).
-- Gateway domains are stored server-side. Phone numbers are never readable
-- directly; the prefs RPC returns a number only to that user or an admin.
-- Text alerts default OFF and can be turned on only after a 10-digit number
-- and an enabled carrier are saved. Texts also require the matching email-type
-- toggle (Shop stage or Approval request). Failures never block a stage move.

create table private.sms_carriers (
  id text primary key,
  label text not null,
  gateway_domain text,
  enabled boolean not null,
  note text,
  sort_order integer not null
);

comment on table private.sms_carriers is
  'Carrier email-to-SMS gateway domains. Not exposed to clients; the dropdown RPC returns labels and notes only.';

insert into private.sms_carriers (id, label, gateway_domain, enabled, note, sort_order) values
  ('verizon', 'Verizon', 'vtext.com', true, 'Verizon is shutting down vtext.com by March 31, 2027.', 10),
  ('tmobile', 'T-Mobile', 'tmomail.net', true, 'No shutdown notice, but delivery can be unreliable. Send yourself a test.', 20),
  ('uscellular', 'US Cellular', 'email.uscc.net', true, 'email.uscc.net currently has no mail servers, so texts may not arrive.', 30),
  ('cricket', 'Cricket', 'mms.cricketwireless.net', true, null, 40),
  ('visible', 'Visible', 'vtext.com', true, 'Uses Verizon''s vtext.com gateway, which is shutting down by March 31, 2027.', 50),
  ('google_fi', 'Google Fi', 'msg.fi.google.com', true, null, 60),
  ('metro', 'Metro by T-Mobile', 'mymetropcs.com', true, null, 70),
  ('att', 'AT&T', null, false, 'AT&T shut down email-to-text on June 17, 2025.', 80),
  ('boost', 'Boost Mobile', null, false, 'No email-to-text gateway is published for Boost.', 90);

alter table public.recon_notify_prefs
  add column if not exists mobile_phone text,
  add column if not exists sms_carrier text,
  add column if not exists text_alerts boolean not null default false;

alter table public.recon_notify_prefs
  drop constraint if exists recon_notify_prefs_mobile_digits,
  add constraint recon_notify_prefs_mobile_digits
    check (mobile_phone is null or mobile_phone ~ '^[0-9]{10}$');

alter table public.recon_notify_prefs
  drop constraint if exists recon_notify_prefs_carrier_fk,
  add constraint recon_notify_prefs_carrier_fk
    foreign key (sms_carrier) references private.sms_carriers (id);

alter table public.recon_notify_prefs
  drop constraint if exists recon_notify_prefs_text_requires_contact,
  add constraint recon_notify_prefs_text_requires_contact
    check (
      text_alerts = false
      or (mobile_phone is not null and sms_carrier is not null)
    );

-- ---------------------------------------------------------------------------
-- Phone normalization and carrier list
-- ---------------------------------------------------------------------------

create or replace function private.normalize_mobile(p_phone text)
returns text
language plpgsql
immutable
set search_path = ''
as $$
declare
  digits text := regexp_replace(coalesce(p_phone, ''), '\D', '', 'g');
begin
  if digits = '' then
    return null;
  end if;
  if length(digits) = 11 and left(digits, 1) = '1' then
    digits := substr(digits, 2);
  end if;
  if length(digits) <> 10 then
    raise exception 'Enter a 10-digit mobile number.' using errcode = '22023';
  end if;
  return digits;
end;
$$;

create or replace function private.recon_sms_carriers()
returns table (id text, label text, enabled boolean, note text)
language sql
stable
security definer
set search_path = ''
as $$
  select c.id, c.label, c.enabled, c.note
    from private.sms_carriers c
   order by c.sort_order, c.label;
$$;

create or replace function public.recon_sms_carriers()
returns table (id text, label text, enabled boolean, note text)
language sql
security invoker
set search_path = ''
as $$
  select * from private.recon_sms_carriers();
$$;

-- ---------------------------------------------------------------------------
-- Preferences: extend getter. Drop first because the return type changes.
-- ---------------------------------------------------------------------------

drop function if exists public.recon_get_notify_prefs();
drop function if exists private.recon_get_notify_prefs();

create function private.recon_get_notify_prefs()
returns table (
  user_id uuid,
  shop_stage boolean,
  approval_request boolean,
  text_alerts boolean,
  mobile_phone text,
  sms_carrier text
)
language sql
stable
security definer
set search_path = ''
as $$
  select p.id,
         private.notify_pref_shop(p.id),
         private.notify_pref_approval(p.id),
         coalesce(n.text_alerts, false),
         n.mobile_phone,
         n.sms_carrier
    from public.profiles p
    left join public.recon_notify_prefs n on n.user_id = p.id
   where p.status = 'approved'
     and (p.id = (select auth.uid()) or private.is_admin())
   order by p.full_name, p.email;
$$;

create function public.recon_get_notify_prefs()
returns table (
  user_id uuid,
  shop_stage boolean,
  approval_request boolean,
  text_alerts boolean,
  mobile_phone text,
  sms_carrier text
)
language sql
security invoker
set search_path = ''
as $$
  select * from private.recon_get_notify_prefs();
$$;

create or replace function private.recon_set_text_prefs(
  p_user uuid,
  p_phone text,
  p_carrier text,
  p_text_alerts boolean
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  actor uuid := (select auth.uid());
  phone text;
  carrier text := nullif(btrim(coalesce(p_carrier, '')), '');
  want_text boolean := coalesce(p_text_alerts, false);
  carrier_ok boolean;
  existing public.recon_notify_prefs%rowtype;
  shop_default boolean;
  approval_default boolean;
begin
  if actor is null then
    raise exception 'Not signed in' using errcode = '42501';
  end if;
  if p_user is null then
    raise exception 'Unknown user' using errcode = '22023';
  end if;
  if p_user is distinct from actor and not private.is_admin() then
    raise exception 'Only an admin can change another user''s text alerts' using errcode = '42501';
  end if;
  if not exists (select 1 from public.profiles where id = p_user and status = 'approved') then
    raise exception 'Unknown user' using errcode = '22023';
  end if;

  phone := private.normalize_mobile(p_phone);

  if carrier is not null then
    select c.enabled into carrier_ok from private.sms_carriers c where c.id = carrier;
    if carrier_ok is null then
      raise exception 'Unknown carrier.' using errcode = '22023';
    end if;
    if not carrier_ok then
      raise exception 'That carrier does not support email-to-text.' using errcode = '22023';
    end if;
  end if;

  if want_text and (phone is null or carrier is null) then
    raise exception 'Add a 10-digit mobile number and a carrier before turning on text alerts.' using errcode = '22023';
  end if;
  if phone is null or carrier is null then
    want_text := false;
  end if;

  select * into existing from public.recon_notify_prefs where user_id = p_user;
  if not found then
    shop_default := private.user_has_explicit_role(p_user, 'shop');
    approval_default := private.user_has_explicit_role(p_user, 'approver') or private.user_is_admin(p_user);
    insert into public.recon_notify_prefs (user_id, shop_stage, approval_request, mobile_phone, sms_carrier, text_alerts, updated_at, updated_by)
    values (p_user, shop_default, approval_default, phone, carrier, want_text, now(), actor);
  else
    update public.recon_notify_prefs
       set mobile_phone = phone,
           sms_carrier = carrier,
           text_alerts = want_text,
           updated_at = now(),
           updated_by = actor
     where user_id = p_user;
  end if;

  return jsonb_build_object(
    'user_id', p_user,
    'mobile_phone', phone,
    'sms_carrier', carrier,
    'text_alerts', want_text
  );
end;
$$;

create or replace function public.recon_set_text_prefs(
  p_user uuid,
  p_phone text,
  p_carrier text,
  p_text_alerts boolean
)
returns jsonb
language sql
security invoker
set search_path = ''
as $$
  select private.recon_set_text_prefs(p_user, p_phone, p_carrier, p_text_alerts);
$$;

-- ---------------------------------------------------------------------------
-- Text recipients: same role pool and email-type toggle as the emails,
-- plus text_alerts, a 10-digit number, and an enabled carrier.
-- ---------------------------------------------------------------------------

create or replace function private.recon_stage_texts(p_stage text)
returns text[]
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(array_agg(distinct (n.mobile_phone || '@' || c.gateway_domain) order by (n.mobile_phone || '@' || c.gateway_domain)), '{}'::text[])
    from public.profiles p
    join public.recon_notify_prefs n on n.user_id = p.id
    join private.sms_carriers c on c.id = n.sms_carrier
   where p.status = 'approved'
     and n.text_alerts
     and n.mobile_phone ~ '^[0-9]{10}$'
     and c.enabled
     and c.gateway_domain is not null
     and case
       when p_stage = 'Pending Approval' then
         (private.user_has_explicit_role(p.id, 'approver') or private.user_is_admin(p.id))
         and private.notify_pref_approval(p.id)
       when p_stage in ('CDJR Shop', 'CDJR Shop Approved') then
         (private.user_has_explicit_role(p.id, 'shop') or private.user_is_admin(p.id))
         and private.notify_pref_shop(p.id)
       else false
     end;
$$;

-- ---------------------------------------------------------------------------
-- Trigger: queue one call if there is an email or a text recipient.
-- ---------------------------------------------------------------------------

create or replace function private.notify_recon_stage()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  hook_secret text;
  v public.recon_vehicles%rowtype;
  emails text[];
  texts text[];
  n_lines integer := 0;
  total numeric := 0;
  title text;
  vehicle_url text;
  payload jsonb;
begin
  if new.to_stage not in ('CDJR Shop', 'CDJR Shop Approved', 'Pending Approval') then
    return new;
  end if;

  select * into v from public.recon_vehicles where id = new.vehicle_id;
  if not found then
    return new;
  end if;

  emails := case
    when new.to_stage = 'Pending Approval' then private.recon_approver_emails()
    else private.recon_shop_emails()
  end;
  texts := private.recon_stage_texts(new.to_stage);
  if coalesce(array_length(emails, 1), 0) = 0 and coalesce(array_length(texts, 1), 0) = 0 then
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
    || replace(replace(replace(coalesce(v.stock, ''), '%', '%25'), '#', '%23'), ' ', '%20');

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
    'emails', to_jsonb(coalesce(emails, '{}'::text[])),
    'texts', to_jsonb(coalesce(texts, '{}'::text[]))
  );

  if new.to_stage = 'Pending Approval' then
    select count(*), coalesce(sum(i.parts_cost + i.labor_cost), 0)
      into n_lines, total
      from public.recon_work_items i
      join public.recon_work_requests r on r.id = i.request_id
     where r.vehicle_id = new.vehicle_id and r.status = 'open';
    payload := payload || jsonb_build_object('line_count', n_lines, 'total', total);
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
$$;

revoke all on table private.sms_carriers from public, anon, authenticated;
revoke all on function private.normalize_mobile(text) from public, anon, authenticated;
revoke all on function private.recon_sms_carriers() from public, anon;
revoke all on function public.recon_sms_carriers() from public, anon;
revoke all on function private.recon_get_notify_prefs() from public, anon;
revoke all on function public.recon_get_notify_prefs() from public, anon;
revoke all on function private.recon_set_text_prefs(uuid, text, text, boolean) from public, anon;
revoke all on function public.recon_set_text_prefs(uuid, text, text, boolean) from public, anon;
revoke all on function private.recon_stage_texts(text) from public, anon, authenticated;
revoke all on function private.notify_recon_stage() from public, anon, authenticated;

grant execute on function private.recon_sms_carriers() to authenticated;
grant execute on function public.recon_sms_carriers() to authenticated;
grant execute on function private.recon_get_notify_prefs() to authenticated;
grant execute on function public.recon_get_notify_prefs() to authenticated;
grant execute on function private.recon_set_text_prefs(uuid, text, text, boolean) to authenticated;
grant execute on function public.recon_set_text_prefs(uuid, text, text, boolean) to authenticated;
