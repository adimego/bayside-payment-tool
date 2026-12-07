import test from 'node:test';
import assert from 'node:assert/strict';
import {
  STAGES, nextStage, formatDuration, timeInStage, stageCounts, vehicleTitle, matchesSearch,
  boardVehicles, pendingCountMap, itemTotal, rolesForProfile, moveAction, describeEvent, formatEastern,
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

test('move action: only the first move is a button; the rest wait for approvals', () => {
  assert.equal(moveAction({ stage: 'New Arrival', canShop: true }).enabled, true);
  assert.equal(moveAction({ stage: 'New Arrival', canShop: false }).enabled, false);
  for (const stage of ['CDJR Shop', 'Pending Approval', 'CDJR Shop Approved', 'Frontline Ready']) {
    assert.equal(moveAction({ stage, canShop: true }).enabled, false);
  }
});

test('timeline wording', () => {
  assert.equal(describeEvent({ event_type: 'arrival' }), 'Arrived from the vAuto report');
  assert.equal(describeEvent({ event_type: 'arrival', actor_name: 'Jo' }), 'Jo added this vehicle');
  assert.equal(describeEvent({ event_type: 'move', actor_name: 'Jo', to_stage: 'CDJR Shop' }), 'Jo moved this unit to CDJR Shop');
  assert.equal(describeEvent({ event_type: 'wholesale', actor_name: 'Mo' }), 'Mo marked this unit Wholesale');
});

test('timestamps show in Eastern time', () => {
  assert.equal(formatEastern('2026-12-04T12:41:00Z'), 'Dec 4, 2026, 7:41 AM EST');
  assert.equal(formatEastern('nope'), '');
});
