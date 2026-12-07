-- Stage-entry emails for Shop and Approvers, plus per-user notification preferences.
-- Recipients and defaults are computed only in the database. A failed notify is
-- logged and never blocks a stage move. Same pg_net + Vault pattern as
-- notify_pending_staff / notify_pending_approval.

-- ---------------------------------------------------------------------------
-- Preferences
-- ---------------------------------------------------------------------------

create table public.recon_notify_prefs (
  user_id uuid primary key references public.profiles (id) on delete cascade,
  shop_stage boolean not null,
  approval_request boolean not null,
  updated_at timestamptz not null default now(),
  updated_by uuid references public.profiles (id) on delete set null
);

comment on table public.recon_notify_prefs is
  'Explicit email-notification toggles. A missing row uses the role default: Shop stage emails ON only for the Shop role (not implied Admin), Approval request emails ON for Approvers and Admins.';

alter table public.recon_notify_prefs enable row level security;
revoke all on table public.recon_notify_prefs from public, anon, authenticated;

-- No direct table access; reads and writes go through recon_*_notify_prefs RPCs.
-- A deny-all policy keeps RLS complete for the advisor without opening the table.
create policy recon_notify_prefs_no_direct
  on public.recon_notify_prefs
  for all
  to authenticated, anon
  using (false)
  with check (false);

-- Explicit role only (Admin is not treated as Shop/Approver here). Used for
-- defaulting the Shop-stage toggle so admins are not flooded unless they opt in.
create or replace function private.user_has_explicit_role(p_user uuid, p_role text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
      from public.user_roles r
      join public.profiles p on p.id = r.user_id
     where r.user_id = p_user
       and r.role = p_role
       and p.status = 'approved'
  );
$$;

create or replace function private.user_is_admin(p_user uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
      from public.profiles p
     where p.id = p_user
       and p.role = 'admin'
       and p.status = 'approved'
  );
$$;

create or replace function private.notify_pref_shop(p_user uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(
    (select n.shop_stage from public.recon_notify_prefs n where n.user_id = p_user),
    private.user_has_explicit_role(p_user, 'shop')
  );
$$;

create or replace function private.notify_pref_approval(p_user uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(
    (select n.approval_request from public.recon_notify_prefs n where n.user_id = p_user),
    private.user_has_explicit_role(p_user, 'approver') or private.user_is_admin(p_user)
  );
$$;

-- Shop-stage recipients: approved users with a Shop role, or an Admin who opted
-- in, whose Shop stage toggle is on (default ON only for the explicit Shop role).
create or replace function private.recon_shop_emails()
returns text[]
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(array_agg(distinct lower(p.email) order by lower(p.email)), '{}'::text[])
    from public.profiles p
   where p.status = 'approved'
     and coalesce(btrim(p.email), '') <> ''
     and (private.user_has_explicit_role(p.id, 'shop') or private.user_is_admin(p.id))
     and private.notify_pref_shop(p.id);
$$;

-- Approval recipients: approved Approvers and Admins whose Approval request
-- toggle is on (default ON for both).
create or replace function private.recon_approver_emails()
returns text[]
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(array_agg(distinct lower(p.email) order by lower(p.email)), '{}'::text[])
    from public.profiles p
   where p.status = 'approved'
     and coalesce(btrim(p.email), '') <> ''
     and (private.user_has_explicit_role(p.id, 'approver') or private.user_is_admin(p.id))
     and private.notify_pref_approval(p.id);
$$;

create or replace function private.recon_get_notify_prefs()
returns table (user_id uuid, shop_stage boolean, approval_request boolean)
language sql
stable
security definer
set search_path = ''
as $$
  select p.id,
         private.notify_pref_shop(p.id),
         private.notify_pref_approval(p.id)
    from public.profiles p
   where p.status = 'approved'
     and (p.id = (select auth.uid()) or private.is_admin())
   order by p.full_name, p.email;
$$;

create or replace function private.recon_set_notify_prefs(p_user uuid, p_shop boolean, p_approval boolean)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  actor uuid := (select auth.uid());
begin
  if actor is null then
    raise exception 'Not signed in' using errcode = '42501';
  end if;
  if p_shop is null or p_approval is null or p_user is null then
    raise exception 'Both notification toggles are required' using errcode = '22023';
  end if;
  if p_user is distinct from actor and not private.is_admin() then
    raise exception 'Only an admin can change another user''s notification preferences' using errcode = '42501';
  end if;
  if not exists (select 1 from public.profiles where id = p_user) then
    raise exception 'Unknown user' using errcode = '22023';
  end if;
  if p_user = actor and not exists (
    select 1 from public.profiles where id = actor and status = 'approved'
  ) then
    raise exception 'Only approved staff can set notification preferences' using errcode = '42501';
  end if;

  insert into public.recon_notify_prefs (user_id, shop_stage, approval_request, updated_at, updated_by)
  values (p_user, p_shop, p_approval, now(), actor)
  on conflict (user_id) do update
    set shop_stage = excluded.shop_stage,
        approval_request = excluded.approval_request,
        updated_at = now(),
        updated_by = actor;

  return jsonb_build_object(
    'user_id', p_user,
    'shop_stage', p_shop,
    'approval_request', p_approval
  );
end;
$$;

create or replace function public.recon_get_notify_prefs()
returns table (user_id uuid, shop_stage boolean, approval_request boolean)
language sql
security invoker
set search_path = ''
as $$
  select * from private.recon_get_notify_prefs();
$$;

create or replace function public.recon_set_notify_prefs(p_user uuid, p_shop boolean, p_approval boolean)
returns jsonb
language sql
security invoker
set search_path = ''
as $$
  select private.recon_set_notify_prefs(p_user, p_shop, p_approval);
$$;

revoke all on function private.user_has_explicit_role(uuid, text) from public, anon, authenticated;
revoke all on function private.user_is_admin(uuid) from public, anon, authenticated;
revoke all on function private.notify_pref_shop(uuid) from public, anon, authenticated;
revoke all on function private.notify_pref_approval(uuid) from public, anon, authenticated;
revoke all on function private.recon_shop_emails() from public, anon, authenticated;
revoke all on function private.recon_approver_emails() from public, anon, authenticated;
revoke all on function private.recon_get_notify_prefs() from public, anon, authenticated;
revoke all on function private.recon_set_notify_prefs(uuid, boolean, boolean) from public, anon;
revoke all on function public.recon_get_notify_prefs() from public, anon;
revoke all on function public.recon_set_notify_prefs(uuid, boolean, boolean) from public, anon;
grant execute on function private.recon_get_notify_prefs() to authenticated;
grant execute on function private.recon_set_notify_prefs(uuid, boolean, boolean) to authenticated;
grant execute on function public.recon_get_notify_prefs() to authenticated;
grant execute on function public.recon_set_notify_prefs(uuid, boolean, boolean) to authenticated;

-- ---------------------------------------------------------------------------
-- Stage-history trigger: one email per entry into Shop, Shop Approved, or Pending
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
    'emails', to_jsonb(emails)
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
    timeout_milliseconds := 15000
  );
  return new;
exception
  when others then
    raise warning 'notify_recon_stage: %', sqlerrm;
    return new;
end;
$$;

drop trigger if exists recon_stage_events_notify_approvers on public.recon_stage_events;
drop trigger if exists recon_stage_events_notify_stage on public.recon_stage_events;
create trigger recon_stage_events_notify_stage
  after insert on public.recon_stage_events
  for each row
  when (new.to_stage in ('CDJR Shop', 'CDJR Shop Approved', 'Pending Approval')
        and new.event_type in ('move', 'return', 'restore'))
  execute function private.notify_recon_stage();

drop function if exists private.notify_pending_approval();

revoke all on function private.notify_recon_stage() from public, anon, authenticated;

comment on function private.notify_recon_stage() is
  'Queues one Bcc email when a vehicle enters CDJR Shop, CDJR Shop Approved, or Pending Approval, including admin overrides. Failures are logged and never block the move.';
