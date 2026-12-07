-- The invoker wrappers need EXECUTE on the private helpers, matching admin_set_roles.
grant execute on function private.recon_get_notify_prefs() to authenticated;
grant execute on function private.recon_set_notify_prefs(uuid, boolean, boolean) to authenticated;
