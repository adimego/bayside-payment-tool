import test from 'node:test';
import assert from 'node:assert/strict';
import {
  stageLabel, storeText, vehicleHash, resolveStoreChoice, storeOptions, inStore, storeAddressLines,
  moveAction, STAGES, boardVehicles, stageCounts,
} from '../src/recon-core.js';

const VA = { id: 1, code: 'cdjr-va', name: 'Bayside CDJR VA', short_name: 'CDJR VA', address: '16045 James Madison Pkwy\nKing George, VA 22485', phone: '(540) 775-2277' };
const FORD = { id: 2, code: 'ford', name: 'Bayside Ford', short_name: 'Ford', address: null };
const KIA = { id: 3, code: 'kia', name: 'Bayside KIA', short_name: 'KIA' };

test('stage keys never change, only labels', () => {
  assert.deepEqual(STAGES, ['New Arrival', 'CDJR Shop', 'Pending Approval', 'CDJR Shop Approved', 'Frontline Ready']);
  assert.equal(stageLabel('CDJR Shop', VA), 'CDJR VA Shop');
  assert.equal(stageLabel('CDJR Shop', FORD), 'Ford Shop');
  assert.equal(stageLabel('CDJR Shop Approved', KIA), 'KIA Shop Approved');
  assert.equal(stageLabel('Pending Approval', FORD), 'Pending Approval');
  assert.equal(stageLabel('New Arrival', null), 'New Arrival');
});

test('All stores view uses the neutral Shop label', () => {
  assert.equal(stageLabel('CDJR Shop', null), 'Shop');
  assert.equal(stageLabel('CDJR Shop Approved', undefined), 'Shop Approved');
  assert.equal(storeText('Move to CDJR Shop', null), 'Move to Shop');
});

test('storeText swaps the shop name inside sentences', () => {
  assert.equal(storeText('Move to CDJR Shop', FORD), 'Move to Ford Shop');
  assert.equal(storeText('Moved from CDJR Shop Approved to Frontline Ready', KIA), 'Moved from KIA Shop Approved to Frontline Ready');
  assert.equal(storeText(null, FORD), '');
  assert.equal(storeText('Waiting on an Approver.', FORD), 'Waiting on an Approver.');
});

test('moveAction labels read per store', () => {
  const act = moveAction({ stage: 'New Arrival', canShop: true, pendingCount: 0, approvedOpen: 0 });
  assert.equal(act.to, 'CDJR Shop');
  assert.equal(storeText(act.label, FORD), 'Move to Ford Shop');
});

test('vehicle links carry the store except for CDJR VA', () => {
  const stores = [VA, FORD];
  assert.equal(vehicleHash({ stock: 'A1', store_id: 1 }, stores), '#/recon/vehicle/A1');
  assert.equal(vehicleHash({ stock: 'A1', store_id: 2 }, stores), '#/recon/vehicle/A1?store=ford');
  assert.equal(vehicleHash({ stock: 'A 1', store_id: 2 }, stores, '/sheet'), '#/recon/vehicle/A%201/sheet?store=ford');
  assert.equal(vehicleHash({ stock: 'A1', store_id: 9 }, stores), '#/recon/vehicle/A1');
  assert.equal(vehicleHash({ stock: 'A1', store_id: 1 }, [], '/saved'), '#/recon/vehicle/A1/saved');
});

test('store choice: saved choice wins when still allowed', () => {
  assert.equal(resolveStoreChoice([VA, FORD], 'ford', false), 'ford');
  assert.equal(resolveStoreChoice([VA, FORD], 'kia', false), 'cdjr-va');
  assert.equal(resolveStoreChoice([FORD], 'cdjr-va', false), 'ford');
  assert.equal(resolveStoreChoice([], 'ford', false), '');
});

test('All stores is for admins with more than one store', () => {
  assert.equal(resolveStoreChoice([VA, FORD], 'all', true), 'all');
  assert.equal(resolveStoreChoice([VA, FORD], 'all', false), 'cdjr-va');
  assert.equal(resolveStoreChoice([VA], 'all', true), 'cdjr-va');
  assert.deepEqual(storeOptions([VA, FORD, KIA], true).map((o) => o.value), ['cdjr-va', 'ford', 'kia', 'all']);
  assert.deepEqual(storeOptions([VA, FORD], false).map((o) => o.value), ['cdjr-va', 'ford']);
  assert.deepEqual(storeOptions([VA], true).map((o) => o.value), ['cdjr-va']);
});

test('board filtering by store keeps stores apart, including duplicate stock numbers', () => {
  const now = Date.now();
  const vs = [
    { id: 'a', stock: 'X1', store_id: 1, stage: 'CDJR Shop', stage_entered_at: new Date(now).toISOString() },
    { id: 'b', stock: 'X1', store_id: 2, stage: 'CDJR Shop', stage_entered_at: new Date(now).toISOString() },
    { id: 'c', stock: 'Y2', store_id: 2, stage: 'New Arrival', stage_entered_at: new Date(now).toISOString() },
  ];
  const ford = vs.filter((x) => inStore(x, 2));
  assert.equal(ford.length, 2);
  assert.equal(stageCounts(ford)['CDJR Shop'], 1);
  assert.deepEqual(boardVehicles(ford, { stage: 'CDJR Shop' }).map((x) => x.id), ['b']);
  assert.equal(vs.filter((x) => inStore(x, 1)).length, 1);
  assert.equal(vs.filter((x) => inStore(x, null)).length, 3);
});

test('work sheet address lines', () => {
  assert.deepEqual(storeAddressLines(VA), ['16045 James Madison Pkwy', 'King George, VA 22485']);
  assert.deepEqual(storeAddressLines(FORD), []);
  assert.deepEqual(storeAddressLines(null), []);
});
