// A virtual clock for rendering a webview page faster than real time (Leo, 2026-12-12: "we need our
// faster-than-real-time ethos to propagate to interacting with the app itself AND the rendering of the
// app itself").
//
// Today a motion proof plays in real time: a 600 ms transition costs 600 ms of wall clock per frame
// sequence, a video is recorded at the page's own pace (Playwright recordVideo), and a slow runner drops
// frames. Here the page's clock is Playwright's `page.clock` (Date, performance.now, timers and
// requestAnimationFrame), and the browser's own animations (CSS transitions and animations, WAAPI) are
// paused and seeked to the same virtual time, so one `stepFrame(dt)` is exactly dt of page time however
// long the runner takes. Layout, observers and paint are the browser's own; no product code changes.
//
//   const clock = await installVirtualClock(page);      // before page.goto
//   await page.goto(url);
//   await clock.start();                                 // the page's time now moves only on step/settle
//   await clock.settle();                                // every timer, frame and animation has run out at once
//   const frames = await clock.captureFrames({ dir, frames: 30, dtMs: 1000 / 60, selectors });
//
// Detector: test/virtual-clock-browser.test.ts.
import { mkdir, writeFile } from "node:fs/promises";
import path from "node:path";
import type { Page } from "playwright";

export type Box = { x: number; y: number; w: number; h: number };
export type FrameRecord = {
  /** Virtual ms since `start`. */
  t: number;
  /** The frame's file, relative to the capture folder. */
  file: string;
  /** Each selector's first match, or null when none. */
  boxes: Record<string, Box | null>;
  /** Animations the browser still runs at this frame. */
  running: number;
};

/** The page side: seeks every animation by `dt`; closes over nothing. */
function seekAnimations(dt: number): number {
  const w = window as unknown as { __vcSeen?: WeakMap<Animation, number>; __vcPage?: WeakSet<Animation> };
  const seen = (w.__vcSeen ??= new WeakMap());
  const pagePaused = (w.__vcPage ??= new WeakSet());
  let running = 0;
  for (const animation of document.getAnimations()) {
    if (pagePaused.has(animation)) continue;
    let at = seen.get(animation);
    if (at === undefined) {
      // The page's own paused animation (animation-play-state, pause()) stays where the page put it.
      if (animation.playState === "paused") {
        pagePaused.add(animation);
        continue;
      }
      animation.pause();
      // New this step: it starts at 0 now, never at the real time the browser already gave it.
      at = 0;
      animation.currentTime = 0;
    }
    at += dt * animation.playbackRate;
    seen.set(animation, at);
    animation.currentTime = at;
    const end = animation.effect?.getComputedTiming().endTime;
    if (end === Infinity || (typeof end === "number" && at < end)) running += 1;
  }
  return running;
}

/** The page side: finishes every finite animation at once, cancels none; returns how many are infinite. */
function finishAnimations(): number {
  const w = window as unknown as { __vcSeen?: WeakMap<Animation, number> };
  let infinite = 0;
  for (const animation of document.getAnimations()) {
    const end = animation.effect?.getComputedTiming().endTime;
    if (end === Infinity) infinite += 1;
    else {
      animation.finish();
      // Keep the seek position in step, or the next step would rewind a fill: forwards animation.
      if (w.__vcSeen?.has(animation)) w.__vcSeen.set(animation, Number(animation.currentTime ?? 0));
    }
  }
  return infinite;
}

function readBoxes(selectors: Record<string, string>): { boxes: Record<string, Box | null>; running: number } {
  const boxes: Record<string, Box | null> = {};
  for (const [name, selector] of Object.entries(selectors)) {
    const rect = document.querySelector(selector)?.getBoundingClientRect();
    boxes[name] = rect ? { x: rect.x, y: rect.y, w: rect.width, h: rect.height } : null;
  }
  const running = document.getAnimations().filter((a) => a.playState !== "finished").length;
  return { boxes, running };
}

export type VirtualClock = {
  /** Marks the page loaded and zeroes `now()`; the page's time only ever moves by `step` and `settle`. */
  start(): Promise<void>;
  /** One frame: dtMs of page time, its timers and requestAnimationFrame callbacks, and the animations seeked. */
  step(dtMs: number): Promise<{ running: number }>;
  /** Runs `maxMs` of page time in `dtMs` steps (or until the page-side `until` holds), finishing every finite animation at each step: timers, frames and motion all land at once. Returns the virtual ms spent. */
  settle(options?: { maxMs?: number; dtMs?: number; until?: () => boolean }): Promise<number>;
  /** Virtual ms since `start`. */
  now(): number;
  /** Steps `frames` frames, a screenshot and the boxes of `selectors` after each; writes frames/NNNN.png and frames.json. */
  captureFrames(options: {
    dir: string;
    frames: number;
    dtMs?: number;
    selectors?: Record<string, string>;
    /** A frame before the first step too (t = 0). Default true. */
    first?: boolean;
  }): Promise<FrameRecord[]>;
};

/** Installs the clock; call before `page.goto` (the page's timers must be the fake ones from its first script). */
export async function installVirtualClock(page: Page): Promise<VirtualClock> {
  await page.clock.install({ time: 0 });
  // Paused before the page's first script: it loads at virtual 0 and its timers wait for `step`.
  await page.clock.pauseAt(1);
  let virtual = 0;
  let started = false;
  const clock: VirtualClock = {
    async start() {
      started = true;
      virtual = 0;
    },
    async step(dtMs) {
      if (!started) throw new Error("virtual clock: call start() after the page loaded");
      await page.clock.runFor(dtMs);
      const running = await page.evaluate(seekAnimations, dtMs);
      virtual += dtMs;
      return { running };
    },
    async settle({ maxMs = 2000, dtMs = 50, until } = {}) {
      const from = virtual;
      while (virtual - from < maxMs) {
        await clock.step(dtMs);
        await page.evaluate(finishAnimations);
        if (until && (await page.evaluate(until))) break;
      }
      return virtual - from;
    },
    now: () => virtual,
    async captureFrames({ dir, frames, dtMs = 1000 / 60, selectors = {}, first = true }) {
      const folder = path.join(dir, "frames");
      await mkdir(folder, { recursive: true });
      const records: FrameRecord[] = [];
      const shoot = async (running: number) => {
        const file = `${String(records.length).padStart(4, "0")}.png`;
        await page.screenshot({ path: path.join(folder, file), animations: "allow", caret: "initial" });
        const read = await page.evaluate(readBoxes, selectors);
        void read.running;
        records.push({ t: Math.round(virtual * 1000) / 1000, file: `frames/${file}`, boxes: read.boxes, running });
      };
      if (first) await shoot(0);
      for (let i = 0; i < frames; i += 1) {
        const { running } = await clock.step(dtMs);
        await shoot(running);
      }
      await writeFile(path.join(dir, "frames.json"), JSON.stringify({ dtMs, frames: records }, null, 2));
      return records;
    },
  };
  return clock;
}
