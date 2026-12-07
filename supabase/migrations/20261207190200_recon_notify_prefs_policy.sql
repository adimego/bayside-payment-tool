-- Deny-all RLS policy so recon_notify_prefs has RLS policies, while remaining
-- unreachable except through the SECURITY DEFINER RPCs (no table grants).
create policy recon_notify_prefs_no_direct
  on public.recon_notify_prefs
  for all
  to authenticated, anon
  using (false)
  with check (false);
