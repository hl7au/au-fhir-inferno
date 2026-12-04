// Browser check (run with a Playwright install, against the compose stack): the owner's session page offers run controls; a viewer's page (same URL,
// no owner cookie) is in read-only mode with no run controls.
import { chromium } from 'playwright';
const base = 'http://localhost';
const suite = 'au_core_v300_preview1';
const browser = await chromium.launch();
const out = [];

const owner = await browser.newContext();
const op = await owner.newPage();
await op.goto(`${base}/suites/${suite}`);
// Landing page for the suite: create a session with the form (as a person does).
const resp = await op.request.post(`${base}/suites/${suite}`, { maxRedirects: 0 });
const sessionUrl = resp.headers()['location'].replace('http://localhost', base);
await op.goto(sessionUrl);
await op.waitForTimeout(6000);
await op.screenshot({ path: 'owner.png', fullPage: false });
const ownerRun = await op.locator('button:has-text("Run All Tests"), button[aria-label*="Run"], button:has-text("RUN")').count();
out.push(`owner url ${op.url()} run controls ${ownerRun}`);

const viewer = await browser.newContext();
const vp = await viewer.newPage();
await vp.goto(sessionUrl);
await vp.waitForTimeout(6000);
await vp.screenshot({ path: 'viewer.png', fullPage: false });
const viewerRun = await vp.locator('button:has-text("Run All Tests"), button[aria-label*="Run"], button:has-text("RUN")').count();
out.push(`viewer url ${vp.url()} run controls ${viewerRun}`);
console.log(out.join('\n'));
await browser.close();
