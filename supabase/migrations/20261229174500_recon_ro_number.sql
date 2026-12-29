-- Optional repair order number, one per vehicle's recon record.
-- Additive only: a nullable text column and a function to save or clear it.
-- Inventory sync inserts new vehicles with ON CONFLICT DO NOTHING and updates only
-- archive fields, so it keeps the RO #. Archived and restored vehicles keep it too.
set local lock_timeout = '5s';

alter table public.recon_vehicles add column ro_number text;

alter table public.recon_vehicles add constraint recon_vehicles_ro_number_check
  check (
    ro_number is null
    or (
      char_length(ro_number) between 1 and 30
      and ro_number = btrim(ro_number)
      and ro_number !~ '[[:cntrl:]]'
    )
  );

comment on column public.recon_vehicles.ro_number is 'Optional repair order number entered by Shop or Admin. Text, so letters and leading zeros are kept.';

create function private.recon_set_ro_number(p_vehicle uuid, p_ro_number text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  uid uuid := (select auth.uid());
  v public.recon_vehicles%rowtype;
  clean text := nullif(regexp_replace(coalesce(p_ro_number, ''), '^\s+|\s+$', '', 'g'), '');
begin
  if uid is null or not coalesce(private.has_role('shop'), false) then
    raise exception 'Only Shop users and Admins can change the RO #.' using errcode = '42501';
  end if;

  select * into v from public.recon_vehicles where id = p_vehicle for update;
  if not found then
    raise exception 'Vehicle not found.';
  end if;
  if not coalesce(private.can_see_store(v.store_id), false) then
    raise exception 'You do not have access to this store.' using errcode = '42501';
  end if;
  -- Same rule as adding shop lines: any active stage; not archived or Wholesale.
  if v.archived_at is not null or v.exit_outcome is not null then
    raise exception 'This vehicle has left the recon process, so the RO # cannot be changed.' using errcode = '23514';
  end if;
  if clean is not null and char_length(clean) > 30 then
    raise exception 'RO # can be at most 30 characters.' using errcode = '22001';
  end if;
  if clean is not null and clean ~ '[[:cntrl:]]' then
    raise exception 'RO # must be a single line.' using errcode = '22023';
  end if;

  if v.ro_number is distinct from clean then
    update public.recon_vehicles set ro_number = clean where id = v.id;
  end if;
  return jsonb_build_object('id', v.id, 'ro_number', clean);
end;
$function$;

create function public.recon_set_ro_number(p_vehicle uuid, p_ro_number text)
 returns jsonb
 language sql
 set search_path to ''
as $function$ select private.recon_set_ro_number(p_vehicle, p_ro_number); $function$;

revoke all on function private.recon_set_ro_number(uuid, text) from public, anon;
revoke all on function public.recon_set_ro_number(uuid, text) from public, anon;
grant execute on function private.recon_set_ro_number(uuid, text) to authenticated, service_role;
grant execute on function public.recon_set_ro_number(uuid, text) to authenticated, service_role;

notify pgrst, 'reload schema';
