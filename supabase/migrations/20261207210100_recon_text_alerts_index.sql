-- Covering index for the carrier foreign key on notification preferences.
create index if not exists recon_notify_prefs_sms_carrier_idx
  on public.recon_notify_prefs (sms_carrier);
