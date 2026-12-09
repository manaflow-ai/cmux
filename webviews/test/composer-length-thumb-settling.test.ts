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
const { flashThumbOnLength, PENDING_BOUND_MS } = await importWithDom(
  () => import("../src/agent-session/acpmux/composerScrollLane"),
);
const { unsettle, UNSETTLE_BOUND_MS } = await importWithDom(
  () => import("../src/agent-session/acpmux/composer/fieldGrowth"),
);
const { markGrowthPending } = await importWithDom(
  () => import("../src/agent-session/acpmux/composer/fieldGrowthEvent"),
);

let observers: (() => void)[] = [];
let frames: FrameRequestCallback[] = [];
const original = {
  ResizeObserver: globalThis.ResizeObserver,
  HTMLElement: globalThis.HTMLElement,
  requestAnimationFrame: globalThis.requestAnimationFrame,
  cancelAnimationFrame: globalThis.cancelAnimationFrame,
};
beforeEach(() => {
  observers = [];
  frames = [];
  globalThis.HTMLElement = new JSDOM("").window.HTMLElement as unknown as typeof HTMLElement;
  globalThis.requestAnimationFrame = (callback) => frames.push(callback);
  globalThis.cancelAnimationFrame = (handle) => {
    frames[handle - 1] = () => {};
  };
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
  Object.assign(globalThis, original);
});
const nextFrame = () => {
  const due = frames;
  frames = [];
  due.forEach((callback) => callback(0));
};

function field() {
  const dom = new JSDOM(`<!doctype html><div id="field"><p>draft</p></div>`);
  globalThis.HTMLElement = dom.window.HTMLElement as unknown as typeof HTMLElement;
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

test("an edit whose growth has yet to start is decided once the growth took the field", () => {
  const { element, size, report, stop } = field();
  // The edit's frame: the draft a line taller, the growth not started (fieldGrowth.ts waits for its observer).
  markGrowthPending(element, true);
  size.scroll = 60;
  report();
  expect(element.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(false);
  // The growth starts in the same round: the field settles toward a height its draft fits.
  markGrowthPending(element, false);
  element.setAttribute(SETTLING_SCROLLER_ATTRIBUTE, "");
  nextFrame();
  expect(element.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(false);
  // Past the cap no growth takes it: the next frame marks it.
  element.removeAttribute(SETTLING_SCROLLER_ATTRIBUTE);
  markGrowthPending(element, true);
  size.scroll = 80;
  report();
  markGrowthPending(element, false);
  nextFrame();
  expect(element.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(true);
  stop();
});

test("a growth that waits frames for its edit is not marked before it starts", () => {
  const { element, size, report, stop } = field();
  // fieldGrowth.ts waits two frames for the edit: the box holds its old height meanwhile.
  markGrowthPending(element, true);
  size.scroll = 60;
  report();
  nextFrame();
  expect(element.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(false);
  markGrowthPending(element, false);
  element.setAttribute(SETTLING_SCROLLER_ATTRIBUTE, "");
  nextFrame();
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

// Frames that never come (WebKit can hold a visible page's frames back and not give them again; Leo,
// 2026-12-09: "Give unsettle a timer fallback."): each wait on frames ends on its timer bound instead.
type Later = { run: () => void; ms: number; cleared: boolean };
function stalledClock() {
  const timers: Later[] = [];
  let handles = 0;
  const frameRequests: (() => void)[] = [];
  return {
    timers,
    frameRequests,
    clock: {
      frame: (run: () => void) => {
        frameRequests.push(run);
        return ++handles;
      },
      cancelFrame: () => {},
      later: (run: () => void, ms: number) => {
        const timer = { run, ms, cleared: false };
        timers.push(timer);
        return timer;
      },
      clear: (handle: unknown) => {
        (handle as Later).cleared = true;
      },
    },
  };
}

test("with no frames, an edit whose growth never starts is decided on the timer: past the cap it is marked", () => {
  const { element, size, report, stop } = field();
  stop();
  const stalled = stalledClock();
  const halt = flashThumbOnLength(element, stalled.clock);
  report();
  markGrowthPending(element, true);
  size.scroll = 60;
  report();
  // No frame runs: without a bound the field was never decided, its thumb dead until the next growth.
  expect(element.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(false);
  expect(stalled.timers).toHaveLength(1);
  expect(stalled.timers[0]!.ms).toBe(PENDING_BOUND_MS);
  stalled.timers[0]!.run();
  expect(element.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(true);
  halt();
});

test("frames that come decide the edit and clear the timer", () => {
  const { element, size, report, stop } = field();
  stop();
  const stalled = stalledClock();
  const halt = flashThumbOnLength(element, stalled.clock);
  report();
  markGrowthPending(element, true);
  size.scroll = 60;
  report();
  markGrowthPending(element, false);
  stalled.frameRequests.shift()!();
  expect(element.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(true);
  expect(stalled.timers[0]!.cleared).toBe(true);
  halt();
});

test("with no frames, a landed field stops settling on the timer, unless it moves again", () => {
  const { element, stop } = field();
  stop();
  const stalled = stalledClock();
  element.setAttribute(SETTLING_SCROLLER_ATTRIBUTE, "");
  unsettle(element, stalled.clock, () => true);
  // No frame runs: without a bound the field stayed settling, every scroll read as the motion's.
  expect(element.hasAttribute(SETTLING_SCROLLER_ATTRIBUTE)).toBe(true);
  expect(stalled.timers).toHaveLength(1);
  expect(stalled.timers[0]!.ms).toBe(UNSETTLE_BOUND_MS);
  stalled.timers[0]!.run();
  expect(element.hasAttribute(SETTLING_SCROLLER_ATTRIBUTE)).toBe(false);
  // A field that started moving again keeps settling.
  const again = stalledClock();
  element.setAttribute(SETTLING_SCROLLER_ATTRIBUTE, "");
  unsettle(element, again.clock, () => false);
  again.timers[0]!.run();
  expect(element.hasAttribute(SETTLING_SCROLLER_ATTRIBUTE)).toBe(true);
});

test("two frames that come end settling and clear the timer", () => {
  const { element, stop } = field();
  stop();
  const stalled = stalledClock();
  element.setAttribute(SETTLING_SCROLLER_ATTRIBUTE, "");
  unsettle(element, stalled.clock, () => true);
  stalled.frameRequests.shift()!();
  expect(element.hasAttribute(SETTLING_SCROLLER_ATTRIBUTE)).toBe(true);
  stalled.frameRequests.shift()!();
  expect(element.hasAttribute(SETTLING_SCROLLER_ATTRIBUTE)).toBe(false);
  expect(stalled.timers[0]!.cleared).toBe(true);
});
