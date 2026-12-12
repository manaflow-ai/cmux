#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 2 || $(uname -s) != Linux ]]; then
  echo 'Run on Linux with two build-pages-web.sh --out directories: onboarding-startup.sh BEFORE AFTER' >&2
  exit 2
fi
export BEFORE_PAGES="$(realpath "$1")" AFTER_PAGES="$(realpath "$2")"
export RECEIPTS="${FAST_CHECKS_OUT:-$PWD/artifacts}"
mkdir -p "$RECEIPTS"
cd webviews
bun - <<'JS'
import assert from 'node:assert/strict';
import { readFile, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { inflateRawSync } from 'node:zlib';
import { chromium } from 'playwright';
import { useSystemChrome } from './test/support/systemChrome.ts';

useSystemChrome(chromium);
const browser = await chromium.launch();
const rate = 6;
const samples = [];
const output = process.env.RECEIPTS;

async function measure(side, round) {
  const root = side === 'before' ? process.env.BEFORE_PAGES : process.env.AFTER_PAGES;
  const page = await browser.newPage({ viewport: { width: 1440, height: 900 }, locale: 'en-US' });
  const session = await page.context().newCDPSession(page);
  await session.send('Emulation.setCPUThrottlingRate', { rate });
  const errors = [];
  const scripts = new Map();
  page.on('pageerror', error => errors.push(error.message));
  await page.route('**/*', async route => {
    const url = new URL(route.request().url());
    const file = path.resolve(root, '.' + url.pathname);
    if (url.origin !== 'https://onboarding.test' || !file.startsWith(root + '/')) return route.abort();
    // The native page handler inflates packed shared scripts and styles on demand.
    const body = await readFile(file).catch(async error => {
      if (error.code !== 'ENOENT') throw error;
      if (!url.pathname.startsWith('/__shared/')) return null;
      const packed = await readFile(file + '.deflate').catch(error => {
        if (error.code !== 'ENOENT') throw error;
        return null;
      });
      return packed && inflateRawSync(packed);
    });
    if (!body) {
      errors.push(url.pathname);
      return route.fulfill({ status: 404 });
    }
    const type = { '.js': 'text/javascript', '.html': 'text/html', '.css': 'text/css' }[path.extname(file)];
    if (file.endsWith('.js')) scripts.set(url.pathname, body.byteLength);
    await route.fulfill({ body, contentType: type });
  });
  await page.addInitScript(() => {
    const state = {
      immersive: true, stageIndex: 0, stage: 'splash', surface: 'overlay', isExpandingFromSplash: false,
      splashRealWindowReady: true, splashAudioReady: true, memberName: 'Guest', isMuted: true,
      safeInsets: { top: 0, bottom: 0, left: 0, right: 0 }, showcaseRect: { x: 220, y: 140, width: 1000, height: 620 },
      beat: 1, tourCounter: '1 / 4', tourTitle: 'Live Tour', tourSubtitle: 'Explore your workspace',
    };
    let subscription;
    window.webkit = { messageHandlers: { cmuxPage: { async postMessage(message) {
      let value = {};
      if (message.t === 'sub') {
        value = { sub: message.id };
        if (message.stream === 'cmux.onboarding.changed') subscription = message.id;
      }
      if (message.op === 'cmux.onboarding.state') value = state;
      if (message.op === 'cmux.onboarding.immersive') {
        if (message.params.action === 'splashCtaReady') window.readyMs = performance.now();
        if (message.params.action === 'beginTourFromSplash') {
          window.__cmuxPageReceive({ t: 'ev', sub: subscription, seq: 1,
            data: { ...state, stageIndex: 1, stage: 'tour', surface: 'tourTop' } });
        }
      }
      return { t: 'ok', id: message.id, value };
    } } } };
  });
  try {
    await page.goto('https://onboarding.test/onboarding/index.html');
    await page.waitForFunction(() => window.readyMs && performance.getEntriesByName('first-contentful-paint').length);
    const timing = await page.evaluate(() => ({
      fcpMs: performance.getEntriesByName('first-contentful-paint')[0].startTime,
      readyMs: Math.round(window.readyMs),
    }));
    const jsBytes = [...scripts.values()].reduce((total, size) => total + size, 0);
    if (!round) {
      // The transparent overlay normally sits above a native window. Supply its
      // backdrop after measurement so white text is legible in both captures.
      await page.locator('#root').evaluate(root => {
        root.style.setProperty('background-color', '#20232a', 'important');
      });
      await page.screenshot({ path: `${output}/${side}-splash.png` });
    }
    await page.getByRole('button', { name: /Get Started/ }).click();
    const title = page.locator('.imm-tour-top .imm-tour-title');
    await title.waitFor({ state: 'visible' });
    await title.evaluate(element => Promise.all(element.getAnimations().map(animation => animation.finished)));
    const tourTitle = (await title.innerText()).trim();
    assert.ok(tourTitle);
    if (!round) await page.screenshot({ path: `${output}/${side}-tour.png` });
    assert.deepEqual(errors, []);
    const sample = { side, round, ...timing, jsBytes, tour: true, tourTitle };
    console.log(JSON.stringify(sample));
    samples.push(sample);
  } catch (error) {
    console.error(errors);
    await page.screenshot({ path: `${output}/${side}-failure.png` });
    throw error;
  } finally {
    await page.close();
  }
}

try {
  for (let round = 0; round < 5; round++) {
    for (const side of round % 2 ? ['after', 'before'] : ['before', 'after']) await measure(side, round);
  }
  const report = { browser: browser.version(), rate, samples };
  for (const side of ['before', 'after']) {
    const group = samples.filter(sample => sample.side === side);
    const median = key => group.map(sample => sample[key]).sort((first, second) => first - second)[2];
    report[side] = { fcpMs: median('fcpMs'), readyMs: median('readyMs'), jsBytes: median('jsBytes') };
  }
  console.log(JSON.stringify(report));
  await writeFile(`${output}/onboarding.json`, JSON.stringify(report, null, 2));
} finally {
  await browser.close();
}
JS
