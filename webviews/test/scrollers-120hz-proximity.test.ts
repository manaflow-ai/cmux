// l10n-allow-file: unit test for scrollers.ts 120Hz proximity & wheelTarget fast paths.
import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import {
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
});
