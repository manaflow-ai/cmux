// l10n-allow-file: 120Hz scroll-rail frame-budget simulator and regression suite.
import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { HoverWave, WAVE_PROPERTY, ZipperWave } from "../src/agent-session/acpmux/threadMinimap/hoverWave";
import { dropListOrigin, listOrigin } from "../src/agent-session/acpmux/threadMinimap/listOrigin";
import {
  filterTurns,
  minimapTurns,
  railShowsOffered,
  ROW_PITCH,
  WAVE_SHAPES,
  type MinimapTurns,
} from "../src/agent-session/acpmux/threadMinimap/model";

const cleanups: (() => void)[] = [];
afterEach(() => {
  while (cleanups.length) cleanups.pop()?.();
});

function setupScrollRailDom(tickCount = 60) {
  const dom = new JSDOM(
    "<!doctype html><div class=acpmux-scroll><div class=acpmux-minimap><nav class=acpmux-minimap__rail><ol class=acpmux-minimap__list></ol></nav></div></div>",
    { url: "http://localhost/", pretendToBeVisual: true },
  );
  const win = dom.window;
  const scope = globalThis as Record<string, unknown>;
  const keys = [
    "window",
    "document",
    "HTMLElement",
    "Element",
    "Node",
    "Event",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "__cmuxRailWaveClock",
  ];
  const saved = keys.map((key) => [key, key in scope, scope[key]] as const);

  const rafQueue: FrameRequestCallback[] = [];
  let rafId = 0;
  let fakeNow = 1000;
  const raf = (cb: FrameRequestCallback) => {
    rafQueue.push(cb);
    return ++rafId;
  };
  const caf = () => {};

  Object.assign(scope, {
    window: win,
    document: win.document,
    HTMLElement: win.HTMLElement,
    Element: win.Element,
    Node: win.Node,
    Event: win.Event,
    requestAnimationFrame: raf,
    cancelAnimationFrame: caf,
    __cmuxRailWaveClock: () => fakeNow,
  });

  cleanups.push(() => {
    for (const [key, had, value] of saved) {
      if (had) scope[key] = value;
      else delete scope[key];
    }
    win.close();
  });

  const scroller = win.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  const rail = win.document.querySelector<HTMLElement>(".acpmux-minimap__rail")!;
  const list = win.document.querySelector<HTMLElement>(".acpmux-minimap__list")!;
  for (let i = 0; i < tickCount; i += 1) {
    const li = win.document.createElement("li");
    li.className = "acpmux-minimap__entry";
    const btn = win.document.createElement("button");
    btn.className = "acpmux-minimap__tick";
    btn.dataset.tick = String(i);
    const bar = win.document.createElement("span");
    bar.className = "acpmux-minimap__bar";
    const dot = win.document.createElement("span");
    dot.className = "acpmux-minimap__dot";
    btn.append(bar, dot);
    li.append(btn);
    list.append(li);
  }

  return {
    win,
    scroller,
    rail,
    list,
    advanceClock(ms: number) {
      fakeNow += ms;
      return fakeNow;
    },
    flushRaf() {
      const due = rafQueue.splice(0, rafQueue.length);
      for (const cb of due) cb(fakeNow);
    },
  };
}

describe("scroll rail 120Hz frame budget", () => {
  test("listOrigin ignores sticky transcript scroll, invalidates on own list scroll, and leaks zero global listeners", () => {
    const { win, scroller, rail, list } = setupScrollRailDom(10);
    let rectReads = 0;
    let currentTop = 120;
    list.getBoundingClientRect = () => {
      rectReads += 1;
      return {
        top: currentTop,
        left: 8,
        width: 32,
        height: 480,
        bottom: currentTop + 480,
        right: 40,
        x: 8,
        y: currentTop,
        toJSON() {},
      } as DOMRect;
    };

    expect(listOrigin(list)).toBe(120);
    expect(rectReads).toBe(1);

    // 120Hz transcript fling on `.acpmux-scroll` must NOT invalidate the sticky rail origin.
    for (let f = 0; f < 120; f += 1) {
      scroller.scrollTop = f * 48;
      scroller.dispatchEvent(new win.Event("scroll"));
      expect(listOrigin(list)).toBe(120);
    }
    expect(rectReads).toBe(1);

    // Scrolling the rail's own list MUST invalidate and re-measure once.
    list.scrollTop = 40;
    list.dispatchEvent(new win.Event("scroll"));
    expect(listOrigin(list)).toBe(80);
    expect(rectReads).toBe(2);

    // Mounting/unmounting 20 rails across chat switches must not stack global scroll listeners.
    let addedScrollListeners = 0;
    const origAdd = win.document.addEventListener.bind(win.document);
    win.document.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "scroll") addedScrollListeners += 1;
      return origAdd(type, fn, opts as boolean | AddEventListenerOptions);
    }) as typeof win.document.addEventListener;

    for (let i = 0; i < 20; i += 1) {
      const temp = win.document.createElement("ol");
      temp.getBoundingClientRect = () =>
        ({ top: 100, left: 0, width: 32, height: 300, bottom: 400, right: 32, x: 0, y: 100, toJSON() {} }) as DOMRect;
      rail.append(temp);
      expect(listOrigin(temp)).toBe(100);
      temp.remove();
      dropListOrigin(temp);
    }
    expect(addedScrollListeners).toBe(0);
    dropListOrigin(list);
  });

  test("HoverWave and ZipperWave animate at 120Hz with zero per-frame querySelector walks", () => {
    const { rail, list, advanceClock, flushRaf } = setupScrollRailDom(60);
    list.getBoundingClientRect = () =>
      ({ top: 120, left: 8, width: 32, height: 480, bottom: 600, right: 40, x: 8, y: 120, toJSON() {} }) as DOMRect;

    let qsCalls = 0;
    const origQS = list.querySelector.bind(list);
    list.querySelector = ((sel: string) => {
      qsCalls += 1;
      return origQS(sel);
    }) as typeof list.querySelector;

    const zipper = new ZipperWave(
      () => rail,
      () => list,
      () => 60,
      ROW_PITCH,
    );
    const hover = new HoverWave(
      Object.values(WAVE_SHAPES)[0]!,
      () => rail,
      () => list,
      () => 60,
      ROW_PITCH,
    );

    for (let f = 0; f < 120; f += 1) {
      advanceClock(8.33);
      const y = 120 + (f % 40) * ROW_PITCH;
      zipper.aim(y);
      hover.aim(y);
      flushRaf();
    }

    expect(qsCalls).toBe(0);
    // Verify the wave actually painted `--acpmux-minimap-wave` onto animated ticks.
    const paintedBars = list.querySelectorAll<HTMLElement>(".acpmux-minimap__bar");
    const litCount = [...paintedBars].filter((bar) => bar.style.getPropertyValue(WAVE_PROPERTY) !== "").length;
    expect(litCount).toBeGreaterThan(0);

    zipper.leave();
    hover.leave();
  });

  test("120Hz fling + streaming tokens across 2,000 turns in split panes stay well under 8.33ms budget", () => {
    const { win, scroller, rail, list, advanceClock, flushRaf } = setupScrollRailDom(60);
    let rectReads = 0;
    list.getBoundingClientRect = () => {
      rectReads += 1;
      return {
        top: 120,
        left: 8,
        width: 32,
        height: 480,
        bottom: 600,
        right: 40,
        x: 8,
        y: 120,
        toJSON() {},
      } as DOMRect;
    };
    let qsCalls = 0;
    const origQS = list.querySelector.bind(list);
    list.querySelector = ((sel: string) => {
      qsCalls += 1;
      return origQS(sel);
    }) as typeof list.querySelector;

    const zipper = new ZipperWave(
      () => rail,
      () => list,
      () => 60,
      ROW_PITCH,
    );

    const TURNS = 2000;
    const baseRows: AcpmuxRow[] = [];
    for (let i = 0; i < TURNS; i += 1) {
      baseRows.push({
        id: `user-${i}`,
        kind: "user",
        text: `Prompt ${i}`,
        version: 1,
        at: 1_700_000_000_000 + i * 1000,
        ...(i === 50 ? { incoming: { kind: "message", message: { name: "worker-1" } } } : {}),
      } as unknown as AcpmuxRow);
      baseRows.push({
        id: `asst-${i}`,
        kind: "assistant",
        text: `Reply ${i}`,
        version: 1,
        at: 1_700_000_000_500 + i * 1000,
      } as unknown as AcpmuxRow);
    }

    let cur1 = baseRows.slice();
    let cur2 = baseRows.slice(0, 1000);
    let prev1: MinimapTurns = minimapTurns(cur1, "pane-1");
    let prev2: MinimapTurns = minimapTurns(cur2, "pane-2");

    // Warm up origin and caches.
    listOrigin(list);
    rectReads = 0;
    qsCalls = 0;

    const firstFiltered1 = filterTurns(prev1.turns, prev1.ticks, 0, "mine");
    const firstOffered1 = railShowsOffered(prev1.turns, prev1.ticks);
    const firstOffered2 = railShowsOffered(prev2.turns, prev2.ticks);

    const frameTimesMs: number[] = [];
    for (let f = 0; f < 120; f += 1) {
      advanceClock(8.33);
      const t0 = performance.now();

      scroller.scrollTop = f * 48;
      scroller.dispatchEvent(new win.Event("scroll"));
      const y = 120 + (f % 40) * ROW_PITCH;
      listOrigin(list);
      zipper.aim(y);
      flushRaf();

      const next1 = cur1.slice();
      const last1 = next1.length - 1;
      next1[last1] = { ...next1[last1]!, text: `Reply ${TURNS - 1} tok ${f}`, version: f + 2 };
      prev1 = minimapTurns(next1, "pane-1", prev1, { base: cur1, rows: next1, from: last1 });
      cur1 = next1;
      const filtered1 = filterTurns(prev1.turns, prev1.ticks, 0, "mine");
      const offered1 = railShowsOffered(prev1.turns, prev1.ticks);
      expect(filtered1.ticks).toBe(firstFiltered1.ticks);
      expect(filtered1.turns.length).toBe(TURNS - 1);
      expect(offered1).toBe(firstOffered1);

      const next2 = cur2.slice();
      const last2 = next2.length - 1;
      next2[last2] = { ...next2[last2]!, text: `Reply p2 tok ${f}`, version: f + 2 };
      prev2 = minimapTurns(next2, "pane-2", prev2, { base: cur2, rows: next2, from: last2 });
      cur2 = next2;
      const offered2 = railShowsOffered(prev2.turns, prev2.ticks);
      expect(offered2).toBe(firstOffered2);

      frameTimesMs.push(performance.now() - t0);
    }

    frameTimesMs.sort((a, b) => a - b);
    const p50 = frameTimesMs[Math.floor(frameTimesMs.length * 0.5)]!;
    expect(rectReads).toBe(0);
    expect(qsCalls).toBe(0);
    expect(p50).toBeLessThan(8.33);
    zipper.leave();
    dropListOrigin(list);
  });

  test("railShowsOffered drops capabilities when turn list shrinks", () => {
    const rowsWithError: AcpmuxRow[] = [
      { id: "u-0", kind: "user", text: "first", version: 1, at: 1 } as unknown as AcpmuxRow,
      { id: "a-0", kind: "assistant", text: "ok", version: 1, at: 2 } as unknown as AcpmuxRow,
      { id: "u-1", kind: "user", text: "second", version: 1, at: 3 } as unknown as AcpmuxRow,
      {
        id: "s-1",
        kind: "turnSummary",
        failed: true,
        failure: "boom",
        version: 1,
        at: 4,
      } as unknown as AcpmuxRow,
    ];
    const full = minimapTurns(rowsWithError, "shrink-pane");
    expect(railShowsOffered(full.turns, full.ticks).has("errors")).toBe(true);

    const trimmed = minimapTurns(rowsWithError.slice(0, 2), "shrink-pane", full);
    expect(railShowsOffered(trimmed.turns, trimmed.ticks).has("errors")).toBe(false);
  });
});
