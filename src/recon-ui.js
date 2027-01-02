// Recon board and vehicle page. Employees only.
import {
  currentProfile, isSignedIn, isApprovedStaff, isAdmin, currentRoles, canViewRecon, canShop, canApprove,
} from './staff.js?v=30c6653';
import {
  listStores, listReconVehicles, getReconVehicle, listVehicleEvents, listVehicleItems, moveReconStage, addReconVehicle,
  listVehicleApprovals, listSalesWork, addWorkItem, updateWorkItem, removeWorkItem, completeWorkItem, decideWorkItem,
  markReconWholesale, listSavedItems, createSavedItem, updateSavedItem, deleteSavedItem, listApprovalQueue,
  getReconMetrics, adminMoveVehicle, listWholesaleVehicles,
  listArchivedVehicles, listVehicleQuotes, restoreReconVehicle, returnFromWholesale,
  listItemNotes, addItemNote, getMetricsStart, setMetricsStart,
  decideAllItems, completeAllItems, listItemCostRows, sendApprovalRequest,
} from './recon.js?v=30c6653';
import { vehiclePhotoHtml } from './inventory.js?v=30c6653';
import {
  STAGES, ROLES, stageCounts, boardVehicles, pendingCountMap, timeInStage, vehicleTitle, stageIndex,
  moveAction, formatEastern, itemTotal, kindLabel, statusLabel, formatMoney, validateItemInput, filterSavedItems,
  itemCounts, wholesaleState, buildQueue, queueSummary, buildTimeline, formatStamp,
  formatDays, formatSheetDate, stageBarWidths, sheetItems, overrideTargets,
  isArchived, archiveReason, archiveLeftAt, archiveVehicles, metricsAveragesLabel, maskCosts,
  workTotals, workTotalsByVehicle,
  stageLabel, storeText, vehicleHash, resolveStoreChoice, storeOptions, inStore, storeAddressLines,
} from './recon-core.js?v=30c6653';
import { sharedQuoteUrl, customerFirstName } from './share.js?v=30c6653';

const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

// ---- Store context ----------------------------------------------------------------------
// ctx.selected is a store code, or 'all' (admins with more than one store). Stock numbers
// repeat across stores, so links to a vehicle carry ?store=<code> for every store but CDJR VA.
const ctx = { stores: [], selected: '' };
const storeKey = () => `bayside.recon.store.${currentProfile()?.id || 'anon'}`;
const selectedStore = () => ctx.stores.find((s) => s.code === ctx.selected) || null;
const selectedStoreId = () => selectedStore()?.id ?? null;
const storeOf = (v) => ctx.stores.find((s) => s.id === v?.store_id) || null;
const vlink = (v, suffix = '') => vehicleHash(v, ctx.stores, suffix);
// Stage and sentence labels for a vehicle's store, or the selected store when no vehicle is given.
const sl = (text, v) => storeText(text, v ? storeOf(v) : selectedStore());
const stl = (stage, v) => stageLabel(stage, v ? storeOf(v) : selectedStore());
const storeBadge = (v) => (ctx.selected === 'all' && storeOf(v) ? ` <span class="badge store">${esc(storeOf(v).short_name)}</span>` : '');
function setStore(code) {
  ctx.selected = code;
  try { localStorage.setItem(storeKey(), code); } catch { /* private mode */ }
}
function hashStoreCode() {
  const q = (location.hash || '').split('?')[1] || '';
  return new URLSearchParams(q).get('store') || '';
}

async function loadStores() {
  const { data, error } = await listStores();
  if (error) return error;
  ctx.stores = data || [];
  let saved = '';
  try { saved = localStorage.getItem(storeKey()) || ''; } catch { /* private mode */ }
  ctx.selected = resolveStoreChoice(ctx.stores, ctx.selected || saved, isAdmin());
  return null;
}

function storeBarHtml() {
  const opts = storeOptions(ctx.stores, isAdmin());
  if (ctx.stores.length === 1) return `<div class="store-bar"><span class="store-name">${esc(ctx.stores[0].name)}</span></div>`;
  return `<div class="store-bar" role="group" aria-label="Store">${opts.map((o) =>
    `<button type="button" class="store-pill${o.value === ctx.selected ? ' active' : ''}" data-store="${esc(o.value)}" aria-pressed="${o.value === ctx.selected}">${esc(o.label)}</button>`).join('')}</div>`;
}

let metricsStartCache = null;
async function metricsStart() {
  if (metricsStartCache !== null) return metricsStartCache;
  const { data, error } = await getMetricsStart();
  metricsStartCache = error ? '' : (data || '');
  return metricsStartCache;
}

function notesFor(notes, itemId) {
  return (notes || []).filter((n) => n.item_id === itemId);
}

function noteThread(notes, itemId, canAdd) {
  const rows = notesFor(notes, itemId);
  const thread = rows.length ? `<ul class="note-thread">${rows.map((n) => `
      <li><span class="when">${esc(n.author_name || 'Staff')} · ${esc(formatStamp(n.created_at))}</span>
        <div>${esc(n.body)}</div></li>`).join('')}</ul>` : '';
  const form = canAdd ? `<form class="note-form" data-note-item="${esc(itemId)}">
      <input name="body" maxlength="1000" placeholder="Add a note" aria-label="Add a note" autocomplete="off">
      <button class="btn small" type="submit">Add note</button>
    </form>` : '';
  if (!thread && !form) return '';
  return `<div class="item-notes">${thread}${form}</div>`;
}

// A line Shop added after the vehicle left CDJR Shop. Pending ones not sent yet say so.
function addedLaterBadge(it) {
  if (!it?.added_later) return '';
  const unsent = it.status === 'pending' && !it.approval_sent_at;
  return `<span class="badge later">Added later · ${esc(formatStamp(it.created_at))}${unsent ? ' · not sent yet' : ''}</span>`;
}

function canAddNotes() {
  return canShop() || canApprove();
}

const STAGE_KEY = 'bayside.recon.stage';
const SHORT = { 'New Arrival': 'New Arrival', 'CDJR Shop': 'CDJR Shop', 'Pending Approval': 'Pending Approval', 'CDJR Shop Approved': 'Shop Approved', 'Frontline Ready': 'Frontline Ready' };
const shortStage = (s) => (s === 'CDJR Shop' ? stl(s) : SHORT[s]);

function gate(app) {
  if (!isSignedIn()) {
    app.innerHTML = '<div class="card"><h1>Recon</h1><p>Recon is for Bayside employees. Sign in to open it.</p><p><a class="btn primary" href="#/staff">Staff sign in</a></p></div>';
    return false;
  }
  if (!isApprovedStaff()) {
    app.innerHTML = '<div class="card"><h1>Recon</h1><p>Your account is not approved yet. An admin needs to approve it first.</p><p><a href="#/staff">Staff page</a></p></div>';
    return false;
  }
  if (!canViewRecon()) {
    app.innerHTML = '<div class="card"><h1>Recon</h1><p>You do not have a Recon role yet. Ask an admin to give you Shop, Approver, or Sales access.</p></div>';
    return false;
  }
  return true;
}

function roleLine() {
  const names = ROLES.filter((r) => (r.id === 'admin' ? isAdmin() : currentRoles().includes(r.id))).map((r) => r.label);
  return names.join(' · ');
}

function canSeeItems() {
  return isAdmin() || canShop() || canApprove();
}

function inventoryByStock(inventory) {
  return new Map((inventory || []).map((v) => [String(v.stock), v]));
}

// Recon photo feeds by store code. CDJR VA uses the public inventory passed in;
// other stores load their own Recon-only feed. A store missing here shows no photo.
const STORE_PHOTO_FEEDS = { ford: 'data/inventory-ford.json', 'prince-frederick': 'data/inventory-prince-frederick.json', 'cdjr-md': 'data/inventory-cdjr-md.json', kia: 'data/inventory-kia.json' };
const storePhotoMaps = {};

async function loadStorePhotos() {
  await Promise.all(Object.entries(STORE_PHOTO_FEEDS).map(async ([code, url]) => {
    if (storePhotoMaps[code] || !ctx.stores.some((s) => s.code === code)) return;
    try {
      const res = await fetch(url, { cache: 'no-cache' });
      if (!res.ok) return;
      const data = await res.json();
      storePhotoMaps[code] = inventoryByStock(data.vehicles);
    } catch {
      // Photos are optional; the card shows the placeholder.
    }
  }));
}

function photoFor(v, invMap) {
  // Each store only uses its own feed, so another store's stock number never borrows a photo.
  const code = storeOf(v)?.code;
  const map = code === 'cdjr-va' ? invMap : storePhotoMaps[code];
  const inv = map ? map.get(String(v.stock)) : null;
  return vehiclePhotoHtml(inv || { year: v.year, make: v.make, model: v.model, trim: v.trim_level }, { className: 'vthumb' });
}

export async function renderRecon(app, parts = [], getInventory = () => []) {
  document.body.classList.remove('sheet');
  if (!gate(app)) return;
  const storeErr = await loadStores();
  if (!storeErr && ctx.stores.length) await loadStorePhotos();
  if (storeErr || !ctx.stores.length) {
    app.innerHTML = `<div class="card"><h1>Recon</h1><p>${storeErr ? esc(storeErr.message || 'Could not load your stores.') : 'You are not assigned to a store yet. Ask an admin to assign you to one.'}</p></div>`;
    return;
  }
  const code = hashStoreCode();
  const stock = parts[2] ? decodeURIComponent(parts[2]) : '';
  if (parts[1] === 'vehicle' && stock) {
    const forStore = ctx.stores.find((s) => s.code === code) || null;
    if (parts[3] === 'saved') return renderSavedItems(app, stock, getInventory, forStore);
    if (parts[3] === 'sheet') return renderWorksheet(app, stock, forStore);
    return renderVehicle(app, stock, getInventory, forStore);
  }
  if (parts[1] === 'saved') return renderSavedItems(app, null, getInventory, null);
  // List pages sit under the store switcher.
  app.innerHTML = '<div id="rc-store-bar"></div><div id="rc-body"></div>';
  const bar = document.getElementById('rc-store-bar');
  bar.innerHTML = storeBarHtml();
  bar.addEventListener('click', (e) => {
    const b = e.target.closest('[data-store]');
    if (!b || b.dataset.store === ctx.selected) return;
    setStore(b.dataset.store);
    renderRecon(app, parts, getInventory);
  });
  const body = document.getElementById('rc-body');
  if (parts[1] === 'approvals') return renderApprovals(body, getInventory);
  if (parts[1] === 'metrics') return renderMetrics(body);
  if (parts[1] === 'archive') return renderArchive(body, getInventory);
  return renderBoard(body, getInventory);
}

// Staff only. Totals over every line on the vehicle, all requests. Running = recommended minus declined.
function totalsFromTotals(t, split = false) {
  if (!t || !t.lineCount) return '';
  const row = (label, value, parts, labor, cls = '') => `<div class="wt ${cls}"><span>${esc(label)}</span><strong>${esc(formatMoney(value))}</strong></div>`
    + (split ? `<div class="wt-split">Parts ${esc(formatMoney(parts))} · Labor ${esc(formatMoney(labor))}</div>` : '');
  const runParts = Math.round((t.parts.recommended - t.parts.declined) * 100) / 100;
  const runLabor = Math.round((t.labor.recommended - t.labor.declined) * 100) / 100;
  return `<div class="work-totals" aria-label="Work totals">
    ${row('Recommended', t.recommended, t.parts.recommended, t.labor.recommended)}
    ${row('Declined', t.declined, t.parts.declined, t.labor.declined)}
    ${row(t.runningLabel, t.running, runParts, runLabor, 'running')}
    ${t.pendingCount ? row('Approved so far', t.approved, t.parts.approved, t.labor.approved) : ''}
  </div>`;
}

function totalsBlock(items, split = false) {
  return totalsFromTotals(workTotals(items), split);
}

async function renderBoard(app, getInventory) {
  const invMap = inventoryByStock(getInventory());
  const showItems = canSeeItems();
  const storeId = selectedStoreId();
  let stage = sessionStorage.getItem(STAGE_KEY);
  if (!STAGES.includes(stage)) stage = STAGES[0];
  let text = '';

  app.innerHTML = `
    <div class="staff-head">
      <h1>Recon</h1>
      <div class="staff-user"><span>${esc(currentProfile()?.full_name || '')}</span>${roleLine() ? ` · <span>${esc(roleLine())}</span>` : ''}</div>
    </div>
    <p class="hint" id="rc-summary">Loading…</p>
    <div class="rc-links">
      ${canApprove() ? '<a class="btn small primary" href="#/recon/approvals" id="rc-queue-link">Approval queue</a>' : ''}
      ${canApprove() ? '<a class="btn small" href="#/recon/metrics">Shop time</a>' : ''}
      ${showItems ? '<a class="btn small" href="#/recon/saved">Saved items</a>' : ''}
      <a class="btn small" href="#/recon/archive">Archive</a>
    </div>
    <div class="stages" id="rc-stages" role="tablist" aria-label="Recon stages"></div>
    <input class="search" id="rc-search" type="search" placeholder="Search stock, VIN, year, make, or model, including archive" aria-label="Search recon vehicles" autocomplete="off">
    <div id="rc-list"></div>
    ${canShop() && storeId ? `
    <details class="card" id="rc-add-wrap">
      <summary><strong>Add a vehicle by hand</strong></summary>
      <p class="hint">Vehicles from the vAuto report are added for you. Use this for a unit that is not on the report.</p>
      <form id="rc-add" class="rc-form">
        <label>Stock number<input name="stock" required maxlength="20" autocomplete="off"></label>
        <label>VIN<input name="vin" maxlength="17" autocomplete="off"></label>
        <label>Year<input name="year" inputmode="numeric" maxlength="4" autocomplete="off"></label>
        <label>Make<input name="make" autocomplete="off"></label>
        <label>Model<input name="model" autocomplete="off"></label>
        <label>Trim<input name="trim" autocomplete="off"></label>
        <button class="btn primary" type="submit">Add to New Arrival</button>
        <p class="form-msg" id="rc-add-msg" role="status"></p>
      </form>
    </details>` : ''}`;

  const [{ data, error }, wholesaleRes, archivedRes, startAt] = await Promise.all([
    listReconVehicles(),
    isAdmin() ? listWholesaleVehicles() : Promise.resolve({ data: [] }),
    listArchivedVehicles(),
    metricsStart(),
  ]);
  const summary = document.getElementById('rc-summary');
  if (error) {
    summary.className = 'form-msg err';
    summary.textContent = error.message || 'Could not load the recon board.';
    return;
  }
  const vehicles = (data || []).filter((v) => inStore(v, storeId));
  const wholesale = (wholesaleRes.data || []).filter((v) => inStore(v, storeId));
  const archived = (archivedRes.data || []).filter((v) => inStore(v, storeId));
  if (archivedRes.error) console.error(archivedRes.error);
  let pending = new Map();
  let totals = new Map();
  if (showItems) {
    const res = await listItemCostRows();
    if (!res.error) {
      pending = pendingCountMap((res.data || []).filter((r) => r.status === 'pending'));
      totals = workTotalsByVehicle(res.data);
    }
  }

  const stagesEl = document.getElementById('rc-stages');
  const listEl = document.getElementById('rc-list');

  function draw() {
    const counts = stageCounts(vehicles);
    summary.className = 'hint';
    summary.textContent = `${vehicles.length} used and trade unit${vehicles.length === 1 ? '' : 's'} in the recon process`;
    const queueLink = document.getElementById('rc-queue-link');
    if (queueLink) queueLink.textContent = `Approval queue · ${counts['Pending Approval']} waiting`;
    stagesEl.innerHTML = STAGES.map((s) => `
      <button type="button" class="stage-tab${s === stage ? ' active' : ''}" data-stage="${esc(s)}" role="tab" aria-selected="${s === stage}">
        <span class="sn">${esc(shortStage(s))}</span><span class="sc">${counts[s]}</span>
      </button>`).join('');
    const now = Date.now();
    const rows = boardVehicles(vehicles, { stage, text });
    const searching = text.trim() !== '';
    const wholesaleHtml = (isAdmin() && wholesale.length && !searching)
      ? `<div class="card" id="rc-wholesale">
          <h2>Wholesale</h2>
          <p class="hint">${wholesale.length} ${wholesale.length === 1 ? 'unit' : 'units'} left the recon process. Open one to put it back in the process.</p>
          <div class="rboard">${wholesale.map((v) => `
            <a class="rcard" href="${vlink(v)}">
              ${photoFor(v, invMap)}
              <div>
                <div class="title">${esc(vehicleTitle(v))}</div>
                <div class="meta"><span class="badge declined">Wholesale</span>${storeBadge(v)} Stock ${esc(v.stock)}</div>
              </div>
            </a>`).join('')}</div>
        </div>`
      : '';
    const archivedRows = searching ? archiveVehicles(archived, { text }) : [];
    const archivedHtml = archivedRows.length ? `<div class="card" id="rc-archived-hits">
        <h2>Archived</h2>
        <p class="hint">${archivedRows.length} ${archivedRows.length === 1 ? 'vehicle' : 'vehicles'} from the archive.</p>
        <div class="rboard">${archivedRows.map((v) => archiveCard(v, invMap)).join('')}</div>
      </div>` : '';
    if (!rows.length) {
      listEl.innerHTML = `<div class="card"><p class="hint">${searching && !archivedRows.length ? 'No vehicles match that search.' : searching ? 'No live vehicles match that search.' : `Nothing in ${esc(stl(stage))} right now.`}</p></div>` + archivedHtml + wholesaleHtml;
      return;
    }
    listEl.innerHTML = `<div class="rboard">${rows.map((v) => {
      const n = pending.get(v.id) || 0;
      const pend = showItems ? (n ? `<span class="pend">${n} pending</span>` : '<span class="pend none">No pending items</span>') : '';
      const vt = totals.get(v.id);
      const run = showItems && vt && vt.lineCount ? `<span class="pend">${esc(formatMoney(vt.running))} ${vt.pendingCount ? 'approved + pending' : 'approved'}</span>` : '';
      return `<a class="rcard" href="${vlink(v)}">
        ${photoFor(v, invMap)}
        <div>
          <div class="title">${esc(vehicleTitle(v))}</div>
          <div class="meta"><span class="badge used">Used</span>${storeBadge(v)} Stock ${esc(v.stock)}${searching ? ` · ${esc(stl(v.stage, v))}` : ''}</div>
          <div class="nums"><span class="age">${esc(timeInStage(v, now, startAt))} in stage</span>${pend}${run}</div>
        </div>
      </a>`;
    }).join('')}</div>` + archivedHtml + wholesaleHtml;
  }

  stagesEl.addEventListener('click', (e) => {
    const tab = e.target.closest('[data-stage]');
    if (!tab) return;
    stage = tab.dataset.stage;
    sessionStorage.setItem(STAGE_KEY, stage);
    draw();
  });
  document.getElementById('rc-search').addEventListener('input', (e) => {
    text = e.target.value;
    draw();
  });
  draw();

  const form = document.getElementById('rc-add');
  if (form) {
    form.addEventListener('submit', async (e) => {
      e.preventDefault();
      const msg = document.getElementById('rc-add-msg');
      const f = Object.fromEntries(new FormData(form).entries());
      f.stock = String(f.stock || '').trim();
      const inv = selectedStore()?.code === 'cdjr-va' ? getInventory().find((v) => String(v.stock) === f.stock) : null;
      if (inv && inv.condition !== 'Used') {
        msg.className = 'form-msg err';
        msg.textContent = 'Only used and trade vehicles go through recon.';
        return;
      }
      msg.className = 'form-msg';
      msg.textContent = 'Adding…';
      const { error: addErr } = await addReconVehicle(f, storeId);
      if (addErr) {
        msg.className = 'form-msg err';
        msg.textContent = /duplicate|unique/i.test(addErr.message || '') ? 'That stock number is already on the board.' : (addErr.message || 'Could not add the vehicle.');
        return;
      }
      sessionStorage.setItem(STAGE_KEY, STAGES[0]);
      renderBoard(app, getInventory);
    });
  }
}

function itemFields(it = {}) {
  const num = (x) => (x === undefined || x === null ? '' : String(Number(x)));
  const kind = it.kind === 'required' ? 'required' : 'recommended';
  return `
    <label>Description<input name="description" required maxlength="200" value="${esc(it.description || '')}" autocomplete="off"></label>
    <label>Type
      <select name="kind">
        <option value="required"${kind === 'required' ? ' selected' : ''}>Required for state inspection</option>
        <option value="recommended"${kind === 'recommended' ? ' selected' : ''}>Recommended</option>
      </select>
    </label>
    <div class="rc-two">
      <label>Parts cost<input name="parts" inputmode="decimal" placeholder="0" value="${esc(num(it.parts_cost ?? it.parts))}" autocomplete="off"></label>
      <label>Labor<input name="labor" inputmode="decimal" placeholder="0" value="${esc(num(it.labor_cost ?? it.labor))}" autocomplete="off"></label>
    </div>`;
}

function formValues(form) {
  const f = Object.fromEntries(new FormData(form).entries());
  return validateItemInput({ description: f.description, kind: f.kind, parts: f.parts, labor: f.labor });
}


function archiveCard(v, invMap) {
  const reason = archiveReason(v);
  const left = archiveLeftAt(v);
  const quotes = Number(v.quote_count) || 0;
  const work = v.approved_total == null
    ? (Number(v.approved_count) ? `${v.approved_count} approved ${Number(v.approved_count) === 1 ? 'item' : 'items'}` : 'No approved work')
    : `${formatMoney(v.approved_total)} approved work`;
  return `<a class="rcard" href="${vlink(v)}">
    ${photoFor(v, invMap)}
    <div>
      <div class="title">${esc(vehicleTitle(v))}</div>
      <div class="meta"><span class="badge declined">Archived</span>${storeBadge(v)}${reason ? ` <span class="badge ${reason === 'Wholesale' ? 'declined' : 'used'}">${esc(reason)}</span>` : ''} Stock ${esc(v.stock)}${v.vin ? ` · VIN ${esc(v.vin)}` : ''}</div>
      <div class="nums"><span class="age">${left ? esc(formatEastern(left)) : ''}</span><span class="pend">${esc(work)}</span><span class="pend">${quotes} ${quotes === 1 ? 'quote' : 'quotes'}</span></div>
    </div>
  </a>`;
}

async function renderArchive(app, getInventory) {
  const invMap = inventoryByStock(getInventory());
  app.innerHTML = `
    <a class="back" href="#/recon">← Recon board</a>
    <div class="staff-head">
      <h1>Archive</h1>
    </div>
    <p class="hint">Vehicles that left the recon process: units that left the inventory, Wholesale exits, and Frontline Ready units that later sold. Saved quotes and shop work stay with the vehicle.</p>
    <input class="search" id="ar-search" type="search" placeholder="Search stock, VIN, year, make, or model" aria-label="Search archived vehicles" autocomplete="off">
    <div id="ar-list"><p class="hint">Loading…</p></div>`;

  const { data, error } = await listArchivedVehicles();
  const storeId = selectedStoreId();
  const listEl = document.getElementById('ar-list');
  if (error) {
    listEl.innerHTML = `<div class="card"><p class="form-msg err">${esc(error.message || 'Could not load the archive.')}</p></div>`;
    return;
  }
  const vehicles = (data || []).filter((v) => inStore(v, storeId));
  let text = '';
  const draw = () => {
    const rows = archiveVehicles(vehicles, { text });
    if (!rows.length) {
      listEl.innerHTML = `<div class="card"><p class="hint">${text.trim() ? 'No archived vehicles match that search.' : 'No archived vehicles yet.'}</p></div>`;
      return;
    }
    listEl.innerHTML = `<p class="hint">${rows.length} ${rows.length === 1 ? 'vehicle' : 'vehicles'}</p><div class="rboard">${rows.map((v) => archiveCard(v, invMap)).join('')}</div>`;
  };
  draw();
  document.getElementById('ar-search').addEventListener('input', (e) => {
    text = e.target.value;
    draw();
  });
}

async function renderVehicle(app, stock, getInventory, forStore = null) {
  const invMap = inventoryByStock(getInventory());
  const showItems = canSeeItems();
  const state = { v: null, events: [], items: [], approvals: [], sales: [], quotes: [], notes: [], startAt: '', editingId: null, msg: '', err: '' };
  app.innerHTML = '<a class="back" href="#/recon">← Recon board</a><div class="card"><p class="hint">Loading…</p></div>';

  async function load() {
    const { data: v, error } = await getReconVehicle(stock, forStore?.id ?? null, selectedStoreId());
    if (error || !v) {
      app.innerHTML = `<a class="back" href="#/recon">← Recon board</a><div class="card"><p class="${error ? 'form-msg err' : 'hint'}">${esc(error?.message || `Stock ${stock} is not on the recon board.`)}</p></div>`;
      return;
    }
    state.v = v;
    // Opening a vehicle from another store switches the board to that store.
    if (storeOf(v) && ctx.selected !== 'all' && ctx.selected !== storeOf(v).code) setStore(storeOf(v).code);
    const [evRes, itemRes, apprRes, salesRes, quoteRes, noteRes, startAt] = await Promise.all([
      listVehicleEvents(v.id),
      showItems ? listVehicleItems(v.id) : Promise.resolve({ data: [] }),
      showItems ? listVehicleApprovals(v.id) : Promise.resolve({ data: [] }),
      showItems ? Promise.resolve({ data: [] }) : listSalesWork(v.id),
      listVehicleQuotes(v.id),
      listItemNotes(v.id),
      metricsStart(),
    ]);
    state.events = evRes.data || [];
    state.items = itemRes.data || [];
    state.approvals = apprRes.data || [];
    state.sales = salesRes.data || [];
    if (quoteRes.error) console.error(quoteRes.error);
    state.quotes = quoteRes.data || [];
    state.notes = noteRes.data || [];
    state.startAt = startAt || '';
    draw();
  }

  function stampLines(it) {
    const rows = [];
    const decision = [...state.approvals].reverse().find((a) => a.item_id === it.id);
    if (decision) {
      rows.push(`${decision.decision === 'approved' ? 'Approved' : 'Declined'} by ${esc(decision.decided_by_name)} · ${esc(formatStamp(decision.decided_at))}`);
      if (decision.notes) rows.push(`“${esc(decision.notes)}”`);
    }
    if (it.status === 'completed' && it.completed_at) {
      rows.push(`Completed by ${esc(it.completed_by_name || 'Shop')} · ${esc(formatStamp(it.completed_at))}`);
    }
    return rows.map((r) => `<div class="item-who">${r}</div>`).join('');
  }

  function itemRow(it, stage) {
    if (state.editingId === it.id) {
      return `<div class="item"><form data-form="edit" data-id="${esc(it.id)}" class="rc-form">${itemFields(it)}
        <div class="qactions"><button class="btn small primary" type="submit">Save line</button><button class="btn small" type="button" data-act="cancel-edit">Cancel</button></div></form></div>`;
    }
    const editable = canShop() && stage === 'CDJR Shop' && it.status === 'pending';
    const completable = canShop() && stage === 'CDJR Shop Approved' && it.status === 'approved';
    return `<div class="item">
      <div class="item-top"><div class="item-name">${esc(it.description)}</div><div class="item-cost">${esc(formatMoney(itemTotal(it)))}</div></div>
      <div class="item-flags"><span class="badge ${it.kind === 'required' ? 'required' : 'recommended'}">${esc(kindLabel(it.kind))}</span><span class="badge ${esc(it.status)}">${esc(statusLabel(it.status))}</span>${addedLaterBadge(it)}</div>
      ${stampLines(it)}
      ${noteThread(state.notes, it.id, canAddNotes())}
      ${editable ? `<div class="qactions line-actions">
        <button class="btn small" type="button" data-act="edit" data-id="${esc(it.id)}">Edit</button>
        <button class="btn small" type="button" data-act="save-item" data-id="${esc(it.id)}">Save as item</button>
        <button class="btn small danger" type="button" data-act="remove" data-id="${esc(it.id)}">Remove</button></div>` : ''}
      ${completable ? `<div class="line-actions"><button class="btn small primary" type="button" data-act="complete" data-id="${esc(it.id)}">Mark completed</button></div>` : ''}
    </div>`;
  }

  function draw() {
    const v = state.v;
    const now = Date.now();
    const cur = stageIndex(v.stage);
    const counts = itemCounts(state.items);
    const approvedOpen = counts.approved;
    const archived = isArchived(v);
    const isWholesale = v.exit_outcome === 'wholesale';
    const act = moveAction({ stage: v.stage, canShop: canShop() && !archived, pendingCount: counts.pending, approvedOpen });
    act.label = sl(act.label, v);
    act.hint = sl(act.hint, v);
    const inShop = !archived && !isWholesale && v.stage === 'CDJR Shop';
    const canAddLine = !archived && !isWholesale && canShop();
    const unsentLater = !archived && !isWholesale && v.stage !== 'CDJR Shop'
      && state.items.some((it) => it.status === 'pending' && !it.approval_sent_at);
    const latePendingSent = !archived && !isWholesale && v.stage !== 'Pending Approval'
      && state.items.some((it) => it.status === 'pending' && it.approval_sent_at);

    const entered = new Map();
    for (const e of [...state.events].reverse()) if (e.to_stage && !entered.has(e.to_stage)) entered.set(e.to_stage, e.created_at);
    const progress = STAGES.map((s, i) => {
      const cls = i < cur ? 'done' : i === cur ? 'current' : '';
      const when = entered.get(s);
      return `<div class="step ${cls}"><span class="dot"></span><span class="sl">${esc(stl(s, v))}</span><span class="st">${i === cur ? esc(timeInStage(v, now, state.startAt)) + ' so far' : when && i < cur ? esc(formatEastern(when).replace(/, \d{4}/, '')) : ''}</span></div>`;
    }).join('');

    const message = state.err ? `<p class="form-msg err" role="status">${esc(state.err)}</p>` : state.msg ? `<p class="form-msg ok" role="status">${esc(state.msg)}</p>` : '';
    const requestBtn = inShop && canShop() ? `
      <button class="btn primary" type="button" id="rc-request" data-act="move" data-to="${esc(act.to)}" ${act.enabled ? '' : 'disabled'}>Request approval</button>
      ${act.hint ? `<p class="hint">${esc(act.hint)}</p>` : ''}` : '';

    const itemsCard = !showItems ? `
      <div class="card">
        <h2>Approved work</h2>
        ${state.sales.length ? state.sales.map((it) => `
          <div class="item"><div class="item-top"><div class="item-name">${esc(it.description)}</div></div>
          <div class="item-flags"><span class="badge ${it.kind === 'required' ? 'required' : 'recommended'}">${esc(kindLabel(it.kind))}</span><span class="badge ${esc(it.status)}">${esc(statusLabel(it.status))}</span></div>
          ${noteThread(state.notes, it.id, false)}</div>`).join('')
          : '<p class="hint">No approved work yet.</p>'}
      </div>` : `
      <div class="card">
        <h2>Work items</h2>
        ${inShop ? message : ''}
        ${canAddLine ? `
          <a class="btn rc-wide" href="${vlink(v, '/saved')}">Add from saved items</a>
          <details class="rc-add-line">
            <summary>Add a line</summary>
            <form data-form="add" class="rc-form">${itemFields()}
              <label class="role-box"><input type="checkbox" name="save"> Also save as a reusable item</label>
              <button class="btn small primary" type="submit">Add line</button>
            </form>
          </details>` : ''}
        ${state.items.length ? state.items.map((it) => itemRow(it, v.stage)).join('') : '<p class="hint">No work items yet.</p>'}
        ${totalsBlock(state.items)}
        ${unsentLater && canShop() ? `
          <div class="bulk-actions">
            <button class="btn primary" type="button" data-act="send-approval">Send approval request</button>
            <p class="hint">Sends one request to the approvers for every new line that has not been sent yet. The vehicle stays in ${esc(stl(v.stage, v))}.</p>
          </div>` : ''}
        ${(!archived && !isWholesale && v.stage === 'Pending Approval' || latePendingSent) && canApprove() && state.items.some((it) => it.status === 'pending') ? `
          <div class="bulk-actions">
            <button class="btn primary" type="button" data-act="approve-all">Approve all</button>
            <button class="btn danger" type="button" data-act="decline-all">Decline all</button>
            <input class="line-note" id="rc-decline-all-note" maxlength="300" placeholder="Note for decline all (optional)" aria-label="Note for decline all" autocomplete="off">
          </div>` : ''}
        ${!archived && !isWholesale && v.stage === 'CDJR Shop Approved' && canShop() && state.items.some((it) => it.status === 'approved') ? `
          <div class="bulk-actions">
            <button class="btn primary" type="button" data-act="complete-all">Mark all completed</button>
          </div>` : ''}
        ${requestBtn}
      </div>`;

    const showNext = !archived && !inShop && !isWholesale;
    const nextCard = showNext ? `
      <div class="card">
        <h2>Next step</h2>
        ${act.label && (canShop() || act.enabled) ? `<button class="btn primary" type="button" data-act="move" data-to="${esc(act.to)}" ${act.enabled ? '' : 'disabled'}>${esc(act.label)}</button>` : ''}
        ${act.hint ? `<p class="hint">${esc(act.hint)}</p>` : ''}
        ${v.stage === 'Pending Approval' && canApprove() ? '<p><a class="btn small primary" href="#/recon/approvals">Open the approval queue</a></p>' : ''}
        ${message}
      </div>` : '';

    const quotesCard = `<div class="card">
        <h2>Saved quotes</h2>
        ${state.quotes.length ? state.quotes.map((q) => {
          const who = q.customer_name ? customerFirstName(q.customer_name) || q.customer_name : 'Saved quote';
          const pay = q.payment != null ? ` · ${formatMoney(q.payment)}/mo` : '';
          const staff = q.staff_name ? ` · ${q.staff_name}` : '';
          const open = q.slug ? `<a class="btn small" href="${esc(sharedQuoteUrl(q.slug))}">Open quote</a>` : '';
          return `<article class="qrow">
            <div><strong>${esc(who)}</strong>
              <div class="meta">${esc(q.vehicle_title || vehicleTitle(v))}${q.stock ? ` · Stock ${esc(q.stock)}` : ''}${pay}${staff} · ${esc(formatStamp(q.created_at))}</div>
            </div>
            <div class="qactions">${open}</div>
          </article>`;
        }).join('') : '<p class="hint">No saved quotes are linked to this stock or VIN. Quotes without a stock or VIN stay on My quotes only.</p>'}
      </div>`;

    const timeline = buildTimeline(state.events, state.approvals, state.items);
    const statusHint = archived
      ? `<span class="badge declined">Archived</span> ${esc(archiveReason(v) || 'Left the recon process')}${archiveLeftAt(v) ? ` · ${esc(formatEastern(archiveLeftAt(v)))}` : ''} · last stage ${esc(stl(v.stage, v))}`
      : (isWholesale
        ? `<span class="badge declined">Wholesale</span> Left the recon process${v.exited_at ? ` · ${esc(formatEastern(v.exited_at))}` : ''}`
        : `${esc(stl(v.stage, v))} for ${esc(timeInStage(v, now, state.startAt))}${counts.pending ? ` · ${counts.pending} ${counts.pending === 1 ? 'item' : 'items'} pending approval` : ''}`);
    app.innerHTML = `
      <div id="rc-vehicle">
        <a class="back" href="${archived ? '#/recon/archive' : '#/recon'}">${archived ? '← Archive' : '← Recon board'}</a>
        <div class="card">
          <div class="rcard-head">${photoFor(v, invMap)}
            <div>
              <h1 class="rc-title">${esc(vehicleTitle(v))}</h1>
              <div class="meta"><span class="badge used">Used</span> Stock ${esc(v.stock)}${v.vin ? ` · VIN ${esc(v.vin)}` : ''}</div>
              <p class="hint">${statusHint}</p>
              <p><a class="btn small" href="${vlink(v, '/sheet')}">Print work sheet</a></p>
            </div>
          </div>
          <div class="progress" aria-label="Recon progress">${progress}</div>
        </div>
        ${nextCard}
        ${itemsCard}
        ${quotesCard}
        ${archived && !isWholesale && isAdmin() ? `
        <div class="card">
          <h2>Restore</h2>
          <p class="hint">Bring this vehicle back onto the recon board in ${esc(stl(v.stage, v))}. History, work, and quotes stay with it. If it is already back in the inventory, the daily sync will do this automatically.</p>
          <button class="btn primary" type="button" data-act="restore">Restore to recon</button>
          ${message}
        </div>` : ''}
        ${isWholesale && !v.archived_at && canApprove() ? `
        <div class="card">
          <h2>Put back in the process</h2>
          <p class="hint">This vehicle is Wholesale. It stays Wholesale, even if it is still in the vAuto inventory, until an Approver or Admin puts it back. It returns to ${esc(stl(v.stage, v))}, its last stage. History, work, and quotes stay with it.</p>
          <form data-form="return-wholesale" class="rc-form">
            <label>Reason (required)<input name="reason" maxlength="300" autocomplete="off"></label>
            <button class="btn primary" type="submit">Put back in the process</button>
          </form>
          ${message}
        </div>` : ''}
        ${isAdmin() && !v.archived_at ? `
        <div class="card">
          <h2>Move to…</h2>
          <p class="hint">As an admin you can move this vehicle to any stage, or to Wholesale. The move is recorded in the history as an Admin move.</p>
          <form data-form="override" class="rc-form">
            <label>Stage
              <select name="to" required>
                ${overrideTargets({ stage: v.stage, isWholesale }).map((opt) =>
                  `<option value="${esc(opt.value)}"${opt.disabled ? ' disabled' : ''}>${esc(sl(opt.label, v))}</option>`).join('')}
              </select>
            </label>
            <label>Reason (optional)<input name="reason" maxlength="300" autocomplete="off"></label>
            <button class="btn" type="submit">Move vehicle</button>
          </form>
        </div>` : ''}
        ${canApprove() && !archived && !isWholesale && !v.archived_at ? `
        <div class="card">
          <h2>Move to Wholesale</h2>
          <p class="hint">Approvers can move this vehicle to Wholesale from any stage. A short reason is required. Line items stay as they are.</p>
          <form data-form="wholesale-any" class="rc-form">
            <label>Reason<input name="reason" maxlength="300" required autocomplete="off"></label>
            <button class="btn danger" type="submit">Move to Wholesale</button>
          </form>
        </div>` : ''}
        <div class="card">
          <h2>Timeline</h2>
          ${timeline.length ? `<ul class="timeline">${timeline.map((e) => `
            <li><div class="when">${esc(formatEastern(e.at))}</div><div class="what">${esc(sl(e.text, v))}</div>${e.note ? `<div class="when">“${esc(e.note)}”</div>` : ''}</li>`).join('')}</ul>` : '<p class="hint">No history yet.</p>'}
        </div>
      </div>`;

    const root = document.getElementById('rc-vehicle');
    root.addEventListener('click', onClick);
    root.addEventListener('submit', onSubmit);
  }

  function fail(error, fallback) {
    state.msg = '';
    state.err = error?.message || fallback;
    draw();
  }

  async function onClick(e) {
    const btn = e.target.closest('[data-act]');
    if (!btn || btn.disabled) return;
    const act = btn.dataset.act;
    const id = btn.dataset.id;
    state.msg = '';
    state.err = '';
    if (act === 'edit') { state.editingId = id; draw(); return; }
    if (act === 'cancel-edit') { state.editingId = null; draw(); return; }
    btn.disabled = true;
    if (act === 'approve-all' || act === 'decline-all') {
      const declining = act === 'decline-all';
      const note = declining ? (document.getElementById('rc-decline-all-note')?.value.trim() || null) : null;
      const n = state.items.filter((it) => it.status === 'pending').length;
      if (!confirm(`${declining ? 'Decline' : 'Approve'} all ${n} undecided ${n === 1 ? 'line' : 'lines'}?`)) { btn.disabled = false; return; }
      const { error } = await decideAllItems(state.v.id, declining ? 'declined' : 'approved', note);
      if (error) return fail(error, 'Could not decide the lines.');
      state.msg = declining ? 'All undecided lines declined.' : 'All undecided lines approved.';
      return load();
    }
    if (act === 'complete-all') {
      const n = state.items.filter((it) => it.status === 'approved').length;
      if (!confirm(`Mark all ${n} approved ${n === 1 ? 'line' : 'lines'} completed?`)) { btn.disabled = false; return; }
      const { error } = await completeAllItems(state.v.id);
      if (error) return fail(error, 'Could not complete the lines.');
      state.msg = 'All approved lines marked completed.';
      return load();
    }
    if (act === 'send-approval') {
      const n = state.items.filter((it) => it.status === 'pending' && !it.approval_sent_at).length;
      if (!confirm(`Send one approval request to the approvers for ${n} new ${n === 1 ? 'line' : 'lines'}? The vehicle stays in its current stage.`)) { btn.disabled = false; return; }
      const { error } = await sendApprovalRequest(state.v.id);
      if (error) return fail(error, 'Could not send the approval request.');
      state.msg = 'Approval request sent.';
      return load();
    }
    if (act === 'restore') {
      if (!confirm('Restore this vehicle to the recon board? History, work, and quotes stay with it.')) { btn.disabled = false; return; }
      const { error } = await restoreReconVehicle(state.v.id);
      if (error) return fail(error, 'Could not restore this vehicle.');
      state.msg = 'Restored to the recon board.';
      return load();
    }
    if (act === 'move') {
      const { error } = await moveReconStage(state.v.id, btn.dataset.to, null);
      if (error) return fail(error, 'Could not move this vehicle.');
      sessionStorage.setItem(STAGE_KEY, btn.dataset.to);
      state.msg = btn.dataset.to === 'Pending Approval' ? 'Sent for approval. Approvers have been emailed.' : '';
      return load();
    }
    if (act === 'remove') {
      if (!confirm('Remove this line?')) { btn.disabled = false; return; }
      const { error } = await removeWorkItem(id);
      if (error) return fail(error, 'Could not remove the line.');
      return load();
    }
    if (act === 'complete') {
      const { error } = await completeWorkItem(id);
      if (error) return fail(error, 'Could not mark the line completed.');
      return load();
    }
    if (act === 'save-item') {
      const it = state.items.find((x) => x.id === id);
      const { error } = await createSavedItem({ description: it.description, kind: it.kind, parts: Number(it.parts_cost), labor: Number(it.labor_cost) });
      if (error) return fail(error, 'Could not save this as a reusable item.');
      state.msg = 'Saved as a reusable item.';
      draw();
    }
  }

  async function onSubmit(e) {
    const noteForm = e.target.closest('form[data-note-item]');
    if (noteForm) {
      e.preventDefault();
      const body = (noteForm.body.value || '').trim();
      if (!body) { state.err = 'Write a note first.'; state.msg = ''; draw(); return; }
      const { error } = await addItemNote(noteForm.dataset.noteItem, body, noteForm.cost?.checked === true);
      if (error) return fail(error, 'Could not add the note.');
      state.msg = 'Note added.';
      state.err = '';
      return load();
    }
    const wsForm = e.target.closest('form[data-form="wholesale-any"]');
    if (wsForm) {
      e.preventDefault();
      const reason = (wsForm.reason.value || '').trim();
      if (!reason) { state.err = 'Add a short reason to move this vehicle to Wholesale.'; state.msg = ''; draw(); return; }
      if (!confirm('Move this vehicle to Wholesale? It leaves the recon board and goes to the Archive.')) return;
      const { error } = await markReconWholesale(state.v.id, reason);
      if (error) return fail(error, 'Could not move this vehicle to Wholesale.');
      state.msg = 'Moved to Wholesale.';
      state.err = '';
      return load();
    }
    const rwForm = e.target.closest('form[data-form="return-wholesale"]');
    if (rwForm) {
      e.preventDefault();
      const reason = (rwForm.reason.value || '').trim();
      if (!reason) { state.err = 'Add a short reason to put this vehicle back in the process.'; state.msg = ''; draw(); return; }
      if (!confirm('Put this vehicle back in the recon process?')) return;
      const { error } = await returnFromWholesale(state.v.id, reason);
      if (error) return fail(error, 'Could not put this vehicle back in the process.');
      state.msg = 'Back in the recon process.';
      state.err = '';
      return load();
    }
    const form = e.target.closest('form[data-form]');
    if (!form) return;
    e.preventDefault();
    state.msg = '';
    state.err = '';
    if (form.dataset.form === 'override') {
      const to = form.to.value;
      const reason = (form.reason.value || '').trim();
      if (!to) return;
      if (!confirm(`Move this vehicle to ${to}? This is an admin override and will be recorded in the history.`)) return;
      const { error } = await adminMoveVehicle(state.v.id, to, reason);
      if (error) return fail(error, 'Could not move this vehicle.');
      if (to !== 'Wholesale') sessionStorage.setItem(STAGE_KEY, to);
      state.msg = to === 'Wholesale' ? 'Marked Wholesale.' : `Moved to ${to}.`;
      return load();
    }
    const parsed = formValues(form);
    if (!parsed.ok) { state.err = parsed.error; draw(); return; }
    if (form.dataset.form === 'add') {
      const save = form.querySelector('[name="save"]')?.checked;
      const { error } = await addWorkItem(state.v.id, parsed.value);
      if (error) return fail(error, 'Could not add the line.');
      if (save) {
        const res = await createSavedItem(parsed.value);
        state.msg = res.error ? 'Line added, but it could not be saved as a reusable item.' : 'Line added and saved as a reusable item.';
      } else {
        state.msg = 'Line added.';
      }
      return load();
    }
    if (form.dataset.form === 'edit') {
      const { error } = await updateWorkItem(form.dataset.id, parsed.value);
      if (error) return fail(error, 'Could not save the line.');
      state.editingId = null;
      state.msg = 'Line updated.';
      return load();
    }
  }

  await load();
}

async function renderSavedItems(app, stock, getInventory, forStore = null) {
  if (!canSeeItems()) {
    app.innerHTML = '<a class="back" href="#/recon">← Recon board</a><div class="card"><h1>Saved items</h1><p>Saved items are for Shop and Approver users.</p></div>';
    return;
  }
  const invMap = inventoryByStock(getInventory());
  app.innerHTML = '<a class="back" href="#/recon">← Recon board</a><div class="card"><p class="hint">Loading…</p></div>';
  let vehicle = null;
  if (stock) {
    const res = await getReconVehicle(stock, forStore?.id ?? null, selectedStoreId());
    vehicle = res.data || null;
  }
  const { data, error } = await listSavedItems();
  if (error) {
    app.innerHTML = `<a class="back" href="#/recon">← Recon board</a><div class="card"><p class="form-msg err">${esc(error.message || 'Could not load saved items.')}</p></div>`;
    return;
  }
  const state = { list: data || [], text: '', editingId: null, msg: '', err: '' };
  const canAdd = Boolean(vehicle) && !isArchived(vehicle) && vehicle.exit_outcome !== 'wholesale' && canShop();
  const backHref = vehicle ? vlink(vehicle) : '#/recon';

  function listHtml() {
    const rows = filterSavedItems(state.list, state.text);
    if (!rows.length) return `<p class="hint">${state.text ? 'No saved items match that search.' : 'No saved items yet.'}</p>`;
    return rows.map((s) => {
      if (state.editingId === s.id) {
        return `<div class="item"><form data-form="edit" data-id="${esc(s.id)}" class="rc-form">${itemFields(s)}
          <div class="qactions"><button class="btn small primary" type="submit">Save changes</button><button class="btn small" type="button" data-act="cancel-edit">Cancel</button></div></form></div>`;
      }
      return `<div class="item">
        <div class="item-name">${esc(s.description)}</div>
        <div class="item-flags"><span class="badge ${s.kind === 'required' ? 'required' : 'recommended'}">${esc(kindLabel(s.kind))}</span></div>
        <div class="item-who">Parts ${esc(formatMoney(s.parts_cost))} · Labor ${esc(formatMoney(s.labor_cost))} · Total ${esc(formatMoney(itemTotal(s)))}</div>
        <div class="qactions line-actions">
          ${canAdd ? `<button class="btn small primary" type="button" data-act="add" data-id="${esc(s.id)}">Add to ticket</button>` : ''}
          ${canShop() ? `<button class="btn small" type="button" data-act="edit" data-id="${esc(s.id)}">Edit</button>` : ''}
          ${isAdmin() ? `<button class="btn small danger" type="button" data-act="delete" data-id="${esc(s.id)}">Delete</button>` : ''}
        </div>
      </div>`;
    }).join('');
  }

  function draw() {
    const message = state.err ? `<p class="form-msg err" role="status">${esc(state.err)}</p>` : state.msg ? `<p class="form-msg ok" role="status">${esc(state.msg)}</p>` : '';
    app.innerHTML = `
      <div id="rc-saved">
        <a class="back" href="${backHref}">← ${esc(vehicle ? vehicleTitle(vehicle) : 'Recon board')}</a>
        <h1>${vehicle ? 'Add from saved items' : 'Saved items'}</h1>
        <div class="staff-user"><span>${esc(currentProfile()?.full_name || '')}</span>${roleLine() ? ` · <span>${esc(roleLine())}</span>` : ''}</div>
        <p class="hint">${vehicle
          ? (canAdd ? 'Choose a template to copy onto this ticket. You can edit it after adding.' : 'This vehicle has left the recon process, so lines cannot be added to it.')
          : 'Reusable lines that Shop can copy onto any ticket.'}</p>
        <input class="search" id="sv-search" type="search" placeholder="Search saved items" aria-label="Search saved items" autocomplete="off" value="${esc(state.text)}">
        ${message}
        <div class="card" id="sv-list">${listHtml()}</div>
        ${canShop() ? `<details class="card">
          <summary><strong>New saved item</strong></summary>
          <form data-form="new" class="rc-form">${itemFields()}<button class="btn small primary" type="submit">Save item</button></form>
        </details>` : ''}
        <p class="hint">Shop and Admin can create or edit these templates. Only Admin can delete them.</p>
      </div>`;
    const root = document.getElementById('rc-saved');
    root.addEventListener('click', onClick);
    root.addEventListener('submit', onSubmit);
    document.getElementById('sv-search').addEventListener('input', (e) => {
      state.text = e.target.value;
      document.getElementById('sv-list').innerHTML = listHtml();
    });
  }

  async function reload() {
    const res = await listSavedItems();
    if (!res.error) state.list = res.data || [];
    draw();
  }

  async function onClick(e) {
    const btn = e.target.closest('[data-act]');
    if (!btn || btn.disabled) return;
    const id = btn.dataset.id;
    const s = state.list.find((x) => x.id === id);
    state.msg = '';
    state.err = '';
    if (btn.dataset.act === 'edit') { state.editingId = id; draw(); return; }
    if (btn.dataset.act === 'cancel-edit') { state.editingId = null; draw(); return; }
    btn.disabled = true;
    if (btn.dataset.act === 'add') {
      const { error: addErr } = await addWorkItem(vehicle.id, { description: s.description, kind: s.kind, parts: Number(s.parts_cost), labor: Number(s.labor_cost) });
      if (addErr) { state.err = addErr.message || 'Could not add the line.'; draw(); return; }
      state.msg = `Added “${s.description}” to the ticket. You can edit it on the vehicle page.`;
      draw();
      return;
    }
    if (btn.dataset.act === 'delete') {
      if (!confirm(`Delete “${s.description}” from saved items?`)) { btn.disabled = false; return; }
      const { data: gone, error: delErr } = await deleteSavedItem(id);
      if (delErr || !gone?.length) { state.err = delErr?.message || 'Only an Admin can delete saved items.'; draw(); return; }
      state.msg = 'Deleted.';
      reload();
    }
  }

  async function onSubmit(e) {
    const form = e.target.closest('form[data-form]');
    if (!form) return;
    e.preventDefault();
    state.msg = '';
    state.err = '';
    const parsed = formValues(form);
    if (!parsed.ok) { state.err = parsed.error; draw(); return; }
    if (form.dataset.form === 'new') {
      const { error: createErr } = await createSavedItem(parsed.value);
      if (createErr) { state.err = createErr.message || 'Could not save the item.'; draw(); return; }
      state.msg = 'Saved.';
      reload();
      return;
    }
    const { data: updated, error: updErr } = await updateSavedItem(form.dataset.id, parsed.value);
    if (updErr || !updated?.length) { state.err = updErr?.message || 'You do not have permission to edit saved items.'; draw(); return; }
    state.editingId = null;
    state.msg = 'Saved.';
    reload();
  }

  void invMap;
  draw();
}

async function renderApprovals(app, getInventory) {
  if (!canApprove()) {
    app.innerHTML = '<a class="back" href="#/recon">← Recon board</a><div class="card"><h1>Approval queue</h1><p>Only Approvers and Admins can approve work.</p></div>';
    return;
  }
  const invMap = inventoryByStock(getInventory());
  app.innerHTML = '<a class="back" href="#/recon">← Recon board</a><div class="card"><p class="hint">Loading…</p></div>';
  const me = currentProfile()?.id;
  const msgs = new Map();
  let queueNotes = [];
  let queueTotals = new Map();
  let queueStart = '';
  let lastQueue = [];

  async function load() {
    const res = await listApprovalQueue(selectedStoreId());
    if (res.error) {
      app.innerHTML = `<a class="back" href="#/recon">← Recon board</a><div class="card"><p class="form-msg err">${esc(res.error.message || 'Could not load the queue.')}</p></div>`;
      return;
    }
    const ids = (res.vehicles || []).map((v) => v.id);
    const [noteLists, startAt] = await Promise.all([
      Promise.all(ids.map((id) => listItemNotes(id))),
      metricsStart(),
    ]);
    queueNotes = noteLists.flatMap((r) => r.data || []);
    queueStart = startAt || '';
    queueTotals = workTotalsByVehicle(res.allItems);
    draw(buildQueue(res.vehicles, res.requests, res.items, res.approvals));
  }

  function lineHtml(it) {
    const d = it.decision;
    const who = d ? (d.decided_by === me ? 'You' : d.decided_by_name) : '';
    return `<div class="item">
      <div class="item-top">
        <div class="item-name">${esc(it.description)}</div>
        <div class="item-costs"><span>Parts ${esc(formatMoney(it.parts_cost))}</span><span>Labor ${esc(formatMoney(it.labor_cost))}</span><strong>Total ${esc(formatMoney(itemTotal(it)))}</strong></div>
      </div>
      <div class="item-flags"><span class="badge ${it.kind === 'required' ? 'required' : 'recommended'}">${esc(kindLabel(it.kind))}</span><span class="badge ${esc(it.status)}">${esc(statusLabel(it.status))}</span>${addedLaterBadge(it)}</div>
      ${d ? `<div class="item-who">${esc(who)} ${d.decision === 'approved' ? 'approved' : 'declined'} this item · ${esc(formatStamp(d.decided_at))}${d.notes ? ` · “${esc(d.notes)}”` : ''}</div>` : ''}
      ${noteThread(queueNotes, it.id, true)}
      ${it.status === 'pending' ? `
        <input class="line-note" data-note-for="${esc(it.id)}" maxlength="300" placeholder="Note (optional)" aria-label="Note for ${esc(it.description)}" autocomplete="off">
        <div class="line-actions rc-decide">
          <button class="btn primary" type="button" data-act="approved" data-id="${esc(it.id)}">Approve</button>
          <button class="btn danger" type="button" data-act="declined" data-id="${esc(it.id)}">Decline</button>
        </div>` : ''}
    </div>`;
  }

  function draw(queue) {
    lastQueue = queue;
    const now = Date.now();
    app.innerHTML = `
      <div id="rc-queue">
        <a class="back" href="#/recon">← Recon board</a>
        <div class="staff-head"><h1>Approval queue</h1><div class="staff-user"><span>${esc(currentProfile()?.full_name || '')}</span>${roleLine() ? ` · <span>${esc(roleLine())}</span>` : ''}</div></div>
        <p class="hint">${queue.length ? esc(queueSummary(queue)) : 'Nothing is waiting for approval.'}</p>
        ${queue.map((q) => {
          const ws = wholesaleState(q.items);
          const m = msgs.get(q.vehicle.id);
          return `<div class="card" data-vehicle="${esc(q.vehicle.id)}">
            <div class="req-head">
              <div class="veh">${esc(vehicleTitle(q.vehicle))}${storeBadge(q.vehicle)}</div>
              <div class="meta">Stock ${esc(q.vehicle.stock)} · Requested by ${esc(q.request.requested_by_name || 'Shop')}, ${esc(formatStamp(q.request.requested_at))} · ${esc(timeInStage(q.vehicle, now, queueStart))} in stage${q.vehicle.stage !== 'Pending Approval' ? ` · <span class="badge later">Added later · vehicle stays in ${esc(stl(q.vehicle.stage, q.vehicle))}</span>` : ''}</div>
              <a class="btn small" href="${vlink(q.vehicle)}">Open vehicle</a>
            </div>
            ${q.items.map(lineHtml).join('')}
            ${totalsFromTotals(queueTotals.get(q.vehicle.id), true)}
            ${m ? `<p class="form-msg err" role="status">${esc(m)}</p>` : ''}
            ${q.items.some((it) => it.status === 'pending') ? `
            <div class="bulk-actions">
              <button class="btn primary" type="button" data-act="approve-all">Approve all</button>
              <button class="btn danger" type="button" data-act="decline-all">Decline all</button>
              <input class="line-note" data-decline-all-note maxlength="300" placeholder="Note for decline all (optional)" aria-label="Note for decline all" autocomplete="off">
            </div>` : ''}
            <div class="wholesale">
              <input class="line-note" data-wholesale-reason="${esc(q.vehicle.id)}" maxlength="300" placeholder="Reason (required unless every line is declined)" aria-label="Wholesale reason">
              <button class="btn danger" type="button" data-act="wholesale" data-vehicle="${esc(q.vehicle.id)}">Move to Wholesale</button>
              ${ws.enabled ? `<button class="btn" type="button" data-act="sendback" data-vehicle="${esc(q.vehicle.id)}">Send back to the shop</button>` : ''}
              <p class="hint">${ws.enabled ? 'Every line is declined, so a reason is optional.' : 'Approvers can move this vehicle to Wholesale with a short reason, even if some lines are not declined.'}</p>
            </div>
          </div>`;
        }).join('')}
      </div>`;
    void invMap;
    const root = document.getElementById('rc-queue');
    root.addEventListener('click', onClick);
    root.addEventListener('submit', async (e) => {
      const form = e.target.closest('form[data-note-item]');
      if (!form) return;
      e.preventDefault();
      const body = (form.body.value || '').trim();
      if (!body) return;
      const { error } = await addItemNote(form.dataset.noteItem, body, form.cost?.checked === true);
      if (error) {
        const card = form.closest('[data-vehicle]');
        if (card) msgs.set(card.dataset.vehicle, error.message || 'Could not add the note.');
      }
      load();
    });
  }

  async function onClick(e) {
    const btn = e.target.closest('[data-act]');
    if (!btn || btn.disabled) return;
    const card = btn.closest('[data-vehicle]');
    const vehicleId = card?.dataset.vehicle;
    msgs.delete(vehicleId);
    btn.disabled = true;
    const act = btn.dataset.act;
    let error = null;
    if (act === 'approve-all' || act === 'decline-all') {
      const declining = act === 'decline-all';
      const note = declining ? (card.querySelector('[data-decline-all-note]')?.value.trim() || null) : null;
      if (!confirm(`${declining ? 'Decline' : 'Approve'} all undecided lines on this vehicle?`)) { btn.disabled = false; return; }
      ({ error } = await decideAllItems(vehicleId, declining ? 'declined' : 'approved', note));
    } else if (act === 'approved' || act === 'declined') {
      const note = card.querySelector(`[data-note-for="${btn.dataset.id}"]`)?.value.trim() || null;
      ({ error } = await decideWorkItem(btn.dataset.id, act, note));
    } else if (act === 'wholesale') {
      const reason = card.querySelector(`[data-wholesale-reason="${btn.dataset.vehicle}"]`)?.value.trim() || null;
      if (!confirm('Move this vehicle to Wholesale? It leaves the recon board and goes to the Archive.')) { btn.disabled = false; return; }
      ({ error } = await markReconWholesale(btn.dataset.vehicle, reason));
    } else if (act === 'sendback') {
      if (!confirm(`Send this vehicle back to ${stl('CDJR Shop', (lastQueue.find((q) => q.vehicle.id === btn.dataset.vehicle) || {}).vehicle)}?`)) { btn.disabled = false; return; }
      ({ error } = await moveReconStage(btn.dataset.vehicle, 'CDJR Shop', 'All lines declined'));
    }
    if (error) msgs.set(vehicleId, error.message || 'That did not go through.');
    load();
  }

  await load();
}

async function renderMetrics(app) {
  if (!canApprove()) {
    app.innerHTML = '<a class="back" href="#/recon">← Recon board</a><div class="card"><h1>Shop time</h1><p>Shop time is for Approvers and Admins.</p></div>';
    return;
  }
  app.innerHTML = '<a class="back" href="#/recon">← Recon board</a><div class="card"><p class="hint">Loading…</p></div>';
  const { data, error } = await getReconMetrics(30, selectedStoreId());
  if (error || !data) {
    app.innerHTML = `<a class="back" href="#/recon">← Recon board</a><div class="card"><p class="form-msg err">${esc(error?.message || 'Could not load shop time.')}</p></div>`;
    return;
  }
  const bars = stageBarWidths(data.stages || []);
  const overallUnits = Number(data.overall?.units) || 0;
  const wholesaleUnits = Number(data.wholesale?.units) || 0;
  const unitWord = (n) => (n === 1 ? 'unit' : 'units');
  app.innerHTML = `
    <div class="staff-head">
      <h1>Shop time</h1>
      <div class="staff-user"><span>${esc(currentProfile()?.full_name || '')}</span>${roleLine() ? ` · <span>${esc(roleLine())}</span>` : ''}</div>
    </div>
    <p class="hint">${esc(metricsAveragesLabel(data.metrics_start, Date.now(), data.days || 30))}</p>
    ${isAdmin() ? `
    <form class="rc-form" id="rc-metrics-start">
      <label>Metrics start (Eastern time)
        <input type="datetime-local" name="start" required>
      </label>
      <button class="btn small" type="submit">Reset metrics start</button>
      <span class="roles-msg hint" role="status"></span>
    </form>` : ''}
    <div class="card">
      <h2>Overall recon time</h2>
      <div class="metric-hero">
        <div class="amt">${esc(formatDays(data.overall?.avg_seconds))}</div>
        <div class="sub">New Arrival to Frontline Ready · ${overallUnits} ${unitWord(overallUnits)} finished</div>
      </div>
    </div>
    <div class="card">
      <h2>Time in each stage</h2>
      ${bars.map((s) => `
        <div class="bar-row">
          <div class="bar-name">${esc(stl(s.stage))}</div>
          <div class="bar-val">${esc(s.label)}</div>
          <div class="bar-track"><div class="bar-fill" style="width:${s.width}%"></div></div>
        </div>`).join('')}
      <p class="hint">Averages include vehicles that left that stage in the last 30 days. Return visits to a stage are added together. Time in Frontline Ready appears once a unit leaves that stage (for example, when it is sold and leaves the inventory).</p>
    </div>
    <div class="card">
      <h2>Wholesale exits</h2>
      <p class="hint" style="margin:0 0 .6rem">Excluded from overall recon time, because these units do not reach Frontline Ready.</p>
      <div class="stat-row"><span>Units marked Wholesale</span><span>${wholesaleUnits}</span></div>
      <div class="stat-row"><span>Average time to exit</span><span>${esc(formatDays(data.wholesale?.avg_seconds))}</span></div>
    </div>`;
}

async function renderWorksheet(app, stock, forStore = null) {
  document.body.classList.add('sheet');
  app.innerHTML = '<div class="sheet-toolbar"><a class="back" href="#/recon">← Recon board</a></div><div class="card"><p class="hint">Loading…</p></div>';
  const { data: v, error } = await getReconVehicle(stock, forStore?.id ?? null, selectedStoreId());
  if (error || !v) {
    document.body.classList.remove('sheet');
    app.innerHTML = `<a class="back" href="#/recon">← Recon board</a><div class="card"><p class="${error ? 'form-msg err' : 'hint'}">${esc(error?.message || `Stock ${stock} is not on the recon board.`)}</p></div>`;
    return;
  }
  const back = vlink(v);
  const { data, error: wErr } = await listSalesWork(v.id);
  if (wErr) {
    document.body.classList.remove('sheet');
    app.innerHTML = `<a class="back" href="${back}">← Vehicle</a><div class="card"><p class="form-msg err">${esc(wErr.message || 'Could not load the work sheet.')}</p></div>`;
    return;
  }
  const items = sheetItems(data || []);
  app.innerHTML = `
    <div class="sheet-toolbar">
      <a class="back" href="${back}">← Vehicle</a>
      <button class="btn primary" type="button" id="rc-print">Print</button>
    </div>
    <div class="sheet-frame"><div class="sheet-page">
      <div class="sheet-brand">
        <img src="assets/bayside-wordmark@2x.png" width="129" height="56" alt="Bayside">
        <div class="sheet-addr">
          <strong>Bayside Auto Group</strong><br>
          ${storeOf(v) ? `${esc(storeOf(v).name)}<br>` : ''}
          ${storeAddressLines(storeOf(v)).map((l) => `${esc(l)}<br>`).join('')}
          ${storeOf(v)?.phone ? esc(storeOf(v).phone) : ''}
        </div>
      </div>
      <h1>Work completed on this vehicle</h1>
      <p class="sheet-lead">A record of recon work finished at Bayside, for your files.</p>
      <div class="veh-block">
        <h2>${esc(vehicleTitle(v))}</h2>
        <p>Stock ${esc(v.stock)}${v.vin ? ` · VIN ${esc(v.vin)}` : ''}</p>
      </div>
      <table class="work-table">
        <thead>
          <tr><th>Work completed</th><th>Type</th><th>Completed</th></tr>
        </thead>
        <tbody>
          ${items.length ? items.map((it) => `
            <tr>
              <td>${esc(maskCosts(it.description))}</td>
              <td>${esc(kindLabel(it.kind))}</td>
              <td>${esc(formatSheetDate(it.completed_at))}</td>
            </tr>`).join('') : '<tr><td colspan="3">No work has been completed on this vehicle yet.</td></tr>'}
        </tbody>
      </table>
      <p class="sheet-foot">
        Bayside Chrysler Dodge Jeep Ram · King George, VA · baysidecdjrva.com<br>
        This list includes only work completed on this vehicle. It is provided for customer records.
      </p>
    </div></div>`;
  document.getElementById('rc-print').addEventListener('click', () => window.print());
}
