#!/usr/bin/env node
/**
 * AetherForge — automated browser smoke test
 * ---------------------------------------------------------------------------
 * Serves the repo over HTTP, drives index.html with Playwright and asserts the
 * things a reviewer would notice in the first 30 seconds:
 *
 *   1. the WebGL2 context initialises and the relic mesh is built
 *   2. zero console errors and zero failed network requests
 *   3. the client's Keccak-256 mirror of `AetherRelic721.powerOf()` is exact
 *   4. the frame loop is actually advancing (FPS > 0, draw calls > 0)
 *   5. screenshots at Common / Rare / Mythic / Holo on desktop + mobile
 *
 * Run:  npm run test:smoke          (after `npm install`)
 * CI-friendly: exits non-zero on the first failed assertion.
 */

import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const OUT = path.join(ROOT, 'artifacts', 'screenshots');
const PORT = Number(process.env.SMOKE_PORT || 4173);

const MIME = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript', '.mjs': 'text/javascript', '.json': 'application/json', '.svg': 'image/svg+xml', '.png': 'image/png' };

const failures = [];
const check = (ok, label, detail) => {
  console.log(`${ok ? '  ok  ' : ' FAIL '} ${label}${detail ? '  — ' + detail : ''}`);
  if (!ok) failures.push(label + (detail ? ': ' + detail : ''));
};

/* ---------------------------------------------------------- static server */
const server = http.createServer((req, res) => {
  const rel = decodeURIComponent(new URL(req.url, 'http://x').pathname);
  const file = path.join(ROOT, rel === '/' ? 'index.html' : rel);
  if (!file.startsWith(ROOT) || !fs.existsSync(file) || fs.statSync(file).isDirectory()) {
    res.writeHead(404); return res.end('not found');
  }
  res.writeHead(200, { 'content-type': MIME[path.extname(file)] || 'application/octet-stream' });
  fs.createReadStream(file).pipe(res);
});

/* --------------------------------------------------------------- the run */
async function main() {
  let chromium;
  try {
    ({ chromium } = await import('playwright'));
  } catch {
    console.error('playwright is not installed. Run:  npm install && npx playwright install chromium');
    process.exit(2);
  }

  fs.mkdirSync(OUT, { recursive: true });
  await new Promise(r => server.listen(PORT, r));
  console.log(`\nAetherForge smoke test — serving ${ROOT} on http://127.0.0.1:${PORT}\n`);

  const browser = await chromium.launch({
    args: ['--use-gl=angle', '--use-angle=swiftshader', '--enable-unsafe-swiftshader', '--no-sandbox']
  });

  const viewports = [
    { name: 'desktop', width: 1440, height: 900 },
    { name: 'mobile', width: 390, height: 844, isMobile: true, hasTouch: true }
  ];

  for (const vp of viewports) {
    const context = await browser.newContext({
      viewport: { width: vp.width, height: vp.height },
      deviceScaleFactor: 2,
      hasTouch: !!vp.hasTouch,
      isMobile: !!vp.isMobile
    });
    const page = await context.newPage();

    const consoleErrors = [];
    const failedRequests = [];
    page.on('console', m => { if (m.type() === 'error') consoleErrors.push(m.text()); });
    page.on('pageerror', e => consoleErrors.push('pageerror: ' + e.message));
    page.on('requestfailed', r => failedRequests.push(`${r.url()} (${r.failure()?.errorText})`));
    page.on('response', r => { if (r.status() >= 400) failedRequests.push(`${r.url()} -> HTTP ${r.status()}`); });

    console.log(`[${vp.name} ${vp.width}x${vp.height}]`);
    await page.goto(`http://127.0.0.1:${PORT}/index.html`, { waitUntil: 'load' });
    await page.waitForFunction(() => window.AetherForge && window.AetherForge.ready(), null, { timeout: 20000 });
    await page.waitForTimeout(2500);

    const boot = await page.evaluate(() => ({
      fatal: document.getElementById('fatal').classList.contains('show'),
      fatalDetail: document.getElementById('fatalDetail').textContent,
      fps: Number(document.getElementById('hudFps').textContent),
      draws: Number(document.getElementById('hudDraws').textContent),
      tier: document.getElementById('hudTier').textContent
    }));

    check(!boot.fatal, 'WebGL2 context + shaders compiled', boot.fatalDetail);
    check(boot.draws > 0, 'draw calls issued', 'draws=' + boot.draws);
    check(boot.fps > 0, 'frame loop advancing', 'fps=' + boot.fps);
    check(boot.tier === 'Common', 'boots into Tier 1 Demo Mode', boot.tier);

    // The client mirrors AetherRelic721.powerOf() through its own Keccak-256.
    // Expectations verified against a live Anvil deployment:
    //   cast call <relic> 'powerOf(uint256)(uint256)' <id>  ->  231 / 411
    const power = await page.evaluate(() =>
      window.AetherForge.powerOf('828927513140', 1, [0, 0, 0, 0]));
    check(power === '231', 'Keccak-256 power math matches the chain', 'got ' + power);

    const socketed = await page.evaluate(() =>
      window.AetherForge.powerOf('828927513140', 1, [1, 5, 0, 0]));
    check(socketed === '411', 'socket bonuses are additive (+40 +140)', 'got ' + socketed);

    const shots = [
      { tier: 1, holo: false, label: 'common' },
      { tier: 3, holo: false, label: 'rare' },
      { tier: 5, holo: false, label: 'mythic' },
      { tier: 5, holo: true, label: 'holographic' }
    ];
    for (const shot of shots) {
      await page.evaluate(t => window.AetherForge.setTier(t), shot.tier);
      await page.evaluate(h => window.AetherForge.setHolo(h), shot.holo);
      await page.waitForTimeout(2200);
      // JPEG, not PNG: the composite pass adds film grain, which makes PNG
      // effectively incompressible (5 MB a frame) for no visible gain.
      const file = path.join(OUT, `${vp.name}-${shot.label}.jpg`);
      await page.screenshot({ path: file, type: 'jpeg', quality: 82 });
      console.log(`       captured ${path.relative(ROOT, file)}`);
    }

    check(consoleErrors.length === 0, 'zero console errors', consoleErrors.join(' | '));
    check(failedRequests.length === 0, 'zero failed network requests', failedRequests.join(' | '));

    await context.close();
    console.log('');
  }

  await browser.close();
  server.close();

  if (failures.length) {
    console.error(`\n${failures.length} check(s) failed:\n  - ${failures.join('\n  - ')}\n`);
    process.exit(1);
  }
  console.log(`All checks passed. Screenshots in ${path.relative(ROOT, OUT)}/\n`);
  process.exit(0);
}

main().catch(err => { console.error(err); server.close(); process.exit(1); });
