// cmux-web-test-timeout: 420
// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// A long reply streams smoothly (Leo, 2026-10-20): its text flows in on every frame at the rate it
// arrives, nothing already drawn above the line being written moves or changes kind, the view stays
// at the reply's latest line, and the frames keep their budget. The page (browser/streaming-text.harness.tsx)
// draws the real transcript over a chat's history with the bottom stack over its foot, and streams a
// 5,000-character Markdown reply (paragraphs, headings, lists, a code block, a table) at Claude's
// cadence and at Codex's, sampling every display frame. Each run prints its whole report.
//
// Both engines the app uses (WebKit draws the pane in cmux NEXT); one not installed skips. The
// frame budget is the main thread's work per frame: the script of the tasks between two frames
// (browser/streaming-text.clock.ts: React's renders, commits and effects with the layout they force,
// the reveal's frame callbacks, the row resize observers, the scroll handler, timers), and the
// style and layout left for the frame. Frame intervals are reported, not held: they measure the host as much as the
// page, and CI runs the dev-server browser files side by side (one frame in twelve came 33 ms apart
// there, job 119122855521). Pierre highlighting a closed fence (120 ms in Chromium, 1.1 s in WebKit
// on a fleet host) is not the page's work and the frames it held are reported apart: this dev page has no
// highlight worker, and the app's page highlights in one (highlightPool.ts).
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit, type Browser, type BrowserType } from "playwright";
import type { Cadence } from "../src/agent-session/acpmux/conversation/streamingTextFixture";
import type { StreamReport } from "./browser/streaming-text.harness";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("streaming-text-frames.test.ts", async () => {
  setDefaultTimeout(180_000);
  /// A follow step larger than this in one frame reads as a jump (streaming-text.harness.tsx SNAP_PX).
  const SNAP_PX = 8;
  /// One line of the reply at the chat font.
  const LINE_PX = 22.75;
  /// The budget a streaming reply keeps.
  const BUDGET = {
    /// The 95th percentile of a frame's work while the reply streams, and the most any frame takes.
    /// On a fleet host at load 20: 9-11 and 15-20 ms in Chromium, 6-7 and 15-26 ms in WebKit.
    p95WorkMs: 16.7,
    maxWorkMs: 50,
    /// Blocks above the one being written that move or change height.
    layoutShifts: 0,
    /// Blocks drawn as one kind, then another (a paragraph that becomes a list or a heading).
    tagFlips: 0,
    /// How far the view may rest from its end while it follows (VirtualTranscript's deadband).
    pinMaxPx: 4,
  };
  const engines: [string, BrowserType][] = [];
  for (const engine of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as [string, BrowserType][]) {
    try {
      await (await engine[1].launch({ headless: true })).close();
      engines.push(engine);
    } catch {
      console.warn(`streaming-text-frames: skipping ${engine[0]} (run \`bunx playwright install ${engine[0]}\`)`);
    }
  }
  if (engines.length === 0) {
    describe.skip("streaming text frames", () => test("no engine", () => {}));
    return;
  }
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  const browsers = new Map<string, Browser>();
  beforeAll(async () => {
    vite = await createServer({
      root: webviews,
      configFile: path.join(webviews, "vite.config.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, "/test/browser/streaming-text.html");
    for (const [name, engine] of engines) browsers.set(name, await engine.launch({ headless: true }));
  });
  afterAll(async () => {
    for (const browser of browsers.values()) await browser.close();
    await vite?.close();
  });

  async function stream(name: string, cadence: Cadence, liveLine = false, eased = true): Promise<StreamReport> {
    const page = await browsers.get(name)!.newPage({ viewport: { width: 900, height: 640 } });
    const { port } = vite!.httpServer!.address() as { port: number };
    // The chase's follow motion (followChase.ts), which these frames measure, is the blocks arm's. The
    // slim `send` arm (the product's, cmux#39825) moves each line at once by design, as Claude Code's
    // transcript does (34.75 px a frame here); send-stream-motion covers it.
    await page.addInitScript(() => {
      const scope = globalThis as { cmuxExperiments?: Record<string, string> };
      scope.cmuxExperiments = { ...scope.cmuxExperiments, "follow-motion": "blocks" };
    });
    await page.goto(`http://127.0.0.1:${port}/test/browser/streaming-text.html`);
    await page.waitForFunction(() => "__streamingText" in window);
    await page.getByText("History answer 6.").waitFor();
    // Wait for the page's actual readiness signals instead of sampling after a wall-clock delay.
    await page.waitForFunction(
      () => document.fonts.status === "loaded" && (document.querySelector(".acpmux-scroll")?.scrollHeight ?? 0) > 0,
    );
    const report = await page.evaluate(
      ({ cadence, liveLine, eased }) =>
        (
          window as unknown as {
            __streamingText: {
              run(options: { cadence: string; liveLine: boolean; eased: boolean }): Promise<unknown>;
            };
          }
        ).__streamingText.run({ cadence, liveLine, eased }),
      { cadence, liveLine, eased },
    );
    await page.close();
    return report as StreamReport;
  }

  /// What the report breaks of the work budget, one line each.
  function overWork(report: StreamReport): string[] {
    const over: string[] = [];
    const { totalMs, heaviest } = report.work;
    if (totalMs.max > BUDGET.maxWorkMs)
      over.push(`a frame's work took ${totalMs.max} ms (budget ${BUDGET.maxWorkMs}): ${JSON.stringify(heaviest)}`);
    if (totalMs.p95 > BUDGET.p95WorkMs) over.push(`p95 frame work ${totalMs.p95} ms (budget ${BUDGET.p95WorkMs})`);
    return over;
  }

  /// What the report breaks of the layout budget, one line each.
  function overLayout(report: StreamReport): string[] {
    const over: string[] = [];
    if (report.layout.shifts > BUDGET.layoutShifts)
      over.push(
        `${report.layout.shifts} layout shifts above the tail: ${report.layout.shiftEvents
          .slice(0, 5)
          .map((shift) => `${shift.tag}#${shift.index} "${shift.text}" top ${shift.top} height ${shift.height}`)
          .join("; ")}`,
      );
    if (report.layout.flips > BUDGET.tagFlips)
      over.push(
        `${report.layout.flips} tag flips: ${report.layout.flipEvents
          .slice(0, 5)
          .map((flip) => `#${flip.index} ${flip.from} "${flip.fromText}" -> ${flip.to} "${flip.text}"`)
          .join("; ")}`,
      );
    if (report.pin.maxFromEnd > BUDGET.pinMaxPx)
      over.push(`the view rested ${report.pin.maxFromEnd}px from its end (budget ${BUDGET.pinMaxPx})`);
    return over;
  }

  test.each(engines.flatMap(([name]) => [`${name} claude`, `${name} codex`]))(
    "%s: a long reply streams within the frame budget, with no shift above its tail",
    async (label) => {
      const [name, cadence] = label.split(" ") as [string, Cadence];
      const report = await stream(name, cadence);
      console.log(`streaming-text-frames ${label}: ${JSON.stringify(report, null, 2)}`);
      expect(overLayout(report)).toEqual([]);
      expect(report.longTasks?.duringStream ?? []).toEqual([]);
      // A frame's work is wall-clock time, so a host that starves the page can break it once (on
      // a fleet host at load 25, one run's grammar load took 850 ms, 40 times its usual 20). The work
      // budget fails when two runs in a row break it.
      if (overWork(report).length === 0) return;
      console.warn(`streaming-text-frames ${label}: over the work budget once (${overWork(report).join("; ")}); again`);
      const again = await stream(name, cadence);
      console.log(`streaming-text-frames ${label} again: ${JSON.stringify(again, null, 2)}`);
      expect(overLayout(again)).toEqual([]);
      expect(overWork(again)).toEqual([]);
    },
  );

  // Leo, 2026-10-27: "i feel like the text streaming feels just a little jumpy... the animation or
  // lack thereof". With the running turn's line under the reply (the app's default), the followed
  // view takes each new line as an eased rise (followGlide.ts) instead of a line-high jump in one
  // frame; and the end of the turn moves nothing (Leo, 2026-10-24: "it snapped back"). The same
  // stream runs with the steps eased and not, in the same page, for the before/after.
  test.each(engines.map(([name]) => name))("%s: a followed reply rises line by line without jumps", async (name) => {
    const stepped = await stream(name, "claude", true, false);
    const eased = await stream(name, "claude", true, true);
    const summary = (report: StreamReport) => ({
      follow: report.follow,
      frames: { over33ms: report.frames.over33ms, intervalMs: report.frames.intervalMs },
      settle: { moves: report.settle.moves, snaps: report.settle.snaps, reversals: report.settle.reversals },
      runway: {
        min: report.runway.min,
        framesUnderDock: report.runway.framesUnderDock,
        under: report.runway.underDock,
      },
      bounces: report.pin.bounceEvents,
      work: report.work.totalMs,
      layoutShifts: report.layout.shifts,
    });
    console.log(
      `streaming-text-frames ${name} follow motion: ${JSON.stringify({ stepped: summary(stepped), eased: summary(eased) }, null, 2)}`,
    );
    // Stepped, the view moves the reply a whole line in one frame (22.75 px at the chat font).
    expect(stepped.follow.p50).toBeGreaterThan(SNAP_PX);
    // Eased, a usual frame moves it a few pixels. A block taller than the live line's room (a
    // heading, a code card) still takes the rest at once, so some frames remain over SNAP_PX, but
    // far fewer than stepped (CI, 2026-10-31: 71 stepped, 25 eased in Chromium). A step counts what
    // moved at once whole and the glide's slide at what a 60 Hz frame draws of it (the harness's
    // follow steps). Frames that arrived late while the page used less than one frame of CPU are
    // reported as runner starvation, while their semantic layout movement remains in this metric;
    // only the glide's scheduler gap is normalized. Layout, long-task and work budgets inspect the
    // same frames.
    // Since the follow chase (followChase.ts, Leo 2026-11-07: "what is satisfying at 120 hertz?")
    // a block rises from behind the stack on the chase, trailing about two lines (cmux#37614): a
    // block past that catches up within 50 ms at no more than a line a 120 Hz slot, never in one
    // jump. These frames come at 60 Hz or later, so one can show two or three slots of it: no
    // frame moves more than three lines (2026-11-07: 28 px Chromium, 57 px WebKit, 96 px stepped).
    // The chase moves on six times as many frames as stepped, so its frames over SNAP_PX are
    // bounded as a share of the moving frames: under a quarter of stepped's (15-20% eased, 97-100%
    // stepped). The 95th percentile stays under 0.9 of a line: a landing block's own frame moves up
    // to 0.8 of a line at once (followChase.ts), so the live line under the reply never drops by the
    // whole block and climbs back (2110 px of its travel down against base's 1393, gallery
    // agent-pane.streaming-text). WebKit's late frames count that move whole (19.4 px; Chromium 12.7).
    expect(eased.follow.p50).toBeLessThanOrEqual(SNAP_PX * 0.6);
    expect(eased.follow.p95).toBeLessThan(LINE_PX * 0.9);
    expect(eased.follow.max).toBeLessThanOrEqual(3 * LINE_PX);
    expect(eased.follow.overSnap / eased.follow.moving).toBeLessThan(
      stepped.follow.overSnap / stepped.follow.moving / 4,
    );
    expect(eased.follow.moving).toBeGreaterThan(0);
    // A measured line lands in the live line's room, over the bottom stack. The frames under the
    // stack are the ones both runs have: a new block (a code card, a paragraph after a table) drawn
    // a frame before its row is measured. Eased, such a frame can sit lower by what the glide still
    // holds back, under one line (CI, 2026-10-31, WebKit: -34.37 stepped, -48.95 eased). The turn's
    // end moves nothing, and the reply never comes back down.
    // A block the chase lets rise from behind the stack (a code card, a table) lies under it for
    // a few frames, within the trail bound of two lines (2026-11-07: -18 px Chromium, -22 px WebKit).
    expect(eased.runway.min).toBeGreaterThanOrEqual(Math.min(stepped.runway.min - LINE_PX, -2 * LINE_PX));
    expect(eased.settle).toMatchObject({ moves: 0, snaps: 0, reversals: 0 });
    expect(overLayout(eased)).toEqual([]);
  });
});
