// Staff auth, saved quotes, and the admin approval screen.
import { createClient } from 'https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2/+esm';
import { SUPABASE_URL, SUPABASE_ANON_KEY, SITE_URL } from './supabase-config.js?v=7c7ac10';
import { quoteVehicleSnapshot, quoteDealSnapshot, quoteResultsSnapshot } from './share.js?v=7c7ac10';

export const supabase = createClient(SUPABASE_URL, SUPABASE_ANON_KEY, {
  auth: {
    flowType: 'pkce',
    detectSessionInUrl: true,
    persistSession: true,
    autoRefreshToken: true,
  },
});

let session = null;
let profile = null;
let roles = [];
let authReady = false;
const listeners = new Set();

export function currentSession() { return session; }
export function currentProfile() { return profile; }
export function isSignedIn() { return Boolean(session?.user); }
export function isApprovedStaff() { return profile?.status === 'approved'; }
export function isAdmin() { return profile?.status === 'approved' && profile?.role === 'admin'; }
// Recon roles (Shop, Approver, Sales) live in user_roles. Admin stays on profiles.role.
// The database is the real gate; these only decide what the page shows.
export function currentRoles() { return roles; }
export function hasRole(role) {
  if (profile?.status !== 'approved') return false;
  if (role === 'admin') return isAdmin();
  // Admin counts as Shop and Approver. Sales stays an explicit role.
  if (role === 'shop' || role === 'approver') return isAdmin() || roles.includes(role);
  return roles.includes(role);
}
export function canViewRecon() { return isAdmin() || (profile?.status === 'approved' && roles.length > 0); }
export function canShop() { return hasRole('shop'); }
export function canApprove() { return hasRole('approver'); }

export function onStaffChange(fn) {
  listeners.add(fn);
  return () => listeners.delete(fn);
}
function notify() { for (const fn of listeners) fn({ session, profile }); }

async function loadProfile() {
  profile = null;
  roles = [];
  if (!session?.user) return;
  const { data, error } = await supabase
    .from('profiles')
    .select('id, full_name, email, phone, role, status, created_at, approved_at')
    .eq('id', session.user.id)
    .maybeSingle();
  if (error) {
    console.error(error);
    return;
  }
  profile = data;
  if (profile?.status === 'approved') {
    const { data: roleRows, error: roleErr } = await supabase
      .from('user_roles')
      .select('role')
      .eq('user_id', session.user.id);
    if (roleErr) console.error(roleErr);
    else roles = (roleRows || []).map((r) => r.role);
  }
}

export async function initStaffAuth() {
  const { data } = await supabase.auth.getSession();
  session = data.session ?? null;
  await loadProfile();
  authReady = true;
  notify();
  supabase.auth.onAuthStateChange(async (event, next) => {
    session = next;
    await loadProfile();
    notify();
    if (event === 'PASSWORD_RECOVERY') {
      location.hash = '#/staff/password';
    }
  });
}

export function authRedirectTo() {
  return SITE_URL.endsWith('/') ? SITE_URL : `${SITE_URL}/`;
}

export async function requestAccount({ fullName, email, password, phone }) {
  const { data, error } = await supabase.auth.signUp({
    email: String(email || '').trim(),
    password,
    options: {
      emailRedirectTo: authRedirectTo(),
      data: {
        full_name: String(fullName || '').trim(),
        phone: String(phone || '').trim() || undefined,
      },
    },
  });
  return { data, error };
}

export async function signIn({ email, password }) {
  const { data, error } = await supabase.auth.signInWithPassword({
    email: String(email || '').trim(),
    password,
  });
  if (!error) {
    session = data.session;
    await loadProfile();
    notify();
  }
  return { data, error };
}

export async function signOut() {
  await supabase.auth.signOut();
  session = null;
  profile = null;
  roles = [];
  notify();
}

export async function requestPasswordReset(email) {
  return supabase.auth.resetPasswordForEmail(String(email || '').trim(), {
    redirectTo: authRedirectTo(),
  });
}

export async function updatePassword(newPassword) {
  return supabase.auth.updateUser({ password: newPassword });
}

export async function saveQuote({ customerName, customerPhone, customerEmail, notes, stock, vehicle, deal, results }) {
  if (!isApprovedStaff()) return { error: { message: 'Your account is not approved yet.' } };
  const { data, error } = await supabase
    .from('quotes')
    .insert({
      staff_id: session.user.id,
      customer_name: String(customerName || '').trim(),
      customer_phone: String(customerPhone || '').trim() || null,
      customer_email: String(customerEmail || '').trim() || null,
      notes: String(notes || '').trim() || null,
      stock: stock || null,
      vehicle: quoteVehicleSnapshot(vehicle),
      deal: quoteDealSnapshot(deal),
      results: quoteResultsSnapshot(results),
    })
    .select('id, slug, created_at')
    .single();
  return { data, error };
}

export async function listMyQuotes() {
  const { data, error } = await supabase
    .from('quotes')
    .select('id, slug, customer_name, stock, vehicle, deal, results, notes, created_at, updated_at')
    .order('created_at', { ascending: false });
  return { data: data || [], error };
}

export async function deleteQuote(id) {
  return supabase.from('quotes').delete().eq('id', id);
}

export async function getSharedQuote(slug) {
  const { data, error } = await supabase.rpc('get_shared_quote', { p_slug: slug });
  return { data, error };
}

export async function adminListProfiles() {
  const { data, error } = await supabase
    .from('profiles')
    .select('id, full_name, email, phone, role, status, created_at, approved_at')
    .order('created_at', { ascending: false });
  return { data: data || [], error };
}

export async function adminListQuotes() {
  const { data, error } = await supabase
    .from('quotes')
    .select('id, slug, staff_id, customer_name, stock, vehicle, notes, created_at')
    .order('created_at', { ascending: false });
  return { data: data || [], error };
}

export async function adminSetStatus(profileId, status) {
  const patch = { status };
  if (status === 'approved') {
    patch.approved_at = new Date().toISOString();
    patch.approved_by = session.user.id;
  }
  return supabase.from('profiles').update(patch).eq('id', profileId);
}

export async function adminDeactivate(profileId) {
  return adminSetStatus(profileId, 'denied');
}

export async function adminListRoles() {
  return supabase.from('user_roles').select('user_id, role');
}

// Replaces the user's roles with exactly this list. The database refuses
// non-admins and refuses removing your own Admin role.
export async function adminSetRoles(userId, roleIds) {
  return supabase.rpc('admin_set_roles', { p_user: userId, p_roles: roleIds });
}

// Store assignments. Admins read every assignment; the database refuses everyone else's.
export async function adminListUserStores() {
  return supabase.from('user_stores').select('user_id, store_id');
}

// Replaces the user's store assignments with exactly this list of store ids. Admin only.
export async function adminSetStores(userId, storeIds) {
  return supabase.rpc('admin_set_stores', { p_user: userId, p_stores: storeIds });
}

export async function listNotifyPrefs() {
  return supabase.rpc('recon_get_notify_prefs');
}

// Admins may pass any user id. Everyone else can only update their own row;
// the database enforces that.
export async function setNotifyPrefs(userId, shopStage, approvalRequest) {
  return supabase.rpc('recon_set_notify_prefs', {
    p_user: userId,
    p_shop: shopStage,
    p_approval: approvalRequest,
  });
}

export async function listSmsCarriers() {
  return supabase.rpc('recon_sms_carriers');
}

// Saves the mobile number, carrier, and Text alerts switch. Admins may pass
// any user id; everyone else can only update their own row.
export async function setTextPrefs(userId, phone, carrier, textAlerts) {
  return supabase.rpc('recon_set_text_prefs', {
    p_user: userId,
    p_phone: phone || null,
    p_carrier: carrier || null,
    p_text_alerts: Boolean(textAlerts),
  });
}
