import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';

const app = fs.readFileSync(new URL('../src/app.js', import.meta.url), 'utf8');

test('old #/recon routes redirect to the standalone Recon site', () => {
  assert.match(app, /const RECON_SITE_URL = 'https:\/\/adimego\.github\.io\/bayside-recon\/';/);
  assert.match(app, /if \(path !== '\/recon' && !path\.startsWith\('\/recon\/'\)\) return null;/);
  assert.match(app, /location\.replace\(reconTarget\);/);
  // The redirect keeps the sub-route and ?store= query.
  assert.match(app, /return RECON_SITE_URL \+ h;/);
});
