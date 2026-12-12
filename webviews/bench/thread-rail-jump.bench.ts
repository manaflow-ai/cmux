// l10n-allow-file: benchmark fixture and diagnostic output, not shipped UI.
// Chromium, production React, the real pane and papercutChat's 1,200-turn log.
// bun bench/thread-rail-jump.bench.ts [turns=1200] [samples=20]
// RAIL_BENCH_OUT stores screenshots/JSON; PROD_DIR reuses this entry's production build.
// Paint samplers stop on success or a 10-second deadline. Finally closes all resources.
/// <reference types="bun" />
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { gzipSync } from "node:zlib";
import { chromium } from "./browsers";
import type { Page, CDPSession } from "playwright";
import { PAPERCUT_CHAT, papercutEvents } from "../test/support/papercutChat";
import { installPaintedFrames } from "../test/support/paintedFrames";
import { perfRow, TARGET_MS } from "./perfRow";
import { sharedPaneDir } from "./support/sharedBuilds";

const pct = (values: number[], p: number) => [...values].sort((a, b) => a - b)[Math.ceil(values.length * p) - 1]!;
const distribution = (values: number[]) => ({ p50: pct(values, 0.5), p95: pct(values, 0.95) });
async function idle(page: Page) {
  await page.evaluate(
    () =>
      new Promise<void>((resolve, reject) => {
        const start = performance.now();
        let previous = -1;
        let stable = 0;
        window.cmuxAfterPaint(() => {
          const top = document.querySelector<HTMLElement>(".acpmux-scroll")!.scrollTop;
          stable = top === previous ? stable + 1 : 0;
          previous = top;
          if (performance.now() - start > 10_000) {
            reject(new Error("Scroll did not settle"));
            return false;
          }
          if (stable < 5) return true;
          resolve();
          return false;
        });
      }),
  );
}
export type RailScenarioResult = {
  p50: number;
  p95: number;
  droppedFrames: number;
  styleMs: number;
  layoutMs: number;
  jsMs: number;
  samples?: unknown[];
};

type SchemaCase = {
  id: string;
  metric: "target_painted" | "frame_time";
  unit: "ms";
  samples: number;
  p50: number | null;
  p95: number | null;
  max: number | null;
  longTasks: { count: number | null; totalMs: number | null; maxMs: number | null };
  reactCommits: number | null;
  frames: { count: number | null; dropped: number | null };
  breakdown: {
    scriptMs: number | null;
    styleMs: number | null;
    layoutMs: number | null;
    paintMs: number | null;
  };
};

const nullLongTasks = () => ({ count: null, totalMs: null, maxMs: null });
const percentiles = (values: number[]) => ({
  samples: values.length,
  p50: values.length ? pct(values, 0.5) : null,
  p95: values.length ? pct(values, 0.95) : null,
  max: values.length ? Math.max(...values) : null,
});

async function withTrace<T>(cdp: CDPSession, directory: string, name: string, run: () => Promise<T>): Promise<T> {
  const events: unknown[] = [];
  const onData = (event: { value?: unknown[] }) => events.push(...(event.value ?? []));
  cdp.on("Tracing.dataCollected", onData);
  let completeResolve: (() => void) | undefined;
  const complete = new Promise<void>((resolve) => (completeResolve = resolve));
  let traceComplete = false;
  const onComplete = () => {
    traceComplete = true;
    completeResolve?.();
  };
  cdp.on("Tracing.tracingComplete", onComplete);
  let started = false;
  try {
    await cdp.send("Tracing.start", {
      categories: "devtools.timeline,blink.user_timing,v8.execute",
      transferMode: "ReportEvents",
    });
    started = true;
    return await run();
  } finally {
    if (started) {
      try {
        await cdp.send("Tracing.end");
        let timeout: ReturnType<typeof setTimeout> | undefined;
        await Promise.race([complete, new Promise<void>((resolve) => (timeout = setTimeout(resolve, 10_000)))]);
        if (timeout) clearTimeout(timeout);
      } catch {
        // A failed trace must not hide the benchmark result or leave a listener behind.
      }
    }
    cdp.off("Tracing.dataCollected", onData);
    cdp.off("Tracing.tracingComplete", onComplete);
    if (started) {
      const trace = JSON.stringify({ complete: traceComplete, traceEvents: events });
      const tracePath = path.join(directory, `${name}.trace.json`);
      fs.writeFileSync(tracePath, trace);
      if (process.env.RAIL_BENCH_EXPORT === "1")
        console.log(`RAIL_BENCH_TRACE ${JSON.stringify({ name, gzipBase64: gzipSync(trace).toString("base64") })}`);
    }
  }
}

function pagedEvents(events: any[], params: Record<string, any>, attach = false) {
  const after = Number(params.afterSeq ?? 0);
  const before = params.beforeSeq === undefined ? Infinity : Number(params.beforeSeq);
  const newest = params.beforeSeq !== undefined || (attach && params.afterSeq === undefined);
  const limit = params.limit === undefined ? (attach ? 400 : Infinity) : Math.max(1, Number(params.limit));
  const maxBytes = params.maxBytes === undefined ? Infinity : Number(params.maxBytes);
  const kinds = Array.isArray(params.kinds) ? params.kinds : [];
  const wanted = (event: any) =>
    kinds.length === 0 ||
    kinds.includes(event.kind) ||
    (event.kind !== "available_commands_update" && kinds.includes("transcript"));
  const page: any[] = [];
  let bytes = 0;
  let hasMore = false;
  const take = (event: any) => {
    if (event.seq <= after || event.seq >= before || !wanted(event)) return true;
    if (page.length >= limit) return !(hasMore = true);
    bytes += JSON.stringify(event.msg).length + event.kind.length + 120;
    if (page.length > 0 && bytes > maxBytes) return !(hasMore = true);
    page.push(event);
    return true;
  };
  if (newest) for (let index = events.length - 1; index >= 0 && take(events[index]!); index -= 1);
  else for (const event of events) if (!take(event)) break;
  if (newest) page.reverse();
  return { events: page, hasMore };
}

async function preloadPaged(page: Page, pages = 2): Promise<number> {
  const rail = page.locator(".acpmux-minimap__list");
  for (let count = 0; count < pages; count += 1) {
    const before = Number(await rail.locator("[aria-setsize]").first().getAttribute("aria-setsize"));
    await page.evaluate(() => {
      const node = document.querySelector<HTMLElement>(".acpmux-scroll");
      if (!node) return;
      node.scrollTop = 0;
      node.dispatchEvent(new WheelEvent("wheel", { bubbles: true, deltaY: -1 }));
    });
    await page.waitForFunction(
      (previous) => Number(document.querySelector("[aria-setsize]")?.getAttribute("aria-setsize") ?? 0) > previous,
      before,
      { timeout: 15_000 },
    );
  }
  return Number(await rail.locator("[aria-setsize]").first().getAttribute("aria-setsize"));
}

function schemaCase(
  id: string,
  metric: SchemaCase["metric"],
  result: RailScenarioResult,
  values: number[],
  frameCount: number | null,
  dropped: number | null,
): SchemaCase {
  return {
    id,
    metric,
    unit: "ms",
    ...percentiles(values),
    longTasks: nullLongTasks(),
    reactCommits: null,
    frames: { count: frameCount, dropped },
    breakdown: {
      scriptMs: result.jsMs ?? null,
      styleMs: result.styleMs ?? null,
      layoutMs: result.layoutMs ?? null,
      paintMs: null,
    },
  };
}

function renderer(cdp: CDPSession) {
  const metrics = async () =>
    Object.fromEntries((await cdp.send("Performance.getMetrics")).metrics.map(({ name, value }) => [name, value]));
  const costs = (before: Record<string, number>, after: Record<string, number>) => {
    const delta = (key: string) => ((after[key] ?? 0) - (before[key] ?? 0)) * 1000;
    return {
      TaskDurationMs: delta("TaskDuration"),
      LayoutDurationMs: delta("LayoutDuration"),
      RecalcStyleDurationMs: delta("RecalcStyleDuration"),
      ScriptDurationMs: delta("ScriptDuration"),
    };
  };
  return { metrics, costs };
}

export async function measureTickJumps(
  page: Page,
  cdp: CDPSession,
  turns: number,
  samples: number,
  frameMs: number,
): Promise<RailScenarioResult & { samples: unknown[] }> {
  const rail = page.locator(".acpmux-minimap__list");
  const { metrics, costs } = renderer(cdp);
  const jumps = [];
  for (let sample = 0; sample < samples; sample++) {
    const index = 20 + ((sample * 463) % (turns - 40));
    await rail.evaluate(async (node, index) => {
      node.scrollTop = index * 10 - node.clientHeight / 2;
      await window.cmuxPaintFrame();
      await window.cmuxPaintFrame();
    }, index);
    const tick = rail.locator(`[data-tick="${index}"]`);
    await tick.waitFor();
    // The actual DOM click starts the sample; actionability and hover time are excluded.
    await page.evaluate(
      ({ index, frameMs }) => {
        const probe = window as unknown as { railJump: unknown };
        probe.railJump = null;
        const button = document.querySelector<HTMLElement>(`[data-tick="${index}"]`)!;
        const prompt = `Question ${button.getAttribute("aria-label")?.match(/Question (\d+)/)?.[1] ?? index + 1}`;
        button.addEventListener(
          "click",
          () => {
            const start = performance.now();
            let previous: number | undefined;
            let frames = 0;
            let dropped = 0;
            let firstPaint: number | undefined;
            let stable = 0;
            let lastTop: number | undefined;
            window.cmuxAfterPaint((frame) => {
              frames++;
              if (previous !== undefined) dropped += Math.max(0, Math.round((frame - previous) / frameMs) - 1);
              previous = frame;
              const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
              const view = scroller.getBoundingClientRect();
              const bubble = [...scroller.querySelectorAll<HTMLElement>(".cv-user__bubble")].find(
                (node) => node.textContent?.trim() === prompt,
              );
              const box = bubble?.getBoundingClientRect();
              const visible =
                box &&
                box.width > 0 &&
                box.height > 0 &&
                box.bottom > view.top &&
                box.top < view.bottom &&
                box.right > view.left &&
                box.left < view.right &&
                box.bottom > 0 &&
                box.top < window.innerHeight &&
                box.right > 0 &&
                box.left < window.innerWidth;
              const elapsed = performance.now() - start;
              if (visible && firstPaint === undefined) firstPaint = elapsed;
              stable = visible && lastTop !== undefined && Math.abs(box.top - lastTop) < 0.5 ? stable + 1 : 0;
              lastTop = visible ? box.top : undefined;
              if (stable >= 3 || elapsed > 10_000) {
                probe.railJump = {
                  index,
                  firstPaintMs: firstPaint,
                  settledMs: elapsed,
                  frames,
                  dropped,
                  timeout: stable < 3,
                };
                return false;
              }
              return true;
            });
          },
          { capture: true, once: true },
        );
      },
      { index, frameMs },
    );
    const before = await metrics();
    await tick.click();
    await page.waitForFunction(() => (window as unknown as { railJump: unknown }).railJump, {}, { timeout: 15_000 });
    const result = await page.evaluate(
      () =>
        (
          window as unknown as {
            railJump: { firstPaintMs: number; timeout: boolean; dropped: number };
          }
        ).railJump,
    );
    if (result.timeout || result.firstPaintMs === undefined) throw new Error(`Jump failed: ${JSON.stringify(result)}`);
    jumps.push({ ...result, ...costs(before, await metrics()) });
    await page.mouse.move(1000, 50);
    await idle(page);
  }
  return {
    ...distribution(jumps.map((j) => j.firstPaintMs)),
    droppedFrames: jumps.reduce((sum, j) => sum + j.dropped, 0),
    styleMs: jumps.reduce((sum, j) => sum + (j.RecalcStyleDurationMs ?? 0), 0),
    layoutMs: jumps.reduce((sum, j) => sum + (j.LayoutDurationMs ?? 0), 0),
    jsMs: jumps.reduce((sum, j) => sum + (j.ScriptDurationMs ?? 0), 0),
    samples: jumps,
  };
}

/// How far an unloaded tick's prompt may move once drawn (sub-pixel layout and a late image settle well under it).
const UNLOADED_MOVED_PX = 4;

/// A click on a tick whose prompt is not held yet (a pending tick of a paged chat, far back), in a fresh
/// pane each sample so every target is cold. It times the click to the prompt's first painted frame and
/// to its settled frame, and adds up how far the prompt's bubble moved after it first showed: the
/// "unnecessary movement" (Leo, 2026-11-21: "load fast, load well, load without like unnecessary
/// movement"). A landing that is right the first time moves 0 px.
export async function measureUnloadedTickJumps(
  open: () => Promise<Page>,
  samples: number,
  /// How long the pointer is on the rail before the click: 0 clicks at once, as a script does; a person
  /// reaches the rail and aims at a tick first (a few hundred ms).
  aimMs = 0,
): Promise<{ firstPaint: number[]; settled: number[]; movedPx: number[]; samples: unknown[] }> {
  const all = [];
  for (let sample = 0; sample < samples; sample++) {
    const page = await open();
    try {
      const rail = page.locator(".acpmux-minimap__list");
      await rail.waitFor();
      const pendingCount = await page.evaluate(() => {
        const bubbles = [...document.querySelectorAll<HTMLElement>(".acpmux-scroll .cv-user__bubble")];
        const oldest = bubbles
          .map((node) => Number(node.textContent?.trim().match(/^Question (\d+)$/)?.[1]))
          .filter(Number.isFinite);
        return Math.min(...oldest) - 1;
      });
      if (!(pendingCount > 10)) throw new Error(`Expected pending ticks, got ${pendingCount}`);
      // Spread over the unheld prompts: the oldest, then deeper and shallower ones.
      const index = Math.floor((((sample * 389) % 97) * (pendingCount - 1)) / 97);
      await rail.evaluate(async (node, index) => {
        node.scrollTop = index * 10 - node.clientHeight / 2;
        await window.cmuxPaintFrame();
        await window.cmuxPaintFrame();
      }, index);
      const tick = rail.locator(`[data-tick="${index}"]`);
      await tick.waitFor();
      if (aimMs > 0) {
        const box = (await rail.boundingBox())!;
        await page.mouse.move(box.x + box.width / 2, box.y + 4);
        await page.waitForTimeout(aimMs);
      }
      await page.evaluate((index) => {
        const probe = window as unknown as { railJump: unknown };
        probe.railJump = null;
        const prompt = `Question ${index + 1}`;
        // On the document, not the tick: the rail may draw the tick anew between this and the click.
        const onClick = (event: MouseEvent) => {
          if (!(event.target as Element | null)?.closest?.(`[data-tick="${index}"]`)) return;
          document.removeEventListener("click", onClick, true);
          {
            const start = performance.now();
            let firstPaint: number | undefined;
            let lastTop: number | undefined;
            let moved = 0;
            let stable = 0;
            let frames = 0;
            let settledAt: number | undefined;
            // Each frame the prompt's top changed in (ms, px; null off screen), to read how it moved.
            const path: [number, number | null, number][] = [];
            window.cmuxAfterPaint(() => {
              frames++;
              const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
              const view = scroller.getBoundingClientRect();
              const bubble = [...scroller.querySelectorAll<HTMLElement>(".cv-user__bubble")].find(
                (node) => node.textContent?.trim() === prompt,
              );
              const box = bubble?.getBoundingClientRect();
              const visible = !!box && box.height > 0 && box.bottom > view.top && box.top < view.bottom;
              const elapsed = performance.now() - start;
              if (visible && firstPaint === undefined) firstPaint = settledAt = elapsed;
              else if (firstPaint !== undefined) {
                // Off screen again after it showed counts as a move of the view's height.
                const top = visible ? box!.top : undefined;
                if (lastTop !== undefined) moved += top === undefined ? view.height : Math.abs(top - lastTop);
                stable = top !== undefined && lastTop !== undefined && Math.abs(top - lastTop) < 0.5 ? stable + 1 : 0;
                if (stable === 0) settledAt = elapsed;
              }
              if (firstPaint !== undefined) {
                const top = visible ? Math.round(box!.top) : null;
                if (path.length < 40 && path.at(-1)?.[1] !== top)
                  path.push([Math.round(elapsed), top, Math.round(scroller.scrollTop)]);
              }
              if (firstPaint !== undefined) lastTop = visible ? box!.top : undefined;
              if (stable >= 10 || elapsed > 10_000) {
                probe.railJump = {
                  index,
                  firstPaintMs: firstPaint,
                  settledMs: settledAt,
                  movedPx: moved,
                  frames,
                  timeout: stable < 10,
                  path,
                };
                return false;
              }
              return true;
            });
          }
        };
        document.addEventListener("click", onClick, true);
      }, index);
      await tick.click();
      await page.waitForFunction(() => (window as unknown as { railJump: unknown }).railJump, {}, { timeout: 15_000 });
      const result = await page.evaluate(
        () =>
          (
            window as unknown as {
              railJump: { firstPaintMs?: number; settledMs: number; movedPx: number; timeout: boolean };
            }
          ).railJump,
      );
      // A jump that lands and then moves (the window swapped for the chat's newest page, the view at the chat's end
      // and back) fails too: the prompt drawn once and kept is the jump (Leo: "load without like unnecessary movement").
      if (result.timeout || result.firstPaintMs === undefined || result.movedPx > UNLOADED_MOVED_PX)
        throw new Error(`Unloaded jump failed: ${JSON.stringify(result)}`);
      all.push({ pendingCount, ...result });
    } finally {
      await page.close();
    }
  }
  return {
    firstPaint: all.map((each) => each.firstPaintMs!),
    // The frame the bubble last moved in (its first paint when it never moved).
    settled: all.map((each) => each.settledMs),
    movedPx: all.map((each) => each.movedPx),
    samples: all,
  };
}

export async function measureRailReveal(
  page: Page,
  cdp: CDPSession,
  turns: number,
  samples: number,
  frameMs: number,
): Promise<RailScenarioResult & { frames: { p50: number; p95: number } }> {
  const rail = page.locator(".acpmux-minimap__list");
  const { metrics, costs } = renderer(cdp);
  const before = await metrics();
  // A tick existing in the DOM is not necessarily painted: its entrance can hold it at
  // opacity/scale zero. Measure a distant rail scroll through its final resting appearance.
  const railDraws = [];
  for (let sample = 0; sample < samples; sample++) {
    const index = 40 + ((sample * 463) % (turns - 80));
    railDraws.push(
      await rail.evaluate(
        (node, { index, frameMs }) =>
          new Promise<{ ms: number; frames: number; dropped: number }>((resolve, reject) => {
            const start = performance.now();
            let frames = 0;
            let previous: number | undefined;
            let dropped = 0;
            node.scrollTop = index * 10 - node.clientHeight / 2;
            window.cmuxAfterPaint((frame) => {
              frames++;
              if (previous !== undefined) dropped += Math.max(0, Math.round((frame - previous) / frameMs) - 1);
              previous = frame;
              const bar = node.querySelector<HTMLElement>(`[data-tick="${index}"] .acpmux-minimap__bar`);
              const entering = bar
                ?.getAnimations()
                .some(
                  (animation) =>
                    (animation as CSSAnimation).animationName === "acpmux-minimap-tick-in" &&
                    animation.playState !== "finished",
                );
              const ms = performance.now() - start;
              if (ms > 10_000) {
                reject(new Error("Rail tick never painted"));
                return false;
              }
              if (!bar || entering || Number(getComputedStyle(bar).opacity) < 0.39) return true;
              resolve({ ms, frames, dropped });
              return false;
            });
          }),
        { index, frameMs },
      ),
    );
  }
  const cost = costs(before, await metrics());
  return {
    ...distribution(railDraws.map((d) => d.ms)),
    droppedFrames: railDraws.reduce((sum, d) => sum + d.dropped, 0),
    styleMs: cost.RecalcStyleDurationMs!,
    layoutMs: cost.LayoutDurationMs!,
    jsMs: cost.ScriptDurationMs!,
    frames: distribution(railDraws.map((d) => d.frames)),
    samples: railDraws,
  };
}

export async function measureRailScroll(
  page: Page,
  cdp: CDPSession,
  frameMs: number,
): Promise<RailScenarioResult & { frames: number; elapsedMs: number; taskMsPerFrame: number; gaps: number }> {
  const rail = page.locator(".acpmux-minimap__list");
  const { metrics, costs } = renderer(cdp);
  // Rail-only scroll work, separately from vsync wall time. Check each exposed center tick.
  const before = await metrics();
  const scroll = await rail.evaluate(
    (node) =>
      new Promise<{ elapsedMs: number; frames: number; gaps: number; intervals: number[] }>((resolve, reject) => {
        const start = performance.now();
        const intervals: number[] = [];
        let previous: number | undefined;
        let frames = 0;
        let gaps = 0;
        window.cmuxAfterPaint(
          (frame) => {
            if (previous !== undefined) intervals.push(frame - previous);
            previous = frame;
            frames++;
            const index = Math.floor((node.scrollTop + node.clientHeight / 2) / 10);
            if (!node.querySelector(`[data-tick="${index}"]`)) gaps++;
            if (performance.now() - start > 10_000) {
              reject(new Error("Rail scroll timeout"));
              return false;
            }
            if (frames < 120) return true;
            resolve({ elapsedMs: performance.now() - start, frames, gaps, intervals });
            return false;
          },
          () => {
            node.scrollTop = ((node.scrollHeight - node.clientHeight) * (frames % 60)) / 59;
          },
        );
      }),
  );
  const scrollCosts = costs(before, await metrics());
  return {
    ...distribution(scroll.intervals),
    droppedFrames: scroll.intervals.reduce((sum, ms) => sum + Math.max(0, Math.round(ms / frameMs) - 1), 0),
    styleMs: scrollCosts.RecalcStyleDurationMs!,
    layoutMs: scrollCosts.LayoutDurationMs!,
    jsMs: scrollCosts.ScriptDurationMs!,
    frames: scroll.frames,
    elapsedMs: scroll.elapsedMs,
    gaps: scroll.gaps,
    taskMsPerFrame: scrollCosts.TaskDurationMs! / scroll.frames,
    samples: scroll.intervals,
  };
}

/// The rail from a cold open of a long chat whose history pages in: from its first painted frame to
/// its last, its box (top and height) and how many prompts it draws. The daemon answers the attach
/// with the latest page and the prompt index after `indexDelayMs` (a real daemon's round trip), and
/// two older pages load once it settles. Leo, 2026-11-03: "things should be instant and not shift
/// layouts", and of this rail: "mostly i just don't like it when the thing shifts and whatnot trying to
/// center itself". Its rows: the first frame's length short of the final one, and the rail's movement
/// summed over every frame (box top and height, plus a row per prompt added above the held ones,
/// which moves every held tick); both should be 0.
export async function measureFirstFrame(page: Page, url: string, turns: number, eventReads: () => number) {
  await page.addInitScript(() => {
    const probe = window as unknown as { railFrames: unknown[]; railStop?: boolean };
    probe.railFrames = [];
    const start = performance.now();
    window.cmuxAfterPaint(() => {
      const nav = document.querySelector<HTMLElement>("nav.acpmux-minimap__rail");
      if (nav && nav.getBoundingClientRect().height > 0) {
        const box = nav.getBoundingClientRect();
        const prompts = Number(nav.querySelector("[aria-setsize]")?.getAttribute("aria-setsize") ?? 0);
        probe.railFrames.push({ at: performance.now() - start, top: box.top, height: box.height, prompts });
      }
      return !probe.railStop && performance.now() - start < 60_000;
    });
  });
  await page.goto(url);
  await page.getByText(`Answer ${turns}:`, { exact: false }).waitFor({ timeout: 120_000 });
  await idle(page);
  // The index has answered (or its delay passed) and the rail has settled.
  await page.waitForTimeout(600);
  // Older pages, read as the transcript reaches its top, until it holds the chat's first prompt (at most two).
  // The client reads pages ahead of the reader and asks again by itself while the view sits at the top
  // (direct.ts readOlderAhead, #42298), so a page can land with no new daemon read and the 1,000-turn fixture
  // can be whole after one scroll: a page has landed on a new read or when the transcript grew above the view
  // by more than a screen, and the loading is over once the first prompt is held.
  const view = () =>
    page.evaluate(() => {
      const node = document.querySelector<HTMLElement>(".acpmux-scroll");
      const whole = [...document.querySelectorAll<HTMLElement>(".cv-user__bubble")].some(
        (bubble) => bubble.textContent?.trim() === "Question 1",
      );
      // The oldest row drawn and the room held above the loaded rows: what an error says the page showed.
      const first = document.querySelector<HTMLElement>(".acpmux-row")?.dataset.rowId ?? "";
      const room = document.querySelector("[data-older-room]")?.getAttribute("data-older-room") ?? "0";
      const top = node ? Math.round(node.scrollTop) : 0;
      return node
        ? { scroll: node.scrollHeight, view: node.clientHeight, whole, first, room, top }
        : { scroll: 0, view: 0, whole, first, room, top };
    });
  const toTop = () =>
    page.evaluate(() => {
      const node = document.querySelector<HTMLElement>(".acpmux-scroll");
      if (!node) return;
      node.scrollTop = 0;
      node.dispatchEvent(new WheelEvent("wheel", { bubbles: true, deltaY: -1 }));
    });
  let landedPages = 0;
  for (; landedPages < 2; landedPages += 1) {
    const reads = eventReads();
    const before = await view();
    await toTop();
    const landed = async () => eventReads() > reads || (await view()).scroll > before.scroll + before.view;
    // Nothing left to read: the pages before (and what they read ahead) hold the whole chat.
    const whole = async () => landedPages > 0 && (await view()).whole;
    const deadline = Date.now() + 15_000;
    // The reader stays at the top while it waits. A page answered from the pages read ahead is no new read, and a
    // long chat holds a window of its rows (#47373), so its height does not grow either: the page lands above the
    // view, which keeps its row and so sits a page below the top, where nothing asks again and the first prompt is
    // never drawn. One scroll to the top then read as "no older page landed" whenever the pages read ahead beat
    // the second scroll (every perf cron measurement from 2026-11-24 to 2026-11-28; on the Linux pool 2 of 4 runs:
    // reads 7 -> 7, room 60709 -> 0, the view left at 59498 px).
    while (!(await landed()) && !(await whole()) && Date.now() < deadline) {
      await page.waitForTimeout(50);
      await toTop();
    }
    if (!(await landed())) {
      await idle(page);
      await toTop();
      await idle(page);
      if (await whole()) break;
      const after = await view();
      throw new Error(
        `No older page landed (page ${landedPages + 1}, events reads ${reads} -> ${eventReads()}, before ${JSON.stringify(before)}, after ${JSON.stringify(after)})`,
      );
    }
    await idle(page);
  }
  await page.waitForTimeout(300);
  const frames = await page.evaluate(() => {
    const probe = window as unknown as {
      railFrames: { at: number; top: number; height: number; prompts: number }[];
      railStop?: boolean;
    };
    probe.railStop = true;
    return probe.railFrames;
  });
  if (!frames.length) throw new Error("The rail never painted");
  const first = frames[0]!;
  const last = frames.at(-1)!;
  let shift = 0;
  for (let at = 1; at < frames.length; at += 1) {
    const [a, b] = [frames[at - 1]!, frames[at]!];
    shift += Math.abs(b.top - a.top) + Math.abs(b.height - a.height) + Math.abs(b.prompts - a.prompts) * 10;
  }
  return {
    frames: frames.length,
    first,
    last,
    // The rail's length: its tick track (a row per prompt), which a box at its height cap hides.
    lengthGapPx: Math.max(Math.abs(last.height - first.height), Math.abs(last.prompts - first.prompts) * 10),
    promptGap: Math.abs(last.prompts - first.prompts),
    shiftPx: shift,
    landedPages,
  };
}

async function main() {
  const turns = Number(process.argv[2] ?? 1200);
  const samples = Number(process.argv[3] ?? 20);
  if (turns < 1000 || samples < 5) throw new Error("Use at least 1,000 turns and five samples");
  const out = process.env.RAIL_BENCH_OUT;
  if (out) fs.mkdirSync(out, { recursive: true });
  const traceOut = out ?? fs.mkdtempSync(path.join(os.tmpdir(), "rail-traces-"));
  // PROD_DIR=dir takes a pane build already there; under bench/web-ui-suite.ts, the suite's one pane build of the run
  // (bench/support/sharedBuilds.ts).
  const given = process.env.PROD_DIR ?? sharedPaneDir({ variant: false }); // its build has no variant
  const temporary = !given;
  const prod = given ?? fs.mkdtempSync(path.join(os.tmpdir(), "rail-jump-"));
  const { events, session } = papercutEvents({ turns, running: false });
  const paged = process.env.RAIL_BENCH_PAGED === "1";
  const pagedRun = paged;
  const methods: string[] = [];
  const answer = (method: string, params: Record<string, any> = {}, paged = pagedRun) => {
    methods.push(method);
    switch (method) {
      case "initialize":
        return {
          protocolVersion: 1,
          _meta: { acpmux: { origin: "local", extensions: [], operations: [] } },
        };
      case "_acpmux/watch":
        return { sessions: [session] };
      case "_acpmux/attach":
        return {
          session,
          lastSeq: events.length,
          ...(paged ? pagedEvents(events, params, true) : { events, hasMore: false }),
        };
      case "_acpmux/events":
        // The prompt index is one unbounded reply, as acpmux's (hub/paging.rs prompt_index).
        if (paged && params.promptIndex)
          return {
            events: events.filter(
              (event: any) => event.kind === "user_message" && event.seq < Number(params.beforeSeq ?? Infinity),
            ),
            hasMore: false,
            lastSeq: events.length,
          };
        return paged
          ? { ...pagedEvents(events, params), lastSeq: events.length }
          : { events: [], hasMore: false, lastSeq: events.length };
      default:
        return null;
    }
  };
  const daemon = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    // `?paged=1` pages this connection's history; `indexDelayMs` holds the prompt index's answer.
    fetch: (request, server) => {
      const query = new URL(request.url).searchParams;
      const data = { paged: query.get("paged") === "1" || paged, indexDelayMs: Number(query.get("indexDelayMs") ?? 0) };
      // The server is untyped for its sockets' data; this bench's sockets carry only this.
      return server.upgrade(request, { data } as never) ? undefined : new Response("WebSocket", { status: 426 });
    },
    websocket: {
      message(ws, raw) {
        const msg = JSON.parse(String(raw));
        const { paged: connectionPaged, indexDelayMs } = ws.data as unknown as { paged: boolean; indexDelayMs: number };
        if (msg.id === undefined) return;
        const reply = () =>
          ws.send(
            JSON.stringify({
              jsonrpc: "2.0",
              id: msg.id,
              result: answer(msg.method, msg.params ?? {}, connectionPaged),
            }),
          );
        if (msg.params?.promptIndex && indexDelayMs > 0) setTimeout(reply, indexDelayMs);
        else reply();
      },
    },
  });
  const server = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    async fetch(request) {
      const pathname = new URL(request.url).pathname;
      const file = Bun.file(path.join(prod, pathname === "/" ? "index.html" : pathname));
      return (await file.exists()) ? new Response(file) : new Response("Not found", { status: 404 });
    },
  });
  const browser = await chromium.launch({
    headless: true,
  });
  try {
    if (temporary) {
      const { build } = await import("vite");
      await build({
        configFile: path.resolve(import.meta.dir, "../vite.config.acpmux-pane.mjs"),
        build: { outDir: prod, emptyOutDir: true },
        logLevel: "error",
      });
    }
    const arms: Record<string, string> = {
      base: "",
      "fixed-stagger":
        ".acpmux-minimap__list { --acpmux-minimap-first: 0 !important; --acpmux-minimap-rows: 1 !important; }",
      "no-entrance": ".acpmux-minimap__bar, .acpmux-minimap__dot { animation: none !important; }",
      // The app's see-through window (data-cmux-see-through on the root): the preview card's glass
      // makes the transcript blur itself under it (ui/glass/seeThroughBlur.ts).
      seethrough: "",
    };
    for (const arm of (process.env.RAIL_BENCH_ARMS ?? "base").split(",").filter(Boolean)) {
      if (!(arm in arms)) throw new Error(`Unknown benchmark arm ${arm}`);
      const page = await browser.newPage({ viewport: { width: 1280, height: 900 } });
      page.on("pageerror", (error) => console.error(error));
      await installPaintedFrames(page);
      const url = `http://127.0.0.1:${server.port}/#endpoint=${encodeURIComponent(`ws://127.0.0.1:${daemon.port}/`)}&token=t&scheme=cmux&session=${PAPERCUT_CHAT}`;
      await page.goto(url);
      await page.getByText(`Answer ${turns}:`, { exact: false }).waitFor({ timeout: 120_000 });
      await idle(page);
      if (arms[arm]) await page.addStyleTag({ content: arms[arm]! });
      if (arm === "seethrough")
        await page.evaluate(() => document.documentElement.setAttribute("data-cmux-see-through", ""));
      const rail = page.locator(".acpmux-minimap__list");
      await rail.waitFor();
      let count = Number(await rail.locator("[aria-setsize]").first().getAttribute("aria-setsize"));
      if (paged) {
        count = await preloadPaged(page);
        await idle(page);
      }
      if (!paged && count !== turns) throw new Error(`Expected ${turns} ticks, got ${count}`);
      const cadence = await page.evaluate(
        () =>
          new Promise<number[]>((resolve) => {
            const frames: number[] = [];
            window.cmuxAfterPaint((frame) => {
              frames.push(frame);
              if (frames.length < 31) return true;
              resolve(frames.slice(1).map((t, i) => t - frames[i]!));
              return false;
            });
          }),
      );
      const frameMs = pct(cadence, 0.5);
      // RAIL_BENCH_RESTYLE=1: instead of timing, how many elements each style recalc of a rail hover and
      // a rail click restyles, and the invalidations behind them (Chromium's invalidation tracking).
      // RAIL_BENCH_RESTYLE=TEXT first deletes every :has() rule whose selector contains TEXT, to find
      // which rule a whole-pane recalc comes from (handbook: pane-level-has-restyles-every-row).
      const restyle = process.env.RAIL_BENCH_RESTYLE;
      if (restyle) {
        if (restyle !== "1")
          console.log(
            "RAIL_RESTYLE removed",
            await page.evaluate((needle) => {
              const removed: string[] = [];
              // `#A-B,C-D`: the A-th to B-th (and C-th to D-th) :has() rules met, to bisect without a name.
              const range = /^#[\d,-]+$/.test(needle)
                ? needle
                    .slice(1)
                    .split(",")
                    .map((span) => span.split("-").map(Number) as [number, number])
                : undefined;
              let seen = 0;
              const walk = (list: CSSRuleList) => {
                for (let i = list.length - 1; i >= 0; i--) {
                  const rule = list[i] as CSSStyleRule & { cssRules?: CSSRuleList };
                  const has = !!rule.selectorText?.includes(":has(");
                  const ordinal = has ? seen++ : -1;
                  if (
                    has &&
                    (range
                      ? range.some(([from, to]) => ordinal >= from && ordinal < to)
                      : rule.selectorText.includes(needle))
                  ) {
                    removed.push(range ? `${ordinal} ${rule.selectorText}` : rule.selectorText.slice(0, 120));
                    if (rule.parentRule && "deleteRule" in rule.parentRule)
                      (rule.parentRule as CSSGroupingRule).deleteRule(i);
                    else rule.parentStyleSheet?.deleteRule(i);
                  } else if (rule.cssRules) walk(rule.cssRules);
                }
              };
              for (const sheet of document.styleSheets) walk(sheet.cssRules);
              return JSON.stringify(removed);
            }, restyle),
          );
        for (const phase of ["hover", "click"]) {
          const index = Math.floor(count / 3);
          await rail.evaluate(async (node, index) => {
            node.scrollTop = index * 10 - node.clientHeight / 2;
            await window.cmuxPaintFrame();
            await window.cmuxPaintFrame();
          }, index);
          const tick = rail.locator(`[data-tick="${index}"]`);
          if (phase === "click") await tick.hover();
          await page.waitForTimeout(500);
          await browser.startTracing(page, {
            categories: ["devtools.timeline", "disabled-by-default-devtools.timeline.invalidationTracking"],
          });
          if (phase === "hover") await tick.hover();
          else await tick.click();
          await page.waitForTimeout(400);
          const trace = JSON.parse((await browser.stopTracing()).toString()) as {
            traceEvents: { name: string; ph: string; cat: string; args?: Record<string, any> }[];
          };
          const reasons = new Map<string, number>();
          const recalcs: number[] = [];
          for (const event of trace.traceEvents) {
            if (event.name === "UpdateLayoutTree" && event.ph === "X") recalcs.push(event.args?.elementCount ?? 0);
            if (!event.cat.includes("invalidationTracking")) continue;
            const data = event.args?.data ?? {};
            const key = [
              event.name,
              data.reason,
              data.nodeName?.slice(0, 70),
              data.changedPseudo && `pseudo ${data.changedPseudo}`,
              data.selectors && JSON.stringify(data.selectors).slice(0, 200),
            ]
              .filter(Boolean)
              .join(" | ");
            reasons.set(key, (reasons.get(key) ?? 0) + 1);
          }
          console.log(
            "RAIL_RESTYLE",
            JSON.stringify({ arm, phase, elements: recalcs.reduce((sum, n) => sum + n, 0), recalcs }),
          );
          for (const [key, times] of [...reasons.entries()].sort((a, b) => b[1] - a[1]).slice(0, 20))
            console.log("RAIL_RESTYLE", phase, times, key);
          await page.mouse.move(1000, 50);
          await idle(page);
        }
        await page.close();
        continue;
      }
      const cdp = await page.context().newCDPSession(page);
      await cdp.send("Performance.enable");
      console.log(`RAIL_BENCH_START ${arm}${paged ? "-paged" : ""} turns=${turns} samples=${samples}`);
      const report = await withTrace(cdp, traceOut, `${arm}${paged ? "-paged" : ""}`, async () => {
        const jump = await measureTickJumps(page, cdp, paged ? count : turns, samples, frameMs);
        const railReveal = await measureRailReveal(page, cdp, paged ? count : turns, samples, frameMs);
        const railScroll = await measureRailScroll(page, cdp, frameMs);
        const cases: SchemaCase[] = [
          schemaCase(
            `thread-rail.tick-click.${paged ? "loaded-after-paging" : "loaded"}-${turns}`,
            "target_painted",
            jump,
            jump.samples.map((sample: any) => sample.firstPaintMs),
            jump.samples.reduce((sum: number, sample: any) => sum + sample.frames, 0),
            jump.samples.reduce((sum: number, sample: any) => sum + sample.dropped, 0),
          ),
          schemaCase(
            `thread-rail.tick-reveal.${paged ? "loaded-after-paging" : "loaded"}-${turns}`,
            "target_painted",
            railReveal,
            railReveal.samples!.map((sample: any) => sample.ms),
            railReveal.samples!.reduce((sum: number, sample: any) => sum + sample.frames, 0),
            railReveal.samples!.reduce((sum: number, sample: any) => sum + sample.dropped, 0),
          ),
          schemaCase(
            `thread-rail.scroll.${paged ? "loaded-after-paging" : "loaded"}-${turns}`,
            "frame_time",
            railScroll,
            railScroll.samples as number[],
            railScroll.frames,
            railScroll.droppedFrames,
          ),
        ];
        const schema = {
          schemaVersion: 1,
          source: {
            repo: process.env.RAIL_BENCH_REPO ?? "manaflow-ai/cmux",
            head: process.env.RAIL_BENCH_HEAD ?? Bun.spawnSync(["git", "rev-parse", "HEAD"]).stdout.toString().trim(),
            base: process.env.RAIL_BENCH_BASE ?? null,
            browser: browser.version(),
            viewport: { width: 1280, height: 900 },
            runner: process.env.RAIL_BENCH_RUNNER ?? process.env.RUNNER_NAME ?? null,
          },
          cases,
          idle: {
            sampleMs: null,
            cpuMs: null,
            cpuPercent: null,
            wakeups: null,
            wakeupSource: null,
          },
          notes: [
            "Long-task, React-commit, paint, and idle counters were not collected; frame drops are cadence estimates.",
            ...(paged
              ? [
                  "loaded-after-paging clicks already loaded targets after two loadOlder pages; unloaded-target click is unsupported until index/loadThrough lands.",
                ]
              : []),
          ],
          paging: paged
            ? {
                loadedTicks: count,
                eventRequests: methods.filter((method) => method === "_acpmux/events").length,
                unloadedTarget: "unsupported",
              }
            : null,
          rawSamples: `${arm}${paged ? "-paged" : ""}-raw-samples.json`,
        };
        const raw = { turns, samples, frameMs, arm, paged, jump, railReveal, railScroll };
        if (out) {
          fs.writeFileSync(path.join(out, schema.rawSamples), JSON.stringify(raw, null, 2));
          fs.writeFileSync(
            path.join(out, `${arm}${paged ? "-paged" : ""}-schema-v1.json`),
            JSON.stringify(schema, null, 2),
          );
        }
        return {
          arm,
          turns,
          samples,
          frameMs,
          browser: browser.version(),
          paged,
          jump,
          railReveal,
          railScroll,
          schema,
        };
      });
      if (out) await page.screenshot({ path: path.join(out, `${arm}-jump.png`) });
      console.log("RAIL_BENCH " + JSON.stringify(report));
      // thread-rail.tick-click.loaded-1000 -> thread_rail.tick_click.loaded_1000.<arm>: a tick click or reveal
      // until the target paints (a response). A rail scroll's frame time is the painted-frame interval, which a
      // headless runner's frame clock sets (16.7 ms), not work: a row with no target, so a dropped frame still shows.
      for (const each of report.schema.cases)
        if (each.p95 !== null)
          perfRow({
            name: `${each.id.replaceAll("-", "_")}.${arm.replaceAll("-", "_")}`,
            p50: each.p50 ?? undefined,
            p95: each.p95,
            target: each.metric === "frame_time" ? undefined : TARGET_MS.response,
          });
      if (out) fs.writeFileSync(path.join(out, `${arm}-results.json`), JSON.stringify(report, null, 2));
      await page.close();
    }
    // The cold open of the same chat, paged, with the prompt index answering 150 ms after it asks.
    if (!process.env.RAIL_BENCH_RESTYLE && process.env.RAIL_BENCH_FIRST_FRAME !== "0") {
      const page = await browser.newPage({ viewport: { width: 1280, height: 900 } });
      page.on("pageerror", (error) => console.error(error));
      await installPaintedFrames(page);
      const endpoint = `ws://127.0.0.1:${daemon.port}/?paged=1&indexDelayMs=150`;
      const url = `http://127.0.0.1:${server.port}/#endpoint=${encodeURIComponent(endpoint)}&token=t&scheme=cmux&session=${PAPERCUT_CHAT}`;
      const first = await measureFirstFrame(
        page,
        url,
        turns,
        () => methods.filter((method) => method === "_acpmux/events").length,
      );
      console.log("RAIL_BENCH_FIRST_FRAME " + JSON.stringify(first));
      // Pixels, not ms; lower is better and the target is 0 (the first frame is the final frame).
      perfRow({ name: `thread_rail.first_paint.length_gap_px.paged_${turns}`, p95: first.lengthGapPx, unit: "px" });
      perfRow({ name: `thread_rail.history_load.shift_px.paged_${turns}`, p95: first.shiftPx, unit: "px" });
      if (out) fs.writeFileSync(path.join(out, "first-frame.json"), JSON.stringify(first, null, 2));
      await page.close();
    }
    // A click on a far-back tick whose prompt is not held: a fresh paged pane per sample, the prompt
    // index answering 150 ms after it asks (a real Mac link's round trip, not loopback's).
    if (process.env.RAIL_BENCH_UNLOADED !== "0") {
      const endpoint = `ws://127.0.0.1:${daemon.port}/?paged=1&indexDelayMs=150`;
      const url = `http://127.0.0.1:${server.port}/#endpoint=${encodeURIComponent(endpoint)}&token=t&scheme=cmux&session=${PAPERCUT_CHAT}`;
      const aimMs = Number(process.env.RAIL_BENCH_AIM_MS ?? 0);
      const aim = aimMs > 0 ? `_aim${aimMs}` : "";
      const unloaded = await measureUnloadedTickJumps(
        async () => {
          const page = await browser.newPage({ viewport: { width: 1280, height: 900 } });
          page.on("pageerror", (error) => console.error(error));
          await installPaintedFrames(page);
          await page.goto(url);
          await page.getByText(`Answer ${turns}:`, { exact: false }).waitFor({ timeout: 120_000 });
          await idle(page);
          return page;
        },
        Math.min(samples, 8),
        aimMs,
      );
      console.log("RAIL_BENCH_UNLOADED " + JSON.stringify(unloaded));
      const first = distribution(unloaded.firstPaint);
      const settled = distribution(unloaded.settled);
      perfRow({
        name: `thread_rail.tick_click.unloaded_${turns}${aim}.first_paint`,
        ...first,
        target: TARGET_MS.response,
      });
      perfRow({
        name: `thread_rail.tick_click.unloaded_${turns}${aim}.settled`,
        ...settled,
        target: TARGET_MS.response,
      });
      // Pixels the prompt moved after it first showed; the target is 0.
      perfRow({
        name: `thread_rail.tick_click.unloaded_${turns}${aim}.moved_px`,
        ...distribution(unloaded.movedPx),
        unit: "px",
      });
      if (out) fs.writeFileSync(path.join(out, "unloaded.json"), JSON.stringify(unloaded, null, 2));
    }
  } finally {
    await browser.close();
    await daemon.stop(true);
    await server.stop(true);
    if (temporary) fs.rmSync(prod, { recursive: true, force: true });
  }
}

// Why it exits 1, last and on stderr, so the suite's report carries the reason (web-ui-suite.ts failureTail).
if (import.meta.main)
  await main().catch((error: unknown) => {
    console.error(`thread-rail-jump: FAIL ${error instanceof Error ? (error.stack ?? error.message) : String(error)}`);
    process.exit(1);
  });
