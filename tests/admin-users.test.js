import test from 'node:test';
import assert from 'node:assert/strict';
import { displayName, filterUsers, userFlags } from '../src/admin-users.js';

const users = [
  { id: '1', full_name: 'Zed Brown', email: 'zed@bayside.test', status: 'approved', roles: ['shop'], storeIds: [1] },
  { id: '2', full_name: 'amy Adams', email: 'amy@bayside.test', status: 'approved', roles: ['approver'], storeIds: [2] },
  { id: '3', full_name: '', email: 'noname@bayside.test', status: 'approved', roles: [], storeIds: [] },
  { id: '4', full_name: 'Adam Lyons', email: 'adam@bayside.test', status: 'approved', roles: ['admin'], storeIds: [] },
  { id: '5', full_name: 'Pat Pending', email: 'pat@bayside.test', status: 'pending', roles: [], storeIds: [] },
];

test('display name falls back to email', () => {
  assert.equal(displayName(users[0]), 'Zed Brown');
  assert.equal(displayName(users[2]), 'noname@bayside.test');
});

test('list is sorted by name, case-insensitive', () => {
  assert.deepEqual(filterUsers(users).map((u) => u.id), ['4', '2', '3', '5', '1']);
});

test('search matches name or email', () => {
  assert.deepEqual(filterUsers(users, { text: 'ADAM' }).map((u) => u.id), ['4', '2']);
  assert.deepEqual(filterUsers(users, { text: 'noname@' }).map((u) => u.id), ['3']);
  assert.deepEqual(filterUsers(users, { text: 'zzz' }), []);
});

test('role filter, including users with no role', () => {
  assert.deepEqual(filterUsers(users, { role: 'shop' }).map((u) => u.id), ['1']);
  assert.deepEqual(filterUsers(users, { role: 'none' }).map((u) => u.id), ['3', '5']);
});

test('store filter treats admins as every store', () => {
  assert.deepEqual(filterUsers(users, { store: '2' }).map((u) => u.id), ['4', '2']);
  assert.deepEqual(filterUsers(users, { store: 'none' }).map((u) => u.id), ['3', '5']);
});

test('status filter combines with search', () => {
  assert.deepEqual(filterUsers(users, { status: 'pending' }).map((u) => u.id), ['5']);
  assert.deepEqual(filterUsers(users, { status: 'approved', text: 'zed' }).map((u) => u.id), ['1']);
});

test('status flags', () => {
  assert.deepEqual(userFlags(users[2]), ['No role']);
  assert.deepEqual(userFlags({ status: 'approved', roles: ['sales'], storeIds: [] }), ['No store assigned']);
  assert.deepEqual(userFlags(users[3]), []);
  assert.deepEqual(userFlags(users[4]), ['Pending approval']);
  assert.deepEqual(userFlags({ status: 'denied', roles: [], storeIds: [] }), ['Deactivated']);
});
