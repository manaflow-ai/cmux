// l10n-allow-file: test labels, not shipped UI.
// cmux-web-test-timeout: 300
// Scroll budgets for a long chat, as a pull request check (Leo, 2026-12-15: "making sure we're always
// speedy/getting speedier!"). A 3000-turn transcript (test/browser/transcript-fling.html, the
// transcript-scroll-frame bench's page) is scrolled up and back down by trackpad wheel input, one
// 40 px step a frame, on the virtual clock (support/virtualClock.ts): the page's timers and
// requestAnimationFrame run only when a step runs them, so every round sees the same inputs in the
// same order however busy the runner is; after each virtual frame the browser draws one of its own, so
// what the frame wrote is laid out by a rendering step, as on a display, and only a layout script asks
// for before that counts as forced. Each run is one warm-up round and ROUNDS measured ones, and
// for each metric the gate reads the median and the p95 over the rounds:
// - forced reflows: Layout passes that script forced while the transcript scrolled (a Chromium
//   trace's Layout inside a script task, support/foldFrameReport.ts). The goal is 0; the budget is a
//   ratchet at what the code does today, which only moves down.
// - heap retained by a round: used JS heap after a forced GC, after the round less before it. A
//   round ends where it began, so what it keeps is a leak.
// - frame work p99: main-thread time per frame (script, style, layout, paint), the 99th percentile
//   over a round's frames. Budget 8.33 ms, a 120 Hz frame.
// A metric fails a PR only when test/scroll-budget-bands.tsv marks it gated: its noise band (k x the
// robust sigma over reruns of the same commit on its host class, measured by
// scripts/cmux-next/perf_budget_band.py) is tight beside its budget. The others print their numbers.
//
// Real Chromium from Playwright; CI fails the file when it cannot launch (requireBrowserLane).
// Locally: CMUX_BROWSER_TESTS=1 bun test test/transcript-scroll-budget-browser.test.ts
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser, type CDPSession, type Page } from "playwright";
import { startTrace, stopTrace, type TraceEvent } from "./support/foldFrameReport";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { gateFailures, readBands, summarize, type RoundValues } from "./support/scrollBudget";
import { installVirtualClock, type VirtualClock } from "./support/virtualClock";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("transcript-scroll-budget-browser.test.ts", async () => {
  setDefaultTimeout(280_000);
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    console.warn("transcript-scroll-budget-browser: skipping (run `bunx playwright install chromium`)");
    describe.skip("transcript scroll budget", () => test("chromium", () => {}));
    return;
  }
  const ROUNDS = Number(process.env.SCROLL_BUDGET_ROUNDS ?? 5);
  const STEPS = 60;
  const STEP_PX = 40;
  const FRAME_MS = 1000 / 120;
  const TURNS = 3000;
  const PAGE = "/test/browser/transcript-fling.html";
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser | undefined;
  beforeAll(async () => {
    vite = await createServer({
      root: webviews,
      configFile: path.join(webviews, "vite.config.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, PAGE);
    // One wheel step is one jump: smooth scrolling would spread it over a number of frames that
    // depends on the runner's frame rate.
    browser = await chromium.launch({ headless: true, args: ["--disable-smooth-scrolling"] });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  /**
   * One wheel step and one virtual frame; the trace's TimeStamp marks where the frame begins. False
   * when the view was already at the end the step scrolls toward (the rows' measured heights can end
   * the way back down a step or two early), and nothing scrolled.
   */
  async function step(page: Page, clock: VirtualClock, dy: number): Promise<boolean> {
    await page.evaluate(() => {
      console.timeStamp("cmux-scroll-budget-frame");
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      const w = window as unknown as { __scrolled?: Promise<void> };
      w.__scrolled = new Promise((resolve) => scroller.addEventListener("scroll", () => resolve(), { once: true }));
      (window as unknown as { __wheels?: number }).__wheels ??= 0;
      if (!(window as unknown as { __wheelCounted?: boolean }).__wheelCounted) {
        (window as unknown as { __wheelCounted?: boolean }).__wheelCounted = true;
        window.addEventListener("wheel", () => ((window as unknown as { __wheels: number }).__wheels += 1), {
          capture: true,
          passive: true,
        });
      }
    });
    await page.mouse.wheel(0, dy);
    // The scroll event comes with the browser's next frame; it never comes when the view is at an end.
    const moved = await Promise.race([
      page.evaluate(() => (window as unknown as { __scrolled: Promise<void> }).__scrolled.then(() => true)),
      // fixed-wait: a bound, not a wait: a step at the view's end gets no scroll event, which the read below then confirms
      new Promise<false>((resolve) => setTimeout(() => resolve(false), 1000)),
    ]);
    if (!moved) {
      // Read only after a second of the browser's own frames: the layout is clean, nothing is forced.
      const atEnd = await page.evaluate((down) => {
        const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
        return down ? scroller.scrollTop + scroller.clientHeight >= scroller.scrollHeight - 1 : scroller.scrollTop <= 0;
      }, dy > 0);
      if (atEnd) return false;
      const state = await page.evaluate(() => {
        const scroller = document.querySelector<HTMLElement>(".acpmux-scroll");
        return {
          scroller: !!scroller,
          top: scroller?.scrollTop,
          height: scroller?.scrollHeight,
          client: scroller?.clientHeight,
          rows: document.querySelectorAll(".acpmux-row").length,
          seeded: "__seeded" in window,
          wheels: (window as unknown as { __wheels?: number }).__wheels,
          hit: (() => {
            const el = document.elementFromPoint(450, 450);
            return el ? `${el.tagName}.${el.className}` : null;
          })(),
        };
      });
      throw new Error(
        `scroll budget: a wheel step of ${dy} px did not scroll the transcript: ${JSON.stringify(state)}`,
      );
    }
    await clock.step(FRAME_MS);
    await drawn();
    return true;
  }

  /**
   * Waits until the browser drew a frame after the virtual one: what its frame callbacks wrote is laid
   * out by the frame's own rendering step, as on a display, before the next wheel step's scroll
   * handlers run. The page's requestAnimationFrame is the virtual clock's; an isolated world's is the
   * browser's own.
   */
  let drawn: () => Promise<void> = async () => {};
  async function followDrawnFrames(cdp: CDPSession): Promise<void> {
    const { frameTree } = await cdp.send("Page.getFrameTree");
    const { executionContextId } = await cdp.send("Page.createIsolatedWorld", {
      frameId: frameTree.frame.id,
      worldName: "scroll-budget-frames",
    });
    drawn = async () => {
      const frame = cdp.send("Runtime.evaluate", {
        expression: "new Promise((resolve) => requestAnimationFrame(() => setTimeout(resolve, 0)))",
        contextId: executionContextId,
        awaitPromise: true,
      });
      const late = await Promise.race([
        frame.then(() => false),
        // fixed-wait: a bound, not a wait: a browser that never draws fails here with a message instead of hanging the file
        new Promise<true>((resolve) => setTimeout(() => resolve(true), 5000)),
      ]);
      if (late) throw new Error("scroll budget: the browser drew no frame in 5 s");
    };
  }

  async function heapBytes(cdp: CDPSession): Promise<number> {
    await cdp.send("HeapProfiler.collectGarbage");
    await cdp.send("HeapProfiler.collectGarbage");
    return (await cdp.send("Runtime.getHeapUsage")).usedSize;
  }

  /** Forced layouts and per-frame main-thread work from one round's trace. */
  function roundCost(events: TraceEvent[]): { forced: number; frameMs: number[]; sites: Record<string, number> } {
    const main = events.find((event) => event.name === "Layout" || event.name === "UpdateLayoutTree");
    const onMain = main ? events.filter((event) => event.pid === main.pid && event.tid === main.tid) : [];
    const SCRIPT = new Set(["FunctionCall", "EventDispatch", "TimerFire", "RunMicrotasks", "v8.callFunction"]);
    const WORK = new Set([
      ...SCRIPT,
      "FireAnimationFrame",
      "ResizeObserverCallback",
      "Layout",
      "UpdateLayoutTree",
      "PrePaint",
      "Paint",
      "Layerize",
      "Commit",
    ]);
    const end = (event: TraceEvent) => event.ts + (event.dur ?? 0);
    const inside = (inner: TraceEvent, outer: TraceEvent) =>
      outer !== inner && outer.ts <= inner.ts && end(inner) <= end(outer);
    const scripts = onMain.filter((event) => event.ph === "X" && SCRIPT.has(event.name));
    const layouts = onMain.filter((event) => event.ph === "X" && event.name === "Layout");
    const forcedLayouts = layouts.filter((layout) => scripts.some((script) => inside(layout, script)));
    const forced = forcedLayouts.length;
    // Where each forced layout was asked for: the innermost script frames, for the log.
    const sites: Record<string, number> = {};
    for (const layout of forcedLayouts) {
      const stack = layout.args?.beginData?.stackTrace ?? [];
      const site =
        stack
          .slice(0, 3)
          .map(
            (frame) =>
              `${frame.functionName || "(anon)"}@${(frame.url ?? "").split("/").pop()?.split("?")[0]}:${(frame.lineNumber ?? 0) + 1}`,
          )
          .join(" < ") || "(no stack)";
      sites[site] = (sites[site] ?? 0) + 1;
    }
    const work = onMain.filter((event) => event.ph === "X" && WORK.has(event.name));
    const top = work.filter((event) => !work.some((outer) => inside(event, outer)));
    const marks = events
      .filter((event) => event.name === "TimeStamp" && event.args?.data?.message === "cmux-scroll-budget-frame")
      .map((event) => event.ts)
      .sort((a, b) => a - b);
    const frameMs = marks.map((from, index) => {
      const to = marks[index + 1] ?? Infinity;
      return (
        top.filter((event) => event.ts >= from && event.ts < to).reduce((sum, event) => sum + (event.dur ?? 0), 0) /
        1000
      );
    });
    return { forced, frameMs, sites };
  }

  let lastSites: Record<string, number> = {};
  async function round(page: Page, clock: VirtualClock, cdp: CDPSession): Promise<RoundValues> {
    const before = await heapBytes(cdp);
    await startTrace(cdp, ["disabled-by-default-devtools.timeline.stack"]);
    for (let index = 0; index < STEPS; index += 1)
      if (!(await step(page, clock, -STEP_PX))) throw new Error("scroll budget: the transcript ran out of rows above");
    // Back down to the latest row, where the round began.
    for (let index = 0; index < STEPS + 10; index += 1) if (!(await step(page, clock, STEP_PX))) break;
    const { forced, frameMs, sites } = roundCost(await stopTrace(cdp));
    lastSites = sites;
    await clock.settle({ maxMs: 500, dtMs: FRAME_MS });
    const after = await heapBytes(cdp);
    const sorted = [...frameMs].sort((a, b) => a - b);
    const p99 = sorted[Math.min(sorted.length - 1, Math.ceil(sorted.length * 0.99) - 1)] ?? 0;
    return {
      "transcript_scroll.forced_reflows": forced,
      "transcript_scroll.heap_retained_kb": Math.round((after - before) / 1024),
      "transcript_scroll.frame_work_p99_ms": Math.round(p99 * 100) / 100,
    };
  }

  test("chromium: scrolling a 3000-turn transcript stays inside its scroll budgets", async () => {
    const page = await browser!.newPage({ viewport: { width: 900, height: 900 } });
    const clock = await installVirtualClock(page);
    const { port } = vite!.httpServer!.address() as { port: number };
    await page.goto(`http://127.0.0.1:${port}${PAGE}`);
    await clock.start();
    await page.waitForFunction(() => "__debug" in window, undefined, { timeout: 120_000, polling: 100 });
    await page.evaluate((turns) => {
      const w = window as unknown as { __debug: { seedRows(count: number): Promise<unknown> }; __seeded?: boolean };
      void w.__debug.seedRows(turns).then(() => (w.__seeded = true));
    }, TURNS);
    for (let frame = 0; frame < 600 && !(await page.evaluate(() => "__seeded" in window)); frame += 1)
      await clock.step(16);
    await clock.settle({ maxMs: 1000, dtMs: FRAME_MS });
    await page.evaluate(() => {
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      scroller.scrollTop = scroller.scrollHeight;
    });
    await clock.settle({ maxMs: 500, dtMs: FRAME_MS });
    await page.locator(".acpmux-scroll").hover();
    const cdp = await page.context().newCDPSession(page);
    await followDrawnFrames(cdp);
    await round(page, clock, cdp);
    const rounds: RoundValues[] = [];
    for (let index = 0; index < ROUNDS; index += 1) rounds.push(await round(page, clock, cdp));
    await page.close();
    const summary = summarize(rounds);
    // One line a metric, which perf_budget_band.py reads from the reruns' logs.
    for (const row of summary) console.log(`scroll-budget ${JSON.stringify(row)}`);
    const sites = Object.entries(lastSites).sort((a, b) => b[1] - a[1]);
    for (const [site, count] of sites.slice(0, 12)) console.log(`scroll-budget-forced ${count} ${site}`);
    const bands = readBands(path.join(import.meta.dir, "scroll-budget-bands.tsv"));
    expect(gateFailures(summary, bands)).toEqual([]);
  });
});
