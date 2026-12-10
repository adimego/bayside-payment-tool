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

/** "2d 4h 15m", "3h 20m", "45m", "<1m". Leading zero units are left out. */
export function formatDuration(ms) {
  if (!Number.isFinite(ms) || ms <= 0) return '0m';
  if (ms < 60000) return '<1m';
  const totalMins = Math.floor(ms / 60000);
  const d = Math.floor(totalMins / (60 * 24));
  const h = Math.floor((totalMins % (60 * 24)) / 60);
  const m = totalMins % 60;
  const parts = [];
  if (d) parts.push(`${d}d`);
  if (h) parts.push(`${h}h`);
  if (m) parts.push(`${m}m`);
  return parts.join(' ') || '0m';
}

export function timeInStage(vehicle, now = Date.now(), metricsStart = null) {
  const entered = Date.parse(vehicle?.stage_entered_at);
  if (!Number.isFinite(entered)) return '';
  let start = entered;
  const floor = metricsStart ? Date.parse(metricsStart) : NaN;
  if (Number.isFinite(floor) && floor > start) start = floor;
  return formatDuration(now - start);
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

/** Left the live board: archived after leaving the feed, or a Wholesale exit. */
export function isArchived(v) {
  return Boolean(v?.archived_at || v?.exit_outcome);
}

/** Why the unit is in the Archive section. */
export function archiveReason(v) {
  if (v?.left_reason) return v.left_reason;
  if (v?.exit_outcome === 'wholesale') return 'Wholesale';
  if (v?.archived_at && v?.stage === 'Frontline Ready') return 'Sold';
  if (v?.archived_at) return 'Left inventory';
  return '';
}

export function archiveLeftAt(v) {
  return v?.left_at || v?.archived_at || v?.exited_at || null;
}

/** Archived matches for the recon search, newest departure first. */
export function archiveVehicles(vehicles, { text = '' } = {}) {
  const q = String(text || '').trim();
  return (vehicles || [])
    .filter((v) => isArchived(v) && (q ? matchesSearch(v, text) : true))
    .sort((a, b) => Date.parse(archiveLeftAt(b) || 0) - Date.parse(archiveLeftAt(a) || 0) || String(a.stock || '').localeCompare(String(b.stock || '')));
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
 * What the vehicle page offers for the next move. The database enforces every
 * rule (role, stage order, no skips); this only decides which button to show.
 * Admin counts as Shop, so the caller passes canShop true for admins.
 */
export function moveAction({ stage, canShop, pendingCount = 0, approvedOpen = 0 }) {
  if (stage === 'New Arrival') {
    return canShop
      ? { to: 'CDJR Shop', label: 'Move to CDJR Shop', enabled: true, hint: '' }
      : { to: 'CDJR Shop', label: 'Move to CDJR Shop', enabled: false, hint: 'Only Shop users can start shop work.' };
  }
  if (stage === 'CDJR Shop') {
    if (!canShop) return { to: 'Pending Approval', label: 'Request approval', enabled: false, hint: 'Only Shop users can request approval.' };
    return pendingCount > 0
      ? { to: 'Pending Approval', label: 'Request approval', enabled: true, hint: '' }
      : { to: 'Pending Approval', label: 'Request approval', enabled: false, hint: 'Add at least one line item first.' };
  }
  if (stage === 'Pending Approval') {
    return { to: 'CDJR Shop Approved', label: '', enabled: false, hint: 'Waiting on an Approver.' };
  }
  if (stage === 'CDJR Shop Approved') {
    if (!canShop) return { to: 'Frontline Ready', label: 'Move to Frontline Ready', enabled: false, hint: 'Only Shop users can finish the work.' };
    return approvedOpen > 0
      ? { to: 'Frontline Ready', label: 'Move to Frontline Ready', enabled: false, hint: `Mark ${approvedOpen} approved ${approvedOpen === 1 ? 'line' : 'lines'} completed first.` }
      : { to: 'Frontline Ready', label: 'Move to Frontline Ready', enabled: true, hint: '' };
  }
  return { to: null, label: '', enabled: false, hint: 'This vehicle is Frontline Ready.' };
}

export const KIND_LABELS = { required: 'Required for state inspection', recommended: 'Recommended' };
export function kindLabel(kind) {
  return KIND_LABELS[kind] || 'Recommended';
}
export function statusLabel(status) {
  const s = String(status || '');
  return s ? s[0].toUpperCase() + s.slice(1) : '';
}

/** "$285" for whole dollars, "$285.10" otherwise. */
export function formatMoney(n) {
  const value = Number(n);
  if (!Number.isFinite(value)) return '$0';
  const whole = Math.abs(value - Math.round(value)) < 0.005;
  return new Intl.NumberFormat('en-US', {
    style: 'currency', currency: 'USD', minimumFractionDigits: whole ? 0 : 2, maximumFractionDigits: 2,
  }).format(value);
}

/** Parse "1,250.5" or "$300" to a number rounded to cents; "" is 0. NaN when it is not a cost. */
export function parseMoney(text) {
  const raw = String(text ?? '').replace(/[$,\s]/g, '');
  if (raw === '') return 0;
  if (!/^\d+(\.\d{0,2})?$/.test(raw)) return NaN;
  return Math.round(Number(raw) * 100) / 100;
}

/** Validate the line item form. The database checks again; this gives a friendly message first. */
export function validateItemInput({ description, kind, parts, labor }) {
  const desc = String(description ?? '').trim();
  if (!desc) return { ok: false, error: 'Enter a description.' };
  if (desc.length > 200) return { ok: false, error: 'Keep the description under 200 characters.' };
  if (kind !== 'required' && kind !== 'recommended') return { ok: false, error: 'Choose Required or Recommended.' };
  const p = parseMoney(parts);
  const l = parseMoney(labor);
  if (Number.isNaN(p) || Number.isNaN(l)) return { ok: false, error: 'Parts and labor must be dollar amounts, like 285 or 89.50.' };
  if (p > 99999 || l > 99999) return { ok: false, error: 'Costs must be under $100,000.' };
  return { ok: true, value: { description: desc, kind, parts: p, labor: l } };
}

export function filterSavedItems(list, text) {
  const q = String(text || '').trim().toLowerCase();
  const rows = [...(list || [])].sort((a, b) => a.description.localeCompare(b.description));
  if (!q) return rows;
  return rows.filter((s) => q.split(/\s+/).every((w) => `${s.description} ${kindLabel(s.kind)}`.toLowerCase().includes(w)));
}

export function itemCounts(items) {
  const c = { pending: 0, approved: 0, declined: 0, completed: 0 };
  for (const it of items || []) if (it.status in c) c[it.status] += 1;
  return c;
}

const WORDS = ['zero', 'one', 'two', 'three', 'four', 'five', 'six', 'seven', 'eight', 'nine', 'ten'];
const word = (n) => WORDS[n] ?? String(n);
const cap = (s) => s[0].toUpperCase() + s.slice(1);

/** Mark Wholesale is allowed only when there is at least one line and every line is declined. */
export function wholesaleState(items) {
  const c = itemCounts(items);
  const total = c.pending + c.approved + c.declined + c.completed;
  if (total > 0 && c.declined === total) {
    return { enabled: true, hint: 'Every line is declined, so this vehicle can be marked Wholesale.' };
  }
  const bits = [];
  if (c.pending) bits.push(`${cap(word(c.pending))} ${c.pending === 1 ? 'line is' : 'lines are'} still pending`);
  const done = c.approved + c.completed;
  if (done) bits.push(bits.length ? `${word(done)} ${done === 1 ? 'is' : 'are'} already approved` : `${cap(word(done))} ${done === 1 ? 'line is' : 'lines are'} already approved`);
  return {
    enabled: false,
    hint: `Available when every line item on this vehicle is declined.${bits.length ? ' ' + bits.join(', and ') + '.' : ''}`,
  };
}

/** Group the approver queue: one entry per vehicle waiting, with its open request, lines and decisions. */
export function buildQueue(vehicles, requests, items, approvals) {
  const reqByVehicle = new Map((requests || []).map((r) => [r.vehicle_id, r]));
  const lastDecision = new Map();
  for (const a of [...(approvals || [])].sort((x, y) => Date.parse(x.decided_at) - Date.parse(y.decided_at))) lastDecision.set(a.item_id, a);
  return (vehicles || []).map((vehicle) => {
    const request = reqByVehicle.get(vehicle.id) || null;
    const lines = (items || [])
      .filter((i) => request && i.request_id === request.id)
      .sort((a, b) => Date.parse(a.created_at) - Date.parse(b.created_at))
      .map((i) => ({ ...i, decision: lastDecision.get(i.id) || null }));
    return { vehicle, request, items: lines };
  }).filter((q) => q.request);
}

export function queueSummary(queue) {
  const lines = queue.reduce((n, q) => n + q.items.filter((i) => i.status === 'pending').length, 0);
  return `${queue.length} ${queue.length === 1 ? 'vehicle' : 'vehicles'} waiting · ${lines} ${lines === 1 ? 'line' : 'lines'} still pending`;
}

export function describeEvent(e) {
  const who = e.actor_name || '';
  if (e.is_override) {
    if (e.event_type === 'wholesale') return `${who || 'An admin'} moved this unit to Wholesale (Admin move)`;
    if (e.to_stage) return `${who || 'An admin'} moved this unit to ${e.to_stage} (Admin move)`;
    return `${who || 'An admin'} made an admin move`;
  }
  switch (e.event_type) {
    case 'arrival':
      return who ? `${who} added this vehicle` : 'Arrived from the vAuto report';
    case 'move':
      return `${who || 'Someone'} moved this unit to ${e.to_stage}`;
    case 'return':
      return `${who || 'Someone'} sent this unit back to ${e.to_stage}`;
    case 'wholesale':
      return `${who || 'An approver'} moved this unit to Wholesale`;
    case 'archive':
      return 'Left the vAuto inventory';
    case 'restore':
      return who ? `${who} restored this vehicle` : 'Back in the vAuto inventory';
    case 'line_added':
      return `Line added by ${who || 'Shop'}`;
    case 'approval_resent':
      return `Approval request re-sent by ${who || 'Shop'}`;
    default:
      return e.event_type;
  }
}

/** Destinations for the admin Move to… control. The current stage is disabled unless the unit is Wholesale. */
export function overrideTargets({ stage, isWholesale }) {
  const stages = STAGES.map((s) => ({ value: s, label: s, disabled: !isWholesale && s === stage }));
  return [...stages, { value: 'Wholesale', label: 'Wholesale', disabled: Boolean(isWholesale) }];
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

/** One merged history for staff: stage moves, approvals, and completed lines, newest first. */
export function buildTimeline(events, approvals, items) {
  const names = new Map((items || []).map((i) => [i.id, i.description]));
  const rows = [];
  for (const e of events || []) rows.push({ at: e.created_at, text: describeEvent(e), note: e.note && e.event_type !== 'arrival' ? e.note : '' });
  for (const a of approvals || []) {
    const what = names.get(a.item_id) || 'a line';
    rows.push({ at: a.decided_at, text: `${a.decided_by_name} ${a.decision === 'approved' ? 'approved' : 'declined'} ${what}`, note: a.notes || '' });
  }
  for (const i of items || []) {
    if (i.status === 'completed' && i.completed_at) rows.push({ at: i.completed_at, text: `${i.completed_by_name || 'Shop'} completed ${i.description}`, note: '' });
  }
  return rows.sort((a, b) => Date.parse(b.at) - Date.parse(a.at));
}

/** Short date for approval stamps, in Eastern time: "Dec 5, 2:14 PM EST". */
export function formatStamp(iso) {
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return '';
  return new Intl.DateTimeFormat('en-US', {
    timeZone: 'America/New_York', month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit', timeZoneName: 'short',
  }).format(d);
}

/** Same days/hours/minutes format as the board. Null or non-numeric is an em dash. */
export function formatDays(seconds) {
  if (seconds === null || seconds === undefined || seconds === '') return '—';
  const n = Number(seconds);
  if (!Number.isFinite(n) || n < 0) return '—';
  return formatDuration(n * 1000);
}

/** "Averages since Dec 8, 2026" in Eastern time. */
export function formatMetricsSince(iso) {
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return '';
  const day = new Intl.DateTimeFormat('en-US', {
    timeZone: 'America/New_York', month: 'short', day: 'numeric', year: 'numeric',
  }).format(d);
  return `Averages since ${day}`;
}

/**
 * Metrics page label. While the metrics start is inside the rolling window,
 * "Averages since <date>". Once the start is older than the window, "Last 30 days".
 */
export function metricsAveragesLabel(metricsStart, now = Date.now(), days = 30) {
  const start = Date.parse(metricsStart);
  const t = typeof now === 'number' ? now : Date.parse(now);
  const span = Math.max(Number(days) || 30, 1) * 86400000;
  if (!Number.isFinite(start) || !Number.isFinite(t) || start < t - span) {
    return `Last ${Math.max(Number(days) || 30, 1)} days`;
  }
  return formatMetricsSince(metricsStart);
}

/** "Nov 7 – Dec 7, 2026 ET" for the rolling window, in Eastern time. */
export function formatRange(since, until) {
  const a = new Date(since);
  const b = new Date(until);
  if (Number.isNaN(a.getTime()) || Number.isNaN(b.getTime())) return '';
  const opt = { timeZone: 'America/New_York', month: 'short', day: 'numeric' };
  const year = new Intl.DateTimeFormat('en-US', { timeZone: 'America/New_York', year: 'numeric' }).format(b);
  const left = new Intl.DateTimeFormat('en-US', opt).format(a);
  const right = new Intl.DateTimeFormat('en-US', opt).format(b);
  return `${left} – ${right}, ${year} ET`;
}

/** "Dec 2, 2026" for the work sheet, date only, in Eastern time. */
export function formatSheetDate(iso) {
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return '';
  return new Intl.DateTimeFormat('en-US', {
    timeZone: 'America/New_York', month: 'short', day: 'numeric', year: 'numeric',
  }).format(d);
}

/** Bar widths as a percent of the longest stage average. Empty averages stay at 0. */
export function stageBarWidths(stages) {
  const secs = (stages || []).map((s) => Number(s.avg_seconds)).filter((n) => Number.isFinite(n) && n > 0);
  const max = Math.max(0, ...secs);
  return (stages || []).map((s) => {
    const n = Number(s.avg_seconds);
    const width = max > 0 && Number.isFinite(n) && n > 0 ? Math.round((n / max) * 1000) / 10 : 0;
    return { ...s, width, label: formatDays(s.avg_seconds) };
  });
}

/** Completed work only, oldest completion first, for the customer work sheet. */
export function sheetItems(rows) {
  return (rows || [])
    .filter((r) => r.status === 'completed')
    .sort((a, b) => (Date.parse(a.completed_at) || 0) - (Date.parse(b.completed_at) || 0) || String(a.description).localeCompare(b.description));
}

/** Digits only. A leading US country code is dropped. Returns null when blank, or throws nothing — caller checks length. */
export function normalizeMobile(phone) {
  let digits = String(phone || '').replace(/\D/g, '');
  if (!digits) return '';
  if (digits.length === 11 && digits.startsWith('1')) digits = digits.slice(1);
  return digits;
}

export function isValidMobile(phone) {
  return /^\d{10}$/.test(normalizeMobile(phone));
}

/** Short plain-text alert, kept under 140 characters, with no link. */
export function smsAlertText({ year, make, model, stock, stage } = {}) {
  const vehicle = [year, make, model].map((part) => (part == null ? '' : String(part).trim())).filter(Boolean).join(' ');
  const stockNo = String(stock || '').trim();
  const stageName = String(stage || '').trim() || 'a new stage';
  const unit = [vehicle, stockNo ? `#${stockNo}` : ''].filter(Boolean).join(' ') || 'a vehicle';
  let text = `Bayside Recon: ${unit} entered ${stageName}`;
  if (text.length > 140) text = `${text.slice(0, 137).trimEnd()}...`;
  return text;
}

/** Replace dollar amounts with "[cost hidden]". Used for the customer work sheet. */
export function maskCosts(text) {
  return String(text ?? '')
    .replace(/\$\s*[0-9][0-9,]*(?:\.[0-9]{1,2})?/g, '[cost hidden]')
    .replace(/[0-9][0-9,]*(?:\.[0-9]{1,2})?\s*(dollars|usd)\b/gi, '[cost hidden]');
}

const cents = (n) => Math.round(n * 100) / 100;

/** Totals over every line item on a vehicle, across all of its requests. Staff only (the rows come from a staff-only table). */
export function workTotals(items) {
  const t = {
    lineCount: 0, pendingCount: 0,
    recommended: 0, declined: 0, approved: 0, pending: 0,
    parts: { recommended: 0, declined: 0, approved: 0, pending: 0 },
    labor: { recommended: 0, declined: 0, approved: 0, pending: 0 },
  };
  for (const it of items || []) {
    const parts = Number(it.parts_cost) || 0;
    const labor = Number(it.labor_cost) || 0;
    const bucket = it.status === 'declined' ? 'declined'
      : (it.status === 'approved' || it.status === 'completed') ? 'approved' : 'pending';
    t.lineCount += 1;
    if (bucket === 'pending') t.pendingCount += 1;
    t.recommended += parts + labor;
    t[bucket] += parts + labor;
    t.parts.recommended += parts; t.parts[bucket] += parts;
    t.labor.recommended += labor; t.labor[bucket] += labor;
  }
  for (const k of ['recommended', 'declined', 'approved', 'pending']) {
    t[k] = cents(t[k]); t.parts[k] = cents(t.parts[k]); t.labor[k] = cents(t.labor[k]);
  }
  t.running = cents(t.recommended - t.declined);
  t.runningLabel = t.pendingCount ? 'Approved + pending' : 'Approved';
  return t;
}

/** Staff only: map of vehicle id to workTotals. */
export function workTotalsByVehicle(rows) {
  const groups = new Map();
  for (const r of rows || []) {
    if (!groups.has(r.vehicle_id)) groups.set(r.vehicle_id, []);
    groups.get(r.vehicle_id).push(r);
  }
  return new Map([...groups].map(([id, list]) => [id, workTotals(list)]));
}

// ---- Stores -----------------------------------------------------------------------------
// Every store uses the same internal stages. Only the label changes: "CDJR Shop" reads
// "<store short name> Shop". With no store (the admin All stores view) it reads "Shop".
export function stageLabel(stage, store) {
  const short = store?.short_name;
  if (stage === 'CDJR Shop') return short ? `${short} Shop` : 'Shop';
  if (stage === 'CDJR Shop Approved') return short ? `${short} Shop Approved` : 'Shop Approved';
  return stage;
}

// Same swap inside a sentence ("Move to CDJR Shop", "...in CDJR Shop Approved").
export function storeText(text, store) {
  const short = store?.short_name;
  return String(text ?? '').replace(/CDJR Shop/g, short ? `${short} Shop` : 'Shop');
}

const DEFAULT_STORE_CODE = 'cdjr-va';

// Link to a vehicle. Stock numbers repeat across stores, so every store but the default
// one carries ?store=<code>. Old CDJR VA links keep working unchanged.
export function vehicleHash(v, stores, suffix = '') {
  const store = (stores || []).find((s) => s.id === v?.store_id);
  const base = `#/recon/vehicle/${encodeURIComponent(v?.stock ?? '')}${suffix}`;
  return store && store.code !== DEFAULT_STORE_CODE ? `${base}?store=${encodeURIComponent(store.code)}` : base;
}

// Which store the recon section shows. A saved choice wins when the user still has it;
// "all" is for admins with more than one store; otherwise the first store they can see.
export function resolveStoreChoice(stores, saved, isAdmin) {
  const list = stores || [];
  if (saved === 'all' && isAdmin && list.length > 1) return 'all';
  if (list.some((s) => s.code === saved)) return saved;
  return list[0]?.code || '';
}

// Options for the switcher: the user's stores, plus All stores for admins.
export function storeOptions(stores, isAdmin) {
  const opts = (stores || []).map((s) => ({ value: s.code, label: s.short_name || s.name }));
  if (isAdmin && opts.length > 1) opts.push({ value: 'all', label: 'All stores' });
  return opts;
}

export function inStore(v, storeId) {
  return storeId == null || v?.store_id === storeId;
}

// Work sheet header lines for a store (address lines come from one text field).
export function storeAddressLines(store) {
  return String(store?.address || '').split(/\r?\n/).map((l) => l.trim()).filter(Boolean);
}

