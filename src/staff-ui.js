// Staff, admin, and public shared-quote screens. Uses the existing brand styles.
import {
  currentProfile,
  isSignedIn,
  isApprovedStaff,
  isAdmin,
  canViewRecon,
  requestAccount,
  signIn,
  signOut,
  requestPasswordReset,
  updatePassword,
  saveQuote,
  listMyQuotes,
  deleteQuote,
  getSharedQuote,
  adminListProfiles,
  adminListQuotes,
  adminSetStatus,
  adminDeactivate,
  adminListRoles,
  adminSetRoles,
  adminListUserStores,
  adminSetStores,
  listNotifyPrefs,
  setNotifyPrefs,
  listSmsCarriers,
  setTextPrefs,
} from './staff.js?v=7c7ac10';
import { ROLES, rolesForProfile, normalizeMobile, isValidMobile } from './recon-core.js?v=7c7ac10';
import { listStores } from './recon.js?v=7c7ac10';
import { displayName, filterUsers, userFlags } from './admin-users.js?v=7c7ac10';
import { vehiclePhotoHtml } from './inventory.js?v=7c7ac10';
import { sharedQuoteUrl, customerFirstName, dealParamsFromSnapshot, formatSavedDate } from './share.js?v=7c7ac10';
import { customQuoteHash } from './custom-vehicle.js?v=7c7ac10';
import { LINKS } from './quote.js?v=7c7ac10';

const money = (n) => Number(n || 0).toLocaleString('en-US', { style: 'currency', currency: 'USD' });



function textPrefsForm(userId, pref, carriers) {
  const phone = pref?.mobile_phone || '';
  const carrier = pref?.sms_carrier || '';
  const on = Boolean(pref?.text_alerts);
  const ready = isValidMobile(phone) && Boolean(carrier);
  const options = ['<option value="">Choose a carrier</option>'].concat((carriers || []).map((c) => {
    const disabled = c.enabled ? '' : ' disabled';
    const note = c.enabled ? '' : ' (unavailable)';
    return `<option value="${esc(c.id)}"${c.id === carrier ? ' selected' : ''}${disabled}>${esc(c.label)}${note}</option>`;
  }));
  const notes = (carriers || []).filter((c) => c.note).map((c) => `${esc(c.label)}: ${esc(c.note)}`).join(' ');
  return `<form class="rc-form text-prefs" data-text-for="${esc(userId)}">
      <label>Mobile number
        <input name="phone" inputmode="tel" maxlength="16" autocomplete="tel" value="${esc(phone)}" placeholder="10-digit number">
      </label>
      <label>Carrier
        <select name="carrier">${options.join('')}</select>
      </label>
      <label class="role-box"><input type="checkbox" name="text_alerts"${on ? ' checked' : ''}${ready ? '' : ' disabled'}> Text alerts</label>
      <button class="btn small" type="submit">Save text alerts</button>
      <span class="roles-msg hint" role="status"></span>
      <p class="hint">Text alerts are off until a 10-digit number and a carrier are saved. A text is sent only when the matching email switch above is also on.</p>
      ${notes ? `<p class="hint">${notes}</p>` : ''}
    </form>`;
}

function bindTextPrefs(root) {
  if (!root) return;
  root.addEventListener('input', (e) => {
    const form = e.target.closest('form[data-text-for]');
    if (!form) return;
    const phone = form.elements.phone?.value || '';
    const carrier = form.elements.carrier?.value || '';
    const box = form.elements.text_alerts;
    const ready = isValidMobile(phone) && Boolean(carrier);
    if (box) {
      box.disabled = !ready;
      if (!ready) box.checked = false;
    }
  });
  root.addEventListener('change', (e) => {
    if (e.target?.name === 'carrier') e.target.form?.dispatchEvent(new Event('input', { bubbles: true }));
  });
  root.addEventListener('submit', async (e) => {
    const form = e.target.closest('form[data-text-for]');
    if (!form) return;
    e.preventDefault();
    const msg = form.querySelector('.roles-msg');
    const phoneRaw = form.elements.phone?.value || '';
    const carrier = form.elements.carrier?.value || '';
    const want = form.elements.text_alerts?.checked === true;
    if (phoneRaw.trim() && !isValidMobile(phoneRaw)) {
      if (msg) msg.textContent = 'Enter a 10-digit mobile number.';
      return;
    }
    const phone = normalizeMobile(phoneRaw);
    const btn = form.querySelector('button[type="submit"]');
    if (btn) btn.disabled = true;
    if (msg) msg.textContent = 'Saving…';
    const { error } = await setTextPrefs(form.dataset.textFor, phone || null, carrier || null, want);
    if (btn) btn.disabled = false;
    if (msg) msg.textContent = error ? errText(error, 'Could not save.') : 'Saved';
  });
}

function notifyBoxes(userId, pref) {
  const shop = Boolean(pref?.shop_stage);
  const approval = Boolean(pref?.approval_request);
  return `<fieldset class="roles" data-notify-for="${esc(userId)}">
      <legend class="hint">Email notifications</legend>
      <label class="role-box"><input type="checkbox" data-notify="shop_stage"${shop ? ' checked' : ''}> Shop stage emails</label>
      <label class="role-box"><input type="checkbox" data-notify="approval_request"${approval ? ' checked' : ''}> Approval request emails</label>
      <span class="roles-msg hint" role="status"></span>
    </fieldset>`;
}

function bindNotifyToggles(root) {
  if (!root) return;
  root.addEventListener('change', async (e) => {
    const box = e.target.closest('input[data-notify]');
    if (!box) return;
    const wrap = box.closest('[data-notify-for]');
    if (!wrap) return;
    const boxes = [...wrap.querySelectorAll('input[data-notify]')];
    const shop = boxes.find((b) => b.dataset.notify === 'shop_stage')?.checked === true;
    const approval = boxes.find((b) => b.dataset.notify === 'approval_request')?.checked === true;
    const msg = wrap.querySelector('.roles-msg');
    boxes.forEach((b) => { b.disabled = true; });
    if (msg) msg.textContent = 'Saving…';
    const { error } = await setNotifyPrefs(wrap.dataset.notifyFor, shop, approval);
    boxes.forEach((b) => { b.disabled = false; });
    if (error) {
      box.checked = !box.checked;
      if (msg) msg.textContent = errText(error, 'Could not save.');
    } else if (msg) {
      msg.textContent = 'Saved';
    }
  });
}

const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

function errText(error, fallback) {
  const m = error?.message || fallback || 'Something went wrong. Please try again.';
  if (/rate limit|over_request|429/i.test(m)) {
    return 'Too many emails were sent from this project this hour (the default built-in limit is 2 emails per hour). Please wait and try again, or ask an admin to add custom SMTP.';
  }
  return m;
}

function quoteOpenHref(row) {
  const dealQs = dealParamsFromSnapshot(row?.deal);
  if (row?.vehicle?.custom) return customQuoteHash(row.vehicle, dealQs);
  if (row?.stock) return `#/vehicle/${encodeURIComponent(row.stock)}?${dealQs}`;
  return '';
}

function formMsg(el, text, ok = false) {
  if (!el) return;
  el.textContent = text || '';
  el.className = ok ? 'form-msg ok' : 'form-msg err';
}

export function updateStaffNav() {
  const staffTab = document.querySelector('.tabs a[data-tab="staff"]');
  const adminTab = document.querySelector('.tabs a[data-tab="admin"]');
  if (staffTab) {
    if (isApprovedStaff() && currentProfile()?.full_name) {
      staffTab.textContent = 'My quotes';
    } else if (isSignedIn()) {
      staffTab.textContent = 'Staff';
    } else {
      staffTab.textContent = 'Staff';
    }
  }
  const reconTab = document.querySelector('.tabs a[data-tab="recon"]');
  if (reconTab) reconTab.hidden = !canViewRecon();
  if (adminTab) {
    adminTab.hidden = !isAdmin();
  }
}

export async function renderStaff(app, pathParts = []) {
  updateStaffNav();
  const sub = pathParts[1] || '';
  if (sub === 'request') return renderRequest(app);
  if (sub === 'requested') return renderRequested(app);
  if (sub === 'reset') return renderReset(app);
  if (sub === 'password') return renderNewPassword(app);

  if (!isSignedIn()) return renderSignIn(app);
  const p = currentProfile();
  if (!p || p.status === 'pending') return renderPending(app, p);
  if (p.status === 'denied') return renderDenied(app, p);
  return renderMyQuotes(app);
}

function renderSignIn(app) {
  app.innerHTML = `
    <h1>Staff sign in</h1>
    <div class="card auth-card">
      <form id="signin-form" class="auth-form">
        <div><label for="si-email">Email</label><input id="si-email" name="email" type="email" autocomplete="username" required></div>
        <div><label for="si-pass">Password</label><input id="si-pass" name="password" type="password" autocomplete="current-password" required></div>
        <p class="form-msg" id="si-msg" hidden></p>
        <button class="btn primary" type="submit">Sign in</button>
      </form>
      <p class="hint"><a href="#/staff/reset">Forgot your password?</a></p>
      <p class="hint">Need an account? <a href="#/staff/request">Request an account</a></p>
    </div>`;
  const msg = document.getElementById('si-msg');
  document.getElementById('signin-form').addEventListener('submit', async (e) => {
    e.preventDefault();
    const fd = new FormData(e.target);
    msg.hidden = false;
    formMsg(msg, 'Signing in…', true);
    const { error } = await signIn({ email: fd.get('email'), password: fd.get('password') });
    if (error) formMsg(msg, errText(error, 'Could not sign in.'));
    else location.hash = '#/staff';
  });
}

function renderRequest(app) {
  app.innerHTML = `
    <a class="back" href="#/staff">← Sign in</a>
    <h1>Request an account</h1>
    <div class="card auth-card">
      <p class="hint">Salespeople can request a staff login here. An admin approves each request before you can save quotes.</p>
      <form id="req-form" class="auth-form">
        <div><label for="rq-name">Full name</label><input id="rq-name" name="fullName" autocomplete="name" required></div>
        <div><label for="rq-email">Email</label><input id="rq-email" name="email" type="email" autocomplete="email" required></div>
        <div><label for="rq-phone">Phone <span class="optional">(optional)</span></label><input id="rq-phone" name="phone" type="tel" autocomplete="tel"></div>
        <div><label for="rq-pass">Password</label><input id="rq-pass" name="password" type="password" autocomplete="new-password" minlength="8" required></div>
        <p class="form-msg" id="rq-msg" hidden></p>
        <button class="btn primary" type="submit">Send request</button>
      </form>
    </div>`;
  const msg = document.getElementById('rq-msg');
  document.getElementById('req-form').addEventListener('submit', async (e) => {
    e.preventDefault();
    const fd = new FormData(e.target);
    msg.hidden = false;
    formMsg(msg, 'Sending request…', true);
    const { error } = await requestAccount({
      fullName: fd.get('fullName'),
      email: fd.get('email'),
      password: fd.get('password'),
      phone: fd.get('phone'),
    });
    if (error) {
      formMsg(msg, errText(error, 'Could not send the request.'));
      return;
    }
    location.hash = '#/staff/requested';
  });
}

function renderRequested(app) {
  app.innerHTML = `
    <h1>Request sent, waiting for approval</h1>
    <div class="card auth-card">
      <p>Thanks. Your request has been sent. An admin will approve your account before you can save quotes.</p>
      <p class="hint">If you receive a confirmation email, tap the link, then <a href="#/staff">sign in</a>.</p>
    </div>`;
}

function renderReset(app) {
  app.innerHTML = `
    <a class="back" href="#/staff">← Sign in</a>
    <h1>Reset your password</h1>
    <div class="card auth-card">
      <form id="rs-form" class="auth-form">
        <div><label for="rs-email">Email</label><input id="rs-email" name="email" type="email" autocomplete="email" required></div>
        <p class="form-msg" id="rs-msg" hidden></p>
        <button class="btn primary" type="submit">Send reset link</button>
      </form>
    </div>`;
  const msg = document.getElementById('rs-msg');
  document.getElementById('rs-form').addEventListener('submit', async (e) => {
    e.preventDefault();
    const fd = new FormData(e.target);
    msg.hidden = false;
    formMsg(msg, 'Sending…', true);
    const { error } = await requestPasswordReset(fd.get('email'));
    if (error) formMsg(msg, errText(error, 'Could not send a reset email.'));
    else formMsg(msg, 'If that email is on file, a reset link is on its way.', true);
  });
}

function renderNewPassword(app) {
  app.innerHTML = `
    <h1>Choose a new password</h1>
    <div class="card auth-card">
      <form id="pw-form" class="auth-form">
        <div><label for="pw-new">New password</label><input id="pw-new" name="password" type="password" autocomplete="new-password" minlength="8" required></div>
        <p class="form-msg" id="pw-msg" hidden></p>
        <button class="btn primary" type="submit">Update password</button>
      </form>
    </div>`;
  const msg = document.getElementById('pw-msg');
  document.getElementById('pw-form').addEventListener('submit', async (e) => {
    e.preventDefault();
    const fd = new FormData(e.target);
    msg.hidden = false;
    formMsg(msg, 'Updating…', true);
    const { error } = await updatePassword(fd.get('password'));
    if (error) formMsg(msg, errText(error, 'Could not update the password.'));
    else {
      formMsg(msg, 'Password updated.', true);
      setTimeout(() => { location.hash = '#/staff'; }, 800);
    }
  });
}

function renderPending(app, p) {
  app.innerHTML = `
    <h1>Waiting for approval</h1>
    <div class="card auth-card">
      <p>Request sent, waiting for approval${p?.full_name ? `, ${esc(p.full_name)}` : ''}.</p>
      <p class="hint">An admin will review your request. You can close this page and sign in again later.</p>
      <button class="btn" type="button" id="so">Sign out</button>
    </div>`;
  document.getElementById('so').addEventListener('click', async () => {
    await signOut();
    location.hash = '#/staff';
  });
}

function renderDenied(app, p) {
  app.innerHTML = `
    <h1>Account not active</h1>
    <div class="card auth-card">
      <p>${esc(p?.full_name || 'This account')} is not approved to save quotes. If you think that's a mistake, talk to an admin.</p>
      <button class="btn" type="button" id="so">Sign out</button>
    </div>`;
  document.getElementById('so').addEventListener('click', async () => {
    await signOut();
    location.hash = '#/staff';
  });
}

async function renderMyQuotes(app) {
  const p = currentProfile();
  app.innerHTML = `
    <div class="staff-head">
      <h1>My quotes</h1>
      <div class="staff-user">
        <span>${esc(p.full_name)}</span>
        ${isAdmin() ? '<a class="btn small" href="#/admin">Admin</a>' : ''}
        <button class="btn small" type="button" id="so">Sign out</button>
      </div>
    </div>
    <div class="card" id="mq-notify-card">
      <h2>Notifications</h2>
      <p class="hint">Shop stage emails go out when a vehicle enters CDJR Shop or CDJR Shop Approved. Approval request emails go out when a vehicle enters Pending Approval. Admins are not sent Shop emails unless that box is on.</p>
      <div id="mq-notify"><p class="hint">Loading…</p></div>
    </div>
    <div class="card">
      <label for="mq-search">Search</label>
      <input id="mq-search" type="search" placeholder="Customer, stock, vehicle">
      <div id="mq-list" class="quote-list"><p class="hint">Loading…</p></div>
    </div>`;
  document.getElementById('so').addEventListener('click', async () => {
    await signOut();
    location.hash = '#/staff';
  });
  const notifyEl = document.getElementById('mq-notify');
  const { data: prefRows, error: prefErr } = await listNotifyPrefs();
  if (prefErr) {
    notifyEl.innerHTML = `<p class="form-msg err">${esc(errText(prefErr, 'Could not load notification settings.'))}</p>`;
  } else {
    const mine = (prefRows || []).find((row) => row.user_id === p.id) || { shop_stage: false, approval_request: false };
    const { data: carriers } = await listSmsCarriers();
    notifyEl.innerHTML = notifyBoxes(p.id, mine) + textPrefsForm(p.id, mine, carriers || []);
    bindNotifyToggles(notifyEl);
    bindTextPrefs(notifyEl);
  }

  const { data, error } = await listMyQuotes();
  const list = document.getElementById('mq-list');
  if (error) {
    list.innerHTML = `<p class="form-msg err">${esc(errText(error, 'Could not load quotes.'))}</p>`;
    return;
  }
  const draw = (q) => {
    const rows = data.filter((row) => {
      const hay = `${row.customer_name} ${row.stock || ''} ${row.vehicle?.name || ''} ${row.vehicle?.make || ''} ${row.vehicle?.model || ''}`.toLowerCase();
      return hay.includes(q);
    });
    if (!rows.length) {
      list.innerHTML = '<p class="empty">No quotes yet. Open a vehicle and tap Save quote.</p>';
      return;
    }
    list.innerHTML = rows.map((row) => {
      const title = row.vehicle?.name || `Stock ${row.stock || '—'}`;
      const pay = row.results?.payment != null ? money(row.results.payment) + '/mo' : '';
      return `<article class="qrow">
        <div>
          <strong>${esc(row.customer_name)}</strong>
          <div class="meta">${esc(title)}${row.stock ? ' · Stock ' + esc(row.stock) : ''}${pay ? ' · ' + esc(pay) : ''} · ${esc(formatSavedDate(row.created_at))}</div>
        </div>
        <div class="qactions">
          ${quoteOpenHref(row) ? `<a class="btn small" href="${esc(quoteOpenHref(row))}">Open</a>` : ''}
          <button class="btn small" type="button" data-copy="${esc(row.slug)}">Copy quote link</button>
          <button class="btn small danger" type="button" data-del="${esc(row.id)}">Delete</button>
        </div>
      </article>`;
    }).join('');
  };
  draw('');
  document.getElementById('mq-search').addEventListener('input', (e) => draw(e.target.value.trim().toLowerCase()));
  list.addEventListener('click', async (e) => {
    const copy = e.target.closest('[data-copy]');
    const del = e.target.closest('[data-del]');
    if (copy) {
      const url = sharedQuoteUrl(copy.dataset.copy);
      try { await navigator.clipboard.writeText(url); copy.textContent = 'Copied'; }
      catch { prompt('Copy this link:', url); }
      setTimeout(() => { copy.textContent = 'Copy quote link'; }, 2000);
    }
    if (del) {
      if (!confirm('Delete this saved quote? The share link will stop working.')) return;
      const { error: delErr } = await deleteQuote(del.dataset.del);
      if (delErr) { alert(errText(delErr, 'Could not delete the quote.')); return; }
      const i = data.findIndex((r) => r.id === del.dataset.del);
      if (i >= 0) data.splice(i, 1);
      draw(document.getElementById('mq-search').value.trim().toLowerCase());
    }
  });
}

export function bindSaveQuote(root, { vehicle, deal, results, getResults }) {
  if (!isApprovedStaff() || !root || (!results && typeof getResults !== 'function')) return;
  if (root.querySelector('.save-quote')) return;
  const box = document.createElement('div');
  box.className = 'save-quote';
  box.innerHTML = `
    <button class="btn primary" type="button" id="sq-open">Save quote</button>
    <form id="sq-form" class="auth-form" hidden>
      <div><label for="sq-name">Customer name</label><input id="sq-name" name="customerName" required></div>
      <div><label for="sq-notes">Notes <span class="optional">(optional, not shown on the customer link)</span></label><textarea id="sq-notes" name="notes" rows="2"></textarea></div>
      <p class="form-msg" id="sq-msg" hidden></p>
      <div class="btns">
        <button class="btn primary" type="submit">Save</button>
        <button class="btn" type="button" id="sq-copy" hidden>Copy quote link</button>
      </div>
    </form>`;
  root.appendChild(box);
  const form = box.querySelector('#sq-form');
  const msg = box.querySelector('#sq-msg');
  const copyBtn = box.querySelector('#sq-copy');
  let savedSlug = null;
  box.querySelector('#sq-open').addEventListener('click', () => {
    form.hidden = false;
    box.querySelector('#sq-name').focus();
  });
  form.addEventListener('submit', async (e) => {
    e.preventDefault();
    const fd = new FormData(form);
    msg.hidden = false;
    formMsg(msg, 'Saving…', true);
    const snap = typeof getResults === 'function' ? getResults() : results;
    const { data, error } = await saveQuote({
      customerName: fd.get('customerName'),
      notes: fd.get('notes'),
      stock: vehicle?.stock,
      vehicle,
      deal,
      results: snap,
    });
    if (error) { formMsg(msg, errText(error, 'Could not save the quote.')); return; }
    savedSlug = data.slug;
    formMsg(msg, 'Quote saved.', true);
    copyBtn.hidden = false;
  });
  copyBtn.addEventListener('click', async (e) => {
    if (!savedSlug) return;
    const url = sharedQuoteUrl(savedSlug);
    try { await navigator.clipboard.writeText(url); e.target.textContent = 'Copied'; }
    catch { prompt('Copy this link:', url); }
    setTimeout(() => { e.target.textContent = 'Copy quote link'; }, 2000);
  });
}

export async function renderSharedQuote(app, slug, { breakdownFromSaved }) {
  app.innerHTML = '<p class="loading">Loading quote…</p>';
  let data, error;
  try {
    ({ data, error } = await getSharedQuote(slug));
  } catch (err) {
    error = err;
  }
  if (error || !data) {
    app.innerHTML = `
      <a class="back" href="#/">← All vehicles</a>
      <div class="card"><h1>Quote not found</h1><p>This link may be expired or incorrect. Call <a href="tel:+15407752277">(540) 775-2277</a>.</p></div>`;
    return;
  }
  try {
  const first = data.customer_first_name || customerFirstName(data.vehicle?.name) || 'Customer';
  const v = data.vehicle || {};
  const title = v.name || [v.year, v.make, v.model, v.trim].filter(Boolean).join(' ') || 'Saved quote';
  const saved = formatSavedDate(data.created_at);
  app.innerHTML = `
    <div class="quote-layout">
      <div class="quote-main">
        <div class="card vhead">
          <div class="vhead-top">
            ${vehiclePhotoHtml({ ...v, name: title }, { className: 'vphoto', eager: true })}
            <div class="vhead-title">
              <h1>${esc(title)}</h1>
              <div class="sub">${v.condition ? `<span class="badge ${v.condition === 'Used' ? 'used' : ''}">${esc(v.condition)}</span>` : ''}${v.custom ? '<span class="badge custom">Custom vehicle</span>' : ''}
                ${data.stock ? 'Stock ' + esc(data.stock) : (v.stock ? 'Stock ' + esc(v.stock) : '')} · Quote for ${esc(first)}</div>
            </div>
          </div>
        </div>
      </div>
      <aside class="card quote-summary">
        <h2>Your quote</h2>
        <div id="quote">${breakdownFromSaved(data.results || {}, data.public_deal || {})}</div>
        <p class="hint">Prices and rates subject to change${saved ? '. Saved ' + esc(saved) : ''}.</p>
        <div class="btns">
          <a class="btn primary" href="${LINKS.applyForFinancing}" target="_blank" rel="noopener">Apply for Financing</a>
          <a class="btn" href="${LINKS.valueMyTrade}" target="_blank" rel="noopener">Value My Trade</a>
        </div>
      </aside>
    </div>`;
  } catch (err) {
    console.error(err);
    app.innerHTML = `
      <a class="back" href="#/">← All vehicles</a>
      <div class="card"><h1>Quote not found</h1><p>This link may be expired or incorrect. Call <a href="tel:+15407752277">(540) 775-2277</a>.</p></div>`;
  }
}

export async function renderAdmin(app) {
  updateStaffNav();
  if (!isAdmin()) {
    app.innerHTML = '<div class="card"><h1>Admin</h1><p>You need an approved admin account to open this page.</p><p><a href="#/staff">Staff sign in</a></p></div>';
    return;
  }
  app.innerHTML = `
    <div id="admin-root">
    <a class="back" href="#/staff">← My quotes</a>
    <h1>Admin</h1>
    <details class="card adm-section" id="ad-pending-wrap">
      <summary><strong>Pending requests</strong> <span class="badge" id="ad-pending-count"></span></summary>
      <div id="ad-pending"><p class="hint">Loading…</p></div>
    </details>
    <div class="card">
      <h2>Users</h2>
      <p class="hint">Click a user to change roles, stores, and alerts. Shop stage emails go to Shop users when a vehicle enters CDJR Shop or CDJR Shop Approved. Admins are not included in those emails unless their Shop stage box is on. Approval request emails go to Approvers and Admins when a vehicle enters Pending Approval.</p>
      <div class="adm-tools">
        <input class="search" id="ad-search" type="search" placeholder="Search name or email" aria-label="Search users by name or email" autocomplete="off">
        <select id="ad-role" aria-label="Filter by role"><option value="">All roles</option>${ROLES.map((r) => `<option value="${r.id}">${r.label}</option>`).join('')}<option value="none">No role</option></select>
        <select id="ad-store" aria-label="Filter by store"><option value="">All stores</option><option value="none">No store assigned</option></select>
        <select id="ad-status" aria-label="Filter by status"><option value="">All statuses</option><option value="approved">Approved</option><option value="pending">Pending</option><option value="denied">Deactivated</option></select>
      </div>
      <p class="hint" id="ad-count" role="status"></p>
      <div id="ad-staff"></div>
    </div>
    <details class="card adm-section">
      <summary><strong>All quotes</strong> <span class="badge" id="ad-quotes-count"></span></summary>
      <div id="ad-quotes"><p class="hint">Loading…</p></div>
    </details>
    </div>
    <div class="adm-drawer" id="adm-drawer" hidden>
      <div class="adm-backdrop" data-close></div>
      <div class="adm-panel" role="dialog" aria-modal="true" aria-labelledby="adm-panel-title" tabindex="-1">
        <div class="adm-panel-head">
          <div><h2 id="adm-panel-title"></h2><div class="meta" id="adm-panel-sub"></div></div>
          <button class="btn small" type="button" data-close>Close</button>
        </div>
        <div id="adm-panel-body"></div>
      </div>
    </div>`;

  const [{ data: profiles, error: pErr }, { data: quotes, error: qErr }, { data: roleRows, error: rErr }, { data: prefRows, error: nErr }, { data: carriers, error: cErr }, { data: storeList, error: sErr }, { data: storeRows, error: usErr }] = await Promise.all([
    adminListProfiles(),
    adminListQuotes(),
    adminListRoles(),
    listNotifyPrefs(),
    listSmsCarriers(),
    listStores(),
    adminListUserStores(),
  ]);
  const root = document.getElementById('admin-root');
  const pendingEl = document.getElementById('ad-pending');
  const staffEl = document.getElementById('ad-staff');
  const quotesEl = document.getElementById('ad-quotes');
  if (pErr) {
    pendingEl.innerHTML = `<p class="form-msg err">${esc(errText(pErr))}</p>`;
    return;
  }
  const pending = profiles.filter((r) => r.status === 'pending');
  document.getElementById('ad-pending-count').textContent = pending.length ? String(pending.length) : '';
  pendingEl.innerHTML = pending.length ? pending.map((r) => `
    <article class="qrow">
      <div><strong>${esc(r.full_name)}</strong><div class="meta">${esc(r.email)}${r.phone ? ' · ' + esc(r.phone) : ''} · requested ${esc(formatSavedDate(r.created_at))}</div></div>
      <div class="qactions">
        <button class="btn small primary" type="button" data-approve="${esc(r.id)}">Approve</button>
        <button class="btn small danger" type="button" data-deny="${esc(r.id)}">Deny</button>
      </div>
    </article>`).join('') : '<p class="hint">No pending requests.</p>';

  const myId = currentProfile()?.id;
  const stores = storeList || [];
  const storeName = (id) => stores.find((s) => String(s.id) === String(id))?.short_name || stores.find((s) => String(s.id) === String(id))?.name || '';
  // Local copies so the list and panel reflect saves without reloading the page.
  const roles = [...(roleRows || [])];
  const userStores = [...(storeRows || [])];
  const prefs = [...(prefRows || [])];
  const rows = () => profiles.map((p) => ({
    ...p,
    roles: rolesForProfile(p, roles),
    storeIds: userStores.filter((s) => s.user_id === p.id).map((s) => s.store_id),
  }));
  const prefFor = (r) => prefs.find((row) => row.user_id === r.id)
    || { shop_stage: r.roles.includes('shop'), approval_request: r.roles.includes('approver') || r.role === 'admin' };

  const storeSel = document.getElementById('ad-store');
  storeSel.insertAdjacentHTML('beforeend', stores.map((s) => `<option value="${esc(s.id)}">${esc(s.name)}</option>`).join(''));
  const filters = { text: '', role: '', store: '', status: '' };
  const loadErr = rErr || nErr || sErr || usErr;

  function chips(r) {
    const roleChips = r.roles.map((id) => `<span class="badge role">${esc(ROLES.find((x) => x.id === id)?.label || id)}</span>`).join('');
    const storeChips = r.roles.includes('admin')
      ? '<span class="badge store">All stores</span>'
      : r.storeIds.map((id) => `<span class="badge store">${esc(storeName(id))}</span>`).join('');
    const flags = userFlags(r).map((f) => `<span class="badge warn">${esc(f)}</span>`).join('');
    return `${roleChips}${storeChips}${flags}`;
  }

  function drawList() {
    const list = filterUsers(rows(), filters);
    document.getElementById('ad-count').textContent = `${list.length} of ${profiles.length} ${profiles.length === 1 ? 'user' : 'users'}`;
    staffEl.innerHTML = (loadErr ? `<p class="form-msg err">${esc(errText(loadErr))}</p>` : '') + (list.length ? `
      <ul class="adm-list">${list.map((r) => `
        <li><button type="button" class="adm-user" data-user="${esc(r.id)}">
          <span class="adm-user-main"><strong>${esc(displayName(r))}</strong>${r.full_name && r.email ? `<span class="meta">${esc(r.email)}</span>` : ''}</span>
          <span class="adm-user-chips">${chips(r)}</span>
          <span class="adm-user-go" aria-hidden="true">›</span>
        </button></li>`).join('')}</ul>` : '<p class="hint">No users match.</p>');
  }
  drawList();

  document.getElementById('ad-search').addEventListener('input', (e) => { filters.text = e.target.value; drawList(); });
  document.getElementById('ad-role').addEventListener('change', (e) => { filters.role = e.target.value; drawList(); });
  storeSel.addEventListener('change', (e) => { filters.store = e.target.value; drawList(); });
  document.getElementById('ad-status').addEventListener('change', (e) => { filters.status = e.target.value; drawList(); });

  // ---- User panel (drawer; full-screen sheet on phones) --------------------------------
  const drawer = document.getElementById('adm-drawer');
  const panel = drawer.querySelector('.adm-panel');
  const body = document.getElementById('adm-panel-body');
  let openId = null;
  let opener = null;

  // Roles are global; store access is separate. Admins see every store, so they get no boxes.
  const storeBoxes = (r) => {
    if (r.role === 'admin') return '<p class="hint roles">Stores: Admin sees every store.</p>';
    return `<fieldset class="roles" data-stores-for="${esc(r.id)}">
        <legend class="hint">Stores (what this person can see in Recon)</legend>
        ${stores.map((s) => `<label class="role-box"><input type="checkbox" data-store="${s.id}"${r.storeIds.includes(s.id) ? ' checked' : ''}> ${esc(s.name)}</label>`).join('')}
        <span class="roles-msg hint" role="status"></span>
      </fieldset>`;
  };
  function panelHtml(r) {
    const pref = prefFor(r);
    const statusText = r.status === 'approved' ? 'Approved' : r.status === 'pending' ? 'Pending approval' : 'Deactivated';
    return `
      <p class="ad-status"><span class="badge ${r.status === 'approved' ? 'cert' : 'warn'}">${esc(statusText)}</span></p>
      ${r.status === 'pending' ? `
      <div class="qactions">
        <button class="btn small primary" type="button" data-approve="${esc(r.id)}">Approve</button>
        <button class="btn small danger" type="button" data-deny="${esc(r.id)}">Deny</button>
      </div>` : ''}
      ${r.status === 'approved' ? `
      <fieldset class="roles" data-roles-for="${esc(r.id)}">
        <legend class="hint">Recon access (Admin includes Shop and Approver)</legend>
        ${ROLES.map((role) => `<label class="role-box"><input type="checkbox" data-role="${role.id}"${r.roles.includes(role.id) ? ' checked' : ''}${role.id === 'admin' && r.id === myId ? ' disabled title="You cannot remove your own Admin role."' : ''}> ${role.label}</label>`).join('')}
        <span class="roles-msg hint" role="status"></span>
      </fieldset>
      ${storeBoxes(r)}
      ${notifyBoxes(r.id, pref)}
      ${textPrefsForm(r.id, pref, carriers || [])}` : ''}
      ${r.status === 'approved' && r.role !== 'admin' ? `
      <div class="qactions adm-danger">
        <button class="btn small danger" type="button" data-off="${esc(r.id)}">Deactivate</button>
      </div>` : ''}`;
  }
  function drawPanel() {
    const r = rows().find((x) => x.id === openId);
    if (!r) return;
    document.getElementById('adm-panel-title').textContent = displayName(r);
    document.getElementById('adm-panel-sub').textContent = r.full_name && r.email ? r.email : '';
    body.innerHTML = panelHtml(r);
  }
  function openPanel(id, from) {
    openId = id;
    opener = from || null;
    drawPanel();
    drawer.hidden = false;
    document.body.classList.add('adm-lock');
    panel.focus();
  }
  function closePanel() {
    if (drawer.hidden) return;
    if (openId) rememberPanelPrefs();
    drawer.hidden = true;
    openId = null;
    document.body.classList.remove('adm-lock');
    drawList();
    if (opener && document.contains(opener)) opener.focus();
    opener = null;
  }
  drawer.addEventListener('click', (e) => { if (e.target.closest('[data-close]')) closePanel(); });
  document.addEventListener('keydown', (e) => {
    if (e.key === 'Escape' && !drawer.hidden && document.contains(drawer)) closePanel();
  });
  staffEl.addEventListener('click', (e) => {
    const b = e.target.closest('[data-user]');
    if (b) openPanel(b.dataset.user, b);
  });

  // Same save behavior as before: each change saves right away through the same RPCs.
  body.addEventListener('change', async (e) => {
    const sbox = e.target.closest('input[data-store]');
    if (sbox) {
      const swrap = sbox.closest('[data-stores-for]');
      const sboxes = [...swrap.querySelectorAll('input[data-store]')];
      const ids = sboxes.filter((b) => b.checked).map((b) => Number(b.dataset.store));
      const smsg = swrap.querySelector('.roles-msg');
      sboxes.forEach((b) => { b.disabled = true; });
      smsg.textContent = 'Saving…';
      const { error } = await adminSetStores(swrap.dataset.storesFor, ids);
      sboxes.forEach((b) => { b.disabled = false; });
      if (error) {
        sbox.checked = !sbox.checked;
        smsg.textContent = errText(error, 'Could not save.');
      } else {
        smsg.textContent = 'Saved';
        const uid = swrap.dataset.storesFor;
        for (let i = userStores.length - 1; i >= 0; i -= 1) if (userStores[i].user_id === uid) userStores.splice(i, 1);
        ids.forEach((id) => userStores.push({ user_id: uid, store_id: id }));
      }
      return;
    }
    const box = e.target.closest('input[data-role]');
    if (!box) return;
    const wrap = box.closest('[data-roles-for]');
    const boxes = [...wrap.querySelectorAll('input[data-role]')];
    const chosen = boxes.filter((b) => b.checked).map((b) => b.dataset.role);
    const msg = wrap.querySelector('.roles-msg');
    boxes.forEach((b) => { b.disabled = true; });
    msg.textContent = 'Saving…';
    const { error } = await adminSetRoles(wrap.dataset.rolesFor, chosen);
    boxes.forEach((b) => { b.disabled = b.dataset.role === 'admin' && wrap.dataset.rolesFor === myId; });
    if (error) {
      box.checked = !box.checked;
      msg.textContent = errText(error, 'Could not save.');
    } else {
      msg.textContent = 'Saved';
      const uid = wrap.dataset.rolesFor;
      for (let i = roles.length - 1; i >= 0; i -= 1) if (roles[i].user_id === uid) roles.splice(i, 1);
      chosen.filter((c) => c !== 'admin').forEach((c) => roles.push({ user_id: uid, role: c }));
      const prof = profiles.find((p) => p.id === uid);
      if (prof) prof.role = chosen.includes('admin') ? 'admin' : 'staff';
      // Redraw so the store boxes follow an Admin change, keeping the message.
      rememberPanelPrefs();
      drawPanel();
      const again = body.querySelector('[data-roles-for] .roles-msg');
      if (again) again.textContent = 'Saved';
    }
  });
  bindNotifyToggles(body);
  bindTextPrefs(body);
  // Keep the local prefs copy current so reopening the panel shows saved values.
  // A failed save reverts its checkbox (or shows an error), so when the panel
  // closes the fields on screen hold the saved values.
  const rememberPanelPrefs = () => {
    const nwrap = body.querySelector('[data-notify-for]');
    if (nwrap) {
      const boxes = [...nwrap.querySelectorAll('input[data-notify]')];
      rememberPrefs(nwrap.dataset.notifyFor, {
        shop_stage: boxes.find((b) => b.dataset.notify === 'shop_stage')?.checked === true,
        approval_request: boxes.find((b) => b.dataset.notify === 'approval_request')?.checked === true,
      });
    }
    const form = body.querySelector('form[data-text-for]');
    const tmsg = form?.querySelector('.roles-msg')?.textContent || '';
    if (form && tmsg === 'Saved') {
      rememberPrefs(form.dataset.textFor, {
        mobile_phone: normalizeMobile(form.elements.phone?.value || '') || null,
        sms_carrier: form.elements.carrier?.value || null,
        text_alerts: form.elements.text_alerts?.checked === true,
      });
    }
  };
  const rememberPrefs = (uid, patch) => {
    const row = prefs.find((x) => x.user_id === uid);
    if (row) Object.assign(row, patch);
    else prefs.push({ user_id: uid, ...patch });
  };

  if (qErr) quotesEl.innerHTML = `<p class="form-msg err">${esc(errText(qErr))}</p>`;
  else {
    document.getElementById('ad-quotes-count').textContent = quotes.length ? String(quotes.length) : '';
    quotesEl.innerHTML = quotes.length ? quotes.map((row) => {
      const staff = profiles.find((p) => p.id === row.staff_id);
      return `<article class="qrow">
        <div><strong>${esc(customerFirstName(row.customer_name) || row.customer_name)}</strong>
          <div class="meta">${esc(row.vehicle?.name || row.stock || 'Quote')} · ${esc(staff?.full_name || 'Staff')} · ${esc(formatSavedDate(row.created_at))}</div>
        </div>
        <div class="qactions">
          <button class="btn small" type="button" data-copy="${esc(row.slug)}">Copy quote link</button>
          <button class="btn small danger" type="button" data-qdel="${esc(row.id)}">Delete</button>
        </div>
      </article>`;
    }).join('') : '<p class="hint">No saved quotes yet.</p>';
  }

  root.addEventListener('click', async (e) => {
    const approve = e.target.closest('[data-approve]');
    const deny = e.target.closest('[data-deny]');
    const copy = e.target.closest('[data-copy]');
    const qdel = e.target.closest('[data-qdel]');
    if (approve) {
      const { error } = await adminSetStatus(approve.dataset.approve, 'approved');
      if (error) alert(errText(error)); else location.reload();
    }
    if (deny) {
      const { error } = await adminSetStatus(deny.dataset.deny, 'denied');
      if (error) alert(errText(error)); else location.reload();
    }
    if (copy) {
      const url = sharedQuoteUrl(copy.dataset.copy);
      try { await navigator.clipboard.writeText(url); copy.textContent = 'Copied'; }
      catch { prompt('Copy this link:', url); }
      setTimeout(() => { copy.textContent = 'Copy quote link'; }, 2000);
    }
    if (qdel) {
      if (!confirm('Delete this saved quote? The share link will stop working.')) return;
      const { error } = await deleteQuote(qdel.dataset.qdel);
      if (error) alert(errText(error)); else location.reload();
    }
  });
  // Deactivate, and approve/deny for a pending user opened from the list.
  drawer.addEventListener('click', async (e) => {
    const off = e.target.closest('[data-off]');
    if (off) {
      if (!confirm('Deactivate this staff account? They will no longer be able to save quotes.')) return;
      const { error } = await adminDeactivate(off.dataset.off);
      if (error) alert(errText(error)); else location.reload();
      return;
    }
    const approve = e.target.closest('[data-approve]');
    const deny = e.target.closest('[data-deny]');
    if (approve) {
      const { error } = await adminSetStatus(approve.dataset.approve, 'approved');
      if (error) alert(errText(error)); else location.reload();
    }
    if (deny) {
      const { error } = await adminSetStatus(deny.dataset.deny, 'denied');
      if (error) alert(errText(error)); else location.reload();
    }
  });
}
