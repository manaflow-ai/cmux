// cmux-web-test-timeout: 420
// Sending and a fast stream move the transcript smoothly at 120 Hz (Leo, 2026-11-07: "When it comes
// to sending messages, I feel like the jump, the jolt is a bit too jarring ... if you think about,
// like, what is satisfying at 120 hertz? That's what we want to aim at."). The page
// (browser/send-stream-motion.harness.tsx) draws the real transcript, sends a prompt from the latest
// row and streams a long Markdown reply fast; Chromium draws one frame every 8.33 ms
// (support/frames120.ts) and each frame's thread top is sampled after its layout. The page runs on
// the frames' own clock (`clock: "frames"`, browser/frameClock.ts): every frame is one 120 Hz slot
// after the last for its frame callbacks, timers and `performance.now`, so a loaded host draws the
// same frames later and the checks below read the same numbers on any host (on the wall clock a
// stall put more of the stream into one frame, and 2 in 20 runs failed the send). Each run prints a
// report: dropped frames, frame time, the largest move of the thread in one frame (send and stream
// apart), how far the drawn rows trailed their layout, and the frames from the stream's last
// growth until the view rests at its end.
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium } from "playwright";
import type { Sample, Scenario } from "./browser/send-stream-motion.harness";
import { analyze, type MotionReport } from "./support/sendStreamMotionReport";
import { FramesUnsupported, open120Hz } from "./support/frames120";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("send-stream-motion.test.ts", async () => {
  const PAGE = "/test/browser/send-stream-motion.html";
  setDefaultTimeout(180_000);
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    console.warn("send-stream-motion: skipping (run `bunx playwright install chromium`)");
    describe.skip("send and stream motion", () => test("no chromium", () => {}));
    return;
  }
  try {
    await (await open120Hz("about:blank")).close();
  } catch (error) {
    if (!(error instanceof FramesUnsupported) || process.env.GITHUB_ACTIONS === "true") throw error;
    console.warn(
      "send-stream-motion: skipping, this Chrome draws no frames on the test's clock (run scripts/ci/ensure-system-chrome.sh and set CMUX_CHROME_HEADLESS_SHELL)",
    );
    describe.skip("send and stream motion", () => test("no chrome-headless-shell", () => {}));
    return;
  }
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  beforeAll(async () => {
    // React's production build, as the app ships it (its development build's checks doubled every
    // frame's work), from a dependency cache of its own so other dev-server files keep theirs.
    vite = await createServer({
      root: webviews,
      configFile: path.join(webviews, "vite.config.ts"),
      mode: "production",
      define: { "process.env.NODE_ENV": JSON.stringify("production") },
      cacheDir: path.join(webviews, "node_modules/.vite-send-stream-motion"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, PAGE);
  });
  afterAll(async () => {
    await vite?.close();
  });

  async function measure(query: string, scenario: Scenario = "send"): Promise<MotionReport> {
    const { port } = vite!.httpServer!.address() as { port: number };
    // The page on the frames' clock: what each frame draws follows from the frames before it, so a
    // loaded host draws the same motion later instead of more text and more pixels in one frame.
    // `rows=end`: from the turn's end on, each frame samples every mounted row where it paints (below).
    const frames = await open120Hz(`http://127.0.0.1:${port}${PAGE}?clock=frames&rows=end&${query}`, {
      clock: "frames",
    });
    try {
      // A loaded fleet VM can take over 30 s to serve the page cold (two runs timed out here with no assertion).
      await frames.page.waitForFunction(() => "__sendStream" in window, undefined, { timeout: 120_000 });
      await frames.page.getByText("History answer 6.").waitFor();
      if (process.env.CMUX_SEGDUMP)
        await frames.page.evaluate(() => {
          const w = window as unknown as { __w: unknown[] };
          w.__w = [];
          const d = Object.getOwnPropertyDescriptor(Element.prototype, "scrollTop")!;
          Object.defineProperty(Element.prototype, "scrollTop", {
            configurable: true,
            get: d.get,
            set(this: Element, v: number) {
              const before = this.scrollTop;
              d.set!.call(this, v);
              const after = this.scrollTop;
              if (Math.abs(after - before) > 8)
                w.__w.push([
                  (window as unknown as { __r?: string }).__r,
                  Math.round(performance.now()),
                  Math.round(before),
                  Math.round(after),
                  new Error()
                    .stack!.split("\n")
                    .slice(2, 4)
                    .map((l) => l.trim().replace(/\(.*\/src\//, "("))
                    .join(" | "),
                ]);
            },
          });
        });
      frames.start();
      const samples = (await frames.page.evaluate(
        (scenario) =>
          (window as unknown as { __sendStream: { run(options: object): Promise<unknown> } }).__sendStream.run({
            scenario,
          }),
        scenario,
      )) as Sample[];
      const pacing = await frames.stop();
      if (process.env.CMUX_SEND_STREAM_DUMP)
        await Bun.write(
          `${process.env.CMUX_SEND_STREAM_DUMP}-${query || "default"}-${scenario}.json`,
          JSON.stringify(samples),
        );
      if (process.env.CMUX_SEGDUMP) {
        const lines: string[] = [];
        for (let i = 1; i < samples.length; i++)
          if (samples[i]!.phase === "segment" && Math.abs(samples[i]!.top - samples[i - 1]!.top) > 8)
            for (let j = i - 3; j <= i + 2; j++) {
              const x = samples[j]!;
              lines.push(
                [
                  j,
                  x.phase,
                  "top",
                  x.top.toFixed(1),
                  "sc",
                  x.scrollTop.toFixed(1),
                  "fromEnd",
                  x.fromEnd.toFixed(1),
                  "lag",
                  x.lag.toFixed(1),
                  "len",
                  x.length,
                  "gap",
                  x.liveGap,
                  "t",
                  Math.round(x.t),
                ].join(" "),
              );
            }
        console.log("SEGDUMP\n" + lines.slice(0, 80).join("\n"));
        const writes = (await frames.page.evaluate(
          () => (window as unknown as { __w: unknown[][] }).__w,
        )) as unknown[][];
        console.log(
          "WRITES\n" +
            writes
              .slice(0, 60)
              .map((x) => x.join(" "))
              .join("\n"),
        );
      }
      return analyze(samples, pacing.frameMs, pacing.dropped, MAX_TRAIL_PX, LINE_PX);
    } finally {
      await frames.close();
    }
  }

  /// One line of the reply at the chat font.
  const LINE_PX = 22.75;
  /// While the reply streams within the trail bound, under 0.85 of a line in 95 of 100 moving frames
  /// (18.2 px, CHASE_LAND_LINES, in every scenario; the most any such frame moves is 18.95 px).
  /// Taking each new block at once moved it 40-130 px in a frame before. The frames of a catch-up
  /// (a block landing past the bound and the frames bringing it back, up to a line each) are held
  /// by MAX_FRAME_PX and OVER_BOUND_FRAMES instead: the send's 12 blocks past the bound make 58 of
  /// its 358 moving frames, so a p95 over all of them counted those blocks, not how the stream moves.
  const P95_STREAM_FRAME_PX = 0.85 * LINE_PX;
  /// The most any frame moves: a line (followChase.ts CHASE_MAX_FRAME_LINES), and a pixel of
  /// rounding. A block landing before a frame's step and another after it in the same frame once
  /// moved the send 34.5 px in a frame (followChase.ts `stepped`).
  const MAX_FRAME_PX = LINE_PX + 1;
  /// Frames after the stream's last growth until the view rests at its end (lag 0, offset at the
  /// end, nothing moving): 30 frames is 250 ms, a spring's settle.
  const REST_FRAMES = 30;
  /// At rest the reply's newest line ends over the composer by the turn footer's band and the rest
  /// gap; more is room left blank under the rows.
  const REST_TAIL_PX = 160;
  /// The trail bound: two lines (followChase.ts CHASE_MAX_TRAIL_LINES). A block that lands past it
  /// is back within it in BURST_S (50 ms, six 120 Hz frames); the fixture's table lands its rows
  /// faster than a line a frame, so more lands while one catches up: the send's longest stretch is
  /// 10 frames (steer 5, tools 2). The unbounded chase trailed by up to 244 px for hundreds of ms.
  const MAX_TRAIL_PX = 2 * LINE_PX;
  const OVER_BOUND_FRAMES = 10;

  const SCENARIOS: Scenario[] = ["send", "tools", "steer"];

  test.each(SCENARIOS)(
    "%s: the spring chase (blocks arm) moves each frame a fraction of a line and rests pinned",
    async (scenario) => {
      const report = await measure("arm=blocks", scenario);
      console.log(`send-stream-motion default ${scenario}: ${JSON.stringify(report, null, 2)}`);
      // Nothing jumps: no frame of the turn moves the rows more than a line (a 120 Hz slot), and
      // most frames of the stream within the trail bound under 0.85 of a line. At the turn's end the
      // move is where the rows in view paint (sendStreamMotionReport `paintedMove`): the fold slides
      // each row from where it was drawn, so the thread's own box can shift while nothing on screen
      // does (the tools turn: the thread 48.57 px in one frame, every row in view under 0.5 px).
      // The reader's own prompt landing (the `send` step, and a steer's `steer` step) is the one move
      // that lands at once (Leo, 2026-11-11: "that slow settle animation is just so bad. Like, just
      // do it."): the motion scale's send step is 0. Every other step keeps the bound.
      // The send's own rows (its `prompt` among them) land at once, as in the steady arm below.
      const sendSteps = new Set(["send", "steer", "prompt"]);
      const steps = Object.entries(report.byPhase).filter(([phase]) => !sendSteps.has(phase));
      expect(steps.length).toBeGreaterThan(0);
      expect(Object.fromEntries(steps.filter(([, step]) => step.maxPx > MAX_FRAME_PX))).toEqual({});
      // And at the turn's end, row by row, the thread's shift plus the row's own layout move plus the
      // fold's offset on it nets within a line: the fold's offsets cover the shift, and a fold that
      // stopped covering it moves every row by the whole shift (turn-end-net-move.test.ts).
      expect(report.turnEnd.frames).toBeGreaterThan(0);
      expect(report.turnEnd.netPx).toBeLessThanOrEqual(MAX_FRAME_PX);
      expect(report.jumpPx.streamCalmP95).toBeLessThanOrEqual(P95_STREAM_FRAME_PX);
      // The end of the turn moves nothing.
      expect(report.jumpPx.after).toBeLessThanOrEqual(1);
      // Never far behind the newest text on a fast stream: half the time within three lines.
      expect(report.lagPx.p50).toBeLessThanOrEqual(3 * LINE_PX);
      // Never more than two lines behind, except for at most 10 frames (83 ms at 120 Hz) after a
      // block lands.
      expect(report.overBound.maxFrames).toBeLessThanOrEqual(OVER_BOUND_FRAMES);
      // Thinking stays put under the reply: its gap never jumps between two frames.
      expect(report.liveGapJumpPx).toBeLessThanOrEqual(16);
      expect(report.liveGapMaxPx).toBeLessThanOrEqual(16);
      expect(report.restsAtEnd).toBe(true);
      expect(report.restFramesAfterStream).toBeLessThanOrEqual(REST_FRAMES);
      // A steer's reply ends 10 px lower than a send's, the same with every arm and motion off.
      expect(report.tailAtEnd).toBeGreaterThanOrEqual(-LINE_PX / 2);
      expect(report.tailAtEnd).toBeLessThanOrEqual(REST_TAIL_PX);
    },
  );

  // The product's `steady` arm (Leo, 2026-11-22: "it's just not great design to have the jolts ...
  // it's not smooth"): the send's own rows land at once as in the slim arm, and the reply drifts at
  // the stream's pace: no frame of a step past a line, at rest pinned soon after the stream stops,
  // and the turn's end moves nothing.
  test.each(SCENARIOS)("%s: the steady arm drifts with the stream and rests when it stops", async (scenario) => {
    const report = await measure("", scenario);
    console.log(`send-stream-motion steady arm ${scenario}: ${JSON.stringify(report, null, 2)}`);
    // The send's own rows (its `prompt` among them) land at once, as in the slim arm.
    const sendSteps = new Set(["send", "steer", "prompt"]);
    const steps = Object.entries(report.byPhase).filter(([phase]) => !sendSteps.has(phase));
    expect(steps.length).toBeGreaterThan(0);
    expect(Object.fromEntries(steps.filter(([, step]) => step.maxPx > MAX_FRAME_PX))).toEqual({});
    expect(report.jumpPx.after).toBeLessThanOrEqual(1);
    expect(report.restsAtEnd).toBe(true);
    expect(report.restFramesAfterStream).toBeLessThanOrEqual(REST_FRAMES);
    expect(report.tailAtEnd).toBeGreaterThanOrEqual(-LINE_PX / 2);
    expect(report.tailAtEnd).toBeLessThanOrEqual(REST_TAIL_PX);
  });

  // The slim `send` arm (Leo, 2026-11-09: "we need to slim down"; the product's until 2026-11-22):
  // only the send's rise moves on a curve; the reply's growth lands in the frame it comes, so the
  // view rests pinned the frame the stream stops and the turn's end moves nothing.
  test.each(SCENARIOS)("%s: the send arm pins the stream at once and rests when it stops", async (scenario) => {
    const report = await measure("arm=send", scenario);
    console.log(`send-stream-motion send arm ${scenario}: ${JSON.stringify(report, null, 2)}`);
    expect(report.jumpPx.after).toBeLessThanOrEqual(1);
    expect(report.restsAtEnd).toBe(true);
    expect(report.restFramesAfterStream).toBeLessThanOrEqual(2);
    expect(report.tailAtEnd).toBeGreaterThanOrEqual(-LINE_PX / 2);
    expect(report.tailAtEnd).toBeLessThanOrEqual(REST_TAIL_PX);
  });

  test("with motion off the view takes each step at once and never trails its layout", async () => {
    const report = await measure("motion=off");
    console.log(`send-stream-motion motion off: ${JSON.stringify(report, null, 2)}`);
    expect(report.lagPx.max).toBe(0);
    expect(report.atOnce).toBeGreaterThan(0);
    expect(report.restsAtEnd).toBe(true);
    expect(report.tailAtEnd).toBeGreaterThanOrEqual(-1);
  });

  // The before/after table for the PR: every arm of the follow-motion experiment on the same page.
  test.skipIf(!process.env.CMUX_SEND_STREAM_ARMS)("every follow-motion arm (CMUX_SEND_STREAM_ARMS=1)", async () => {
    for (const arm of (process.env.CMUX_SEND_STREAM_ARMS ?? "").split(",").filter(Boolean)) {
      for (const scenario of SCENARIOS) {
        const report = await measure(`arm=${arm}`, scenario);
        console.log(`send-stream-motion arm ${arm} ${scenario}: ${JSON.stringify(report)}`);
      }
    }
  });
});
