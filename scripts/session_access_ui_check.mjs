// Browser check for session access control (run with a Playwright install).
//
//   BASE=http://localhost node scripts/session_access_ui_check.mjs
//
// 1. A browser creates a session with the suite form, as a person does, and gets the
//    owner cookie. Its session page offers run controls.
// 2. The owner's page starts a run through the browser's own fetch, so the request carries
//    the real Origin, Sec-Fetch-Site and cookie a browser sends: it must be accepted.
// 3. A second browser (no cookie) opening the same URL is put in read-only mode, has no
//    run controls, and the same fetch from its page is refused with 403.
//
// Inputs are fake values only. Never point this at production.
import { chromium } from 'playwright';

const base = process.env.BASE || 'http://localhost';
if (/inferno\.hl7\.org\.au/.test(base)) throw new Error('not against production');
const suite = 'au_core_v300_preview1';
const group = `${suite}-${suite}_fhir_api-au_core_v030_ballot_capability_statement`;
const inputs = [
  { name: 'url', value: 'https://fhir.hl7.org.au/aucore/fhir/DEFAULT' },
  { name: 'patient_ids', value: 'baratz-toni' },
  { name: 'header_name', value: 'X-Vendor-Key' },
  { name: 'header_value', value: 'ui-check-fake-header-value-0001' },
];
const runControls = 'button:has-text("Run All Tests"), button[aria-label*="Run"], button:has-text("RUN")';
const browser = await chromium.launch();
const out = [];
let failed = false;
const check = (label, ok, detail = '') => {
  out.push(`${ok ? 'PASS' : 'FAIL'}  ${label}${detail ? `  (${detail})` : ''}`);
  if (!ok) failed = true;
};

// The page's own fetch: same origin, browser-set headers, cookies included.
const startRun = (page, sessionId) => page.evaluate(async ({ sessionId, group, inputs }) => {
  const r = await fetch('/suites/api/test_runs', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ test_session_id: sessionId, test_group_id: group, inputs }),
  });
  return { status: r.status, body: await r.text() };
}, { sessionId, group, inputs });

const owner = await browser.newContext();
const op = await owner.newPage();
// The suite path serves the kit landing page here, so post the suite form directly; the
// page's request context shares the browser's cookie jar, so the owner cookie lands there.
const created = await op.request.post(`${base}/suites/${suite}`, { maxRedirects: 0 });
await op.goto(new URL(created.headers()['location'], base).toString());
const sessionUrl = op.url().split('#')[0];
const sessionId = sessionUrl.split('/').pop();
await op.waitForTimeout(6000);
await op.screenshot({ path: 'ui-owner.png' });
const cookies = (await owner.cookies()).map((c) => c.name);
check('owner: browser received the owner cookie', cookies.some((n) => n.endsWith('inferno_session_keys')), cookies.join(','));
check('owner: session page has run controls', (await op.locator(runControls).count()) > 0);
const ownerRun = await startRun(op, sessionId);
check('owner: run started from the page is accepted', ownerRun.status === 200, `HTTP ${ownerRun.status}`);
if (ownerRun.status === 200) {
  const runId = JSON.parse(ownerRun.body).id;
  await op.evaluate((id) => fetch(`/suites/api/test_runs/${id}`, { method: 'DELETE' }), runId);
}

const viewer = await browser.newContext();
const vp = await viewer.newPage();
await vp.goto(sessionUrl);
await vp.waitForTimeout(6000);
await vp.screenshot({ path: 'ui-viewer.png' });
check('viewer: page switched to read-only (/view)', vp.url().endsWith('/view'), vp.url());
check('viewer: no run controls', (await vp.locator(runControls).count()) === 0);
const banner = await vp.locator('#inferno-view-only-banner').innerText().catch(() => '');
check('viewer: banner says why the page is read-only', banner.includes('did not create this test session'));
check('owner: no read-only banner', (await op.locator('#inferno-view-only-banner').count()) === 0);
const viewerRun = await startRun(vp, sessionId);
check('viewer: run started from the page is refused', viewerRun.status === 403, `HTTP ${viewerRun.status}`);

console.log(`base ${base}\nsession ${sessionId}\n${out.join('\n')}`);
await browser.close();
process.exit(failed ? 1 : 0);
