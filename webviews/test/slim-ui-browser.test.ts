// cmux-web-test-timeout: 300
// Real Playwright browser smoke test for `bun run slim-ui`:
//   1. Runs every built-in scenario (`steer-send`, `markdown-emphasis`, `annotation-newlines`,
//      `narrow-hat`, `subagent-stream`) and raw `.ndjson` slice replay through the real
//      `acpmux-preview` + `direct.ts` React tree, asserting 0 row remounts, 0 blank/flash frames,
//      0 layout jolts, and valid frame-strip screenshots (`before.png`, `during.png`, `after.png`).
//   2. Proves via synthetic fault injection that `slim-ui` actually catches a DOM row remount, a
//      blank/flash frame, and a layout jolt instead of silently passing.
//
// Run on the fleet:
//   cmux-ci test --setup playwright -- 'cd webviews && CMUX_BROWSER_TESTS=1 bun test test/slim-ui-browser.test.ts'
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { chromium, webkit, type Browser, type BrowserType } from "playwright";
import { runSlimUiCheck, WEBVIEWS_ROOT } from "../scripts/agent-pane/slim-ui";
import { SLIM_SCENARIO_IDS } from "../scripts/agent-pane/slim-ui/scenarios";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("slim-ui-browser.test.ts", async () => {
  setDefaultTimeout(240_000);

  const engines: Array<["chromium" | "webkit", BrowserType]> = [];
  for (const entry of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as Array<["chromium" | "webkit", BrowserType]>) {
    try {
      await (await entry[1].launch({ headless: true })).close();
      engines.push(entry);
    } catch {
      console.warn(`slim-ui-browser: skipping ${entry[0]}`);
    }
  }
  if (engines.length === 0) {
    describe.skip("slim-ui browser smoke", () => test("no browser engine available", () => {}));
    return;
  }

  const primary = engines[0]!;
  let primaryBrowser!: Browser;
  let webkitBrowser: Browser | undefined;
  const tempDirs: string[] = [];

  const makeOut = (label: string) => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), `cmux-slim-ui-smoke-${label}-`));
    tempDirs.push(dir);
    return dir;
  };

  beforeAll(async () => {
    primaryBrowser = await primary[1].launch({ headless: true });
    const webkitEntry = engines.find(([name]) => name === "webkit");
    if (webkitEntry && webkitEntry[0] !== primary[0]) {
      webkitBrowser = await webkitEntry[1].launch({ headless: true });
    }
  });

  afterAll(async () => {
    await primaryBrowser?.close();
    await webkitBrowser?.close();
    for (const dir of tempDirs) fs.rmSync(dir, { recursive: true, force: true });
  });

  for (const fixture of SLIM_SCENARIO_IDS) {
    test(`${primary[0]}: scenario "${fixture}" passes with 0 remounts, 0 blank frames, 0 jolts, and screenshots`, async () => {
      const out = makeOut(fixture);
      const report = await runSlimUiCheck({
        fixture,
        out,
        browser: primary[0],
        theme: "dark",
        noCache: false,
        json: false,
        browserInstance: primaryBrowser,
      });

      expect(report.failures).toEqual([]);
      expect(report.passed).toBe(true);
      expect(report.metrics.framesObserved).toBeGreaterThan(0);
      expect(report.metrics.rowRemounts).toEqual([]);
      expect(report.metrics.blankFrames).toEqual([]);
      expect(report.metrics.layoutJolts).toEqual([]);

      for (const shot of [
        report.artifacts.before,
        report.artifacts.during,
        report.artifacts.after,
        report.artifacts.report,
      ]) {
        expect(fs.existsSync(shot)).toBe(true);
        expect(fs.statSync(shot).size).toBeGreaterThan(100);
      }
    });
  }

  test(`${primary[0]}: raw .ndjson event slice replays cleanly through direct.ts`, async () => {
    const eventsPath = path.join(
      WEBVIEWS_ROOT,
      "src/agent-session/acpmux-preview/fixtures/agent-session-events.ndjson",
    );
    const report = await runSlimUiCheck({
      events: eventsPath,
      slice: "1..25",
      out: makeOut("ndjson-slice"),
      browser: primary[0],
      theme: "dark",
      noCache: false,
      json: false,
      browserInstance: primaryBrowser,
    });

    expect(report.failures).toEqual([]);
    expect(report.passed).toBe(true);
    expect(report.metrics.rowRemounts).toEqual([]);
    expect(report.metrics.blankFrames).toEqual([]);
    expect(report.metrics.layoutJolts).toEqual([]);
  });

  test(`${primary[0]}: catches synthetic row remount, blank/flash frame, and layout jolt`, async () => {
    const remountReport = await runSlimUiCheck({
      fixture: "markdown-emphasis",
      out: makeOut("fault-remount"),
      browser: primary[0],
      theme: "dark",
      noCache: false,
      json: false,
      browserInstance: primaryBrowser,
      injectFault: "row-remount",
    });
    expect(remountReport.passed).toBe(false);
    expect(remountReport.metrics.rowRemounts.length).toBeGreaterThan(0);

    const blankReport = await runSlimUiCheck({
      fixture: "markdown-emphasis",
      out: makeOut("fault-blank"),
      browser: primary[0],
      theme: "dark",
      noCache: false,
      json: false,
      browserInstance: primaryBrowser,
      injectFault: "blank-frame",
    });
    expect(blankReport.passed).toBe(false);
    expect(blankReport.metrics.blankFrames.length).toBeGreaterThan(0);

    const joltReport = await runSlimUiCheck({
      fixture: "markdown-emphasis",
      out: makeOut("fault-jolt"),
      browser: primary[0],
      theme: "dark",
      noCache: false,
      json: false,
      browserInstance: primaryBrowser,
      injectFault: "layout-jolt",
    });
    expect(joltReport.passed).toBe(false);
    expect(joltReport.metrics.layoutJolts.length).toBeGreaterThan(0);
  });

  if (engines.some(([name]) => name === "webkit")) {
    test("webkit: steer-send fast-check runs cleanly on WebKit too", async () => {
      const report = await runSlimUiCheck({
        fixture: "steer-send",
        out: makeOut("webkit-steer"),
        browser: "webkit",
        theme: "dark",
        noCache: false,
        json: false,
        browserInstance: webkitBrowser,
      });

      expect(report.failures).toEqual([]);
      expect(report.passed).toBe(true);
      expect(report.metrics.rowRemounts).toEqual([]);
      expect(report.metrics.blankFrames).toEqual([]);
      expect(report.metrics.layoutJolts).toEqual([]);
    });
  }
});
