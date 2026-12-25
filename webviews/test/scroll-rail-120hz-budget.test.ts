// l10n-allow-file: the rail's list origin under a 120Hz transcript fling.
import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { dropListOrigin, listOrigin } from "../src/agent-session/acpmux/threadMinimap/listOrigin";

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

describe("scroll rail list origin", () => {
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
});
