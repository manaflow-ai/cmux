// cmux-web-test-timeout: 600
// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// The very bottom of a chat is a plain state, not a trigger (Leo, 2026-11-29: "i think one of the big
// causes of flicker and animation oddities is when i scroll to the very bottom of the chat. there's
// really weird stuff that goes on there?", then "like jolts and whatnot. it is too much of a cue
// condition instead of just being a thing. it should rarely cue up events").
//
// The real pane (`?mock`: the real direct client against the in-page mock daemon), a long chat open at
// its latest row, measured on every frame while it sits there: idle (A), streaming a reply with tool
// rows and the turn's end fold (B), the same under duress, thousands of rows and faster chunks (C),
// and with the reader's small wheel nudges at the end while it streams (D). Per scenario it counts:
// - scroll writes (conversation/scrollController.ts `__cmuxScrollTrace`), by writer;
// - follow flips (followTrace.ts `snapshot().following`, read each frame; its stops and arms);
// - Jump to latest (`.acpmux-jump-latest[data-shown]`) and the bottom fade (`[data-fade-bottom]`) toggles;
// - rows mounted and unmounted (a MutationObserver on the thread);
// - transcript renders (perf.ts `renders`, through `cmuxAcpmuxDebug.renders()`);
// - jolts: frames whose offset moved while the view rested more than the follow deadband from its end.
// One `BOTTOM-CHURN {json}` line per scenario and engine. Strict limits apply unless BOTTOM_CHURN_STRICT=0 (a base measurement).
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit, type Browser, type BrowserType, type Page } from "playwright";
import { JUMP_LATEST } from "../src/agent-session/acpmux/transcriptSelectors";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

type Sample = {
  seconds: number;
  frames: number;
  contentChanges: number;
  writes: number;
  writesPerSecond: number;
  writers: Record<string, number>;
  writersAfterInput: Record<string, number>;
  flipsAfterInput: number;
  pillAfterInput: number;
  fadeAfterInput: number;
  following: boolean;
  followFlips: number;
  followOff: number;
  stops: number;
  arms: string[];
  pillToggles: number;
  fadeToggles: number;
  rowsAdded: number;
  rowsRemoved: number;
  churnFrames: number;
  renders: Record<string, number>;
  jolts: number;
  maxFromEnd: number;
  maxTranslate: number;
  endFromEnd: number;
  deltas?: number;
  timeline?: string[];
};

await requireBrowserLane("agent-pane-bottom-plain-state.test.ts", async () => {
  /// Strict limits (the plain-state target). Follow flips and pill or fade toggles with no reader input: none.
  const FOLLOW_FLIPS_MAX = 0;
  const PILL_TOGGLES_MAX = 0;
  const FADE_TOGGLES_MAX = 0;
  /// Scroll writes per sampled frame whose content changed (scrollHeight moved). A frame can hold more
  /// than one change (a chunk and the row it measured), each followed by its own write: base runs at
  /// 1.1 to 1.6 (chromium and WebKit, 80 and 3000 turns), so a doubling is a feedback loop.
  const WRITES_PER_CONTENT_CHANGE_MAX = 2;
  /// Jolt frames: the offset moved while the view sat past the follow deadband from its end.
  const JOLTS_MAX = 0;
  const STRICT = process.env.BOTTOM_CHURN_STRICT !== "0";
  /// D, nudges of a pixel or two while it streams, never leaves the end: a nudge that came as a chunk
  /// landed let go once per engine and the reply ran 2,119 to 2,425 px away below the view (it was held
  /// to 1, 1, 1 and 1, where base ran 1, 3, 3 and 31).
  const D_LIMITS = { flips: 0, pill: 0, fade: 0, jolts: 0 };
  setDefaultTimeout(300_000);
  const engines: [string, BrowserType][] = [];
  for (const engine of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as [string, BrowserType][]) {
    try {
      await (await engine[1].launch({ headless: true })).close();
      engines.push(engine);
    } catch {
      console.warn(
        `agent-pane-bottom-plain-state: skipping ${engine[0]} (run \`bunx playwright install ${engine[0]}\`)`,
      );
    }
  }
  if (engines.length === 0) {
    describe.skip("bottom plain state", () => test("no engine", () => {}));
    return;
  }
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  const browsers = new Map<string, Browser>();
  beforeAll(async () => {
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, "/?mock");
    for (const [name, engine] of engines) browsers.set(name, await engine.launch({ headless: true }));
  });
  afterAll(async () => {
    for (const browser of browsers.values()) await browser.close();
    await vite?.close();
  });

  /// A page on the mock daemon with a seeded chat open at its latest row, at rest.
  async function open(name: string, turns: number, light: boolean): Promise<{ page: Page; session: string }> {
    const page = await browsers.get(name)!.newPage({ viewport: { width: 900, height: 760 } });
    await page.addInitScript(() => {
      (globalThis as { __cmuxScrollTrace?: unknown[] }).__cmuxScrollTrace = [];
    });
    const { port } = vite!.httpServer!.address() as { port: number };
    await page.goto(`http://127.0.0.1:${port}/?mock`);
    await page.waitForFunction(() => "cmuxAcpmuxDebug" in window, null, { timeout: 60_000 });
    const seeded = (await page.evaluate(
      ([turns, light]) => (window as any).cmuxAcpmuxDebug.loadSeed(turns, { light }),
      [turns, light] as const,
    )) as Record<string, any>;
    expect(seeded.error).toBeUndefined();
    await page.locator(".acpmux-composer-prompt").first().waitFor({ timeout: 30_000 });
    await page.evaluate(() => document.fonts.ready);
    await rest(page);
    return { page, session: String(seeded.session) };
  }

  /// The view holds still, nothing finite animating, for 10 frames (at most ~8 s).
  const rest = (page: Page) =>
    page.evaluate(async () => {
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      // raf-read: only waits for the view to hold still; the counts come from the sampler, not from here.
      const frame = () => new Promise<void>((done) => requestAnimationFrame(() => done()));
      const moving = () =>
        scroller
          .getAnimations({ subtree: true })
          .some(
            (animation) =>
              animation.playState === "running" && Number.isFinite(animation.effect?.getComputedTiming().endTime),
          );
      let last = NaN;
      for (let held = 0, frames = 0; held < 10 && frames < 480; frames += 1) {
        await frame();
        held = scroller.scrollTop === last && !moving() ? held + 1 : 0;
        last = scroller.scrollTop;
      }
    });

  /// Starts the per-frame sampler (rAF, after the page's own frame callbacks queued before it).
  const startSampling = (page: Page) =>
    page.evaluate(async (jumpLatest) => {
      const trace = await import(/* @vite-ignore */ `${location.origin}/followTrace.ts`);
      const w = window as any;
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      const thread = scroller.querySelector<HTMLElement>(".acpmux-thread");
      (w.cmuxAcpmuxDebug.renders as () => unknown)();
      const log = (globalThis as { __cmuxScrollTrace?: { writer: string; at: number }[] }).__cmuxScrollTrace ?? [];
      const state = {
        started: performance.now(),
        traceFrom: log.length,
        frames: 0,
        contentChanges: 0,
        followFlips: 0,
        followOff: 0,
        pillToggles: 0,
        fadeToggles: 0,
        rowsAdded: 0,
        rowsRemoved: 0,
        churnFrames: 0,
        jolts: 0,
        flipsAfterInput: 0,
        pillAfterInput: 0,
        fadeAfterInput: 0,
        maxFromEnd: 0,
        maxTranslate: 0,
        running: true,
        timeline: [] as string[],
      };
      w.__bottomMark = (label: string) =>
        state.timeline.push(
          `${Math.round(performance.now() - state.started)}ms ${label} top=${Math.round(scroller.scrollTop)} end=${Math.round(scroller.scrollHeight - scroller.clientHeight - scroller.scrollTop)}`,
        );
      /// The reader's last wheel, and the scroll writes made since it (what the transcript did on
      /// its own after the reader arrived, scenario E).
      const READER_MOTION_MS = 400;
      let lastWheel = Number.NEGATIVE_INFINITY;
      addEventListener("wheel", () => (lastWheel = performance.now()), { capture: true, passive: true });
      w.__bottomLastWheel = () => lastWheel;
      const isRow = (node: Node) => node instanceof HTMLElement && node.classList.contains("acpmux-row");
      let frameChurn = 0;
      const observer = new MutationObserver((records) => {
        for (const record of records) {
          for (const node of record.addedNodes)
            if (isRow(node)) {
              state.rowsAdded += 1;
              frameChurn += 1;
            }
          for (const node of record.removedNodes)
            if (isRow(node)) {
              state.rowsRemoved += 1;
              frameChurn += 1;
            }
        }
      });
      if (thread) observer.observe(thread, { childList: true });
      const pill = () => document.querySelector(jumpLatest)?.hasAttribute("data-shown") ?? false;
      const fade = () => scroller.hasAttribute("data-fade-bottom");
      let last = {
        top: scroller.scrollTop,
        height: scroller.scrollHeight,
        following: trace.followTrace.snapshot().following as boolean,
        pill: pill(),
        fade: fade(),
      };
      const translateY = () => {
        if (!thread) return 0;
        const parts = getComputedStyle(thread).translate.trim().split(/\s+/);
        return parts.length < 2 ? 0 : Number.parseFloat(parts[1]!) || 0;
      };
      // raf-read: the sampler counts what each frame is about to paint (offset, follow, pill), once per frame.
      const tick = () => {
        if (!state.running) return;
        state.frames += 1;
        const now = {
          top: scroller.scrollTop,
          height: scroller.scrollHeight,
          following: trace.followTrace.snapshot().following as boolean,
          pill: pill(),
          fade: fade(),
        };
        const fromEnd = now.height - scroller.clientHeight - now.top;
        // Motion within READER_MOTION_MS of the reader's wheel is the reader's (the browser eases a wheel's scroll).
        const readerMoving = performance.now() - lastWheel <= READER_MOTION_MS;
        if (now.height !== last.height) state.contentChanges += 1;
        const at = `${Math.round(performance.now() - state.started)}ms`;
        if (now.following !== last.following)
          state.timeline.push(`${at} follow ${now.following} end=${Math.round(fromEnd)}`);
        if (now.pill !== last.pill) state.timeline.push(`${at} pill ${now.pill} end=${Math.round(fromEnd)}`);
        if (now.following !== last.following) {
          state.followFlips += 1;
          if (!now.following) state.followOff += 1;
        }
        if (now.pill !== last.pill) state.pillToggles += 1;
        if (now.fade !== last.fade) state.fadeToggles += 1;
        if (!readerMoving && performance.now() > lastWheel + READER_MOTION_MS && lastWheel > 0) {
          if (now.following !== last.following) state.flipsAfterInput += 1;
          if (now.pill !== last.pill) state.pillAfterInput += 1;
          if (now.fade !== last.fade) state.fadeAfterInput += 1;
        }
        // A jolt is the transcript moving the view on its own away from its end.
        if (Math.abs(now.top - last.top) > 0.5 && Math.abs(fromEnd) > 4 && !readerMoving) state.jolts += 1;
        state.maxFromEnd = Math.max(state.maxFromEnd, Math.abs(fromEnd));
        state.maxTranslate = Math.max(state.maxTranslate, Math.abs(translateY()));
        if (frameChurn > 0) state.churnFrames += 1;
        frameChurn = 0;
        last = now;
        // raf-read: the sampler counts what each frame is about to paint (offset, follow, pill), once per frame.
        requestAnimationFrame(tick);
      };
      requestAnimationFrame(tick);
      w.__bottomChurn = {
        stop() {
          state.running = false;
          observer.disconnect();
          const seconds = (performance.now() - state.started) / 1000;
          const writes = log.slice(state.traceFrom);
          const writers: Record<string, number> = {};
          for (const write of writes) writers[write.writer] = (writers[write.writer] ?? 0) + 1;
          const snapshot = trace.followTrace.snapshot() as {
            stops: { at: number }[];
            arms: { at: number; path: string; input: string | null }[];
          };
          const renders = (w.cmuxAcpmuxDebug.renders as () => Record<string, number>)();
          const kept: Record<string, number> = {};
          let mounts = 0;
          for (const [key, value] of Object.entries(renders)) {
            if (key.startsWith("mount:") || key.startsWith("remount:")) mounts += value;
            else kept[key] = value;
          }
          kept["mounts(all rows)"] = mounts;
          const { running: _, started, traceFrom: __, ...counts } = state;
          return {
            seconds: Math.round(seconds * 100) / 100,
            ...counts,
            writes: writes.length,
            writersAfterInput: writes
              .filter((write) => write.at > lastWheel + READER_MOTION_MS)
              .reduce<Record<string, number>>(
                (all, write) => ({ ...all, [write.writer]: (all[write.writer] ?? 0) + 1 }),
                {},
              ),
            writesPerSecond: Math.round((writes.length / seconds) * 10) / 10,
            writers,
            stops: snapshot.stops.filter((stop) => stop.at >= started).length,
            arms: snapshot.arms
              .filter((arm) => arm.at >= started)
              .map((arm) => `${arm.path}${arm.input ? `(${arm.input})` : ""}`),
            renders: kept,
            maxFromEnd: Math.round(state.maxFromEnd),
            maxTranslate: Math.round(state.maxTranslate),
            endFromEnd: Math.round(scroller.scrollHeight - scroller.clientHeight - scroller.scrollTop),
            following: trace.followTrace.snapshot().following as boolean,
          };
        },
      };
    }, JUMP_LATEST);
  const stopSampling = (page: Page) => page.evaluate(() => (window as any).__bottomChurn.stop()) as Promise<Sample>;

  /// Streams one turn through the in-page mock daemon (mock.ts `streamLoadTurn`): text every
  /// `chunkMs`, a tool row every `toolEvery` chunks, then its turn_result (the turn's end fold).
  const streamTurn = (page: Page, session: string, seconds: number, chunkMs: number, toolEvery: number) =>
    page.evaluate(
      async ([session, seconds, chunkMs, toolEvery]) => {
        const { MockAcpmuxSocket } = await import(/* @vite-ignore */ `${location.origin}/mock.ts`);
        const mock = MockAcpmuxSocket.live;
        const w = window as any;
        w.__bottomStream = mock.streamLoadTurn(session, {
          seconds,
          chunkChars: 24,
          chunkMs,
          toolEvery,
          fixedSchedule: true,
        });
      },
      [session, seconds, chunkMs, toolEvery] as const,
    );
  const streamDone = (page: Page) =>
    page.evaluate(async () => {
      const result = await (window as any).__bottomStream;
      return result?.deltas as number | undefined;
    });

  const report = (engine: string, scenario: string, sample: Sample) => {
    console.log(`BOTTOM-CHURN ${JSON.stringify({ engine, scenario, ...sample })}`);
    // Weak invariants, true on base: the scenario ran and the view ended at the chat's end.
    expect(sample.frames).toBeGreaterThan(10);
    // E's reader leaves the end on purpose and comes back, so only A to D must end there.
    if (scenario !== "E") expect(sample.endFromEnd).toBeLessThan(200);
    if (!STRICT) return;
    // A to D stay at the end the whole time. E leaves by the reader's wheel and comes back by it: it
    // is judged once it is back, where it must follow again and cue nothing more.
    if (scenario === "E") {
      expect(sample.following, "E follows again at the end").toBe(true);
      expect(sample.endFromEnd, "E rests at the end").toBeLessThanOrEqual(4);
      expect(sample.flipsAfterInput, "E follow flips after arriving").toBeLessThanOrEqual(FOLLOW_FLIPS_MAX);
      expect(sample.pillAfterInput, "E Jump to latest toggles after arriving").toBeLessThanOrEqual(PILL_TOGGLES_MAX);
      expect(sample.fadeAfterInput, "E bottom fade toggles after arriving").toBeLessThanOrEqual(FADE_TOGGLES_MAX);
    } else if (scenario === "D") {
      expect(sample.followFlips, "D follow flips").toBeLessThanOrEqual(D_LIMITS.flips);
      expect(sample.pillToggles, "D Jump to latest toggles").toBeLessThanOrEqual(D_LIMITS.pill);
      expect(sample.fadeToggles, "D bottom fade toggles").toBeLessThanOrEqual(D_LIMITS.fade);
      expect(sample.endFromEnd, "D rests at the end").toBeLessThanOrEqual(4);
    } else {
      expect(sample.followFlips, `${scenario} follow flips`).toBeLessThanOrEqual(FOLLOW_FLIPS_MAX);
      expect(sample.pillToggles, `${scenario} Jump to latest toggles`).toBeLessThanOrEqual(PILL_TOGGLES_MAX);
      expect(sample.fadeToggles, `${scenario} bottom fade toggles`).toBeLessThanOrEqual(FADE_TOGGLES_MAX);
      expect(sample.endFromEnd, `${scenario} rests at the end`).toBeLessThanOrEqual(4);
    }
    expect(sample.jolts, `${scenario} jolts`).toBeLessThanOrEqual(scenario === "D" ? D_LIMITS.jolts : JOLTS_MAX);
    // Back at the end, the transcript's own writes only follow the content: no ride or glide of its own.
    const own = Object.entries(sample.writersAfterInput).filter(([writer]) => writer !== "follow");
    expect(own, `${scenario} writes of its own after the reader's last input`).toEqual([]);
    expect(sample.writes, `${scenario} scroll writes`).toBeLessThanOrEqual(
      Math.max(2, sample.contentChanges * WRITES_PER_CONTENT_CHANGE_MAX + 2),
    );
  };

  for (const [engine] of engines) {
    describe(engine, () => {
      test("A: idle at the bottom of a long chat", async () => {
        const { page } = await open(engine, 80, false);
        await startSampling(page);
        await page.waitForTimeout(3000); // fixed-wait: the idle window under test
        report(engine, "A", await stopSampling(page));
        await page.close();
      });

      test("B: streaming at the bottom, tool rows and the end fold", async () => {
        const { page, session } = await open(engine, 80, false);
        await startSampling(page);
        await streamTurn(page, session, 4, 33, 30);
        const deltas = await streamDone(page);
        await rest(page);
        report(engine, "B", { ...(await stopSampling(page)), deltas });
        await page.close();
      });

      test("C: duress, thousands of rows and faster chunks", async () => {
        const { page, session } = await open(engine, 3000, true);
        await startSampling(page);
        await streamTurn(page, session, 7, 16, 20);
        const deltas = await streamDone(page);
        await rest(page);
        report(engine, "C", { ...(await stopSampling(page)), deltas });
        await page.close();
      });

      test("D: the reader's small nudges at the end while it streams", async () => {
        const { page, session } = await open(engine, 80, false);
        const box = (await page.locator(".acpmux-scroll").boundingBox())!;
        await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2);
        await startSampling(page);
        await streamTurn(page, session, 4, 33, 30);
        for (const dy of [-2, 2, -1, 3, -1, 1, 120, 2, -2, 240]) {
          await page.evaluate((dy) => (window as any).__bottomMark(`wheel ${dy}`), dy);
          await page.mouse.wheel(0, dy);
          await page.waitForTimeout(250); // fixed-wait: the reader's pace between nudges
        }
        const deltas = await streamDone(page);
        await rest(page);
        report(engine, "D", { ...(await stopSampling(page)), deltas });
        await page.close();
      });

      // Leo's case: scrolled up while it streams, then scrolled back down to the very bottom, on past
      // its end (the wheel's last events scroll nothing). Arriving is a plain state too: the view
      // follows again at once, the pill and fade go once, and nothing glides or rides on its own.
      test("E: the reader scrolls back down to the very bottom while it streams", async () => {
        const { page, session } = await open(engine, 80, false);
        const box = (await page.locator(".acpmux-scroll").boundingBox())!;
        await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2);
        await startSampling(page);
        await streamTurn(page, session, 5, 33, 30);
        // Up six screens' worth of wheel, a read, then down well past the end (the last ones scroll nothing).
        for (const dy of [-100, -100, -100, -100, -100, -100, 0, ...Array<number>(14).fill(400), 100, 100]) {
          if (dy === 0) {
            await page.waitForTimeout(500); // fixed-wait: the reader reads, parked, while it streams
            continue;
          }
          await page.evaluate((dy) => (window as any).__bottomMark(`wheel ${dy}`), dy);
          await page.mouse.wheel(0, dy);
          await page.waitForTimeout(60); // fixed-wait: a wheel's pace
        }
        // Rest at the end while the reply streams on, then while it settles.
        await page.waitForTimeout(1500); // fixed-wait: the window at the bottom under test
        const deltas = await streamDone(page);
        await rest(page);
        report(engine, "E", { ...(await stopSampling(page)), deltas });
        await page.close();
      });
    });
  }
});
