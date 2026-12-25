// cmux-web-test-timeout: 300
// l10n-allow-file: probe.
// The turn-end fold's arriving reply, read from painted frames in Chromium and WebKit: real Web Animations,
// real layout, `getComputedStyle(reply).opacity` and `getBoundingClientRect()` sampled on every
// requestAnimationFrame (reply-settle-place-browser.test.ts mocks `animate` in JSDOM instead).
// - cmux#48689 F1: a relayout during the fold (the reply's row placed again, as when a row above it
//   measured shorter) makes a kept row cross the reply's box; the reply's hold is read again, so it
//   shows no ink on any frame a kept row overlaps it.
// - cmux#48689 F2: with a hold near the move's length, the fold's backstop waits for the held fade:
//   the reply's ink never jumps faster than a linear fade, and the fold stays marked until it is full.
// - cmux#48689 F3: a reply that plays its own entrance (`acpmux-row--message-enter`) and that no kept
//   row crosses gets no fade of the fold's.
// Rows are absolutely placed divs in a `position: relative` thread; no CSS is loaded, so the fold
// runs on the settle fallback (180 ms) and nothing else animates.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit, type Browser } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

type Box = { top: number; bottom: number };
type Frame = {
  t: number;
  reply: Box & { opacity: number };
  kept: Box;
  keptBelow?: Box;
  folding: boolean;
  animations: number;
};
type Run = { frames: Frame[]; relayoutAt: number; ms: number; holds: number[]; heldAtStart: boolean };
type Stage = {
  stallBetweenReads?: boolean;
  /** Where the kept row was drawn when the turn ended, and its place after the swap. */
  keptWas: number;
  keptTop: number;
  replyTop: number;
  replyClass?: string;
  /** Optional retained row below the arriving reply, to exercise an entrance between kept rows. */
  keptBelowWas?: number;
  keptBelowTop?: number;
  /** The frame on which the reply's row is placed again at `relayoutTop` (none: -1). */
  relayoutFrame: number;
  relayoutTop?: number;
};

await requireBrowserLane("reply-settle-frames-real-browser.test.ts", async () => {
  setDefaultTimeout(240_000);
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser;
  beforeAll(async () => {
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.gallery-dev.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    // The page is blank; the modules the stage imports are what a cold server would make it wait for.
    const conversation = `${vite.config.base}src/agent-session/acpmux/conversation/`;
    await warmViteServer(vite, `${conversation}turnEndFold.ts`);
    await warmViteServer(vite, `${conversation}turns.ts`);
    browser = await chromium.launch({ headless: true });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  /** Stages one turn end on a blank same-origin page and samples every painted frame until it settles. */
  const run = async (stage: Stage, engine = browser): Promise<Run> => {
    const page = await engine.newPage({ viewport: { width: 800, height: 900 } });
    try {
      const origin = `http://127.0.0.1:${(vite!.httpServer!.address() as { port: number }).port}`;
      // A blank page through Vite's HTML transform, so it carries the React refresh preamble the
      // fold's imports (chat metrics, icons) expect.
      const blank = await vite!.transformIndexHtml(
        "/blank.html",
        "<!doctype html><html><head></head><body></body></html>",
      );
      await page.route(`${origin}/blank.html`, (route) => route.fulfill({ contentType: "text/html", body: blank }));
      await page.goto(`${origin}/blank.html`);
      const base = `${vite!.config.base}src/agent-session/acpmux/conversation/`;
      return await page.evaluate(
        async ({ stage, fold: foldUrl, turns: turnsUrl }) => {
          const { captureTurnEnd, playTurnEnd, settleTurnEnd, TURN_END_ATTR } = await import(foldUrl);
          const { LIVE_THINKING } = await import(turnsUrl);
          document.body.style.margin = "0";
          const thread = document.createElement("main");
          // These pin the fold's slide mechanics, the `fade` look's (the shipped look, `wipe`, slides nothing).
          thread.setAttribute("data-turn-end-fold", "fade");
          thread.style.cssText = "position: relative; height: 2000px; margin: 0; padding: 0; border: 0";
          document.body.append(thread);
          const draw = (id: string, kind: string, top: number, height: number, extra = "") => {
            const node = document.createElement("div");
            node.className = `acpmux-row acpmux-${kind} ${extra}`.trim();
            node.dataset.rowId = id;
            node.setAttribute("aria-posinset", String(thread.children.length + 1));
            node.style.cssText = `position: absolute; left: 0; right: 0; top: ${top}px; height: ${height}px`;
            node.textContent = "Lorem ipsum dolor sit amet";
            thread.append(node);
            return node;
          };
          // Before the swap: the kept row where it was drawn, and the running turn's line (kept too, so
          // nothing leaves a copy and the fold has no exit lead: the move starts on its first frame).
          draw("worked-u", "worked", stage.keptWas, 34);
          draw(LIVE_THINKING, "thinking", stage.keptWas + 34, 22);
          if (stage.keptBelowWas !== undefined) draw("worked-d", "worked", stage.keptBelowWas, 34);
          const row = (id: string, kind: string) => ({ id, version: 1, at: 1, kind });
          const capture = captureTurnEnd(
            thread,
            thread,
            [
              row("worked-u", "worked"),
              row(LIVE_THINKING, "thinking"),
              ...(stage.keptBelowWas === undefined ? [] : [row("worked-d", "worked")]),
            ],
            "chat",
          );
          if (!capture) throw new Error("captureTurnEnd gave no capture");
          thread.replaceChildren();
          const kept = draw("worked-u", "worked", stage.keptTop, 34);
          const reply = draw("answer-new", "assistant", stage.replyTop, 120, stage.replyClass);
          const keptBelow =
            stage.keptBelowTop === undefined ? undefined : draw("worked-d", "worked", stage.keptBelowTop, 34);
          const ms = Number.parseFloat(getComputedStyle(thread).getPropertyValue("--cmux-motion-settle")) || 180;
          const fold = playTurnEnd(thread, capture, "chat", thread);
          if (!fold) throw new Error("playTurnEnd played nothing");
          // A pending play can advance one row before the fold's first frame. Check the real
          // animations here, before the frame callback can overwrite their start times.
          const heldAtStart = [...fold.animations].every(
            (animation: Animation) => animation.playState === "paused" && animation.currentTime === 0,
          );
          const holds = () =>
            reply
              .getAnimations()
              .map((animation: Animation) => Number(animation.effect?.getTiming().delay ?? 0))
              .filter((delay: number) => Number.isFinite(delay));
          const seen: number[] = [...holds()];
          const frames: Frame[] = [];
          let relayoutAt = -1;
          await new Promise<void>((resolve, reject) => {
            let first: number | undefined;
            const step = (time: number) => {
              first ??= time;
              const box = (node: HTMLElement) => {
                const rect = node.getBoundingClientRect();
                return { top: rect.top, bottom: rect.bottom };
              };
              const keptBox = box(kept);
              if (stage.stallBetweenReads && keptBelow) {
                // Simulate work between sampling adjacent rows in one frame, as in the stream replay.
                const until = performance.now() + 13;
                while (performance.now() < until) {
                  // Keep the main thread busy without yielding to another animation frame.
                }
              }
              frames.push({
                t: time - first,
                reply: { ...box(reply), opacity: Number.parseFloat(getComputedStyle(reply).opacity) },
                kept: keptBox,
                ...(keptBelow && { keptBelow: box(keptBelow) }),
                folding: thread.hasAttribute(TURN_END_ATTR),
                animations: reply.getAnimations().length,
              });
              if (frames.length - 1 === stage.relayoutFrame && stage.relayoutTop !== undefined) {
                // The relayout: the reply's row placed again (its inline top), which the fold's
                // MutationObserver reads before this frame paints.
                reply.style.top = `${stage.relayoutTop}px`;
                relayoutAt = frames.length;
                queueMicrotask(() => queueMicrotask(() => seen.push(...holds())));
              }
              const last = frames.at(-1)!;
              const done = !last.folding && last.reply.opacity === 1 && document.getAnimations().length === 0;
              if (done && frames.length > relayoutAt + 3) return resolve();
              if (frames.length > 600) return reject(new Error("the fold never settled"));
              // raf-read: the fade is the behavior; each frame's ink is read as that frame is drawn.
              requestAnimationFrame(step);
            };
            // raf-read: every frame of the fade (above).
            requestAnimationFrame(step);
          });
          settleTurnEnd(thread, fold);
          return { frames, relayoutAt, ms, holds: seen, heldAtStart };
        },
        { stage, fold: `${base}turnEndFold.ts`, turns: `${base}turns.ts` },
      );
    } finally {
      await page.close();
    }
  };

  const overlap = (a: Box, b: Box) => Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top);

  const checkRetainedRows = async (engine: Browser, stallBetweenReads: boolean) => {
    const result = await run(
      {
        keptWas: 504,
        keptTop: 100,
        keptBelowWas: 555,
        keptBelowTop: 151,
        replyTop: 700,
        relayoutFrame: -1,
        stallBetweenReads,
      },
      engine,
    );
    expect(result.heldAtStart).toBe(true);
    expect(result.frames[0]!.kept.top).toBeCloseTo(504, 0);
    expect(result.frames.at(-1)!.kept.top).toBeCloseTo(100, 0);
    for (const frame of result.frames) {
      expect(frame.keptBelow!.top - frame.kept.top).toBeCloseTo(51, 0);
    }
  };

  test("two retained rows wait for the first frame and travel together", () => checkRetainedRows(browser, false));

  test("WebKit keeps retained rows together across a stall within one frame", async () => {
    const engine = await webkit.launch({ headless: true });
    try {
      await checkRetainedRows(engine, true);
    } finally {
      await engine.close();
    }
  });

  test("F1: a relayout that makes a kept row cross the reply holds the reply's ink again", async () => {
    // At the first pass the kept row slides 520 -> 100 and the reply sits at 600: nothing crosses it,
    // so its fade starts at once. Two frames in, the reply is placed at 334, across that slide.
    const result = await run({ keptWas: 520, keptTop: 100, replyTop: 600, relayoutFrame: 2, relayoutTop: 334 });
    const after = result.frames.slice(result.relayoutAt);
    const crossed = after.filter((frame) => overlap(frame.kept, frame.reply) > 0.5);
    const inkWhileCrossed = Math.max(0, ...crossed.map((frame) => frame.reply.opacity));
    const final = result.frames.at(-1)!;
    const offTop = Math.max(...after.map((frame) => Math.abs(frame.reply.top - final.reply.top)));
    console.log(
      `reply-settle-frames F1 ${JSON.stringify({ frames: result.frames.length, crossedFrames: crossed.length, inkWhileCrossed, offTop, holds: result.holds, ms: result.ms })}`,
    );
    expect(crossed.length).toBeGreaterThan(0);
    expect(inkWhileCrossed).toBeLessThanOrEqual(0.05);
    expect(final.reply.opacity).toBe(1);
    expect(final.reply.top).toBe(334);
    expect(offTop).toBeLessThanOrEqual(1);
  });

  test("F2: a hold near the move's length fades in full, with no backstop snap", async () => {
    // The kept row slides 520 -> 300 through the reply's place (334..454) from the start: the reply
    // holds most of the move, then fades over the move's length past it.
    const result = await run({ keptWas: 520, keptTop: 300, replyTop: 334, relayoutFrame: -1 });
    let worstStep = -Infinity;
    let worstExcess = -Infinity;
    for (let index = 1; index < result.frames.length; index += 1) {
      const [was, now] = [result.frames[index - 1]!, result.frames[index]!];
      const rise = now.reply.opacity - was.reply.opacity;
      worstStep = Math.max(worstStep, rise);
      worstExcess = Math.max(worstExcess, rise - ((now.t - was.t) / result.ms + 0.15));
    }
    const unmarked = result.frames.filter((frame) => frame.reply.opacity < 1 && !frame.folding);
    const crossed = result.frames.filter((frame) => overlap(frame.kept, frame.reply) > 0.5);
    console.log(
      `reply-settle-frames F2 ${JSON.stringify({ frames: result.frames.length, worstStep, worstExcess, unmarked: unmarked.length, inkWhileCrossed: Math.max(0, ...crossed.map((frame) => frame.reply.opacity)), holds: result.holds, ms: result.ms })}`,
    );
    expect(worstExcess).toBeLessThanOrEqual(0);
    expect(result.frames.at(-1)!.reply.opacity).toBe(1);
    expect(unmarked.length).toBe(0);
  });

  test("F3: a reply with its own entrance that nothing crosses gets no fade from the fold", async () => {
    // The kept row slides 280 -> 300, above the reply (334..454) all the way.
    const result = await run({
      keptWas: 280,
      keptTop: 300,
      replyTop: 334,
      replyClass: "acpmux-row--message-enter",
      relayoutFrame: -1,
    });
    const animated = result.frames.filter((frame) => frame.animations > 0);
    const faint = result.frames.filter((frame) => frame.reply.opacity < 1);
    console.log(
      `reply-settle-frames F3 ${JSON.stringify({ frames: result.frames.length, animated: animated.length, faint: faint.length, holds: result.holds })}`,
    );
    expect(result.frames.some((frame) => frame.folding)).toBe(true);
    expect(animated.length).toBe(0);
    expect(faint.length).toBe(0);
  });

  for (const replyClass of ["acpmux-row--enter", "acpmux-row--message-enter"])
    test(`F4: ${replyClass} between retained rows stays clear while either row crosses`, async () => {
      // The arriving reply is between two rows retained by the turn-end swap. The upper retained row
      // moves 520 -> 300 through the reply's place while the lower retained row stays below it. The
      // reply's own entrance must hold at zero ink for every crossing frame, then remain fully visible.
      const result = await run({
        keptWas: 520,
        keptTop: 300,
        keptBelowWas: 600,
        keptBelowTop: 454,
        replyTop: 334,
        replyClass,
        relayoutFrame: -1,
      });
      const crossed = result.frames.filter((frame) => {
        const upper = overlap(frame.kept, frame.reply) > 0.5;
        const lower = frame.keptBelow !== undefined && overlap(frame.keptBelow, frame.reply) > 0.5;
        return upper || lower;
      });
      const inkWhileCrossed = Math.max(0, ...crossed.map((frame) => frame.reply.opacity));
      const final = result.frames.at(-1)!;
      console.log(
        `reply-settle-frames F4 ${JSON.stringify({ frames: result.frames.length, crossedFrames: crossed.length, inkWhileCrossed, finalOpacity: final.reply.opacity })}`,
      );
      expect(crossed.length).toBeGreaterThan(0);
      expect(inkWhileCrossed).toBeLessThanOrEqual(0.05);
      expect(final.reply.opacity).toBe(1);
    });

  for (const variant of ["ghost", "slide", "dissolve", "dip", "swap"] as const) {
    const moving = variant !== "ghost";
    test(
      moving
        ? `F6 ${variant}: a retained row moving past a row drawn at rest stays clipped until clear`
        : "F5: a retained row that skips offscreen motion still covers a visible fold ghost",
      async () => {
        const page = await browser.newPage({ viewport: { width: 600, height: 400 } });
        try {
          const origin = `http://127.0.0.1:${(vite!.httpServer!.address() as { port: number }).port}`;
          const blank = await vite!.transformIndexHtml("/blank.html", "<!doctype html><html><body></body></html>");
          await page.route(`${origin}/blank.html`, (route) => route.fulfill({ contentType: "text/html", body: blank }));
          await page.goto(`${origin}/blank.html`);
          const result = await page.evaluate(
            async ({ foldUrl, moving, variant }) => {
              const { captureTurnEnd, playTurnEnd, settleTurnEnd, TURN_END_SNAPSHOT_ATTR } = await import(foldUrl);
              document.body.style.margin = "0";
              const scroller = document.createElement("div");
              scroller.style.cssText = "height:300px;overflow:auto";
              const thread = document.createElement("div");
              thread.setAttribute("data-turn-end-fold", variant === "dissolve" ? "dissolve" : "fade");
              thread.setAttribute(
                "data-turn-end-subagent",
                variant === "dip" || variant === "swap" ? variant : "slide",
              );
              thread.style.cssText = "position:relative;height:1000px";
              scroller.append(thread);
              document.body.append(scroller);
              const draw = (id: string, top: number, height: number) => {
                const node = document.createElement("div");
                node.className = "acpmux-row";
                node.dataset.rowId = id;
                node.style.cssText = `position:absolute;left:0;right:0;top:${top}px;height:${height}px;font:20px/24px Arial`;
                node.textContent = `${id} paragraph`;
                thread.append(node);
                return node;
              };
              const upper = draw("upper", 0, variant === "ghost" || variant === "slide" ? 200 : 120);
              const gone = draw("gone", moving ? 600 : 500, 100);
              const lower = draw("lower", moving ? 500 : 650, 40);
              if (variant === "dip" || variant === "swap") lower.classList.add("acpmux-subagents");
              scroller.scrollTop = 400;
              const rows = ["upper", "lower"].map((id) => ({ id, kind: "assistant", version: 1, at: 1 }));
              const capture = captureTurnEnd(thread, scroller, rows, "s", true);
              // The first row was entirely above the view. After reflow it meets the visible ghost's
              // captured place. It must draw at rest, while the ghost clips against that actual place.
              gone.remove();
              upper.style.top = "400px";
              lower.style.top = "650px";
              const fold = playTurnEnd(thread, capture, "s", scroller);
              const ghost = moving ? lower : thread.querySelector<HTMLElement>(".acpmux-row--fold-ghost")!;
              // Freeze the fold's first painted state; the exit fade must not hide an invalid cover.
              for (const animation of fold.animations) {
                animation.pause();
                animation.currentTime = 0;
              }
              const box = ghost.getBoundingClientRect();
              const retained = upper.getBoundingClientRect();
              const style = getComputedStyle(ghost);
              const inset = /^inset\(([^)]*)\)/.exec(style.clipPath);
              const sides = inset?.[1]!.split(/\s+/).map((side) => Number.parseFloat(side)) ?? [0];
              const overlap =
                Math.min(retained.bottom, box.bottom - (sides[2] ?? sides[0]!)) -
                Math.max(retained.top, box.top + sides[0]!);
              const out = {
                overlap,
                upperTop: retained.top,
                upperAnimations: upper.getAnimations().length,
                ghostOpacity: Number(style.opacity),
                ghost: Boolean(ghost),
                folding: Boolean(fold),
                finalTop: 0,
                finalOpacity: 0,
                finalClipped: 0,
                snapshot: Boolean(thread.querySelector(`[${TURN_END_SNAPSHOT_ATTR}="lower"]`)),
                liveClippedDuringSwap: 0,
              };
              if (moving) {
                // Read real interpolated clips across the entire move, not just its first frame.
                for (const fraction of [0, 0.25, 0.5, 0.75, 1]) {
                  for (const animation of fold.animations) {
                    const timing = animation.effect.getTiming();
                    animation.currentTime = timing.delay + Number(timing.duration) * fraction;
                  }
                  const snapshot = thread.querySelector<HTMLElement>(`[${TURN_END_SNAPSHOT_ATTR}="lower"]`);
                  for (const painted of [lower, ...(snapshot ? [snapshot] : [])]) {
                    const now = painted.getBoundingClientRect();
                    const style = getComputedStyle(painted);
                    const inset = /^inset\(([^)]*)\)/.exec(style.clipPath);
                    const sides = inset?.[1]!.split(/\s+/).map(Number.parseFloat) ?? [0];
                    if (variant === "swap" && painted === lower)
                      out.liveClippedDuringSwap = Math.max(out.liveClippedDuringSwap, sides[0]!, sides[2] ?? sides[0]!);
                    if (Number(style.opacity) <= 0.05) continue;
                    out.overlap = Math.max(
                      out.overlap,
                      Math.min(retained.bottom, now.bottom - (sides[2] ?? sides[0]!)) -
                        Math.max(retained.top, now.top + sides[0]!),
                    );
                  }
                }
                const finalStyle = getComputedStyle(lower);
                const finalInset = /^inset\(([^)]*)\)/.exec(finalStyle.clipPath);
                const finalSides = finalInset?.[1]!.split(/\s+/).map(Number.parseFloat) ?? [0];
                out.finalTop = lower.getBoundingClientRect().top;
                out.finalOpacity = Number(finalStyle.opacity);
                out.finalClipped = Math.max(finalSides[0]!, finalSides[2] ?? finalSides[0]!);
              }
              settleTurnEnd(thread, fold);
              return out;
            },
            {
              foldUrl: `${origin}${vite!.config.base}src/agent-session/acpmux/conversation/turnEndFold.ts`,
              moving,
              variant,
            },
          );
          console.log(`reply-settle-frames ${moving ? "F6" : "F5"} ${variant} ${JSON.stringify(result)}`);
          expect(result.folding).toBe(true);
          expect(result.ghost).toBe(true);
          expect(result.upperTop).toBe(0);
          expect(result.upperAnimations).toBe(0);
          expect(result.ghostOpacity).toBe(variant === "swap" ? 0 : 1);
          expect(result.overlap).toBeLessThanOrEqual(0);
          if (moving) {
            expect(result.finalTop).toBe(250);
            expect(result.finalOpacity).toBe(1);
            expect(result.finalClipped).toBe(0);
            if (variant === "swap") {
              expect(result.snapshot).toBe(true);
              expect(result.liveClippedDuringSwap).toBe(0);
            }
          }
        } finally {
          await page.close();
        }
      },
    );
  }
  for (const variant of ["slide", "dissolve", "dip", "swap", "viscous", "spring", "water", "nonmonotone"] as const)
    for (const direction of ["up", "down"] as const)
      for (const initialClip of [0, 64.75])
        test(`F7 ${variant} ${direction} clip${initialClip}: retained rows refresh stale clips against each other's fold paths`, async () => {
          const page = await browser.newPage({ viewport: { width: 800, height: 900 } });
          try {
            const origin = `http://127.0.0.1:${(vite!.httpServer!.address() as { port: number }).port}`;
            const blank = await vite!.transformIndexHtml("/blank.html", "<!doctype html><html><body></body></html>");
            await page.route(`${origin}/blank.html`, (route) =>
              route.fulfill({ contentType: "text/html", body: blank }),
            );
            await page.goto(`${origin}/blank.html`);
            const result = await page.evaluate(
              async ({ foldUrl, variant, direction, initialClip }) => {
                const { captureTurnEnd, playTurnEnd, settleTurnEnd, TURN_END_SNAPSHOT_ATTR } = await import(foldUrl);
                document.body.style.margin = "0";
                const thread = document.createElement("main");
                thread.setAttribute(
                  "data-turn-end-fold",
                  variant === "dissolve" || variant === "viscous" || variant === "spring" || variant === "water"
                    ? variant
                    : "fade",
                );
                thread.setAttribute(
                  "data-turn-end-subagent",
                  variant === "dip" || variant === "swap" ? variant : "slide",
                );
                thread.style.cssText = "position:relative;height:1200px";
                if (variant === "nonmonotone")
                  thread.style.setProperty("--cmux-ease-settle", "linear(0, 1.4, -0.2, 1)");
                document.body.append(thread);
                const draw = (id: string, top: number, height: number) => {
                  const node = document.createElement("div");
                  node.className = "acpmux-row";
                  node.dataset.rowId = id;
                  node.style.cssText = `position:absolute;top:${top}px;height:${height}px;left:0;right:0`;
                  node.textContent = id;
                  thread.append(node);
                  return node;
                };
                // Replay the stale captured clip and retained-footer geometry from the full-chat failure.
                const upper = draw("upper", 346.25, 149);
                const lower = draw("lower", 383.5, 40);
                if (variant === "dip" || variant === "swap") lower.classList.add("acpmux-subagents");
                const priorClip = upper.animate(
                  [
                    { clipPath: `inset(-4096px -4096px ${initialClip}px -4096px)` },
                    { clipPath: "inset(-4096px -4096px 0px -4096px)" },
                  ],
                  { duration: 1000, fill: "both" },
                );
                priorClip.pause();
                priorClip.currentTime = 0;
                const gone = draw("gone", 700, 20);
                const rows = ["upper", "lower"].map((id) => ({
                  id,
                  kind: "assistant",
                  version: 1,
                  at: 1,
                }));
                const capture = captureTurnEnd(thread, thread, rows, "s", true);
                priorClip.cancel();
                gone.remove();
                upper.style.top = direction === "up" ? "100px" : "600px";
                lower.style.top = direction === "up" ? "304px" : "804px";
                upper.style.clipPath = "none";
                const fold = playTurnEnd(thread, capture, "s", thread);
                const overlaps: number[] = [];
                let firstClip = 0;
                const snapshot = thread.querySelector<HTMLElement>(`[${TURN_END_SNAPSHOT_ATTR}="lower"]`);
                const lowerJump = lower
                  .getAnimations()
                  .some((animation) =>
                    (animation.effect as KeyframeEffect)
                      .getKeyframes()
                      .some((frame) => frame.offset === 0.35 && frame.translate !== undefined),
                  );
                const lowerTranslate = lower
                  .getAnimations()
                  .some((animation) =>
                    (animation.effect as KeyframeEffect).getKeyframes().some((frame) => frame.translate !== undefined),
                  );
                const visible = (row: HTMLElement) => {
                  const box = row.getBoundingClientRect();
                  const style = getComputedStyle(row);
                  const inset = /^inset\(([^)]*)\)/.exec(style.clipPath);
                  const sides = inset?.[1]!.split(/\s+/).map(Number.parseFloat) ?? [0];
                  return {
                    top: box.top + Math.max(0, sides[0]!),
                    bottom: box.bottom - Math.max(0, sides[2] ?? sides[0]!),
                    opacity: Number(style.opacity),
                  };
                };
                const timings = [...fold.animations].map((animation) => animation.effect.getTiming());
                const start = Math.min(...timings.map((timing) => Number(timing.delay)));
                const end = Math.max(...timings.map((timing) => Number(timing.delay) + Number(timing.duration)));
                for (let step = 0; step <= 100; step += 1) {
                  for (const animation of fold.animations) {
                    animation.pause();
                    animation.currentTime = start + ((end - start) * step) / 100;
                  }
                  const a = visible(upper);
                  const clip = Number.parseFloat(getComputedStyle(upper).clipPath.split(" ")[2] ?? "0") || 0;
                  if (step === 0) firstClip = clip;
                  for (const row of [lower, ...(snapshot ? [snapshot] : [])]) {
                    const b = visible(row);
                    if (a.opacity <= 0.05 || b.opacity <= 0.05) continue;
                    overlaps.push(Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top));
                  }
                }
                settleTurnEnd(thread, fold);
                return {
                  overlaps,
                  firstClip,
                  snapshot: !!snapshot,
                  lowerJump,
                  lowerTranslate,
                  snapshotRemoved: !snapshot?.isConnected,
                  lowerFinalClip: getComputedStyle(lower).clipPath,
                  finalTop: upper.getBoundingClientRect().top,
                  finalLowerTop: lower.getBoundingClientRect().top,
                  text: [upper.textContent, lower.textContent],
                  capturedClip: capture.rows.find((row) => row.id === "upper")?.clip,
                  finalClip: getComputedStyle(upper).clipPath,
                };
              },
              {
                foldUrl: `${origin}${vite!.config.base}src/agent-session/acpmux/conversation/turnEndFold.ts`,
                variant,
                direction,
                initialClip,
              },
            );
            console.log(
              `reply-settle-frames F7 ${variant} ${direction} clip${initialClip} ${JSON.stringify({ ...result, overlaps: Math.max(...result.overlaps) })}`,
            );
            if (variant === "swap") expect(result.snapshot).toBe(true);
            expect(result.capturedClip ?? 0).toBe(initialClip);
            expect(result.lowerJump).toBe(variant === "dip" || variant === "dissolve");
            expect(result.lowerTranslate).toBe(variant !== "swap");
            expect(result.snapshotRemoved).toBe(true);
            expect(result.lowerFinalClip).toBe("none");
            expect(result.finalTop).toBe(direction === "up" ? 100 : 600);
            expect(result.finalLowerTop).toBe(direction === "up" ? 304 : 804);
            expect(result.text).toEqual(["upper", "lower"]);
            expect(Math.max(...result.overlaps)).toBeLessThanOrEqual(0);
            expect(result.firstClip).toBeGreaterThanOrEqual(111.75);
            expect(result.finalClip).toBe("none");
          } finally {
            await page.close();
          }
        });
  for (const variant of ["slide", "swap", "viscous"] as const)
    for (const refresh of ["unchanged", "growth"] as const)
      test(`F8 ${variant} ${refresh}: retained coverage follows an in-flight measurement pass`, async () => {
        const page = await browser.newPage({ viewport: { width: 800, height: 900 } });
        try {
          const origin = `http://127.0.0.1:${(vite!.httpServer!.address() as { port: number }).port}`;
          const blank = await vite!.transformIndexHtml("/blank.html", "<!doctype html><html><body></body></html>");
          await page.route(`${origin}/blank.html`, (route) => route.fulfill({ contentType: "text/html", body: blank }));
          await page.goto(`${origin}/blank.html`);
          const result = await page.evaluate(
            async ({ foldUrl, variant, refresh }) => {
              const { captureTurnEnd, playTurnEnd, settleTurnEnd, TURN_END_SNAPSHOT_ATTR, turnEndFoldPerf } =
                await import(foldUrl);
              document.body.style.margin = "0";
              const thread = document.createElement("main");
              thread.setAttribute("data-turn-end-fold", variant === "viscous" ? variant : "fade");
              thread.setAttribute("data-turn-end-subagent", variant === "swap" ? variant : "slide");
              thread.style.cssText = "position:relative;height:1200px";
              document.body.append(thread);
              const draw = (id: string, top: number, height: number) => {
                const node = document.createElement("div");
                node.className = "acpmux-row";
                node.dataset.rowId = id;
                node.style.cssText = `position:absolute;top:${top}px;height:${height}px;left:0;right:0`;
                node.textContent = id;
                thread.append(node);
                return node;
              };
              // Replay the stale captured clip and retained-footer geometry from the full-chat failure.
              const upper = draw("upper", 346.25, 149);
              const lower = draw("lower", 383.5, 40);
              if (variant === "swap") lower.classList.add("acpmux-subagents");
              const gone = draw("gone", 700, 20);
              const rows = ["upper", "lower"].map((id) => ({
                id,
                kind: "assistant",
                version: 1,
                at: 1,
              }));
              const capture = captureTurnEnd(thread, thread, rows, "s", true);
              gone.remove();
              upper.style.top = "600px";
              lower.style.top = "804px";
              upper.style.clipPath = "none";
              const fold = playTurnEnd(thread, capture, "s", thread);
              const overlaps: number[] = [];
              const badFrames: unknown[] = [];
              const snapshot = thread.querySelector<HTMLElement>(`[${TURN_END_SNAPSHOT_ATTR}="lower"]`);
              const lowerJump = lower
                .getAnimations()
                .some((animation) =>
                  (animation.effect as KeyframeEffect)
                    .getKeyframes()
                    .some((frame) => frame.offset === 0.35 && frame.translate !== undefined),
                );
              const lowerTranslate = lower
                .getAnimations()
                .some((animation) =>
                  (animation.effect as KeyframeEffect).getKeyframes().some((frame) => frame.translate !== undefined),
                );
              const visible = (row: HTMLElement) => {
                const box = row.getBoundingClientRect();
                const style = getComputedStyle(row);
                const inset = /^inset\(([^)]*)\)/.exec(style.clipPath);
                const sides = inset?.[1]!.split(/\s+/).map(Number.parseFloat) ?? [0];
                return {
                  top: box.top + Math.max(0, sides[0]!),
                  bottom: box.bottom - Math.max(0, sides[2] ?? sides[0]!),
                  opacity: Number(style.opacity),
                };
              };
              const motion = () =>
                upper
                  .getAnimations()
                  .find((a) => (a.effect as KeyframeEffect).getKeyframes().some((f) => f.translate !== undefined));
              let preserved = false;
              let refreshed = false;
              let steps = 0;
              for (; steps < 100 && thread.hasAttribute("data-turn-end-folding"); steps += 1) {
                await new Promise<void>((resolve) => requestAnimationFrame(() => resolve()));
                if (steps === 2) {
                  const before = motion();
                  const beforeTime = Number(before?.currentTime);
                  const passes = turnEndFoldPerf.passes;
                  upper.setAttribute("aria-posinset", "1");
                  await Promise.resolve();
                  await Promise.resolve();
                  preserved = before === motion() && Number(before?.currentTime) >= beforeTime;
                  refreshed = turnEndFoldPerf.passes > passes;
                }
                if (steps === 3 && refresh === "growth") {
                  upper.style.height = "169px";
                  lower.style.top = "824px";
                  await Promise.resolve();
                  await Promise.resolve();
                }
                const a = visible(upper);
                for (const row of [lower, ...(snapshot ? [snapshot] : [])]) {
                  const b = visible(row);
                  if (a.opacity <= 0.05 || b.opacity <= 0.05) continue;
                  const overlap = Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top);
                  overlaps.push(overlap);
                  if (overlap > 0)
                    badFrames.push({
                      steps,
                      overlap,
                      a,
                      b,
                      now: document.timeline.currentTime,
                      clocks: upper.getAnimations().map((animation) => ({
                        start: animation.startTime,
                        current: animation.currentTime,
                        timing: animation.effect!.getTiming(),
                      })),
                    });
                }
              }
              settleTurnEnd(thread, fold);
              return {
                overlaps,
                badFrames,
                preserved,
                refreshed,
                steps,
                snapshot: !!snapshot,
                lowerJump,
                lowerTranslate,
                snapshotRemoved: !snapshot?.isConnected,
                lowerFinalClip: getComputedStyle(lower).clipPath,
                finalTop: upper.getBoundingClientRect().top,
                finalLowerTop: lower.getBoundingClientRect().top,
                text: [upper.textContent, lower.textContent],
                finalClip: getComputedStyle(upper).clipPath,
              };
            },
            {
              foldUrl: `${origin}${vite!.config.base}src/agent-session/acpmux/conversation/turnEndFold.ts`,
              variant,
              refresh,
            },
          );
          console.log(
            `reply-settle-frames F8 ${variant} ${refresh} ${JSON.stringify({ ...result, overlaps: Math.max(...result.overlaps) })}`,
          );
          if (variant === "swap") expect(result.snapshot).toBe(true);
          expect(result.preserved).toBe(true);
          expect(result.refreshed).toBe(true);
          expect(result.steps).toBeGreaterThan(3);
          expect(result.steps).toBeLessThan(100);
          expect(result.lowerJump).toBe(false);
          expect(result.lowerTranslate).toBe(variant !== "swap");
          expect(result.snapshotRemoved).toBe(true);
          expect(result.lowerFinalClip).toBe("none");
          expect(result.finalTop).toBe(600);
          expect(result.finalLowerTop).toBe(refresh === "growth" ? 824 : 804);
          expect(result.text).toEqual(["upper", "lower"]);
          expect(Math.max(...result.overlaps)).toBeLessThanOrEqual(0);

          expect(result.finalClip).toBe("none");
        } finally {
          await page.close();
        }
      });
  for (const variant of ["slide", "viscous", "nonmonotone"] as const)
    for (const direction of ["up", "down"] as const)
      for (const order of ["before", "after"] as const)
        test(`F9 ${variant} ${direction} ${order}: a moving retained row clears a stationary retained neighbor`, async () => {
          const page = await browser.newPage({ viewport: { width: 800, height: 900 } });
          page.on("requestfailed", (request) =>
            console.warn(`F9 request failed ${request.url()}: ${request.failure()?.errorText}`),
          );
          try {
            const origin = `http://127.0.0.1:${(vite!.httpServer!.address() as { port: number }).port}`;
            const blank = await vite!.transformIndexHtml("/blank.html", "<!doctype html><html><body></body></html>");
            await page.route(`${origin}/blank.html`, (route) =>
              route.fulfill({ contentType: "text/html", body: blank }),
            );
            await page.goto(`${origin}/blank.html`);
            const result = await page.evaluate(
              async ({ foldUrl, variant, direction, order }) => {
                const { captureTurnEnd, playTurnEnd, settleTurnEnd } = await import(foldUrl);
                document.body.style.margin = "0";
                const thread = document.createElement("main");
                thread.setAttribute("data-turn-end-fold", variant === "viscous" ? variant : "fade");
                thread.style.cssText = "position:relative;height:1200px";
                if (variant === "nonmonotone")
                  thread.style.setProperty("--cmux-ease-settle", "linear(0, 1.4, -0.2, 1)");
                document.body.append(thread);
                const draw = (id: string, top: number, height: number) => {
                  const node = document.createElement("div");
                  node.className = "acpmux-row";
                  node.dataset.rowId = id;
                  node.style.cssText = `position:absolute;top:${top}px;height:${height}px;left:0;right:0`;
                  node.textContent = id;
                  thread.append(node);
                  return node;
                };
                const still = draw("still", 300, 80);
                const mover = draw("mover", direction === "down" ? 250 : 430, 40);
                if (order === "before") thread.insertBefore(mover, still);
                const gone = draw("gone", 700, 20);
                const rows = ["still", "mover"].map((id) => ({ id, kind: "assistant", version: 1, at: 1 }));
                const capture = captureTurnEnd(thread, thread, rows, "s", true);
                gone.remove();
                mover.style.top = direction === "down" ? "430px" : "240px";
                const fold = playTurnEnd(thread, capture, "s", thread);
                const moves = mover
                  .getAnimations()
                  .some((a) => (a.effect as KeyframeEffect).getKeyframes().some((f) => f.translate !== undefined));
                const stillAnimations = still.getAnimations().length;
                const times = [...fold.animations].map((a) => a.effect!.getTiming());
                const start = Math.min(...times.map((t) => Number(t.delay)));
                const end = Math.max(...times.map((t) => Number(t.delay) + Number(t.duration)));
                let overlap = -Infinity;
                let stillUnclipped = true;
                for (let step = 0; step <= 100; step++) {
                  for (const animation of fold.animations) {
                    animation.pause();
                    animation.currentTime = start + ((end - start) * step) / 100;
                  }
                  const box = mover.getBoundingClientRect();
                  const style = getComputedStyle(mover);
                  const inset = /^inset\(([^)]*)\)/.exec(style.clipPath);
                  const sides = inset?.[1]!.split(/\s+/).map(Number.parseFloat) ?? [0];
                  const top = box.top + Math.max(0, sides[0]!);
                  const bottom = box.bottom - Math.max(0, sides[2] ?? sides[0]!);
                  overlap = Math.max(overlap, Math.min(bottom, 380) - Math.max(top, 300));
                  stillUnclipped &&= getComputedStyle(still).clipPath === "none";
                }
                settleTurnEnd(thread, fold);
                return {
                  overlap,
                  moves,
                  stillAnimations,
                  stillUnclipped,
                  finalTop: mover.getBoundingClientRect().top,
                  finalClip: getComputedStyle(mover).clipPath,
                };
              },
              {
                foldUrl: `${origin}${vite!.config.base}src/agent-session/acpmux/conversation/turnEndFold.ts`,
                variant,
                direction,
                order,
              },
            );
            console.log(`reply-settle-frames F9 ${variant} ${direction} ${order} ${JSON.stringify(result)}`);
            expect(result.overlap).toBeLessThanOrEqual(0);
            expect(result.moves).toBe(true);
            expect(result.stillAnimations).toBe(0);
            expect(result.stillUnclipped).toBe(true);
            expect(result.finalTop).toBe(direction === "down" ? 430 : 240);
            expect(result.finalClip).toBe("none");
          } finally {
            await page.close();
          }
        });
});
