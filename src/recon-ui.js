// Recon board and vehicle page. Employees only.
import {
  currentProfile, isSignedIn, isApprovedStaff, isAdmin, currentRoles, canViewRecon, canShop, canApprove,
} from './staff.js';
import {
  listReconVehicles, listPendingItems, getReconVehicle, listVehicleEvents, listVehicleItems, moveReconStage, addReconVehicle,
} from './recon.js';
import { vehiclePhotoHtml } from './inventory.js';
import {
  STAGES, ROLES, stageCounts, boardVehicles, pendingCountMap, timeInStage, vehicleTitle, stageIndex,
  moveAction, describeEvent, formatEastern, itemTotal,
} from './recon-core.js';

const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const money = (n) => new Intl.NumberFormat('en-US', { style: 'currency', currency: 'USD' }).format(n);
const STAGE_KEY = 'bayside.recon.stage';
const SHORT = { 'New Arrival': 'New Arrival', 'CDJR Shop': 'CDJR Shop', 'Pending Approval': 'Pending Approval', 'CDJR Shop Approved': 'Shop Approved', 'Frontline Ready': 'Frontline Ready' };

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

function photoFor(v, invMap) {
  const inv = invMap.get(String(v.stock));
  return vehiclePhotoHtml(inv || { year: v.year, make: v.make, model: v.model, trim: v.trim_level }, { className: 'vthumb' });
}

export async function renderRecon(app, parts = [], getInventory = () => []) {
  if (!gate(app)) return;
  if (parts[1] === 'vehicle' && parts[2]) return renderVehicle(app, decodeURIComponent(parts[2]), getInventory);
  return renderBoard(app, getInventory);
}

async function renderBoard(app, getInventory) {
  const invMap = inventoryByStock(getInventory());
  const showItems = canSeeItems();
  let stage = sessionStorage.getItem(STAGE_KEY);
  if (!STAGES.includes(stage)) stage = STAGES[0];
  let text = '';

  app.innerHTML = `
    <div class="staff-head">
      <h1>Recon</h1>
      <div class="staff-user"><span>${esc(currentProfile()?.full_name || '')}</span>${roleLine() ? ` · <span>${esc(roleLine())}</span>` : ''}</div>
    </div>
    <p class="hint" id="rc-summary">Loading…</p>
    <div class="stages" id="rc-stages" role="tablist" aria-label="Recon stages"></div>
    <input class="search" id="rc-search" type="search" placeholder="Search stock number, VIN, or name" aria-label="Search recon vehicles" autocomplete="off">
    <div id="rc-list"></div>
    ${canShop() ? `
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

  const { data, error } = await listReconVehicles();
  const summary = document.getElementById('rc-summary');
  if (error) {
    summary.className = 'form-msg err';
    summary.textContent = error.message || 'Could not load the recon board.';
    return;
  }
  const vehicles = data || [];
  let pending = new Map();
  if (showItems) {
    const res = await listPendingItems();
    if (!res.error) pending = pendingCountMap(res.data);
  }

  const stagesEl = document.getElementById('rc-stages');
  const listEl = document.getElementById('rc-list');

  function draw() {
    const counts = stageCounts(vehicles);
    summary.className = 'hint';
    summary.textContent = `${vehicles.length} used and trade unit${vehicles.length === 1 ? '' : 's'} in the recon process`;
    stagesEl.innerHTML = STAGES.map((s) => `
      <button type="button" class="stage-tab${s === stage ? ' active' : ''}" data-stage="${esc(s)}" role="tab" aria-selected="${s === stage}">
        <span class="sn">${esc(SHORT[s])}</span><span class="sc">${counts[s]}</span>
      </button>`).join('');
    const now = Date.now();
    const rows = boardVehicles(vehicles, { stage, text });
    const searching = text.trim() !== '';
    if (!rows.length) {
      listEl.innerHTML = `<div class="card"><p class="hint">${searching ? 'No vehicles match that search.' : `Nothing in ${esc(stage)} right now.`}</p></div>`;
      return;
    }
    listEl.innerHTML = `<div class="rboard">${rows.map((v) => {
      const n = pending.get(v.id) || 0;
      const pend = showItems ? (n ? `<span class="pend">${n} pending</span>` : '<span class="pend none">No pending items</span>') : '';
      return `<a class="rcard" href="#/recon/vehicle/${encodeURIComponent(v.stock)}">
        ${photoFor(v, invMap)}
        <div>
          <div class="title">${esc(vehicleTitle(v))}</div>
          <div class="meta"><span class="badge used">Used</span> Stock ${esc(v.stock)}${searching ? ` · ${esc(v.stage)}` : ''}</div>
          <div class="nums"><span class="age">${esc(timeInStage(v, now))} in stage</span>${pend}</div>
        </div>
      </a>`;
    }).join('')}</div>`;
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
      const inv = getInventory().find((v) => String(v.stock) === f.stock);
      if (inv && inv.condition !== 'Used') {
        msg.className = 'form-msg err';
        msg.textContent = 'Only used and trade vehicles go through recon.';
        return;
      }
      msg.className = 'form-msg';
      msg.textContent = 'Adding…';
      const { error: addErr } = await addReconVehicle(f);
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

async function renderVehicle(app, stock, getInventory) {
  const invMap = inventoryByStock(getInventory());
  app.innerHTML = '<a class="back" href="#/recon">← Recon board</a><div class="card"><p class="hint">Loading…</p></div>';
  const { data: v, error } = await getReconVehicle(stock);
  if (error || !v) {
    app.innerHTML = `<a class="back" href="#/recon">← Recon board</a><div class="card"><p class="${error ? 'form-msg err' : 'hint'}">${esc(error?.message || `Stock ${stock} is not on the recon board.`)}</p></div>`;
    return;
  }
  const showItems = canSeeItems();
  const [evRes, itemRes] = await Promise.all([
    listVehicleEvents(v.id),
    showItems ? listVehicleItems(v.id) : Promise.resolve({ data: [] }),
  ]);
  const events = evRes.data || [];
  const items = itemRes.data || [];
  const act = moveAction({ stage: v.stage, canShop: canShop() });
  const now = Date.now();
  const cur = stageIndex(v.stage);

  // When each stage was first entered, for the progress list.
  const entered = new Map();
  for (const e of [...events].reverse()) if (e.to_stage && !entered.has(e.to_stage)) entered.set(e.to_stage, e.created_at);

  const progress = STAGES.map((s, i) => {
    const cls = i < cur ? 'done' : i === cur ? 'current' : '';
    const when = entered.get(s);
    return `<div class="step ${cls}"><span class="dot"></span><span class="sl">${esc(s)}</span><span class="st">${i === cur ? esc(timeInStage(v, now)) + ' so far' : when && i < cur ? esc(formatEastern(when).replace(/, \d{4}/, '')) : ''}</span></div>`;
  }).join('');

  const itemsHtml = !showItems ? '' : `
    <div class="card">
      <h2>Work items</h2>
      ${items.length ? items.map((it) => `
        <div class="item">
          <div class="item-top"><div class="item-name">${esc(it.description)}</div><div class="item-cost">${esc(money(itemTotal(it)))}</div></div>
          <div class="item-flags"><span class="badge ${it.kind === 'required' ? 'required' : 'recommended'}">${it.kind === 'required' ? 'Required' : 'Recommended'}</span> <span class="badge ${esc(it.status)}">${esc(it.status[0].toUpperCase() + it.status.slice(1))}</span></div>
        </div>`).join('') : '<p class="hint">No work items yet.</p>'}
    </div>`;

  app.innerHTML = `
    <a class="back" href="#/recon">← Recon board</a>
    <div class="card">
      <div class="rcard-head">${photoFor(v, invMap)}
        <div>
          <h1 class="rc-title">${esc(vehicleTitle(v))}</h1>
          <div class="meta"><span class="badge used">Used</span> Stock ${esc(v.stock)}${v.vin ? ` · VIN ${esc(v.vin)}` : ''}</div>
          <p class="hint">${esc(v.stage)} for ${esc(timeInStage(v, now))}</p>
        </div>
      </div>
      <div class="progress" aria-label="Recon progress">${progress}</div>
    </div>
    <div class="card">
      <h2>Next step</h2>
      ${act.label ? `<button class="btn primary" type="button" id="rc-move" ${act.enabled ? '' : 'disabled'}>${esc(act.label)}</button>` : ''}
      ${act.hint ? `<p class="hint">${esc(act.hint)}</p>` : ''}
      <p class="form-msg" id="rc-move-msg" role="status"></p>
    </div>
    ${itemsHtml}
    <div class="card">
      <h2>History</h2>
      ${events.length ? `<ul class="timeline">${events.map((e) => `
        <li><div class="what">${esc(describeEvent(e))}</div><div class="when">${esc(formatEastern(e.created_at))}</div></li>`).join('')}</ul>` : '<p class="hint">No history yet.</p>'}
    </div>`;

  const move = document.getElementById('rc-move');
  if (move && act.enabled) {
    move.addEventListener('click', async () => {
      const msg = document.getElementById('rc-move-msg');
      move.disabled = true;
      msg.className = 'form-msg';
      msg.textContent = 'Moving…';
      const { error: moveErr } = await moveReconStage(v.id, act.to, null);
      if (moveErr) {
        move.disabled = false;
        msg.className = 'form-msg err';
        msg.textContent = moveErr.message || 'Could not move this vehicle.';
        return;
      }
      sessionStorage.setItem(STAGE_KEY, act.to);
      renderVehicle(app, stock, getInventory);
    });
  }
}
