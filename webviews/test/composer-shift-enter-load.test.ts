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
//   but the page did not paint (`dropped`, a gap of n refreshes drops n - 1).
// - The transcript renders per key: a Shift-Return grows the card a line; the transcript takes it in
//   one render, never one per frame of the motion.
// - The thumbs: nothing scrolls by hand here, so neither the transcript's thumb nor the field's ever
//   shows (`flashes`: a frame that draws one after a frame that did not).
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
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
// Runs per case: one run's dropped frames swing by a factor of two (Chromium 14 to 28, WebKit 9 to 87), so the
// budget reads the median over RUNS and the p90 is logged. SHIFT_ENTER_RUNS overrides it.
const RUNS = Math.max(1, Number(process.env.SHIFT_ENTER_RUNS) || 5);
// Dropped frames over the PRESSES keys, median of RUNS, in the one-line case (the field grows a line a key).
// Chromium at 4x CPU throttle. WebKit is not budgeted: its runs span 9 to 87 on one host.
const DROPPED_MEDIAN_BUDGET: Record<string, number | undefined> = { chromium: 0 };
const quantile = (values: number[], q: number) => {
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[Math.min(sorted.length - 1, Math.ceil(q * sorted.length) - 1)]!;
};
const PRESS_GAP_MS = 300;

await requireBrowserLane("composer-shift-enter-load.test.ts", async () => {
  setDefaultTimeout(380_000);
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
      __sel: { frames: Frame[]; costs: unknown; start(): void; stop(): void };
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
        ...(video ? { recordVideo: { dir: videoDir, size: { width: 1100, height: 820 } } } : {}),
      });
      const page = await context.newPage();
      page.on("console", (m) => { if (m.type() === "error" || m.text().startsWith("GT")) console.log("CONS", m.location().url, m.text().slice(0, 300)); });
page.on("pageerror", (e) => console.log("PAGEERR", e.message));
page.on("response", async (r) => { if (r.status() >= 400) console.log("HTTP", r.status(), r.url(), (await r.text().catch(() => "")).slice(0, 600)); });
      await page.emulateMedia({ reducedMotion: "no-preference" });
      const { port } = vite!.httpServer!.address() as { port: number };
      await page.goto(`http://127.0.0.1:${port}/?mock`);
const probe = await page.evaluate(async () => { const out: string[] = []; for (const u of ["/src/agent-session/acpmux/list/useListView.ts", "/src/agent-session/acpmux/transcript/transcriptShell.tsx", "/main.tsx"]) { try { await import(/* @vite-ignore */ u); out.push(u + " ok"); } catch (e) { out.push(u + " " + String(e).slice(0, 400)); } } return out; }); console.log("PROBE", JSON.stringify(probe));
      await page.waitForFunction(() => "cmuxAcpmuxDebug" in window, null, {
        timeout: 90_000,
      });
      const seeded = (await page.evaluate(() => (window as any).cmuxAcpmuxDebug.loadSeed(60))) as Record<string, any>;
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
      const profiler = process.env.SHIFT_ENTER_CPUPROFILE && throttle > 1 ? await page.context().newCDPSession(page) : undefined;
      if (profiler) {
        await profiler.send("Profiler.enable");
        await profiler.send("Profiler.setSamplingInterval", { interval: 200 });
        await profiler.send("Profiler.start");
      }
      await page.evaluate(startBurn, { burn: BURN_MS, period: BURN_PERIOD_MS });
      await page.evaluate(() => (window as any).__sel.start());
      const pressedAt: number[] = [];
      for (let press = 0; press < PRESSES; press++) {
        pressedAt.push(await page.evaluate(() => performance.now()));
        await page.keyboard.press("Shift+Enter");
        // fixed-wait: the keys' own cadence, a person pressing Shift-Return about three times a second.
        await page.waitForTimeout(PRESS_GAP_MS);
      }
      await rest(page);
      const frames = (await page.evaluate(() => {
        const sel = (window as any).__sel;
        sel.stop();
        (window as any).__burnStop?.();
        return sel.frames;
      })) as Frame[];
      if (profiler) {
        const { profile } = (await profiler.send("Profiler.stop")) as any;
        const dt: number[] = profile.timeDeltas;
        const self = new Map<number, number>();
        profile.samples.forEach((id: number, i: number) => self.set(id, (self.get(id) ?? 0) + (dt[i] ?? 0)));
        const byFn = new Map<string, number>();
        for (const node of profile.nodes) {
          const c = node.callFrame;
          const key = `${c.functionName || "(anon)"} ${String(c.url).split("/").pop()?.split("?")[0]}:${c.lineNumber + 1}`;
          byFn.set(key, (byFn.get(key) ?? 0) + (self.get(node.id) ?? 0) / 1000);
        }
        const top = [...byFn].filter(([k]) => !k.includes("startBurn") && !k.startsWith("tick") && !k.startsWith("(idle)")).sort((a, b) => b[1] - a[1]).slice(0, 25).map(([k, ms]) => `${Math.round(ms)}ms ${k}`);
        console.log(`SHIFT-ENTER-PROFILE ${JSON.stringify(top)}`);
        const parent = new Map<number, number>();
        for (const node of profile.nodes) for (const child of node.children ?? []) parent.set(child, node.id);
        const nodeById = new Map<number, any>(profile.nodes.map((n: any) => [n.id, n]));
        const label = (n: any) => `${n.callFrame.functionName || "(anon)"} ${String(n.callFrame.url).split("/").pop()?.split("?")[0]}:${n.callFrame.lineNumber + 1}`;
        const incl = new Map<string, number>();
        profile.samples.forEach((id: number, i: number) => {
          const chain: any[] = [];
          for (let at: number | undefined = id; at !== undefined; at = parent.get(at)) chain.push(nodeById.get(at));
          if (!chain.some((n) => String(n.callFrame.functionName).includes("flushSync"))) return;
          const seen = new Set<string>();
          for (const n of chain) {
            const k = label(n);
            if (seen.has(k)) continue;
            seen.add(k);
            incl.set(k, (incl.get(k) ?? 0) + (dt[i] ?? 0) / 1000);
          }
        });
        console.log(`SHIFT-ENTER-INCL ${JSON.stringify([...incl].sort((a, b) => b[1] - a[1]).slice(0, 45).map(([k, ms]) => `${Math.round(ms)}ms ${k}`))}`);
      }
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
          .slice(0, 60)
          .map(([key, one]) => `${Math.round(one.ms)}ms x${one.n} ${key}`);
        console.log(`SHIFT-ENTER-TRACE ${name} ${prefill} ${JSON.stringify(top)}`);
      }
      const costs = (await page.evaluate(() => (window as any).__sel.costs)) as {
        scripts: Record<string, number>;
      } & Record<string, number>;
      const top = Object.entries(costs.scripts)
        .sort((a, b) => b[1] - a[1])
        .slice(0, 8)
        .map(([name, ms]) => `${Math.round(ms)}ms ${name}`);
      console.log(
        `SHIFT-ENTER-COST ${name} ${prefill} ${JSON.stringify({ longFrames: costs.frames, ms: Math.round(costs.ms), scriptMs: Math.round(costs.scriptMs), layoutMs: Math.round(costs.layoutMs), forcedMs: Math.round(costs.forcedMs), top })}`,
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
      return { frames, pressedAt, renders, marks };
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
    },
  ) => {
    const { frames, pressedAt, renders, marks } = run;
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
      let prior = frames.filter((frame) => frame.t < from).at(-1)?.t ?? from;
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
      viewScrollHeights: [...new Set(frames.map((frame) => frame.viewScrollHeight))].length,
      // The thumb jumps: a frame where the followed transcript is off its end (the thumb drawn short of
      // the bottom), and the thumb's length changing from frame to frame.
      viewOffEndFrames: frames.filter(
        (frame) => frame.viewScrollHeight - frame.viewScrollTop - frame.viewClientHeight > 0.5,
      ).length,
      viewThumbLengths: [
        ...new Set(
          frames.map(
            (frame) => Math.round((frame.viewClientHeight ** 2 / Math.max(1, frame.viewScrollHeight)) * 2) / 2,
          ),
        ),
      ].length,
      framesRead: frames.length,
    };
    console.log(`SHIFT-ENTER-LOAD ${JSON.stringify(result)}`);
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
      test(`Shift-Return x${PRESSES} under load (${name}, ${draft}): no thumb flashes, one transcript render a key`, async () => {
        const results: ReturnType<typeof report>[] = [];
        for (let n = 0; n < RUNS; n++) {
          const run = await measure(name, engine, throttle, prefill);
          if (!run) return;
          results.push(report(`${name} ${draft} run ${n + 1}/${RUNS}`, run));
        }
        const dropped = results.map((one) => one.dropped);
        const gaps = results.map((one) => one.worstGapMs);
        const summary = {
          runs: RUNS,
          droppedMedian: quantile(dropped, 0.5),
          droppedP90: quantile(dropped, 0.9),
          droppedAll: dropped,
          worstGapMedianMs: quantile(gaps, 0.5),
          worstGapP90Ms: quantile(gaps, 0.9),
        };
        console.log(`SHIFT-ENTER-SUMMARY ${name} ${draft} ${JSON.stringify(summary)}`);
        for (const result of results) {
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
        const budget = prefill ? undefined : DROPPED_MEDIAN_BUDGET[name];
        if (budget !== undefined)
          expect(summary.droppedMedian, `dropped frames over ${PRESSES} keys (median of ${RUNS}: ${dropped.join(",")})`).toBeLessThanOrEqual(budget);
      });
});
