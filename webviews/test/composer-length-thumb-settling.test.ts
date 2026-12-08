// Leo, 2026-12-08: "also shift entering in the composer the composer growing animation loses frames under
// load and the scroll thumb flickers intermittently". A Shift-Return pressed while the field still grows
// lengthens the draft a line over the motion's height, though it fits the height the field lands on. The
// draft's length thumb (composerScrollLane.ts flashThumbOnLength) is for a draft past the cap: a settling
// field (composer/fieldGrowth.ts) is not marked, and a growth that starts settling drops a mark the
// edit's frame left (scrollers.ts unmarkScrolling).
import { afterEach, beforeEach, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import type { ScrollTimers } from "../src/scrollers";
import { importWithDom } from "./support/importWithDom";

const { SCROLLING_ATTRIBUTE, SETTLING_SCROLLER_ATTRIBUTE, markScrolling, unmarkScrolling } = await importWithDom(
  () => import("../src/scrollers"),
);
const { flashThumbOnLength } = await importWithDom(() => import("../src/agent-session/acpmux/composerScrollLane"));

let observers: (() => void)[] = [];
const original = globalThis.ResizeObserver;
beforeEach(() => {
  observers = [];
  globalThis.ResizeObserver = class {
    constructor(callback: () => void) {
      observers.push(() => callback());
    }
    observe() {}
    unobserve() {}
    disconnect() {}
  } as unknown as typeof ResizeObserver;
});
afterEach(() => {
  globalThis.ResizeObserver = original;
});

function field() {
  const dom = new JSDOM(`<!doctype html><div id="field"><p>draft</p></div>`);
  const element = dom.window.document.getElementById("field")! as unknown as HTMLElement;
  const size = { scroll: 40, client: 40 };
  Object.defineProperty(element, "scrollHeight", { get: () => size.scroll });
  Object.defineProperty(element, "clientHeight", { get: () => size.client });
  const stop = flashThumbOnLength(element);
  const report = () => observers.forEach((observe) => observe());
  report();
  return { element, size, report, stop };
}

test("a line typed past the cap marks the field: its thumb shows briefly", () => {
  const { element, size, report, stop } = field();
  size.scroll = 60;
  report();
  expect(element.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(true);
  stop();
});

test("Shift-Return while the field grows to a height it fits does not mark it", () => {
  const { element, size, report, stop } = field();
  element.setAttribute(SETTLING_SCROLLER_ATTRIBUTE, "");
  // The motion holds the box at 40 px while the draft is a line taller.
  size.scroll = 60;
  report();
  expect(element.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(false);
  stop();
});

test("a growth that starts settling drops the mark its edit's frame left", () => {
  const cleared: unknown[] = [];
  const timers: ScrollTimers = { set: () => 7, clear: (handle) => cleared.push(handle) };
  const { element, stop } = field();
  markScrolling(element, timers);
  expect(element.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(true);
  unmarkScrolling(element, timers);
  expect(element.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(false);
  expect(cleared).toEqual([7]);
  stop();
});
