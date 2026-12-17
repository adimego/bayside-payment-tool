// The recon alert Edge Function must be email only: no carrier gateway sends.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';

const src = fs.readFileSync(new URL('../supabase/functions/notify-pending-approval/index.ts', import.meta.url), 'utf8');

test('notify-pending-approval has no text recipient logic', () => {
  assert.doesNotMatch(src, /gatewayRecipients|smsText|body\.texts/);
  assert.doesNotMatch(src, /smtp text failed/);
  // Only one kind of send remains: the email with Bcc recipients.
  assert.equal((src.match(/client\.send\(/g) || []).length, 1);
});

test('notify-pending-approval drops carrier gateway addresses from email recipients', () => {
  assert.match(src, /!isGatewayAddress\(e\)/);
  for (const d of ['vtext\\.com', 'tmomail\\.net', 'mms\\.cricketwireless\\.net']) assert.ok(src.includes(d), d);
});
