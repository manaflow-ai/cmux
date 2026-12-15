// Real-browser verification for the fast UI invariant harness: single Chromium boot, parallel pages,
// proving both that clean surfaces pass and that injected stacking-context occlusion, vertical CLS,
// scroll forced synchronous layouts, and runtime console/icon/i18n bugs are caught in real Chromium.
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser } from "playwright";
import { ALL_BUILTIN_SCENARIOS } from "../scripts/ui-invariants/scenarios";
import { runWithBrowser } from "../scripts/verify-ui-invariants";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("ui-invariants-browser.test.ts", async () => {
  setDefaultTimeout(60_000);
  if (!(await probeEngineOrSkip("ui-invariants-browser.test.ts", "chromium", chromium))) return;

  const webviewsRoot = path.resolve(import.meta.dir, "..");
  let browser: Browser | undefined;
  let browserLaunchMs = 0;

  beforeAll(async () => {
    const t0 = performance.now();
    browser = await chromium.launch({ headless: true });
    browserLaunchMs = Math.round(performance.now() - t0);
  });

  afterAll(async () => {
    await browser?.close();
  });

  describe("real-browser UI invariant verifier", () => {
    test("verifies all 4 built-in real-CSS invariant scenarios in parallel on one browser context", async () => {
      const report = await runWithBrowser(
        browser!,
        webviewsRoot,
        {
          concurrency: 4,
          scenarios: [...ALL_BUILTIN_SCENARIOS],
          injectBug: false,
        },
        browserLaunchMs,
      );
      expect(report.passed).toBe(true);
      expect(report.scenarios).toHaveLength(ALL_BUILTIN_SCENARIOS.length);
      for (const scenario of report.scenarios) {
        expect(scenario.violations).toEqual([]);
      }
      const scrollScenario = report.scenarios.find((s) => s.name === "scroll-120hz-zero-fsl");
      expect(scrollScenario?.metrics.scrollFrames).toBe(24);
      expect(scrollScenario?.metrics.forcedSyncLayouts).toBe(0);
    });

    test("catches real occlusion, vertical CLS jump, scroll FSL storm, and console/icon/i18n bugs", async () => {
      const report = await runWithBrowser(
        browser!,
        webviewsRoot,
        {
          concurrency: 4,
          scenarios: [...ALL_BUILTIN_SCENARIOS],
          injectBug: true,
        },
        browserLaunchMs,
      );
      expect(report.passed).toBe(false);

      const byName = new Map(report.scenarios.map((s) => [s.name, s]));
      expect(byName.get("floating-toolbar-non-occlusion")?.violations.some((v) => v.kind === "hit-test-occluded")).toBe(
        true,
      );
      expect(byName.get("status-transition-zero-cls")?.violations.some((v) => v.kind === "layout-shift")).toBe(true);
      expect(byName.get("scroll-120hz-zero-fsl")?.violations.some((v) => v.kind === "forced-sync-layout")).toBe(true);
      const hygieneKinds = new Set(byName.get("runtime-hygiene-and-icons")?.violations.map((v) => v.kind));
      expect(hygieneKinds.has("console-error")).toBe(true);
      expect(hygieneKinds.has("broken-media")).toBe(true);
      expect(hygieneKinds.has("i18n-leak")).toBe(true);
    });
  });
});
