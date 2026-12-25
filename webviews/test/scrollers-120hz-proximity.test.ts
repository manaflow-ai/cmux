// l10n-allow-file: unit test for scrollers.ts 120Hz proximity & wheelTarget fast paths.
import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import {
  NEAR_ATTRIBUTE,
  SCROLLING_ATTRIBUTE,
  SHOWN_SCROLLER_ATTRIBUTE,
  installScrollerProximity,
  installScrollingMarks,
} from "../src/scrollers";

const cleanups: (() => void)[] = [];
afterEach(() => {
  while (cleanups.length) cleanups.pop()?.();
});

describe("scrollers.ts 120Hz proximity & wheelTarget caching", () => {
  test("stationary pointer during 120Hz wheel/scroll fling skips redundant getComputedStyle & getBoundingClientRect calls", () => {
    const dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
    cleanups.push(() => dom.window.close());
    const win = dom.window;
    const doc = win.document;

    const rafQueue: FrameRequestCallback[] = [];
    (win as any).requestAnimationFrame = (cb: FrameRequestCallback) => {
      rafQueue.push(cb);
      return rafQueue.length;
    };
    (win as any).cancelAnimationFrame = () => {};
    (win as any).MessageChannel = undefined;

    const scroller = doc.createElement("div");
    scroller.setAttribute(SHOWN_SCROLLER_ATTRIBUTE, "");
    const rows: HTMLElement[] = [];
    for (let i = 0; i < 60; i++) {
      const row = doc.createElement("div");
      const inner = doc.createElement("span");
      row.appendChild(inner);
      scroller.appendChild(row);
      rows.push(inner);
    }
    doc.body.appendChild(scroller);

    Object.defineProperties(scroller, {
      scrollHeight: { configurable: true, get: () => 5000 },
      clientHeight: { configurable: true, get: () => 800 },
      scrollWidth: { configurable: true, get: () => 900 },
      clientWidth: { configurable: true, get: () => 900 },
      offsetWidth: { configurable: true, get: () => 908 },
      offsetHeight: { configurable: true, get: () => 800 },
    });

    let rectReads = 0;
    scroller.getBoundingClientRect = () => {
      rectReads += 1;
      return { left: 0, top: 0, right: 908, bottom: 800, width: 908, height: 800 } as DOMRect;
    };

    let computedStyleReads = 0;
    const origGetCS = win.getComputedStyle.bind(win);
    (win as any).getComputedStyle = (el: Element) => {
      computedStyleReads += 1;
      if (el === scroller) {
        return {
          overflowY: "scroll",
          overflowX: "hidden",
          borderLeftWidth: "0px",
          borderRightWidth: "0px",
          borderTopWidth: "0px",
          borderBottomWidth: "0px",
        } as unknown as CSSStyleDeclaration;
      }
      return origGetCS(el);
    };

    installScrollingMarks(doc as unknown as Document);
    installScrollerProximity(doc as unknown as Document);

    // Move pointer into the middle of the transcript (x=400, NOT near the 900..908 scrollbar lane).
    const move = new win.Event("pointermove", { bubbles: true }) as any;
    move.clientX = 400;
    move.clientY = 300;
    move.buttons = 0;
    move.composedPath = () => [rows[0], rows[0]!.parentElement, scroller, doc.body, doc.documentElement];
    rows[0]!.dispatchEvent(move);
    while (rafQueue.length) rafQueue.shift()!(performance.now());

    // First wheel + scroll activates SCROLLING_ATTRIBUTE and establishes lastScrolled.
    const firstWheel = new win.Event("wheel", { bubbles: true }) as any;
    firstWheel.deltaX = 0;
    firstWheel.deltaY = -120;
    firstWheel.composedPath = () => [rows[0], rows[0]!.parentElement, scroller, doc.body, doc.documentElement];
    rows[0]!.dispatchEvent(firstWheel);
    scroller.dispatchEvent(new win.Event("scroll"));
    while (rafQueue.length) rafQueue.shift()!(performance.now());
    expect(scroller.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(true);

    // Now measure 50 consecutive 120Hz wheel+scroll ticks where rows scroll past the stationary pointer.
    rectReads = 0;
    computedStyleReads = 0;
    for (let i = 1; i <= 50; i++) {
      const row = rows[i]!;
      const wheel = new win.Event("wheel", { bubbles: true }) as any;
      wheel.deltaX = 0;
      wheel.deltaY = -120;
      wheel.composedPath = () => [row, row.parentElement, scroller, doc.body, doc.documentElement];
      row.dispatchEvent(wheel);
      scroller.dispatchEvent(new win.Event("scroll"));
      while (rafQueue.length) rafQueue.shift()!(performance.now());
    }

    // Both proximity rect reads and wheelTarget getComputedStyle walks must be 0 during steady fling.
    expect(rectReads).toBe(0);
    expect(computedStyleReads).toBe(0);
  });

  test("pointer sweep over a shown scroller caches lane geometry across frames and reuses one MessageChannel", () => {
    const dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
    cleanups.push(() => dom.window.close());
    const win = dom.window;
    const doc = win.document;

    const rafQueue: FrameRequestCallback[] = [];
    (win as any).requestAnimationFrame = (cb: FrameRequestCallback) => {
      rafQueue.push(cb);
      return rafQueue.length;
    };
    (win as any).cancelAnimationFrame = () => {};

    let channelConstructs = 0;
    const posted: (() => void)[] = [];
    (win as any).MessageChannel = class {
      port1 = { onmessage: null as null | (() => void), close() {} };
      port2 = { postMessage: () => posted.push(() => this.port1.onmessage?.()), close() {} };
      constructor() {
        channelConstructs += 1;
      }
    };
    const flushAll = () => {
      while (rafQueue.length) rafQueue.shift()!(0);
      while (posted.length) posted.shift()!();
    };

    let roCallback: ((entries: any[]) => void) | null = null;
    const observed = new Set<Element>();
    (win as any).ResizeObserver = class {
      constructor(cb: (entries: any[]) => void) {
        roCallback = cb;
      }
      observe(el: Element) {
        observed.add(el);
      }
      unobserve(el: Element) {
        observed.delete(el);
      }
      disconnect() {
        observed.clear();
      }
    };

    const scroller = doc.createElement("div");
    scroller.setAttribute(SHOWN_SCROLLER_ATTRIBUTE, "");
    const rail = doc.createElement("div");
    scroller.appendChild(rail);
    doc.body.appendChild(scroller);

    let boxRight = 908;
    let boxWidth = 908;
    let clientWidth = 900;
    let scrollHeightReads = 0;
    let rectReads = 0;
    let computedStyleReads = 0;

    Object.defineProperties(scroller, {
      scrollHeight: {
        configurable: true,
        get: () => {
          scrollHeightReads += 1;
          return 5000;
        },
      },
      clientHeight: { configurable: true, get: () => 800 },
      scrollWidth: { configurable: true, get: () => clientWidth },
      clientWidth: { configurable: true, get: () => clientWidth },
      offsetWidth: { configurable: true, get: () => boxWidth },
      offsetHeight: { configurable: true, get: () => 800 },
    });
    scroller.getBoundingClientRect = () => {
      rectReads += 1;
      return { left: 0, top: 0, right: boxRight, bottom: 800, width: boxWidth, height: 800 } as DOMRect;
    };

    const origGetCS = win.getComputedStyle.bind(win);
    (win as any).getComputedStyle = (el: Element) => {
      computedStyleReads += 1;
      if (el === scroller) {
        return {
          overflowY: "scroll",
          overflowX: "hidden",
          borderLeftWidth: "0px",
          borderRightWidth: "0px",
          borderTopWidth: "0px",
          borderBottomWidth: "0px",
        } as unknown as CSSStyleDeclaration;
      }
      return origGetCS(el);
    };

    installScrollerProximity(doc as unknown as Document);

    const dispatchMove = (x: number, y: number, target: Element = rail) => {
      const move = new win.Event("pointermove", { bubbles: true }) as any;
      move.clientX = x;
      move.clientY = y;
      move.buttons = 0;
      move.composedPath = () => [target, scroller, doc.body, doc.documentElement];
      target.dispatchEvent(move);
      flushAll();
    };

    // First move populates the lane cache without reading scrollHeight (pointer is outside the 8 px lane).
    dispatchMove(860, 100);
    expect(rectReads).toBe(1);
    expect(computedStyleReads).toBe(1);
    expect(scrollHeightReads).toBe(0);
    expect(observed.has(scroller)).toBe(true);
    expect(scroller.hasAttribute(NEAR_ATTRIBUTE)).toBe(false);

    // Initial ResizeObserver observation matching the measured border box must keep the cache warm.
    roCallback!([{ target: scroller, borderBoxSize: [{ inlineSize: 908, blockSize: 800 }] }]);
    expect(observed.has(scroller)).toBe(true);

    // Sweep 60 frames over the rail while the scroller also auto-scrolls itself (streaming load):
    // zero style reads, zero rect reads, zero scrollHeight reads, and still only 1 MessageChannel.
    rectReads = 0;
    computedStyleReads = 0;
    scrollHeightReads = 0;
    for (let i = 0; i < 60; i++) {
      scroller.dispatchEvent(new win.Event("scroll"));
      dispatchMove(860, 100 + i * 4);
    }
    expect(rectReads).toBe(0);
    expect(computedStyleReads).toBe(0);
    expect(scrollHeightReads).toBe(0);
    expect(channelConstructs).toBe(1);
    expect(scroller.hasAttribute(NEAR_ATTRIBUTE)).toBe(false);

    // Entering the 8 px scrollbar lane [900, 908) verifies overflow and marks NEAR_ATTRIBUTE without
    // re-reading getComputedStyle or getBoundingClientRect.
    dispatchMove(904, 200, scroller);
    expect(rectReads).toBe(0);
    expect(computedStyleReads).toBe(0);
    expect(scrollHeightReads).toBe(1);
    expect(scroller.hasAttribute(NEAR_ATTRIBUTE)).toBe(true);

    // ResizeObserver resize invalidates the cache so the widened pane's new lane [1100, 1108) is picked up.
    boxRight = 1108;
    boxWidth = 1108;
    clientWidth = 1100;
    roCallback!([{ target: scroller, borderBoxSize: [{ inlineSize: 1108, blockSize: 800 }] }]);
    expect(observed.has(scroller)).toBe(false);

    dispatchMove(904, 200, scroller);
    expect(rectReads).toBe(1);
    expect(computedStyleReads).toBe(1);
    expect(scroller.hasAttribute(NEAR_ATTRIBUTE)).toBe(false);

    dispatchMove(1104, 200, scroller);
    expect(scroller.hasAttribute(NEAR_ATTRIBUTE)).toBe(true);
  });

  test("ancestor scroll invalidates nested scroller lane cache while self-scroll preserves it", () => {
    const dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
    cleanups.push(() => dom.window.close());
    const win = dom.window;
    const doc = win.document;

    const rafQueue: FrameRequestCallback[] = [];
    (win as any).requestAnimationFrame = (cb: FrameRequestCallback) => {
      rafQueue.push(cb);
      return rafQueue.length;
    };
    (win as any).cancelAnimationFrame = () => {};
    (win as any).MessageChannel = undefined;
    (win as any).ResizeObserver = class {
      observe() {}
      unobserve() {}
      disconnect() {}
    };

    const outer = doc.createElement("div");
    const inner = doc.createElement("div");
    inner.setAttribute(SHOWN_SCROLLER_ATTRIBUTE, "");
    const child = doc.createElement("span");
    inner.appendChild(child);
    outer.appendChild(inner);
    doc.body.appendChild(outer);

    let innerTop = 100;
    let innerRectReads = 0;
    Object.defineProperties(inner, {
      scrollHeight: { configurable: true, get: () => 2000 },
      clientHeight: { configurable: true, get: () => 200 },
      scrollWidth: { configurable: true, get: () => 292 },
      clientWidth: { configurable: true, get: () => 292 },
      offsetWidth: { configurable: true, get: () => 300 },
      offsetHeight: { configurable: true, get: () => 200 },
    });
    inner.getBoundingClientRect = () => {
      innerRectReads += 1;
      return { left: 0, top: innerTop, right: 300, bottom: innerTop + 200, width: 300, height: 200 } as DOMRect;
    };

    const origGetCS = win.getComputedStyle.bind(win);
    (win as any).getComputedStyle = (el: Element) => {
      if (el === inner) {
        return {
          overflowY: "scroll",
          overflowX: "hidden",
          borderLeftWidth: "0px",
          borderRightWidth: "0px",
          borderTopWidth: "0px",
          borderBottomWidth: "0px",
        } as unknown as CSSStyleDeclaration;
      }
      return origGetCS(el);
    };

    installScrollerProximity(doc as unknown as Document);

    const move = (x: number, y: number) => {
      const ev = new win.Event("pointermove", { bubbles: true }) as any;
      ev.clientX = x;
      ev.clientY = y;
      ev.buttons = 0;
      ev.composedPath = () => [child, inner, outer, doc.body, doc.documentElement];
      child.dispatchEvent(ev);
      while (rafQueue.length) rafQueue.shift()!(0);
    };

    move(100, 150);
    expect(innerRectReads).toBe(1);

    // Self-scroll on inner does NOT invalidate inner's cached rect.
    inner.dispatchEvent(new win.Event("scroll"));
    move(100, 160);
    expect(innerRectReads).toBe(1);

    // Ancestor scroll on outer shifts inner up to top=0 and invalidates inner's cached rect.
    innerTop = 0;
    outer.dispatchEvent(new win.Event("scroll"));
    move(296, 50);
    expect(innerRectReads).toBe(2);
    expect(inner.hasAttribute(NEAR_ATTRIBUTE)).toBe(true);
  });
});
