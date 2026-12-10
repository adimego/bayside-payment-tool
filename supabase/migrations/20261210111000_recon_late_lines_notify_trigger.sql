-- The stage-alert trigger only fired for move/return/restore events. Include approval_resent
-- so a re-sent approval request reaches the store's approvers through notify-pending-approval.
-- Let the re-sent approval request event fire the approver alert.
drop trigger if exists recon_stage_events_notify_stage on public.recon_stage_events;
create trigger recon_stage_events_notify_stage
  after insert on public.recon_stage_events
  for each row
  when (new.to_stage = any (array['CDJR Shop', 'CDJR Shop Approved', 'Pending Approval'])
        and new.event_type = any (array['move', 'return', 'restore', 'approval_resent']))
  execute function private.notify_recon_stage();
