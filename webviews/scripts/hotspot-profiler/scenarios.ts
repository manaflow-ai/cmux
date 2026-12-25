// l10n-allow-file: developer profiling CLI real-browser scenario drivers, not shipped UI.
import type { Browser, BrowserContext, CDPSession, Page } from "playwright";
import { analyzeScenarioProfile, computePerformanceDelta, type SourceLocationResolver } from "./analyze";
import type {
  CdpCpuProfile,
  CdpPerformanceMetric,
  HotspotScenarioName,
  ScenarioProfileReport,
  TimelineTraceEvent,
} from "./types";

export type ScenarioRunOptions = {
  baseUrl: string;
  turns: number;
  durationMs: number;
  trace: boolean;
  resolve: SourceLocationResolver;
};

export type PreparedScenarioPage = {
  scenario: HotspotScenarioName;
  context: BrowserContext;
  page: Page;
};

async function openSeededPane(page: Page, baseUrl: string, turns: number): Promise<void> {
  await page.addInitScript(() => {
    const mock = globalThis as { cmuxAcpmuxMockListSize?: number; cmuxAcpmuxMockPaged?: boolean };
    mock.cmuxAcpmuxMockListSize = 120;
    mock.cmuxAcpmuxMockPaged = true;
  });
  await page.goto(`${baseUrl}/?mock`, { waitUntil: "domcontentloaded", timeout: 60_000 });
  await page.waitForFunction(() => "cmuxAcpmuxDebug" in window, null, { timeout: 60_000 });
  const seeded = (await page.evaluate(
    (count) =>
      (
        window as unknown as {
          cmuxAcpmuxDebug: { loadSeed: (n: number, opts?: Record<string, unknown>) => unknown };
        }
      ).cmuxAcpmuxDebug.loadSeed(count, { light: false }),
    turns,
  )) as { error?: string };
  if (seeded?.error) throw new Error(`loadSeed failed: ${seeded.error}`);
  await page.locator(".acpmux-scroll").first().waitFor({ timeout: 30_000 });
  await page.waitForTimeout(200);
}

/**
 * Opens and seeds a dedicated BrowserContext + Page for one scenario so multiple scenarios can
 * warm up concurrently before being CPU-profiled strictly one at a time.
 */
export async function prepareScenarioPage(
  browser: Browser,
  scenario: HotspotScenarioName,
  baseUrl: string,
  turns: number,
): Promise<PreparedScenarioPage> {
  const context = await browser.newContext({ viewport: { width: 1280, height: 820 } });
  const page = await context.newPage();
  try {
    await openSeededPane(page, baseUrl, turns);
    return { scenario, context, page };
  } catch (error) {
    await context.close().catch(() => {});
    throw error;
  }
}

async function driveScenario(page: Page, scenario: HotspotScenarioName, durationMs: number): Promise<void> {
  if (scenario === "transcript-fling") {
    const box = await page.locator(".acpmux-scroll").first().boundingBox();
    if (!box) throw new Error("transcript-fling: .acpmux-scroll boundingBox unavailable");
    await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2);
    const start = performance.now();
    while (performance.now() - start < durationMs) {
      const up = performance.now() - start < durationMs / 2;
      await page.mouse.wheel(0, up ? -380 : 380);
      await page.waitForTimeout(8);
    }
    return;
  }

  if (scenario === "streaming-reply") {
    const seconds = Math.max(0.4, durationMs / 1000);
    await page.evaluate(
      (sec) =>
        (
          window as unknown as {
            cmuxAcpmuxDebug: { loadRun: (opts: Record<string, unknown>) => Promise<unknown> };
          }
        ).cmuxAcpmuxDebug.loadRun({
          seconds: sec,
          chunk_ms: 12,
          tool_every: 18,
          scroll_speed: 0,
        }),
      seconds,
    );
    return;
  }

  if (scenario === "composer-typing") {
    const field = page
      .locator('.acpmux-composer-prompt[contenteditable="true"], .acpmux-composer-prompt [contenteditable="true"]')
      .first();
    await field.waitFor({ timeout: 10_000 });
    await field.click();
    const text =
      "Please profile the 120Hz transcript scroll rail, streaming markdown tail, and composer keystroke budget across long sessions. ";
    const start = performance.now();
    let idx = 0;
    while (performance.now() - start < durationMs) {
      const ch = text[idx % text.length]!;
      await page.keyboard.type(ch, { delay: 0 });
      idx += 1;
      await page.waitForTimeout(12);
    }
    return;
  }

  if (scenario === "rail-hover-scrub") {
    const rail = page.locator(".acpmux-minimap__list").first();
    await rail.waitFor({ timeout: 10_000 });
    const box = await rail.boundingBox();
    if (!box) throw new Error("rail-hover-scrub: .acpmux-minimap__list boundingBox unavailable");
    const cx = box.x + Math.min(12, box.width / 2);
    const steps = Math.max(24, Math.floor(durationMs / 10));
    for (let i = 0; i < steps; i += 1) {
      const phase = (i % 40) / 40;
      const frac = phase < 0.5 ? phase * 2 : (1 - phase) * 2;
      const y = box.y + 4 + frac * Math.max(4, box.height - 8);
      await page.mouse.move(cx, y);
      await page.waitForTimeout(8);
    }
    return;
  }

  if (scenario === "chat-find") {
    await page
      .locator(".acpmux-scroll")
      .first()
      .click({ position: { x: 80, y: 80 } });
    await page.keyboard.press("Meta+f");
    const findInput = page.locator(".acpmux-find input").first();
    const visible = await findInput.isVisible().catch(() => false);
    if (!visible) {
      await page.keyboard.press("Control+f");
    }
    await findInput.waitFor({ timeout: 5_000 }).catch(() => {});
    if (await findInput.isVisible().catch(() => false)) {
      await findInput.click();
      const queries = ["Turn", "answer", "file", "error", "step"];
      const start = performance.now();
      let q = 0;
      while (performance.now() - start < durationMs) {
        await findInput.fill(queries[q % queries.length]!);
        await page.keyboard.press("Enter");
        await page.waitForTimeout(40);
        await page.keyboard.press("Enter");
        await page.waitForTimeout(40);
        q += 1;
      }
    } else {
      await page.mouse.wheel(0, -240);
      await page.waitForTimeout(Math.min(300, durationMs));
    }
  }
}

/**
 * Profiles a pre-seeded scenario page strictly sequentially (no cross-scenario CPU contention) and
 * closes its BrowserContext afterward.
 */
export async function profilePreparedScenario(
  browser: Browser,
  prepared: PreparedScenarioPage,
  options: Pick<ScenarioRunOptions, "durationMs" | "trace" | "resolve">,
): Promise<ScenarioProfileReport> {
  const { scenario, context, page } = prepared;
  let cdp: CDPSession | undefined;
  let tracingActive = false;

  try {
    await page.bringToFront();
    cdp = await context.newCDPSession(page);
    await cdp.send("Performance.enable");
    await cdp.send("Profiler.enable");
    await cdp.send("Profiler.setSamplingInterval", { interval: 200 });

    const beforeMetrics = (await cdp.send("Performance.getMetrics")).metrics as CdpPerformanceMetric[];
    if (options.trace) {
      await browser.startTracing(page, {
        categories: ["devtools.timeline", "disabled-by-default-devtools.timeline.stack"],
      });
      tracingActive = true;
    }
    await cdp.send("Profiler.start");
    const t0 = performance.now();

    await driveScenario(page, scenario, options.durationMs);

    const wallMs = performance.now() - t0;
    const { profile } = (await cdp.send("Profiler.stop")) as { profile: CdpCpuProfile };
    let traceEvents: TimelineTraceEvent[] = [];
    if (tracingActive) {
      tracingActive = false;
      const traceBuf = await browser.stopTracing();
      const parsed = JSON.parse(traceBuf.toString("utf8")) as { traceEvents?: TimelineTraceEvent[] };
      traceEvents = parsed.traceEvents ?? [];
    }
    const afterMetrics = (await cdp.send("Performance.getMetrics")).metrics as CdpPerformanceMetric[];

    const analyzed = analyzeScenarioProfile({
      scenario,
      profile,
      traceEvents,
      resolve: options.resolve,
    });
    const metrics = computePerformanceDelta(
      beforeMetrics,
      afterMetrics,
      wallMs,
      analyzed.cpuSamples,
      analyzed.cpuSampledMs,
    );

    return {
      scenario,
      metrics,
      hotspots: analyzed.hotspots,
    };
  } finally {
    if (tracingActive) {
      await browser.stopTracing().catch(() => {});
    }
    await cdp?.detach().catch(() => {});
    await context.close().catch(() => {});
  }
}

export async function runProfiledScenario(
  browser: Browser,
  scenario: HotspotScenarioName,
  options: ScenarioRunOptions,
): Promise<ScenarioProfileReport> {
  const prepared = await prepareScenarioPage(browser, scenario, options.baseUrl, options.turns);
  return profilePreparedScenario(browser, prepared, options);
}
