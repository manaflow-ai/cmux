// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// The thread minimap's motion, measured in WebKit (the engine the app draws the pane in) against the
// Codex desktop app's recordings (minimap-ref SPEC): hover grows the tick to 26 px within 120 ms
// (the motion scale's micro step; Codex's spring curve, run faster than its 160 ms)
// with no delay; a click lands the prompt's bubble 35 px below the transcript's top at once, with no
// glide (Leo, 2026-10-29: "faster scrttoll"; it scrolled about 400 ms on Codex's curve before); its bubble's highlight runs 1400 ms. Under
// Reduce Motion none of them animate.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { webkit, type Browser, type Page } from "playwright";
import { MOTION_MS } from "../src/motion/scale.generated";
import { installPaintedFrames } from "./support/paintedFrames";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("thread-minimap-motion.test.ts", async () => {
  setDefaultTimeout(120_000);
  // The probe gets 30 s, not Playwright's 180 s default, which is longer than the runner's 120 s per-file
  // limit (run-webviews-tests.sh). On the fleet's aws Macs, where steps run over SSH as ec2-user, WebKit
  // never answers its launch (Chromium starts there in 300 ms). The default made the runner kill the
  // file before its skip could run (TIMEOUT on aws-m4pro-3 and -6, 2026-10-22). Where the lane is
  // required (GitHub Actions), a WebKit that does not launch fails the file instead (probeEngineOrSkip).
  if (!(await probeEngineOrSkip("thread minimap motion", "webkit", webkit))) return;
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
    await warmViteServer(vite, "/test/browser/thread-minimap.html");
    browser = await webkit.launch({ headless: true });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  const row = (id: string, kind: string, text?: string, extra: Record<string, unknown> = {}) => ({
    id,
    kind,
    text,
    version: 1,
    at: 1,
    ...extra,
  });
  /// Eighteen prompts, as the reference thread has, with replies tall enough to scroll between.
  const rows = Array.from({ length: 18 }, (_, index) => [
    row(`t${index}-user`, "user", `Reply with only the word ok and the number ${index + 1}. No tools.`),
    row(`t${index}-answer`, "assistant", `ok ${index + 1}\n\nA second paragraph so the turn has some height.`),
    row(`t${index}-end`, "turnSummary", undefined, { status: "completed", durationMs: 1_000 }),
  ]).flat();

  async function open(reduce: boolean, wave?: string): Promise<Page> {
    const { port } = vite!.httpServer!.address() as { port: number };
    const page = await browser!.newPage({ viewport: { width: 1280, height: 820 } });
    await installPaintedFrames(page);
    await page.emulateMedia({ reducedMotion: reduce ? "reduce" : "no-preference" });
    await page.goto(`http://127.0.0.1:${port}/test/browser/thread-minimap.html${wave ? `?wave=${wave}` : ""}`);
    await page.waitForFunction(() => "__showRows" in window);
    await page.evaluate((shown) => (window as unknown as { __showRows(rows: unknown): void }).__showRows(shown), rows);
    await page.waitForSelector(".acpmux-minimap__tick");
    // To the top, where the later prompts are below and still mounted.
    await page.evaluate(() => {
      document.querySelector<HTMLElement>(".acpmux-scroll")!.scrollTop = 0;
    });
    await settled(page);
    return page;
  }

  /// Until no animation is left running and the transcript has held its scroll position over three
  /// painted frames.
  const settled = (page: Page) =>
    page.evaluate(async () => {
      const node = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      const finite = () =>
        document.getAnimations().filter((animation) => animation.effect?.getComputedTiming().endTime !== Infinity);
      for (let tries = 0; tries < 20; tries++) {
        await Promise.all(finite().map((animation) => animation.finished.catch(() => undefined)));
        await new Promise<void>((resolve) => {
          let last = -1;
          let still = 0;
          window.cmuxAfterPaint(() => {
            still = node.scrollTop === last ? still + 1 : 0;
            last = node.scrollTop;
            if (still < 2) return true;
            resolve();
            return false;
          });
        });
        if (finite().every((animation) => animation.playState !== "running")) return;
      }
    });

  /// The center of row `index`'s tick, in page coordinates.
  const tickPoint = (page: Page, index: number) =>
    page.evaluate((at) => {
      const box = document.querySelector<HTMLElement>(`[data-tick="${at}"]`)!.getBoundingClientRect();
      return { x: box.left + 8, y: box.top + box.height / 2 };
    }, index);
  test("a one-screen chat shows its first prompt tick and clicking it highlights without scrolling", async () => {
    const { port } = vite!.httpServer!.address() as { port: number };
    const page = await browser!.newPage({ viewport: { width: 1280, height: 820 } });
    try {
      await page.emulateMedia({ reducedMotion: "no-preference" });
      await page.goto(`http://127.0.0.1:${port}/test/browser/thread-minimap.html`);
      await page.waitForFunction(() => "__showRows" in window);
      const show = (shown: typeof rows) =>
        page.evaluate((value) => (window as unknown as { __showRows(rows: unknown): void }).__showRows(value), shown);
      await show([]);
      await page.waitForSelector(".acpmux-scroll");
      expect(await page.locator(".acpmux-minimap__tick").count()).toBe(0);
      await show(rows.slice(0, 3));
      await page.waitForSelector(".acpmux-minimap__tick", { timeout: 5_000 });
      expect(await page.locator(".acpmux-minimap__tick").count()).toBe(1);
      const scroll = () =>
        page.evaluate(() => {
          const node = document.querySelector<HTMLElement>(".acpmux-scroll")!;
          return { top: node.scrollTop, room: node.scrollHeight - node.clientHeight };
        });
      expect(await scroll()).toEqual({ top: 0, room: 0 });
      await page.locator(".acpmux-minimap__tick").click();
      await page.waitForFunction(() =>
        document
          .querySelector('[data-row-id="t0-user"] .cv-user__bubble')
          ?.getAnimations()
          .some((animation) => animation.id === "acpmux-landing"),
      );
      expect(await scroll()).toEqual({ top: 0, room: 0 });
    } finally {
      await page.close();
    }
  });
  test(`stepped arm: hover grows the tick to 26 px within ${MOTION_MS.micro} ms, with no delay, on the spring curve`, async () => {
    // The stepped fisheye (wave.experiment.ts `stepped`) grows each tick on its own CSS transition.
    const page = await open(false, "stepped");
    const style = await page.evaluate(() => {
      const css = getComputedStyle(document.querySelector<HTMLElement>('[data-tick="5"] .acpmux-minimap__bar')!);
      return {
        property: css.transitionProperty,
        delay: css.transitionDelay,
        duration: css.transitionDuration,
        easing: css.transitionTimingFunction,
      };
    });
    // At rest the bar also fades its opacity as the band moves (the wave): both properties start
    // at once and run the scale's micro step.
    expect(style.property).toBe("transform, opacity");
    expect(style.delay).toBe("0s, 0s");
    expect(style.duration).toBe(`${MOTION_MS.micro / 1000}s, ${MOTION_MS.micro / 1000}s`);
    const point = await tickPoint(page, 5);
    await page.mouse.move(point.x + 300, point.y);
    // The pointer's arrival starts a transform transition at once (no dwell). Its timeline is read
    // by holding and seeking it, not by sampling frames: a CI runner's headless WebKit paces
    // frames unevenly. The hold starts in the transition's own `transitionrun`.
    await page.evaluate(() => {
      const bar = document.querySelector<HTMLElement>('[data-tick="5"] .acpmux-minimap__bar')!;
      const held = window as unknown as { __held?: Animation; __over: number };
      held.__over = 0;
      document.addEventListener("pointerover", () => (held.__over = performance.now()), { once: true, capture: true });
      bar.addEventListener(
        "transitionrun",
        () => {
          const running = bar
            .getAnimations()
            .find((entry) => (entry as CSSTransition).transitionProperty === "transform");
          running?.pause();
          held.__held = running;
          (held as unknown as { __run: number }).__run = performance.now();
        },
        { once: true },
      );
    });
    await page.mouse.move(point.x, point.y);
    await page.waitForFunction(() => "__held" in window, undefined, { timeout: 5_000 });
    const transition = await page.evaluate(() => {
      const bar = document.querySelector<HTMLElement>('[data-tick="5"] .acpmux-minimap__bar')!;
      const held = window as unknown as { __held?: Animation; __over: number; __run: number };
      const running = held.__held;
      if (!running) return undefined;
      const timing = running.effect!.getComputedTiming();
      const width = (ms: number) => {
        running.pause();
        running.currentTime = ms;
        return 26 * new DOMMatrixReadOnly(getComputedStyle(bar).transform).a;
      };
      const widths = [0, 30, 60, 84, 120].map(width);
      running.currentTime = 120;
      running.play();
      return {
        duration: timing.duration,
        delay: timing.delay,
        // From the pointer reaching the row to the transition starting.
        wait: held.__run - held.__over,
        widths,
      };
    });
    expect(transition).toBeDefined();
    expect(transition!.wait).toBeLessThan(60);
    // 120 ms, no delay, on the spring (the CSS `linear()` curve, or its cubic-bezier fallback).
    expect(transition!.duration).toBe(MOTION_MS.micro);
    expect(transition!.delay).toBe(0);
    const [w0, w30, w60, w84, w120] = transition!.widths;
    // From the 6 px rest through the lengths between (a transition, not a jump) to 26 px.
    expect(Math.round(w0!)).toBe(6);
    expect(w30!).toBeGreaterThan(8);
    expect(w30!).toBeLessThan(25.4);
    expect(w60!).toBeGreaterThan(w30!);
    // Never past 26 px (the spring does not pass its end), then 26 px.
    expect(w84!).toBeLessThan(26.1);
    expect(Math.round(w120!)).toBe(26);
    const hovered = await page.evaluate(() => {
      const css = getComputedStyle(document.querySelector<HTMLElement>('[data-tick="5"] .acpmux-minimap__bar')!);
      return { delay: css.transitionDelay, duration: css.transitionDuration };
    });
    expect(hovered).toEqual({ delay: "0s", duration: `${MOTION_MS.micro / 1000}s` });
    await page.close();
  });

  // The hover wave (the cosine arm, hoverWave.ts): one loop grows the bump in on the rail's spring
  // over the micro step and eases it toward the pointer, then stops; leaving hands the ticks back to
  // the rail's own transforms. Frames are read as painted; a CI runner's headless WebKit paces them
  // unevenly, so the checks hold at any pace.
  test("the wave grows the hovered tick to 26 px on the spring, stops when still, and clears on leave", async () => {
    const page = await open(false, "cosine-4");
    const point = await tickPoint(page, 5);
    await page.mouse.move(point.x + 300, point.y);
    await page.evaluate(() => {
      const probe = window as unknown as { __frames: { t: number; width: number }[]; __over?: number };
      probe.__frames = [];
      document.addEventListener("pointerover", () => (probe.__over = performance.now()), { once: true, capture: true });
      const bar = document.querySelector<HTMLElement>('[data-tick="5"] .acpmux-minimap__bar')!;
      window.cmuxAfterPaint(() => {
        probe.__frames.push({
          t: performance.now(),
          width: 26 * new DOMMatrixReadOnly(getComputedStyle(bar).transform).a,
        });
        return probe.__frames.length < 40;
      });
    });
    await page.mouse.move(point.x, point.y);
    await page.waitForFunction(() => (window as unknown as { __frames: unknown[] }).__frames.length >= 40);
    await page.waitForSelector('.acpmux-minimap__rail[data-wave-state="still"]', { timeout: 5_000 });
    const { over, frames } = await page.evaluate(() => {
      const probe = window as unknown as { __frames: { t: number; width: number }[]; __over: number };
      return { over: probe.__over, frames: probe.__frames.filter((frame) => frame.t >= probe.__over) };
    });
    expect(over).toBeGreaterThan(0);
    // Through the lengths between (no jump from 6 to 26), never past 26 px.
    expect(frames.some((frame) => frame.width > 8 && frame.width < 25)).toBe(true);
    for (const frame of frames) expect(frame.width).toBeLessThan(26.1);
    // At 26 px once the micro step has run (a frame painted at least 120 ms after the pointer came).
    const late = frames.filter((frame) => frame.t - over >= 140);
    expect(late.length).toBeGreaterThan(0);
    for (const frame of late) expect(Math.abs(frame.width - 26)).toBeLessThan(0.3);
    // Leaving: no wave and no property left on any tick, and the tick eases back to rest.
    await page.mouse.move(point.x + 300, point.y);
    const left = await page.evaluate(() => ({
      wave: document.querySelector(".acpmux-minimap__rail")!.hasAttribute("data-wave"),
      written: [...document.querySelectorAll<HTMLElement>(".acpmux-minimap__tick, .acpmux-minimap__tick *")].filter(
        (tick) => tick.style.getPropertyValue("--acpmux-minimap-wave") !== "",
      ).length,
    }));
    expect(left).toEqual({ wave: false, written: 0 });
    await settled(page);
    const rest = await page.evaluate(
      () =>
        26 *
        new DOMMatrixReadOnly(
          getComputedStyle(document.querySelector<HTMLElement>('[data-tick="5"] .acpmux-minimap__bar')!).transform,
        ).a,
    );
    expect(Math.round(rest)).toBe(6);
    await page.close();
  });

  // The zipper (the default, hoverWave.ts `ZipperWave`): the hovered tick grows to 26 px on its own
  // ease, the loop stops when every tick is there, and leaving shrinks the ticks back to rest before
  // the rail's own transforms take over again, with no property left behind.
  test("the zipper grows the hovered tick to 26 px, stops when still, and clears once back at rest", async () => {
    const page = await open(false);
    const point = await tickPoint(page, 5);
    await page.mouse.move(point.x + 300, point.y);
    await page.evaluate(() => {
      const probe = window as unknown as { __frames: { t: number; width: number }[]; __over?: number };
      probe.__frames = [];
      document.addEventListener("pointerover", () => (probe.__over = performance.now()), { once: true, capture: true });
      const bar = document.querySelector<HTMLElement>('[data-tick="5"] .acpmux-minimap__bar')!;
      window.cmuxAfterPaint(() => {
        probe.__frames.push({
          t: performance.now(),
          width: 26 * new DOMMatrixReadOnly(getComputedStyle(bar).transform).a,
        });
        return probe.__frames.length < 40;
      });
    });
    await page.mouse.move(point.x, point.y);
    await page.waitForFunction(() => (window as unknown as { __frames: unknown[] }).__frames.length >= 40);
    await page.waitForSelector('.acpmux-minimap__rail[data-wave-state="still"]', { timeout: 5_000 });
    const { over, frames } = await page.evaluate(() => {
      const probe = window as unknown as { __frames: { t: number; width: number }[]; __over: number };
      return { over: probe.__over, frames: probe.__frames.filter((frame) => frame.t >= probe.__over) };
    });
    expect(over).toBeGreaterThan(0);
    // Never past 26 px (the ease does not overshoot), at 26 once its quick step has run.
    for (const frame of frames) expect(frame.width).toBeLessThan(26.1);
    const late = frames.filter((frame) => frame.t - over >= 140);
    expect(late.length).toBeGreaterThan(0);
    for (const frame of late) expect(Math.abs(frame.width - 26)).toBeLessThan(0.3);
    await page.mouse.move(point.x + 300, point.y);
    await page.waitForFunction(
      () => !document.querySelector(".acpmux-minimap__rail")!.hasAttribute("data-wave"),
      undefined,
      {
        timeout: 5_000,
      },
    );
    const written = await page.evaluate(
      () =>
        [...document.querySelectorAll<HTMLElement>(".acpmux-minimap__tick, .acpmux-minimap__tick *")].filter(
          (tick) => tick.style.getPropertyValue("--acpmux-minimap-wave") !== "",
        ).length,
    );
    expect(written).toBe(0);
    await settled(page);
    const rest = await page.evaluate(
      () =>
        26 *
        new DOMMatrixReadOnly(
          getComputedStyle(document.querySelector<HTMLElement>('[data-tick="5"] .acpmux-minimap__bar')!).transform,
        ).a,
    );
    expect(Math.round(rest)).toBe(6);
    await page.close();
  });

  test("a click lands the bubble 35 px down at once, with no glide, and highlights it 1400 ms", async () => {
    const page = await open(false);
    // The mounted prompt about 650 px down.
    const target = await page.evaluate(() => {
      const view = document.querySelector<HTMLElement>(".acpmux-scroll")!.getBoundingClientRect();
      const prompts = [...document.querySelectorAll<HTMLElement>(".acpmux-row.acpmux-user")];
      const pick = prompts.find((node) => node.getBoundingClientRect().top - view.top > 620)!;
      return Number(pick.dataset.rowId!.replace(/^t(\d+)-user$/, "$1"));
    });
    const point = await tickPoint(page, target);
    await page.mouse.move(point.x, point.y);
    // The hover settles: the tick grown and its preview card open.
    await page.locator(".acpmux-minimap__card").waitFor({ timeout: 5_000 });
    await settled(page);
    // The click, while the target's row is mounted (an unmounted one jumps at once, by design).
    // Capture painted frames after the click rather than waiting for a wall-clock sample window:
    // the click writes the landing in its task, and two held paints are the state we need.
    const clickResult = await page.evaluate((index) => {
      const node = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      const row = document.querySelector(`.acpmux-row[data-row-id="t${index}-user"]`);
      const frames: number[] = [];
      return new Promise<{ mounted: boolean; frames: number[] }>((resolve) => {
        let previous = node.scrollTop;
        let steady = 0;
        document.querySelector<HTMLElement>(`[data-tick="${index}"]`)!.click();
        window.cmuxAfterPaint(() => {
          const current = node.scrollTop;
          frames.push(current);
          if (Math.abs(current - previous) <= 1) steady += 1;
          else steady = 0;
          previous = current;
          if (steady >= 2) {
            resolve({ mounted: row !== null, frames });
            return false;
          }
          return true;
        });
      });
    }, target);
    expect(clickResult.mounted).toBe(true);
    const scrolls = clickResult.frames;
    const final = scrolls.at(-1)!;
    expect(final).toBeGreaterThan(500);
    // Every painted frame after the click already shows the landing: the scroll was set in the click's task.
    expect(scrolls.length).toBeGreaterThan(0);
    for (const scroll of scrolls) expect(Math.abs(scroll - final)).toBeLessThanOrEqual(1);
    const landing = await page.evaluate((index) => {
      const view = document.querySelector<HTMLElement>(".acpmux-scroll")!.getBoundingClientRect();
      const bubble = document.querySelector<HTMLElement>(`.acpmux-row[data-row-id="t${index}-user"] .cv-user__bubble`)!;
      const animation = bubble.getAnimations().find((entry) => entry.id === "acpmux-landing");
      const timing = animation?.effect?.getTiming();
      return {
        offset: bubble.getBoundingClientRect().top - view.top,
        duration: timing?.duration,
        easing: timing?.easing,
      };
    }, target);
    expect(Math.abs(landing.offset - 35)).toBeLessThanOrEqual(1);
    expect(landing.duration).toBe(1400);
    expect(landing.easing?.replace(/\s/g, "")).toBe("cubic-bezier(0.23,1,0.32,1)");
    await page.close();
  });

  // Only a rail click lands at once; Next Turn (Ctrl-Opt-Down) keeps its glide on the step curve.
  test("Next Turn still glides to the next prompt over the step's duration", async () => {
    const page = await open(false);
    await page.mouse.move(900, 400);
    await settled(page);
    // Observe the motion's per-frame writes and then wait for the painted scroll position to hold.
    // This checks that Next Turn glides without making the result depend on elapsed milliseconds or
    // how many WebKit frames a loaded runner happened to paint. The list that draws the transcript by
    // default, TanStackTranscript (#76468, list/listFlag.ts `tanStackVirtualEnabled`), runs the step's
    // glide on its own frames and places the rail's band itself (`minimapPlaced`), so it sends no
    // `acpmux-motion-scroll` (only scrollMotion.ts `animateScroll` does): each glide frame's write is
    // heard as the scroller's own `scroll` event instead, and both are recorded.
    const glide = await page.evaluate(() => {
      const node = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      const motionFrames: number[] = [];
      const painted: number[] = [];
      const recordMotion = () => motionFrames.push(node.scrollTop);
      return new Promise<{ before: number; painted: number[]; motion: number[] }>((resolve) => {
        let previous = node.scrollTop;
        let steady = 0;
        node.addEventListener("acpmux-motion-scroll", recordMotion);
        node.addEventListener("scroll", recordMotion, { passive: true });
        const before = node.scrollTop;
        window.dispatchEvent(new CustomEvent("cmux-acpmux-nextTurn"));
        window.cmuxAfterPaint(() => {
          const current = node.scrollTop;
          painted.push(current);
          if (Math.abs(current - previous) <= 1) steady += 1;
          else steady = 0;
          previous = current;
          if (steady >= 2) {
            node.removeEventListener("acpmux-motion-scroll", recordMotion);
            node.removeEventListener("scroll", recordMotion);
            resolve({ before, painted, motion: motionFrames });
            return false;
          }
          return true;
        });
      });
    });
    const final = glide.painted.at(-1)!;
    expect(final).toBeGreaterThan(0);
    // The explicit step emits a changing motion frame before it holds at the destination.
    expect(new Set(glide.motion).size).toBeGreaterThan(1);
    expect(glide.motion.some((scroll) => scroll > glide.before && scroll < final - 1)).toBe(true);
    await page.close();
  });

  /// The flash's keyframe colors' alpha, read off the landing animation on the clicked prompt's bubble.
  async function landingAlphas(page: Page, index: number): Promise<number[]> {
    return page.evaluate(async (index) => {
      document.querySelector<HTMLElement>(`[data-tick="${index}"]`)!.click();
      await window.cmuxPaintFrame();
      await window.cmuxPaintFrame();
      const bubble = document.querySelector<HTMLElement>(`.acpmux-row[data-row-id="t${index}-user"] .cv-user__bubble`)!;
      const animation = bubble.getAnimations().find((entry) => entry.id === "acpmux-landing");
      const frames = (animation?.effect as KeyframeEffect | null)?.getKeyframes() ?? [];
      // Resolve each color through a probe, so color-mix() and named colors come back as rgb()/color().
      const probe = document.createElement("div");
      document.body.append(probe);
      const alphas = frames.map((frame) => {
        probe.style.backgroundColor = String(frame.backgroundColor ?? "");
        const color = getComputedStyle(probe).backgroundColor;
        const alpha = /\/\s*([\d.]+)\s*\)$/.exec(color)?.[1] ?? /^rgba\([^)]*,\s*([\d.]+)\)$/.exec(color)?.[1];
        return alpha === undefined ? 1 : Number(alpha);
      });
      probe.remove();
      return alphas;
    }, index);
  }

  // Leo 2026-10-20: the prompt bubble is glass, never opaque, not even while it flashes.
  test("the landing flash stays glass: every frame is translucent", async () => {
    const page = await open(false);
    const alphas = await landingAlphas(page, 9);
    expect(alphas.length).toBe(3);
    for (const alpha of alphas) expect(alpha).toBeLessThan(1);
    await page.close();
  });

  // Reduce Transparency makes the bubble opaque (glass.css), and its flash with it: no frame lets the
  // backdrop through.
  test("under Reduce Transparency every frame of the landing flash is opaque", async () => {
    const page = await open(false);
    await page.evaluate(() => document.documentElement.setAttribute("data-reduce-transparency", ""));
    const alphas = await landingAlphas(page, 9);
    expect(alphas.length).toBe(3);
    for (const alpha of alphas) expect(alpha).toBe(1);
    await page.close();
  });

  test("under Reduce Motion the tick, the scroll and the highlight do not animate", async () => {
    const page = await open(true);
    const point = await tickPoint(page, 9);
    await page.mouse.move(point.x, point.y);
    await page.evaluate(() => window.cmuxPaintFrame().then(() => window.cmuxPaintFrame()));
    const hovered = await page.evaluate(() => {
      const css = getComputedStyle(document.querySelector<HTMLElement>('[data-tick="9"] .acpmux-minimap__bar')!);
      return { duration: css.transitionDuration, width: 26 * new DOMMatrixReadOnly(css.transform).a };
    });
    // No transition (an engine may report a stylesheet's near-zero reduce-motion duration).
    expect(parseFloat(hovered.duration)).toBeLessThan(0.001);
    expect(Math.round(hovered.width)).toBe(26);
    const result = await page.evaluate(async () => {
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      const before = scroller.scrollTop;
      document.querySelector<HTMLElement>('[data-tick="9"]')!.click();
      const after = scroller.scrollTop;
      await window.cmuxPaintFrame();
      await window.cmuxPaintFrame();
      const bubble = document.querySelector<HTMLElement>('.acpmux-row[data-row-id="t9-user"] .cv-user__bubble');
      return {
        moved: after !== before,
        settled: scroller.scrollTop === after,
        animations: bubble?.getAnimations().filter((entry) => entry.id === "acpmux-landing").length ?? 0,
      };
    });
    expect(result).toEqual({ moved: true, settled: true, animations: 0 });
    await page.close();
  });
});
