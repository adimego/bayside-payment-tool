// Pure helpers for the Admin user list: search, filters, and sorting.
import { ROLES } from './recon-core.js?v=7c7ac10';

export function displayName(p) {
  return String(p?.full_name || '').trim() || String(p?.email || '').trim() || 'Unnamed user';
}

const byName = (a, b) => displayName(a).localeCompare(displayName(b), 'en', { sensitivity: 'base', numeric: true })
  || String(a.email || '').localeCompare(String(b.email || ''));

// opts: { text, role: '' | role id | 'none', store: '' | store id | 'none', status: '' | status }
// rows carry .roles (array of role ids) and .storeIds (array of store ids).
export function filterUsers(rows, { text = '', role = '', store = '', status = '' } = {}) {
  const q = String(text || '').trim().toLowerCase();
  return (rows || [])
    .filter((r) => !q || `${r.full_name || ''} ${r.email || ''}`.toLowerCase().includes(q))
    .filter((r) => !role || (role === 'none' ? !(r.roles || []).length : (r.roles || []).includes(role)))
    .filter((r) => {
      if (!store) return true;
      if ((r.roles || []).includes('admin')) return store !== 'none';
      const ids = (r.storeIds || []).map(String);
      return store === 'none' ? ids.length === 0 : ids.includes(String(store));
    })
    .filter((r) => !status || r.status === status)
    .sort(byName);
}

// Short status flags for the list. Empty when nothing needs attention.
export function userFlags(r) {
  const flags = [];
  if (r.status === 'pending') flags.push('Pending approval');
  else if (r.status === 'denied') flags.push('Deactivated');
  if (r.status === 'approved') {
    const roles = r.roles || [];
    if (!roles.length) flags.push('No role');
    else if (!roles.includes('admin') && !(r.storeIds || []).length) flags.push('No store assigned');
  }
  return flags;
}

export const ROLE_LABELS = Object.fromEntries(ROLES.map((r) => [r.id, r.label]));
