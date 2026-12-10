// cmux-web-test-timeout: 900
// l10n-allow-file: typed fixture text and diagnostics, not shipped UI.
// Shift-Return six times in the chat composer while the page is starved of CPU, the frames read one
// by one. Leo, 2026-12-08: "also shift entering in the composer the composer growing animation loses
// frames under load and the scroll thumb flickers intermittently".
//
// The real pane (`?mock`: the real direct client against the in-page mock daemon) with a seeded chat
// followed at its latest row. Load: the page's main thread is busy most of every frame (a burn of
// BURN_MS in every BURN_PERIOD_MS, as a loaded host leaves the web process a slice of a core), and in
// Chromium the CPU is throttled on top. Every painted frame is read after the pane's own observers.
//
// - The growth's frames: from each key to the card at rest, the frames the display would have shown
//   but the page did not paint (`dropped`, a gap of n refreshes drops n - 1). The burn drops frames of
//   its own with no key at all, so each run first reads QUIET_MS of frames under the same load and no
//   key: the load's floor, at its rate over the motion's time, is taken off (`added`, what the growth
//   adds). One run's count still swings with the host, so each case runs RUNS times after an unread
//   warm-up (a cold dev server and JIT), and the budget holds the median of `added` (DROPPED_BUDGET);
//   the p90, the raw counts, the host's load and the time are logged beside it.
// - The transcript renders per key: a Shift-Return grows the card a line; the transcript takes it in
//   one render, never one per frame of the motion.
// - The thumbs: nothing scrolls by hand here, so neither the transcript's thumb nor the field's ever
//   shows (`flashes`: a frame that draws one after a frame that did not).
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import os from "node:os";
import path from "node:path";
import { chromium, webkit, type Browser, type BrowserType, type Page } from "playwright";
import { installPaintedFrames } from "./support/paintedFrames";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";
import { COMPOSER_MD, COMPOSER_MD_FIELD } from "../src/agent-session/acpmux/composerSelectors";

type Frame = {
  t: number;
  card: number;
  field: number;
  viewThumb: boolean;
  viewScrollTop: number;
  viewScrollHeight: number;
  viewClientHeight: number;
  fieldThumb: boolean;
  viewMarked: boolean;
  fieldMarked: boolean;
};

const REFRESH_MS = 1000 / 60;
const BURN_MS = 10;
const BURN_PERIOD_MS = 20;
const PRESSES = 6;
const PRESS_GAP_MS = 300;
/// Frames read under the load with no key before the first, for the load's own floor.
const QUIET_MS = 1500;
/// The trace read for a key's growth: from the key to this many ms after it.
const MOTION_TRACE_MS = 250;
/// Runs per case, after one unread warm-up: the dropped-frame budget is held on their median.
const RUNS = Math.max(1, Number(process.env.SHIFT_ENTER_RUNS ?? 3) || 3);
/// The seeded chat's turns: 60 by default; a long session (RFD 0262's duress, `SHIFT_ENTER_TURNS=1000`) reads the
/// same frames with that many turns in the transcript.
const TURNS = Math.max(1, Number(process.env.SHIFT_ENTER_TURNS ?? 60) || 60);
/// The growth's dropped frames over the six keys, median of RUNS, per engine: what the growth may add over
/// the load's own floor (0 with no key on a quiet host). Set from the base's distribution, base and head
/// interleaved in one job (scripts/measure/composer-shift-enter-frames.sh, rounds=5 runs=2, 30 cores, load
/// 0.04-0.18 a core): base Chromium (4x throttle) median 16, p90 18, its rounds' medians 15.5-17.5; base WebKit
/// median 9, p90 14, rounds 7.5-20.5. The head (the room taken after the growth's first frame, listDockMotion.ts
/// `grew`) read Chromium median 14, p90 16, rounds 12-15, and WebKit median 3.5, p90 5, rounds 3-4.5. WebKit's gap is
/// wide: its budget sits under every base round and well over every head round, so the base fails it and a
/// regression back to the key's own frame does too. Chromium's rounds overlap within a frame or two (15.5 against
/// 15): its bound is loose, over the head's p90, a gross regression's guard that a noisy run does not trip.
const DROPPED_BUDGET: Record<string, number> = { chromium: 18, webkit: 6 };
/// The host's load (1-minute average) per core above which the budget is read and logged, not held. A loaded
/// pool's own jobs take frames the growth does not: at 0.6-0.9 a core the head read Chromium 12-19 (the base
/// 19-30), at 1.1-1.5 a core 18.5 (median), and one round at 7 a core printed nothing (96 cores, the final head
/// against the base). A budget held there reds whatever runs beside a busy pool. The thumb and render checks
/// hold at any load.
const BUDGET_LOAD_PER_CORE = 0.5;

/// The `q` quantile (0..1) of `values`, nearest rank.
const quantile = (values: number[], q: number) => {
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[Math.min(sorted.length - 1, Math.max(0, Math.ceil(q * sorted.length) - 1))] ?? 0;
};

await requireBrowserLane("composer-shift-enter-load.test.ts", async () => {
  setDefaultTimeout(Math.max(380_000, (RUNS + 1) * 130_000));
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  beforeAll(async () => {
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, "/?mock");
  });
  afterAll(async () => {
    await vite?.close();
  });

  /// The page side: `__sel.start()` records one Frame per painted frame, read after the pane's own
  /// observers (a probe resized in each frame's callbacks, as composer-smooth-grow.test.ts reads).
  const sampler = ({ COMPOSER_MD_FIELD }: { COMPOSER_MD_FIELD: string }) => {
    const w = window as unknown as {
      __sel: { frames: Frame[]; costs: unknown; marks: unknown; start(): void; stop(): void };
    };
    // A scroller's thumb is drawn while it overflows with ink up: the stylesheet's ink (none at rest
    // under the app's fade, full while marked scrolling) or the fade's script-stepped one, both read
    // from the computed property. A settling minimal scroller (the composer's field) draws none.
    const thumb = (element: HTMLElement) => {
      if (element.scrollHeight <= element.clientHeight) return false;
      if (element.hasAttribute("data-cmux-scroller-settling")) return false;
      const ink = Number.parseFloat(getComputedStyle(element).getPropertyValue("--cmux-shown-scroller-ink"));
      return Number.isFinite(ink) && ink > 0;
    };
    // Every time a scroller is marked scrolling (its thumb fades in) and every scroll event on it,
    // counted directly: a mark lasts SCROLLING_HIDE_MS, so one mark is one flash whatever the
    // frames sampled.
    const marks = { view: 0, field: 0, viewScrolls: 0, fieldScrolls: 0 };
    let marker: MutationObserver | undefined;
    let scrolled: ((event: Event) => void) | undefined;
    let frameTime = 0;
    const read = (): Frame | undefined => {
      const view = document.querySelector<HTMLElement>(".acpmux-scroll");
      const card = document.querySelector<HTMLElement>(".acpmux-composer-box");
      const field = document.querySelector<HTMLElement>(COMPOSER_MD_FIELD);
      if (!view || !card || !field) return undefined;
      const round = (value: number) => Math.round(value * 100) / 100;
      return {
        t: round(frameTime),
        card: round(card.getBoundingClientRect().height),
        field: round(field.getBoundingClientRect().height),
        viewThumb: thumb(view),
        viewScrollTop: round(view.scrollTop),
        viewScrollHeight: round(view.scrollHeight),
        viewClientHeight: round(view.clientHeight),
        fieldThumb: thumb(field),
        viewMarked: view.hasAttribute("data-cmux-scrolling"),
        fieldMarked: field.hasAttribute("data-cmux-scrolling"),
      };
    };
    let stop: (() => void) | undefined;
    let observer: ResizeObserver | undefined;
    let loafs: PerformanceObserver | undefined;
    const costs = {
      frames: 0,
      ms: 0,
      scriptMs: 0,
      layoutMs: 0,
      forcedMs: 0,
      scripts: {} as Record<string, number>,
      /// Each long frame: start (page ms), length, its render's part, its scripts.
      entries: [] as {
        at: number;
        ms: number;
        render: number;
        scripts: string[];
      }[],
    };
    w.__sel = {
      frames: [],
      costs,
      marks,
      start() {
        w.__sel.frames = [];
        const view = document.querySelector<HTMLElement>(".acpmux-scroll")!;
        const field = document.querySelector<HTMLElement>(COMPOSER_MD_FIELD)!;
        marker = new MutationObserver((records) => {
          for (const record of records) {
            const target = record.target as HTMLElement;
            if (record.oldValue !== null || !target.hasAttribute("data-cmux-scrolling")) continue;
            if (target === view) marks.view++;
            else if (target === field) marks.field++;
          }
        });
        for (const element of [view, field])
          marker.observe(element, {
            attributes: true,
            attributeFilter: ["data-cmux-scrolling"],
            attributeOldValue: true,
          });
        scrolled = (event: Event) => {
          if (event.target === view) marks.viewScrolls++;
          else if (event.target === field) marks.fieldScrolls++;
        };
        document.addEventListener("scroll", scrolled, {
          capture: true,
          passive: true,
        });
        // Where a long frame's time goes (Chromium's long-animation-frame entries): its scripts by
        // source and its style and layout, the burn's own task excluded.
        try {
          loafs = new PerformanceObserver((list) => {
            for (const entry of list.getEntries() as any[]) {
              costs.entries.push({
                at: entry.startTime,
                ms: Math.round(entry.duration),
                render: entry.renderStart ? Math.round(entry.startTime + entry.duration - entry.renderStart) : 0,
                scripts: (entry.scripts ?? []).map(
                  (script: any) =>
                    `${Math.round(script.duration)}:${script.invoker ?? ""}${script.sourceFunctionName ? ` ${script.sourceFunctionName}` : ""}@${
                      String(script.sourceURL ?? "")
                        .split("/")
                        .pop()
                        ?.split("?")[0]
                    }:${script.sourceCharPosition ?? ""}`,
                ),
              });
              costs.frames++;
              costs.ms += entry.duration;
              if (entry.styleAndLayoutStart)
                costs.layoutMs += entry.startTime + entry.duration - entry.styleAndLayoutStart;
              for (const script of entry.scripts ?? []) {
                const name = `${script.invoker ?? ""} ${String(script.sourceFunctionName ?? "")}@${String(
                  script.sourceURL ?? "",
                )
                  .split("/")
                  .pop()}`;
                if (name.includes("startBurn") || name.includes("tick")) continue;
                costs.scriptMs += script.duration;
                costs.scripts[name] = (costs.scripts[name] ?? 0) + script.duration;
                costs.forcedMs += script.forcedStyleAndLayoutDuration ?? 0;
              }
            }
          });
          loafs.observe({ type: "long-animation-frame", buffered: false });
        } catch {}
        const probe = document.createElement("div");
        probe.style.cssText = "position:fixed;left:0;top:0;height:1px;width:1px;pointer-events:none;visibility:hidden";
        document.body.append(probe);
        observer = new ResizeObserver(() => {
          const frame = read();
          if (frame) w.__sel.frames.push(frame);
        });
        observer.observe(probe);
        let wide = false;
        stop = window.cmuxAfterPaint(
          () => true,
          (time) => {
            frameTime = time;
            wide = !wide;
            probe.style.width = wide ? "2px" : "1px";
          },
        );
        w.__sel.stop = () => {
          stop?.();
          observer?.disconnect();
          loafs?.disconnect();
          marker?.disconnect();
          if (scrolled) document.removeEventListener("scroll", scrolled, { capture: true });
          probe.remove();
        };
      },
      stop() {},
    };
  };

  /// A main thread busy BURN_MS in every BURN_PERIOD_MS, until stopped.
  const startBurn = ({ burn, period }: { burn: number; period: number }) => {
    const w = window as unknown as { __burnStop?: () => void };
    let on = true;
    const tick = () => {
      if (!on) return;
      const until = performance.now() + burn;
      while (performance.now() < until) {
        /* busy */
      }
      setTimeout(tick, period - burn);
    };
    tick();
    w.__burnStop = () => (on = false);
  };

  const rest = async (page: Page) => {
    await page.waitForFunction(
      () => document.querySelector(".acpmux-composer-box")!.getAnimations({ subtree: true }).length === 0,
      null,
      { timeout: 60_000 },
    );
    await page.evaluate(() => window.cmuxPaintFrame());
    await page.evaluate(() => window.cmuxPaintFrame());
  };

  const measure = async (name: string, engine: BrowserType, throttle: number, prefill: number) => {
    if (!(await probeEngineOrSkip(`composer-shift-enter-load ${name}`, name, engine))) return undefined;
    const browser: Browser = await engine.launch({ headless: true });
    try {
      // SHIFT_ENTER_VIDEO=<label>: each case recorded to $FAST_CHECKS_OUT (the recorder takes CPU, so the numbers
      // come from a run without it).
      const video = process.env.SHIFT_ENTER_VIDEO;
      const videoDir = process.env.FAST_CHECKS_OUT || "/tmp";
      const context = await browser.newContext({
        viewport: { width: 1100, height: 820 },
        ...(video
          ? {
              recordVideo: {
                dir: videoDir,
                size: { width: 1100, height: 820 },
              },
            }
          : {}),
      });
      const page = await context.newPage();
      // The chat as it ships: the dev build's layout watch reads every drawn row each frame
      // (conversation/layoutWatch.ts `layoutWatchWanted`), work a shipped page never does.
      await page.addInitScript(() => localStorage.setItem("cmux.layoutWatch", "0"));
      await page.emulateMedia({ reducedMotion: "no-preference" });
      const { port } = vite!.httpServer!.address() as { port: number };
      // A load can stall on a busy host (a cold dev server's transform, its dependency reload: no hook after
      // 240 s, nothing logged); the page is loaded again, up to three times, before anything is read.
      for (let load = 1; ; load++) {
        await page.goto(`http://127.0.0.1:${port}/?mock`);
        try {
          await page.waitForFunction(() => "cmuxAcpmuxDebug" in window, null, {
            timeout: 90_000,
          });
          break;
        } catch (error) {
          if (load >= 3) throw error;
          console.log(`SHIFT-ENTER-RELOAD ${name} load ${load} stalled`);
        }
      }
      const seeded = (await page.evaluate((turns) => (window as any).cmuxAcpmuxDebug.loadSeed(turns), TURNS)) as Record<
        string,
        any
      >;
      expect(seeded.error).toBeUndefined();
      // The app's pane theme fades the agent chat's thumbs at rest (paneTheme.ts); the mock page may not.
      await page.evaluate(() => document.documentElement.setAttribute("data-cmux-scroller-fade", ""));
      await installPaintedFrames(page);
      await page.evaluate(sampler, { COMPOSER_MD_FIELD });
      await page.locator(COMPOSER_MD).click();
      await page.keyboard.type("x");
      // A long draft: lines typed at rest, past the field's cap, so the presses scroll the field.
      for (let line = 0; line < prefill; line++) {
        await page.keyboard.press("Shift+Enter");
        await page.keyboard.type("x");
      }
      await rest(page);
      // Past the typing's own scrolling mark (scrollers.ts SCROLLING_HIDE_MS) and the thumb's fade.
      await page.waitForFunction(
        (selector) => !document.querySelector(selector)!.hasAttribute("data-cmux-scrolling"),
        COMPOSER_MD_FIELD,
        { timeout: 10_000 },
      );
      // And past its fade: no ink left on the field.
      await page.waitForFunction(
        (selector) =>
          !(
            Number.parseFloat(
              getComputedStyle(document.querySelector(selector)!).getPropertyValue("--cmux-shown-scroller-ink"),
            ) > 0
          ),
        COMPOSER_MD_FIELD,
        { timeout: 10_000 },
      );
      const perf = "/perf.ts";
      await page.evaluate(async (url) => (await import(/* @vite-ignore */ url)).acpmuxPerf.resetRenders(), perf);
      if (throttle > 1) {
        const cdp = await page.context().newCDPSession(page);
        await cdp.send("Emulation.setCPUThrottlingRate", { rate: throttle });
      }
      // Chromium's own trace of the presses: main-thread time by event (nested events counted in their own name
      // as well as their parent's).
      const trace = throttle > 1 ? await page.context().newCDPSession(page) : undefined;
      const events: any[] = [];
      if (trace) {
        trace.on("Tracing.dataCollected", ({ value }: { value: any[] }) => events.push(...value));
        await trace.send("Tracing.start", {
          categories: "devtools.timeline,disabled-by-default-devtools.timeline,blink",
          transferMode: "ReportEvents",
        } as never);
      }
      await page.evaluate(startBurn, { burn: BURN_MS, period: BURN_PERIOD_MS });
      await page.evaluate(() => (window as any).__sel.start());
      const quietFrom = await page.evaluate(() => performance.now());
      // fixed-wait: the load's floor, frames read under the burn with no key.
      await page.waitForTimeout(QUIET_MS);
      const quiet = {
        from: quietFrom,
        until: await page.evaluate(() => performance.now()),
      };
      // SHIFT_ENTER_CPU_PROFILE=1: a sampled JS profile of the presses, self and total ms per function.
      const profiling = trace && process.env.SHIFT_ENTER_CPU_PROFILE ? trace : undefined;
      if (profiling) {
        await profiling.send("Profiler.enable");
        await profiling.send("Profiler.setSamplingInterval", { interval: 200 });
        await profiling.send("Profiler.start");
      }
      const pressedAt: number[] = [];
      for (let press = 0; press < PRESSES; press++) {
        pressedAt.push(
          await page.evaluate(() => {
            // The trace's clock against the page's: a TimeStamp event at this key.
            console.timeStamp("shift-enter-key");
            return performance.now();
          }),
        );
        await page.keyboard.press("Shift+Enter");
        // fixed-wait: the keys' own cadence, a person pressing Shift-Return about three times a second.
        await page.waitForTimeout(PRESS_GAP_MS);
      }
      await rest(page);
      if (profiling) {
        const { profile } = (await profiling.send("Profiler.stop")) as { profile: any };
        const nodes = new Map<number, any>(profile.nodes.map((node: any) => [node.id, node]));
        const parent = new Map<number, number>();
        for (const node of profile.nodes) for (const child of node.children ?? []) parent.set(child, node.id);
        const label = (node: any) =>
          `${node.callFrame.functionName || "(anon)"}@${String(node.callFrame.url).split("/").at(-1)?.split("?")[0]}:${node.callFrame.lineNumber + 1}`;
        const self = new Map<string, number>();
        const total = new Map<string, number>();
        profile.samples.forEach((id: number, index: number) => {
          const ms = (profile.timeDeltas[index + 1] ?? 0) / 1000;
          const leaf = nodes.get(id);
          if (!leaf || /burn|idle|program|garbage/i.test(leaf.callFrame.functionName)) return;
          self.set(label(leaf), (self.get(label(leaf)) ?? 0) + ms);
          const seen = new Set<string>();
          for (let at: number | undefined = id; at !== undefined; at = parent.get(at)) {
            const name = label(nodes.get(at));
            if (seen.has(name)) continue;
            seen.add(name);
            total.set(name, (total.get(name) ?? 0) + ms);
          }
        });
        const top = (map: Map<string, number>, n: number) =>
          [...map]
            .sort((x, y) => y[1] - x[1])
            .slice(0, n)
            .map(([fn, ms]) => `${Math.round(ms)} ${fn}`);
        console.log(`SHIFT-ENTER-CPU-SELF ${name} ${prefill} ${JSON.stringify(top(self, 40))}`);
        console.log(`SHIFT-ENTER-CPU-TOTAL ${name} ${prefill} ${JSON.stringify(top(total, 80))}`);
      }
      const frames = (await page.evaluate(() => {
        const sel = (window as any).__sel;
        sel.stop();
        (window as any).__burnStop?.();
        return sel.frames;
      })) as Frame[];
      const marks = (await page.evaluate(() => (window as any).__sel.marks)) as Record<string, number>;
      if (trace) {
        const done = new Promise((resolve) => trace.once("Tracing.tracingComplete", resolve));
        await trace.send("Tracing.end");
        await done;
        const main = events.find((event) => event.name === "thread_name" && event.args?.name === "CrRendererMain");
        const byName = new Map<string, { ms: number; n: number }>();
        for (const event of events) {
          if (event.ph !== "X" || !main || event.pid !== main.pid || event.tid !== main.tid) continue;
          const data = event.args?.data ?? event.args?.beginData ?? {};
          const where =
            event.name === "FunctionCall"
              ? ` ${data.functionName ?? ""}@${String(data.url ?? "")
                  .split("/")
                  .pop()}`
              : "";
          const key = event.name + where;
          const one = byName.get(key) ?? { ms: 0, n: 0 };
          one.ms += (event.dur ?? 0) / 1000;
          one.n++;
          byName.set(key, one);
        }
        const top = [...byName]
          .filter(([key]) => !key.includes("tick@") && !key.includes("startBurn"))
          .sort((a, b) => b[1].ms - a[1].ms)
          .slice(0, 16)
          .map(([key, one]) => `${Math.round(one.ms)}ms x${one.n} ${key}`);
        console.log(`SHIFT-ENTER-TRACE ${name} ${prefill} ${JSON.stringify(top)}`);
        // The same, only from each key to MOTION_TRACE_MS after it: the growth's frames.
        const stamps = events
          .filter((event) => event.name === "TimeStamp" && event.args?.data?.message === "shift-enter-key")
          .map((event) => event.ts / 1000)
          .sort((a, b) => a - b);
        if (stamps.length === pressedAt.length) {
          const inMotion = new Map<string, { ms: number; n: number }>();
          for (const event of events) {
            if (event.ph !== "X" || !main || event.pid !== main.pid || event.tid !== main.tid) continue;
            const at = event.ts / 1000;
            if (!stamps.some((stamp) => at >= stamp && at < stamp + MOTION_TRACE_MS)) continue;
            const data = event.args?.data ?? event.args?.beginData ?? {};
            const where =
              event.name === "FunctionCall"
                ? ` ${data.functionName ?? ""}@${
                    String(data.url ?? "")
                      .split("/")
                      .pop()
                      ?.split("?")[0]
                  }`
                : "";
            const one = inMotion.get(event.name + where) ?? { ms: 0, n: 0 };
            one.ms += (event.dur ?? 0) / 1000;
            one.n++;
            inMotion.set(event.name + where, one);
          }
          console.log(
            `SHIFT-ENTER-MOTION-TRACE ${name} ${prefill} ${JSON.stringify(
              [...inMotion]
                .filter(([key]) => !key.includes("tick@") && !key.includes("startBurn"))
                .sort((a, b) => b[1].ms - a[1].ms)
                .slice(0, 24)
                .map(([key, one]) => `${Math.round(one.ms)}ms x${one.n} ${key}`),
            )}`,
          );
          // Who forces style and layout in those windows: each forced pass under its innermost script.
          const near = (event: any) =>
            event.ph === "X" &&
            main &&
            event.pid === main.pid &&
            event.tid === main.tid &&
            stamps.some((stamp) => event.ts / 1000 >= stamp && event.ts / 1000 < stamp + MOTION_TRACE_MS);
          const calls = events.filter(
            (event) =>
              near(event) &&
              (event.name === "FunctionCall" ||
                event.name === "FireAnimationFrame" ||
                event.name === "EventDispatch" ||
                event.name === "TimerFire" ||
                event.name === "FireIdleCallback"),
          );
          const forcedBy = new Map<string, { ms: number; n: number }>();
          for (const event of events) {
            if (event.name !== "Blink.ForcedStyleAndLayout.UpdateTime" || !near(event)) continue;
            let inner: any;
            for (const call of calls)
              if (
                call.ts <= event.ts &&
                call.ts + (call.dur ?? 0) >= event.ts + (event.dur ?? 0) &&
                (!inner || call.ts >= inner.ts)
              )
                inner = call;
            const data = inner?.args?.data ?? {};
            const key = !inner
              ? "(none)"
              : inner.name === "FunctionCall"
                ? `${data.functionName || "(anon)"}@${
                    String(data.url ?? "")
                      .split("/")
                      .pop()
                      ?.split("?")[0]
                  }:${data.lineNumber ?? ""}`
                : `${inner.name} ${data.type ?? ""}`;
            const one = forcedBy.get(key) ?? { ms: 0, n: 0 };
            one.ms += (event.dur ?? 0) / 1000;
            one.n++;
            forcedBy.set(key, one);
          }
          console.log(
            `SHIFT-ENTER-FORCED ${name} ${prefill} ${JSON.stringify(
              [...forcedBy]
                .sort((a, b) => b[1].ms - a[1].ms)
                .slice(0, 16)
                .map(([key, one]) => `${Math.round(one.ms)}ms x${one.n} ${key}`),
            )}`,
          );
        } else console.log(`SHIFT-ENTER-MOTION-TRACE ${name} stamps=${stamps.length}`);
      }
      const costs = (await page.evaluate(() => (window as any).__sel.costs)) as {
        scripts: Record<string, number>;
        entries: { at: number; ms: number; render: number; scripts: string[] }[];
      } & Record<string, number>;
      const top = Object.entries(costs.scripts)
        .sort((a, b) => b[1] - a[1])
        .slice(0, 8)
        .map(([name, ms]) => `${Math.round(ms)}ms ${name}`);
      console.log(
        `SHIFT-ENTER-COST ${name} ${prefill} ${JSON.stringify({ longFrames: costs.frames, ms: Math.round(costs.ms), scriptMs: Math.round(costs.scriptMs), layoutMs: Math.round(costs.layoutMs), forcedMs: Math.round(costs.forcedMs), top })}`,
      );
      const at0 = pressedAt[0] ?? 0;
      console.log(
        `SHIFT-ENTER-LOAFS ${name} ${prefill} ${JSON.stringify(
          costs.entries
            .filter((entry) => entry.at + entry.ms >= at0)
            .map((entry) => `${Math.round(entry.at - at0)}+${entry.ms} r${entry.render} ${entry.scripts.join(" | ")}`),
        )}`,
      );
      const renders = (await page.evaluate(
        async (url) => Object.fromEntries((await import(/* @vite-ignore */ url)).acpmuxPerf.renders),
        perf,
      )) as Record<string, number>;
      await page.close();
      await context.close();
      if (video) {
        const recorded = await page.video()?.path();
        const named = path.join(videoDir, `shift-enter-${video}-${name}-${prefill ? "past-cap" : "one-line"}.webm`);
        if (recorded) await Bun.write(named, Bun.file(recorded));
        console.log(`SHIFT-ENTER-VIDEO ${named}`);
      }
      return { frames, pressedAt, renders, marks, quiet };
    } finally {
      await browser.close();
    }
  };

  /// The frames from each key until the card has held still for four frames.
  const report = (
    name: string,
    run: {
      frames: Frame[];
      pressedAt: number[];
      renders: Record<string, number>;
      marks: Record<string, number>;
      quiet: { from: number; until: number };
    },
  ) => {
    const { frames, pressedAt, renders, marks, quiet } = run;
    // The load's floor: frames it drops per ms with no key.
    const still = frames.filter((frame) => frame.t >= quiet.from && frame.t <= quiet.until);
    let floorDropped = 0;
    for (let index = 1; index < still.length; index++)
      floorDropped += Math.max(0, Math.round((still[index]!.t - still[index - 1]!.t) / REFRESH_MS) - 1);
    const floorPerMs = still.length > 1 ? floorDropped / (still.at(-1)!.t - still[0]!.t) : 0;
    let motionMs = 0;
    /// Per key, each moving frame as `ms since the frame before:px the card grew so far`.
    const gaps: string[][] = [];
    let dropped = 0;
    let motionFrames = 0;
    let worstGap = 0;
    let firstFrameShare = 0;
    for (let press = 0; press < pressedAt.length; press++) {
      const from = pressedAt[press]!;
      const until = pressedAt[press + 1] ?? Infinity;
      const window = frames.filter((frame) => frame.t >= from && frame.t < until);
      const before = frames.filter((frame) => frame.t < from).at(-1)?.card ?? window[0]?.card ?? 0;
      const end = window.at(-1)?.card ?? before;
      const growth = end - before;
      let last = -1;
      for (let index = 0; index < window.length; index++) {
        const previous = index ? window[index - 1]!.card : before;
        if (Math.abs(window[index]!.card - previous) >= 0.05) last = index;
      }
      const moving = window.slice(0, last + 1);
      motionFrames += moving.length;
      gaps.push(
        moving.map((frame, index) => {
          const previous = index ? moving[index - 1]!.t : (frames.filter((one) => one.t < from).at(-1)?.t ?? from);
          return `${Math.round(frame.t - previous)}:${Math.round(frame.card - before)}`;
        }),
      );
      let prior = frames.filter((frame) => frame.t < from).at(-1)?.t ?? from;
      if (moving.length) motionMs += moving.at(-1)!.t - prior;
      for (const frame of moving) {
        const gap = frame.t - prior;
        worstGap = Math.max(worstGap, gap);
        dropped += Math.max(0, Math.round(gap / REFRESH_MS) - 1);
        prior = frame.t;
      }
      const first = moving[0];
      if (first && Math.abs(growth) > 0.5)
        firstFrameShare = Math.max(firstFrameShare, Math.abs(first.card - before) / Math.abs(growth));
    }
    // Each time a thumb comes or goes, ms from the first key: where a flicker falls against the keys.
    for (const key of ["viewThumb", "fieldThumb"] as const) {
      const turns = frames.flatMap((frame, index) =>
        index === 0 || frame[key] !== frames[index - 1]![key]
          ? [`${Math.round(frame.t - (pressedAt[0] ?? 0))}:${frame[key] ? "on" : "off"}`]
          : [],
      );
      console.log(
        `SHIFT-ENTER-TURNS ${name} ${key} keys=${JSON.stringify(pressedAt.map((at) => Math.round(at - (pressedAt[0] ?? 0))))} ${JSON.stringify(turns)}`,
      );
    }
    const onsets = (key: "viewMarked" | "fieldMarked") =>
      frames.reduce((sum, frame, index) => sum + (frame[key] && !(index && frames[index - 1]![key]) ? 1 : 0), 0);
    const flashes = (key: "viewThumb" | "fieldThumb") =>
      frames.reduce((sum, frame, index) => sum + (frame[key] && !(index && frames[index - 1]![key]) ? 1 : 0), 0);
    const result = {
      engine: name,
      presses: pressedAt.length,
      grew: Math.round((frames.at(-1)!.card - frames[0]!.card) * 100) / 100,
      motionFrames,
      dropped,
      floorPerSecond: Math.round(floorPerMs * 1000 * 10) / 10,
      added: Math.round((dropped - floorPerMs * motionMs) * 10) / 10,
      worstGapMs: Math.round(worstGap * 10) / 10,
      firstFrameShare: Math.round(firstFrameShare * 100) / 100,
      transcriptRenders: renders.transcript ?? 0,
      viewThumbFlashes: flashes("viewThumb"),
      viewThumbFrames: frames.filter((frame) => frame.viewThumb).length,
      fieldThumbFlashes: flashes("fieldThumb"),
      fieldThumbFrames: frames.filter((frame) => frame.fieldThumb).length,
      // Marks a painted frame drew (its thumb faded in); the observer's count also has marks set and dropped
      // in one frame's steps, before any paint (the edit's caret reveal, then the growth taking the field).
      viewMarkedScrolling: onsets("viewMarked"),
      fieldMarkedScrolling: onsets("fieldMarked"),
      viewMarksSet: marks.view,
      fieldMarksSet: marks.field,
      viewScrollEvents: marks.viewScrolls,
      fieldScrollEvents: marks.fieldScrolls,
      viewScrollHeights: new Set(frames.map((frame) => frame.viewScrollHeight)).size,
      // The thumb jumps: a frame where the followed transcript is off its end (the thumb drawn short of
      // the bottom), and the thumb's length changing from frame to frame.
      viewOffEndFrames: frames.filter(
        (frame) => frame.viewScrollHeight - frame.viewScrollTop - frame.viewClientHeight > 0.5,
      ).length,
      viewThumbLengths: new Set(
        frames.map((frame) => Math.round((frame.viewClientHeight ** 2 / Math.max(1, frame.viewScrollHeight)) * 2) / 2),
      ).size,
      framesRead: frames.length,
    };
    console.log(`SHIFT-ENTER-LOAD ${JSON.stringify(result)}`);
    console.log(
      `SHIFT-ENTER-GAPS ${name} at=${JSON.stringify(pressedAt.map((at, press) => (frames.filter((frame) => frame.t < at).at(-1) ? Math.round(frames.filter((frame) => frame.t < at).at(-1)!.t - (pressedAt[0] ?? 0)) : press)))} keys=${JSON.stringify(pressedAt.map((at) => Math.round(at - (pressedAt[0] ?? 0))))} ${JSON.stringify(gaps)}`,
    );
    return result;
  };

  for (const [name, engine, throttle] of [
    ["chromium", chromium, 4],
    ["webkit", webkit, 1],
  ] as const)
    for (const [draft, prefill] of [
      ["one line", 0],
      ["past the cap", 24],
    ] as const)
      test(`Shift-Return x${PRESSES} under load (${name}, ${draft}): no thumb flashes, one transcript render a key, dropped frames in budget`, async () => {
        const added: number[] = [];
        const dropped: number[] = [];
        const loads: number[] = [];
        for (let attempt = -1; attempt < RUNS; attempt++) {
          const run = await measure(name, engine, throttle, prefill);
          if (!run) return;
          // The warm-up: a cold dev server and JIT, unread.
          if (attempt < 0) continue;
          const result = report(`${name} ${draft}`, run);
          added.push(result.added);
          dropped.push(result.dropped);
          loads.push(os.loadavg()[0]!);
          if (!prefill) expect(result.grew, "the card grew a line a key").toBeGreaterThan(0);
          expect(result.viewThumbFlashes, "transcript thumb flashes with nothing scrolled by hand").toBe(0);
          expect(result.viewMarkedScrolling, "transcript marked scrolling by a Shift-Return").toBe(0);
          if (!prefill) {
            expect(result.fieldThumbFlashes, "composer thumb flashes with nothing scrolled by hand").toBe(0);
            expect(result.fieldMarkedScrolling, "composer marked scrolling by a growth it fits").toBe(0);
          } else {
            // A long draft's caret scrolls it: its thumb shows (scroller-send-no-flash.test.ts), once for keys a
            // person presses three times a second, never off and on again between them.
            expect(result.fieldThumbFlashes, "composer thumb off and on again between keys").toBeLessThanOrEqual(1);
          }
          expect(result.transcriptRenders, "transcript renders over the keys").toBeLessThanOrEqual(PRESSES * 2);
        }
        const median = quantile(added, 0.5);
        // The busiest the host was over the runs, a core.
        const loadPerCore = Math.max(...loads, os.loadavg()[0]!) / os.cpus().length;
        console.log(
          `SHIFT-ENTER-DROPPED ${JSON.stringify({ engine: name, draft, turns: TURNS, runs: added.length, added, median, p90: quantile(added, 0.9), dropped, droppedMedian: quantile(dropped, 0.5), loadPerCore: Math.round(loadPerCore * 100) / 100, load1: Math.round(os.loadavg()[0]! * 10) / 10, cores: os.cpus().length, at: new Date().toISOString() })}`,
        );
        // A draft past the cap does not grow: its keys scroll the field, and nothing waits on the transcript.
        if (!prefill && loadPerCore > BUDGET_LOAD_PER_CORE)
          console.log(
            `SHIFT-ENTER-OVERLOADED ${name}: load ${loadPerCore.toFixed(2)} a core over ${BUDGET_LOAD_PER_CORE}, budget ${DROPPED_BUDGET[name]} read (median ${median}), not held`,
          );
        else if (!prefill)
          expect(
            median,
            `growth's dropped frames over the load's floor, median of ${added.length} (${added.join(", ")})`,
          ).toBeLessThanOrEqual(DROPPED_BUDGET[name]!);
      });
});
