// Recon portal logic with no DOM and no network, so it can be unit tested.
// The database enforces every rule (stage order, roles, Wholesale). These
// helpers only decide what to show and which buttons to offer.

export const STAGES = ['New Arrival', 'CDJR Shop', 'Pending Approval', 'CDJR Shop Approved', 'Frontline Ready'];
export const ROLES = [
  { id: 'shop', label: 'Shop' },
  { id: 'approver', label: 'Approver' },
  { id: 'sales', label: 'Sales' },
  { id: 'admin', label: 'Admin' },
];

export function stageIndex(stage) {
  return STAGES.indexOf(stage);
}

export function nextStage(stage) {
  const i = stageIndex(stage);
  return i >= 0 && i < STAGES.length - 1 ? STAGES[i + 1] : null;
}

/** "42m", "5h", "1d 6h". Server time stamps in, plain words out. */
export function formatDuration(ms) {
  if (!Number.isFinite(ms) || ms < 0) return '0m';
  const mins = Math.floor(ms / 60000);
  if (mins < 60) return `${mins}m`;
  const hrs = Math.floor(mins / 60);
  if (hrs < 24) return `${hrs}h`;
  const d = Math.floor(hrs / 24);
  const h = hrs % 24;
  return h ? `${d}d ${h}h` : `${d}d`;
}

export function timeInStage(vehicle, now = Date.now()) {
  const t = Date.parse(vehicle?.stage_entered_at);
  if (!Number.isFinite(t)) return '';
  return formatDuration(now - t);
}

export function stageCounts(vehicles) {
  const counts = Object.fromEntries(STAGES.map((s) => [s, 0]));
  for (const v of vehicles || []) if (v.stage in counts) counts[v.stage] += 1;
  return counts;
}

export function vehicleTitle(v) {
  return [v?.year, v?.make, v?.model, v?.trim_level].filter(Boolean).join(' ') || `Stock ${v?.stock || ''}`.trim();
}

export function matchesSearch(v, text) {
  const q = String(text || '').trim().toLowerCase();
  if (!q) return true;
  const hay = `${v.stock} ${v.vin || ''} ${vehicleTitle(v)}`.toLowerCase();
  return q.split(/\s+/).every((word) => hay.includes(word));
}

/**
 * Vehicles for the board. With a search, look across every stage so a stock
 * number is easy to find; otherwise show the chosen stage. Longest wait first.
 */
export function boardVehicles(vehicles, { stage, text = '' } = {}) {
  const searching = String(text).trim() !== '';
  return (vehicles || [])
    .filter((v) => (searching ? matchesSearch(v, text) : v.stage === stage))
    .sort((a, b) => Date.parse(a.stage_entered_at) - Date.parse(b.stage_entered_at) || a.stock.localeCompare(b.stock));
}

export function pendingCountMap(rows) {
  const map = new Map();
  for (const r of rows || []) map.set(r.vehicle_id, (map.get(r.vehicle_id) || 0) + 1);
  return map;
}

export function itemTotal(item) {
  return Math.round((Number(item?.parts_cost || 0) + Number(item?.labor_cost || 0)) * 100) / 100;
}

/** Roles are checkboxes; admin also comes from the existing profiles.role. */
export function rolesForProfile(profile, roleRows) {
  const set = new Set((roleRows || []).filter((r) => r.user_id === profile.id).map((r) => r.role));
  if (profile.role === 'admin' && profile.status === 'approved') set.add('admin');
  return ROLES.map((r) => r.id).filter((id) => set.has(id));
}

/**
 * What the detail page offers for a move. Only the first move is a button in
 * this release; the rest need a work request and an approval, which come next.
 */
export function moveAction({ stage, canShop }) {
  if (stage === 'New Arrival') {
    return canShop
      ? { to: 'CDJR Shop', label: 'Move to CDJR Shop', enabled: true, hint: '' }
      : { to: 'CDJR Shop', label: 'Move to CDJR Shop', enabled: false, hint: 'Only Shop users can start shop work.' };
  }
  if (stage === 'CDJR Shop') {
    return { to: 'Pending Approval', label: 'Request approval', enabled: false, hint: 'Requesting approval is coming in the next update.' };
  }
  if (stage === 'Pending Approval') {
    return { to: 'CDJR Shop Approved', label: '', enabled: false, hint: 'Waiting on an Approver.' };
  }
  if (stage === 'CDJR Shop Approved') {
    return { to: 'Frontline Ready', label: '', enabled: false, hint: 'Approved work must be completed first.' };
  }
  return { to: null, label: '', enabled: false, hint: 'This vehicle is Frontline Ready.' };
}

export function describeEvent(e) {
  const who = e.actor_name || '';
  switch (e.event_type) {
    case 'arrival':
      return who ? `${who} added this vehicle` : 'Arrived from the vAuto report';
    case 'move':
      return `${who || 'Someone'} moved this unit to ${e.to_stage}`;
    case 'return':
      return `${who || 'Someone'} sent this unit back to ${e.to_stage}`;
    case 'wholesale':
      return `${who || 'An approver'} marked this unit Wholesale`;
    case 'archive':
      return 'Left the vAuto inventory';
    case 'restore':
      return 'Back in the vAuto inventory';
    default:
      return e.event_type;
  }
}

/** "Dec 4, 2026, 7:41 AM EST" in the dealership's time zone. */
export function formatEastern(iso) {
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return '';
  return new Intl.DateTimeFormat('en-US', {
    timeZone: 'America/New_York',
    month: 'short', day: 'numeric', year: 'numeric',
    hour: 'numeric', minute: '2-digit', timeZoneName: 'short',
  }).format(d);
}
