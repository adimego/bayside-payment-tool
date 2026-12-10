-- Match the re-sent request's lines by a clock timestamp shared by the line stamps and the
-- history event. now() is the same for the whole transaction, so it could also match lines
-- sent earlier in the same transaction.
create or replace function private.recon_send_approval_request(p_vehicle uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
  v public.recon_vehicles%rowtype;
  n integer;
  who text;
  sent_at timestamptz := clock_timestamp();
begin
  if uid is null or not private.has_role('shop') then
    raise exception 'Only Shop users can send an approval request.' using errcode = '42501';
  end if;

  select * into v from public.recon_vehicles where id = p_vehicle for update;
  if not found then
    raise exception 'Vehicle not found.';
  end if;
  if v.archived_at is not null or v.exit_outcome is not null then
    raise exception 'This vehicle has left the recon process.';
  end if;

  who := coalesce(private.recon_actor_name(), 'Shop');
  update public.recon_work_items i
     set approval_sent_at = sent_at
   where i.vehicle_id = v.id and i.status = 'pending' and i.approval_sent_at is null
     and exists (select 1 from public.recon_work_requests r where r.id = i.request_id and r.status = 'open');
  get diagnostics n = row_count;
  if n = 0 then
    raise exception 'There are no new lines to send for approval.' using errcode = '23514';
  end if;

  update public.recon_work_requests
     set requested_by = uid, requested_by_name = who, requested_at = now()
   where vehicle_id = v.id and status = 'open';

  insert into public.recon_stage_events (vehicle_id, event_type, from_stage, to_stage, actor_id, actor_name, note, created_at)
  values (v.id, 'approval_resent', v.stage, 'Pending Approval', uid, who,
          'Approval request re-sent by ' || who || ' (' || n || ' new ' || case when n = 1 then 'line' else 'lines' end || ')', sent_at);

  return jsonb_build_object('id', v.id, 'sent', n, 'stage', v.stage);
end;
$$;

create or replace function public.recon_send_approval_request(p_vehicle uuid)
returns jsonb
language sql
set search_path = ''
as $$ select private.recon_send_approval_request(p_vehicle); $$;

revoke all on function private.recon_send_approval_request(uuid) from public, anon;
revoke all on function public.recon_send_approval_request(uuid) from public, anon;
grant execute on function private.recon_send_approval_request(uuid) to authenticated;
grant execute on function public.recon_send_approval_request(uuid) to authenticated;

