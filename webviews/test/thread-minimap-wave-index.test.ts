// l10n-allow-file: the rail waves' tick lookups at 120Hz.
import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { HoverWave, WAVE_PROPERTY, ZipperWave } from "../src/agent-session/acpmux/threadMinimap/hoverWave";
import { ROW_PITCH, WAVE_SHAPES } from "../src/agent-session/acpmux/threadMinimap/model";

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

describe("rail wave tick lookups", () => {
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
    let walks = 0;
    const origQSA = list.querySelectorAll.bind(list);
    list.querySelectorAll = ((sel: string) => {
      walks += 1;
      return origQSA(sel);
    }) as typeof list.querySelectorAll;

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
    // At most one index build per wave while the list is unchanged.
    expect(walks).toBeGreaterThan(0);
    expect(walks).toBeLessThanOrEqual(2);
    // Verify the wave actually painted `--acpmux-minimap-wave` onto animated ticks.
    const paintedBars = list.querySelectorAll<HTMLElement>(".acpmux-minimap__bar");
    const litCount = [...paintedBars].filter((bar) => bar.style.getPropertyValue(WAVE_PROPERTY) !== "").length;
    expect(litCount).toBeGreaterThan(0);

    zipper.leave();
    hover.leave();
  });

  test("a tick replaced mid-list, the count unchanged, still gets the wave", () => {
    const { rail, list, advanceClock, flushRaf } = setupScrollRailDom(60);
    list.getBoundingClientRect = () =>
      ({ top: 120, left: 8, width: 32, height: 480, bottom: 600, right: 40, x: 8, y: 120, toJSON() {} }) as DOMRect;
    const zipper = new ZipperWave(
      () => rail,
      () => list,
      () => 60,
      ROW_PITCH,
    );
    const rowY = (row: number) => 120 + row * ROW_PITCH + ROW_PITCH / 2;
    // The wave runs near the top first, so the index holds every tick, row 30's old element with them.
    for (let f = 0; f < 30; f += 1) {
      advanceClock(8.33);
      zipper.aim(rowY(5));
      flushRaf();
    }
    // React swaps row 30's element (a new key): same row, same child count, a new node.
    const target = 30;
    const old = list.querySelector<HTMLElement>(`[data-tick="${target}"]`)!;
    const fresh = old.cloneNode(true) as HTMLElement;
    old.replaceWith(fresh);
    for (let f = 0; f < 30; f += 1) {
      advanceClock(8.33);
      zipper.aim(rowY(target));
      flushRaf();
    }
    const bar = fresh.querySelector<HTMLElement>(".acpmux-minimap__bar")!;
    expect(bar.style.getPropertyValue(WAVE_PROPERTY)).not.toBe("");
    zipper.leave();
  });
});
