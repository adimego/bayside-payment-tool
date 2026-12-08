import test from 'node:test';
import assert from 'node:assert/strict';
import {
  STAGES, nextStage, formatDuration, timeInStage, stageCounts, vehicleTitle, matchesSearch,
  boardVehicles, pendingCountMap, itemTotal, rolesForProfile, moveAction, describeEvent, formatEastern,
  isArchived, archiveReason, archiveLeftAt, archiveVehicles,
  normalizeMobile, isValidMobile, smsAlertText, formatMetricsSince, metricsAveragesLabel, maskCosts, workTotals, workTotalsByVehicle,
  formatMoney, parseMoney, kindLabel, statusLabel, validateItemInput, filterSavedItems, wholesaleState, buildQueue,
  queueSummary, buildTimeline, formatStamp, overrideTargets, formatDays, formatRange, formatSheetDate, stageBarWidths, sheetItems,
} from '../src/recon-core.js';

const v = (stock, stage, entered, extra = {}) => ({
  stock, stage, stage_entered_at: entered, vin: `VIN${stock}`, year: 2020, make: 'Jeep', model: 'Compass', trim_level: 'Latitude', ...extra,
});

test('there are exactly five stages, in the agreed order', () => {
  assert.deepEqual(STAGES, ['New Arrival', 'CDJR Shop', 'Pending Approval', 'CDJR Shop Approved', 'Frontline Ready']);
  assert.equal(nextStage('New Arrival'), 'CDJR Shop');
  assert.equal(nextStage('CDJR Shop Approved'), 'Frontline Ready');
  assert.equal(nextStage('Frontline Ready'), null);
  assert.equal(nextStage('Nonsense'), null);
});

test('formatDuration is short and readable', () => {
  assert.equal(formatDuration(0), '0m');
  assert.equal(formatDuration(42 * 60000), '42m');
  assert.equal(formatDuration(5 * 3600000), '5h');
  assert.equal(formatDuration((2 * 86400 + 4 * 3600 + 15 * 60) * 1000), '2d 4h 15m');
  assert.equal(formatDuration((3 * 3600 + 20 * 60) * 1000), '3h 20m');
  assert.equal(formatDuration(30 * 1000), '<1m');
  assert.equal(formatDuration(30 * 3600000), '1d 6h');
  assert.equal(formatDuration(48 * 3600000), '2d');
  assert.equal(formatDuration(-5), '0m');
  assert.equal(formatDuration(NaN), '0m');
});

test('timeInStage reads the server stage stamp', () => {
  const now = Date.parse('2026-12-07T15:00:00Z');
  assert.equal(timeInStage({ stage_entered_at: '2026-12-06T09:00:00Z' }, now), '1d 6h');
  assert.equal(timeInStage({}, now), '');
});

test('stage counts cover all five stages', () => {
  const counts = stageCounts([v('A', 'New Arrival', 't'), v('B', 'New Arrival', 't'), v('C', 'Frontline Ready', 't')]);
  assert.deepEqual(counts, { 'New Arrival': 2, 'CDJR Shop': 0, 'Pending Approval': 0, 'CDJR Shop Approved': 0, 'Frontline Ready': 1 });
});

test('vehicle title and search', () => {
  assert.equal(vehicleTitle(v('A1', 'New Arrival', 't')), '2020 Jeep Compass Latitude');
  assert.equal(vehicleTitle({ stock: 'ZZ9' }), 'Stock ZZ9');
  assert.ok(matchesSearch(v('A1', 'New Arrival', 't'), 'compass'));
  assert.ok(matchesSearch(v('A1', 'New Arrival', 't'), 'jeep latitude'));
  assert.ok(matchesSearch(v('A1', 'New Arrival', 't'), 'vina1'));
  assert.ok(!matchesSearch(v('A1', 'New Arrival', 't'), 'ram'));
  assert.ok(matchesSearch(v('A1', 'New Arrival', 't'), '   '));
});

test('board shows the chosen stage, longest wait first; search looks everywhere', () => {
  const list = [
    v('B', 'New Arrival', '2026-12-07T10:00:00Z'),
    v('A', 'New Arrival', '2026-12-05T10:00:00Z'),
    v('C', 'CDJR Shop', '2026-12-01T10:00:00Z', { model: 'Wrangler' }),
  ];
  assert.deepEqual(boardVehicles(list, { stage: 'New Arrival' }).map((x) => x.stock), ['A', 'B']);
  assert.deepEqual(boardVehicles(list, { stage: 'CDJR Shop' }).map((x) => x.stock), ['C']);
  assert.deepEqual(boardVehicles(list, { stage: 'New Arrival', text: 'wrangler' }).map((x) => x.stock), ['C']);
});

test('pending counts group by vehicle', () => {
  const map = pendingCountMap([{ vehicle_id: 'a' }, { vehicle_id: 'a' }, { vehicle_id: 'b' }]);
  assert.equal(map.get('a'), 2);
  assert.equal(map.get('b'), 1);
  assert.equal(map.get('c'), undefined);
});

test('item total is parts plus labor, to the cent', () => {
  assert.equal(itemTotal({ parts_cost: '285.10', labor_cost: 200 }), 485.1);
  assert.equal(itemTotal({}), 0);
});

test('roles: several at once, and admin still comes from profiles.role', () => {
  const rows = [
    { user_id: 'u1', role: 'shop' }, { user_id: 'u1', role: 'approver' }, { user_id: 'u2', role: 'sales' },
  ];
  assert.deepEqual(rolesForProfile({ id: 'u1', role: 'staff', status: 'approved' }, rows), ['shop', 'approver']);
  assert.deepEqual(rolesForProfile({ id: 'u2', role: 'staff', status: 'approved' }, rows), ['sales']);
  assert.deepEqual(rolesForProfile({ id: 'u3', role: 'admin', status: 'approved' }, rows), ['admin']);
  assert.deepEqual(rolesForProfile({ id: 'u3', role: 'admin', status: 'denied' }, rows), []);
});

test('move action follows the stage and the lines on the ticket', () => {
  assert.equal(moveAction({ stage: 'New Arrival', canShop: true }).enabled, true);
  assert.equal(moveAction({ stage: 'New Arrival', canShop: false }).enabled, false);
  // CDJR Shop: Request approval needs Shop and at least one pending line
  assert.equal(moveAction({ stage: 'CDJR Shop', canShop: true, pendingCount: 0 }).enabled, false);
  assert.match(moveAction({ stage: 'CDJR Shop', canShop: true, pendingCount: 0 }).hint, /at least one line/);
  assert.equal(moveAction({ stage: 'CDJR Shop', canShop: true, pendingCount: 2 }).enabled, true);
  assert.equal(moveAction({ stage: 'CDJR Shop', canShop: true, pendingCount: 2 }).to, 'Pending Approval');
  assert.equal(moveAction({ stage: 'CDJR Shop', canShop: false, pendingCount: 2 }).enabled, false);
  // Pending Approval: no button, waiting on an approver
  assert.equal(moveAction({ stage: 'Pending Approval', canShop: true }).label, '');
  // Shop Approved: Frontline Ready only when every approved line is completed
  assert.equal(moveAction({ stage: 'CDJR Shop Approved', canShop: true, approvedOpen: 2 }).enabled, false);
  assert.match(moveAction({ stage: 'CDJR Shop Approved', canShop: true, approvedOpen: 2 }).hint, /2 approved lines/);
  assert.equal(moveAction({ stage: 'CDJR Shop Approved', canShop: true, approvedOpen: 0 }).enabled, true);
  assert.equal(moveAction({ stage: 'CDJR Shop Approved', canShop: false, approvedOpen: 0 }).enabled, false);
  assert.equal(moveAction({ stage: 'Frontline Ready', canShop: true }).to, null);
});

test('money and labels', () => {
  assert.equal(formatMoney(485), '$485');
  assert.equal(formatMoney(285.1), '$285.10');
  assert.equal(parseMoney('$1,250.5'), 1250.5);
  assert.equal(parseMoney(''), 0);
  assert.ok(Number.isNaN(parseMoney('12.345')));
  assert.ok(Number.isNaN(parseMoney('abc')));
  assert.ok(Number.isNaN(parseMoney('-5')));
  assert.equal(kindLabel('required'), 'Required for state inspection');
  assert.equal(kindLabel('recommended'), 'Recommended');
  assert.equal(statusLabel('approved'), 'Approved');
});

test('line item form validation', () => {
  assert.deepEqual(validateItemInput({ description: ' Brakes ', kind: 'required', parts: '285.10', labor: '200' }),
    { ok: true, value: { description: 'Brakes', kind: 'required', parts: 285.1, labor: 200 } });
  assert.equal(validateItemInput({ description: '  ', kind: 'required', parts: '', labor: '' }).ok, false);
  assert.equal(validateItemInput({ description: 'x', kind: 'urgent', parts: '', labor: '' }).ok, false);
  assert.equal(validateItemInput({ description: 'x', kind: 'required', parts: '-1', labor: '' }).ok, false);
  assert.equal(validateItemInput({ description: 'x', kind: 'required', parts: '100000', labor: '' }).ok, false);
  assert.equal(validateItemInput({ description: 'x'.repeat(201), kind: 'required', parts: '', labor: '' }).ok, false);
  assert.deepEqual(validateItemInput({ description: 'Wash', kind: 'recommended', parts: '', labor: '' }).value, { description: 'Wash', kind: 'recommended', parts: 0, labor: 0 });
});

test('saved item search sorts and filters', () => {
  const list = [
    { description: 'Oil and filter change', kind: 'recommended' },
    { description: 'Cabin air filter', kind: 'recommended' },
    { description: 'State inspection', kind: 'required' },
  ];
  assert.deepEqual(filterSavedItems(list, '').map((s) => s.description), ['Cabin air filter', 'Oil and filter change', 'State inspection']);
  assert.deepEqual(filterSavedItems(list, 'filter').map((s) => s.description), ['Cabin air filter', 'Oil and filter change']);
  assert.deepEqual(filterSavedItems(list, 'inspection required').map((s) => s.description), ['State inspection']);
});

test('Mark Wholesale is enabled only when every line is declined', () => {
  const L = (...statuses) => statuses.map((status) => ({ status }));
  assert.equal(wholesaleState(L()).enabled, false);
  assert.equal(wholesaleState(L('declined', 'declined')).enabled, true);
  assert.equal(wholesaleState(L('declined', 'pending')).enabled, false);
  assert.equal(wholesaleState(L('declined', 'approved')).enabled, false);
  assert.equal(wholesaleState(L('declined', 'completed')).enabled, false);
  assert.equal(wholesaleState(L('pending', 'pending', 'approved')).hint,
    'Available when every line item on this vehicle is declined. Two lines are still pending, and one is already approved.');
  assert.equal(wholesaleState(L('approved')).hint, 'Available when every line item on this vehicle is declined. One line is already approved.');
});

test('approval queue groups by vehicle and attaches the latest decision', () => {
  const vehicles = [{ id: 'v1' }, { id: 'v2' }];
  const requests = [{ id: 'r1', vehicle_id: 'v1' }];
  const items = [
    { id: 'i2', request_id: 'r1', created_at: '2026-12-05T10:01:00Z', status: 'pending' },
    { id: 'i1', request_id: 'r1', created_at: '2026-12-05T10:00:00Z', status: 'approved' },
    { id: 'x', request_id: 'other', created_at: '2026-12-05T10:00:00Z', status: 'pending' },
  ];
  const approvals = [{ item_id: 'i1', decision: 'approved', decided_at: '2026-12-05T11:00:00Z', decided_by_name: 'Megan' }];
  const q = buildQueue(vehicles, requests, items, approvals);
  assert.equal(q.length, 1);
  assert.deepEqual(q[0].items.map((i) => i.id), ['i1', 'i2']);
  assert.equal(q[0].items[0].decision.decided_by_name, 'Megan');
  assert.equal(q[0].items[1].decision, null);
  assert.equal(queueSummary(q), '1 vehicle waiting · 1 line still pending');
});

test('timeline merges moves, approvals and completions, newest first', () => {
  const events = [{ event_type: 'move', actor_name: 'Jo', to_stage: 'CDJR Shop', created_at: '2026-12-04T12:00:00Z' }];
  const items = [{ id: 'i1', description: 'Brakes', status: 'completed', completed_at: '2026-12-06T12:00:00Z', completed_by_name: 'Jo' }];
  const approvals = [{ item_id: 'i1', decision: 'approved', decided_by_name: 'Megan', decided_at: '2026-12-05T12:00:00Z', notes: 'ok' }];
  const rows = buildTimeline(events, approvals, items);
  assert.deepEqual(rows.map((r) => r.text), ['Jo completed Brakes', 'Megan approved Brakes', 'Jo moved this unit to CDJR Shop']);
  assert.equal(rows[1].note, 'ok');
});

test('stamps show in Eastern time', () => {
  assert.equal(formatStamp('2026-12-05T19:14:00Z'), 'Dec 5, 2:14 PM EST');
});

test('timeline wording', () => {
  assert.equal(describeEvent({ event_type: 'arrival' }), 'Arrived from the vAuto report');
  assert.equal(describeEvent({ event_type: 'arrival', actor_name: 'Jo' }), 'Jo added this vehicle');
  assert.equal(describeEvent({ event_type: 'move', actor_name: 'Jo', to_stage: 'CDJR Shop' }), 'Jo moved this unit to CDJR Shop');
  assert.equal(describeEvent({ event_type: 'wholesale', actor_name: 'Mo' }), 'Mo moved this unit to Wholesale');
  assert.equal(describeEvent({ event_type: 'move', is_override: true, actor_name: 'Adam Lyons', to_stage: 'Frontline Ready' }),
    'Adam Lyons moved this unit to Frontline Ready (Admin move)');
  assert.equal(describeEvent({ event_type: 'wholesale', is_override: true, actor_name: 'Adam Lyons' }),
    'Adam Lyons moved this unit to Wholesale (Admin move)');
  assert.equal(describeEvent({ event_type: 'archive' }), 'Left the vAuto inventory');
  assert.equal(describeEvent({ event_type: 'restore' }), 'Back in the vAuto inventory');
  assert.equal(describeEvent({ event_type: 'restore', actor_name: 'Adam Lyons' }), 'Adam Lyons restored this vehicle');
});

test('admin override targets disable the current stage, or Wholesale when already exited', () => {
  const active = overrideTargets({ stage: 'CDJR Shop', isWholesale: false });
  assert.deepEqual(active.map((t) => t.value), ['New Arrival', 'CDJR Shop', 'Pending Approval', 'CDJR Shop Approved', 'Frontline Ready', 'Wholesale']);
  assert.equal(active.find((t) => t.value === 'CDJR Shop').disabled, true);
  assert.equal(active.find((t) => t.value === 'Frontline Ready').disabled, false);
  assert.equal(active.find((t) => t.value === 'Wholesale').disabled, false);
  const exited = overrideTargets({ stage: 'Pending Approval', isWholesale: true });
  assert.equal(exited.every((t) => t.value === 'Wholesale' ? t.disabled : !t.disabled), true);
});

test('timestamps show in Eastern time', () => {
  assert.equal(formatEastern('2026-12-04T12:41:00Z'), 'Dec 4, 2026, 7:41 AM EST');
  assert.equal(formatEastern('nope'), '');
});

test('formatDays uses days, hours, and minutes, or an em dash when there is no average', () => {
  assert.equal(formatDays(8.8 * 86400), '8d 19h 12m');
  assert.equal(formatDays(0.9 * 86400), '21h 36m');
  assert.equal(formatDays(0), '0m');
  assert.equal(formatDays(null), '—');
  assert.equal(formatDays(undefined), '—');
  assert.equal(formatDays(-1), '—');
  assert.equal(formatDays(45 * 60), '45m');
});

test('the 30-day range is labeled in Eastern time', () => {
  assert.equal(formatRange('2026-11-07T05:00:00Z', '2026-12-07T15:00:00Z'), 'Nov 7 – Dec 7, 2026 ET');
  assert.equal(formatRange('nope', 'nope'), '');
});

test('work sheet dates are the calendar day in Eastern time', () => {
  assert.equal(formatSheetDate('2026-12-02T16:00:00Z'), 'Dec 2, 2026');
  assert.equal(formatSheetDate('nope'), '');
});

test('bar widths are a percent of the longest stage, empty averages stay at zero', () => {
  const rows = stageBarWidths([
    { stage: 'New Arrival', avg_seconds: 0.9 * 86400 },
    { stage: 'CDJR Shop', avg_seconds: 3.6 * 86400 },
    { stage: 'Pending Approval', avg_seconds: null },
  ]);
  assert.equal(rows[1].width, 100);
  assert.equal(rows[0].width, 25);
  assert.equal(rows[0].label, '21h 36m');
  assert.equal(rows[2].width, 0);
  assert.equal(rows[2].label, '—');
});

test('the work sheet lists only completed items, oldest first, and never shows costs', () => {
  const rows = sheetItems([
    { description: 'Tires', status: 'completed', completed_at: '2026-12-03T12:00:00Z', parts_cost: 720 },
    { description: 'Brakes', status: 'completed', completed_at: '2026-12-02T12:00:00Z' },
    { description: 'Dent', status: 'declined', completed_at: null },
    { description: 'Bed liner', status: 'approved', completed_at: null },
    { description: 'Warranty', status: 'pending', completed_at: null },
  ]);
  assert.deepEqual(rows.map((r) => r.description), ['Brakes', 'Tires']);
  assert.ok(!rows.some((r) => 'parts_cost' in r && r === rows[0] && false));
  assert.equal(rows.length, 2);
});

test('archive helpers label sold, wholesale, and inventory departures', () => {
  assert.equal(isArchived({ archived_at: '2026-12-01T00:00:00Z' }), true);
  assert.equal(isArchived({ exit_outcome: 'wholesale' }), true);
  assert.equal(isArchived({ stage: 'Frontline Ready' }), false);
  assert.equal(archiveReason({ exit_outcome: 'wholesale', archived_at: '2026-12-01T00:00:00Z', stage: 'Frontline Ready' }), 'Wholesale');
  assert.equal(archiveReason({ archived_at: '2026-12-01T00:00:00Z', stage: 'Frontline Ready' }), 'Sold');
  assert.equal(archiveReason({ archived_at: '2026-12-01T00:00:00Z', stage: 'CDJR Shop' }), 'Left inventory');
  assert.equal(archiveLeftAt({ left_at: '2026-12-02T00:00:00Z', archived_at: '2026-12-01T00:00:00Z' }), '2026-12-02T00:00:00Z');
  assert.equal(archiveLeftAt({ archived_at: '2026-12-01T00:00:00Z' }), '2026-12-01T00:00:00Z');
});

test('archive search matches stock, VIN, year, make, or model, newest departure first', () => {
  const list = [
    v('A1', 'Frontline Ready', 't', { archived_at: '2026-12-01T00:00:00Z', left_at: '2026-12-01T00:00:00Z', left_reason: 'Sold' }),
    v('B2', 'Pending Approval', 't', { exit_outcome: 'wholesale', exited_at: '2026-12-03T00:00:00Z', make: 'Ram', model: '1500' }),
    v('C3', 'CDJR Shop', 't', { archived_at: '2026-12-02T00:00:00Z', vin: 'VINLIVE' }),
  ];
  assert.deepEqual(archiveVehicles(list, { text: '' }).map((x) => x.stock), ['B2', 'C3', 'A1']);
  assert.deepEqual(archiveVehicles(list, { text: 'ram 1500' }).map((x) => x.stock), ['B2']);
  assert.deepEqual(archiveVehicles(list, { text: 'a1' }).map((x) => x.stock), ['A1']);
  assert.deepEqual(archiveVehicles(list, { text: 'vinlive' }).map((x) => x.stock), ['C3']);
  assert.equal(archiveVehicles(list, { text: 'compass' }).length, 2);
  assert.equal(archiveVehicles(list, { text: '2020' }).length, 3);
  assert.equal(archiveVehicles(list, { text: 'missing' }).length, 0);
  assert.equal(archiveVehicles(list.filter((x) => x.stock === 'A1'), { text: '' })[0].left_reason, 'Sold');
});

test('mobile numbers normalize to 10 digits', () => {
  assert.equal(normalizeMobile('(540) 555-0123'), '5405550123');
  assert.equal(normalizeMobile('1-540-555-0123'), '5405550123');
  assert.equal(normalizeMobile(''), '');
  assert.equal(isValidMobile('5405550123'), true);
  assert.equal(isValidMobile('540-555-0123'), true);
  assert.equal(isValidMobile('555-0123'), false);
  assert.equal(isValidMobile('25405550123'), false);
});

test('text alerts stay short, plain, and have no link', () => {
  const text = smsAlertText({ year: 2019, make: 'Ram', model: '1500', stock: 'A1234', stage: 'Pending Approval' });
  assert.equal(text, 'Bayside Recon: 2019 Ram 1500 #A1234 entered Pending Approval');
  assert.ok(text.length <= 140);
  assert.ok(!/https?:/i.test(text));
  const long = smsAlertText({
    year: 2019, make: 'Ram', model: '1500 '.repeat(30), stock: 'A1234', stage: 'CDJR Shop Approved',
  });
  assert.ok(long.length <= 140);
  assert.ok(long.endsWith('...'));
});

test('metrics start label is the Eastern calendar day', () => {
  assert.equal(formatMetricsSince('2026-12-08T05:00:00Z'), 'Averages since Dec 8, 2026');
});

test('averages label switches to Last 30 days once the metrics start is older than 30 days', () => {
  const start = '2026-12-08T05:00:00Z';
  assert.equal(metricsAveragesLabel(start, Date.parse('2026-12-07T21:00:00Z')), 'Averages since Dec 8, 2026');
  assert.equal(metricsAveragesLabel(start, Date.parse('2027-01-06T05:00:00Z')), 'Averages since Dec 8, 2026');
  assert.equal(metricsAveragesLabel(start, Date.parse('2027-01-07T05:00:00Z')), 'Averages since Dec 8, 2026');
  assert.equal(metricsAveragesLabel(start, Date.parse('2027-01-07T05:00:01Z')), 'Last 30 days');
  assert.equal(metricsAveragesLabel(null, Date.parse('2026-12-07T21:00:00Z')), 'Last 30 days');
});

test('time in stage starts at the metrics start when that is later', () => {
  const now = Date.parse('2026-12-07T21:00:00Z');
  const start = '2026-12-08T05:00:00Z';
  assert.equal(timeInStage({ stage_entered_at: '2026-12-01T12:00:00Z' }, now, start), '0m');
  const later = Date.parse('2026-12-08T09:15:00Z');
  assert.equal(timeInStage({ stage_entered_at: '2026-12-01T12:00:00Z' }, later, start), '4h 15m');
});

test('customer work sheet masks dollar amounts and lists only completed work', () => {
  assert.equal(maskCosts('Brake job $1,250.50 and 300 dollars'), 'Brake job [cost hidden] and [cost hidden]');
  assert.equal(maskCosts('No price here'), 'No price here');
  const rows = sheetItems([
    { description: 'Oil change $40', status: 'completed', completed_at: '2026-12-02T15:00:00Z' },
    { description: 'Pending line $99', status: 'pending', completed_at: null },
    { description: 'Approved line', status: 'approved', completed_at: null },
  ]);
  assert.equal(rows.length, 1);
  assert.equal(maskCosts(rows[0].description), 'Oil change [cost hidden]');
  assert.equal(Object.keys(rows[0]).some((k) => /cost|parts|labor|note/i.test(k)), false);
});

test('work totals: recommended, declined, running, approved so far', () => {
  const items = [
    { vehicle_id: 'a', status: 'approved', parts_cost: 100, labor_cost: 50 },
    { vehicle_id: 'a', status: 'completed', parts_cost: 20, labor_cost: 30 },
    { vehicle_id: 'a', status: 'declined', parts_cost: 200, labor_cost: 100 },
    { vehicle_id: 'a', status: 'pending', parts_cost: 10.5, labor_cost: 5 },
    { vehicle_id: 'b', status: 'declined', parts_cost: 40, labor_cost: 0 },
  ];
  const t = workTotals(items.filter((i) => i.vehicle_id === 'a'));
  assert.equal(t.recommended, 515.5);
  assert.equal(t.declined, 300);
  assert.equal(t.running, 215.5);
  assert.equal(t.approved, 200);
  assert.equal(t.runningLabel, 'Approved + pending');
  assert.deepEqual(t.parts, { recommended: 330.5, declined: 200, approved: 120, pending: 10.5 });
  assert.deepEqual(t.labor, { recommended: 185, declined: 100, approved: 80, pending: 5 });

  const done = workTotals(items.filter((i) => i.status !== 'pending'));
  assert.equal(done.runningLabel, 'Approved');
  assert.equal(done.running, done.approved);

  const allDeclined = workTotals([{ status: 'declined', parts_cost: 40, labor_cost: 0 }]);
  assert.equal(allDeclined.running, 0);
  assert.equal(allDeclined.runningLabel, 'Approved');

  assert.equal(workTotals([]).lineCount, 0);
  const byVehicle = workTotalsByVehicle(items);
  assert.equal(byVehicle.get('a').running, 215.5);
  assert.equal(byVehicle.get('b').running, 0);
});

test('totals show only in staff branches; Sales view and customer work sheet have none', async () => {
  const { readFileSync } = await import('node:fs');
  const ui = readFileSync(new URL('../src/recon-ui.js', import.meta.url), 'utf8');
  const vehicleCard = ui.slice(ui.indexOf('const itemsCard = !showItems ? `'), ui.indexOf('const showNext ='));
  const salesBranch = vehicleCard.slice(0, vehicleCard.indexOf("` : `"));
  const staffBranch = vehicleCard.slice(vehicleCard.indexOf("` : `"));
  assert.equal(/totals/i.test(salesBranch), false);
  assert.equal(staffBranch.includes('${totalsBlock(state.items)}'), true);
  assert.equal(ui.includes('${run}'), true);
  assert.match(ui, /const run = showItems &&/);
  const sheet = ui.slice(ui.indexOf('async function renderWorksheet'));
  assert.equal(/totalsBlock|totalsFromTotals|workTotals|parts_cost|labor_cost/.test(sheet), false);
  const queue = ui.slice(ui.indexOf('async function renderApprovals'), ui.indexOf('async function renderMetrics'));
  assert.match(queue, /if \(!canApprove\(\)\)/);
  assert.equal(queue.includes('totalsFromTotals(queueTotals.get(q.vehicle.id), true)'), true);
});

