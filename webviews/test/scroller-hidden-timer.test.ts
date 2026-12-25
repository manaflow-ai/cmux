import { expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import type { ScrollTimers } from "../src/scrollers";
import { importWithDom } from "./support/importWithDom";

const { HIDDEN_SCROLLER_ATTRIBUTE, markScrolling, SCROLLING_ATTRIBUTE, SCROLLING_HIDE_MS, unmarkScrolling } =
  await importWithDom(() => import("../src/scrollers"));

function fixture() {
  const dom = new JSDOM("<!doctype html><div></div>");
  const element = dom.window.document.querySelector("div") as unknown as Element;
  const callbacks = new Map<number, () => void>();
  const delays: number[] = [];
  let next = 0;
  const timers: ScrollTimers = {
    set(callback, ms) {
      delays.push(ms);
      callbacks.set(++next, callback);
      return next;
    },
    clear(handle) {
      callbacks.delete(handle as number);
    },
  };
  return { dom, element, callbacks, delays, timers };
}

test("scrolling a hidden scrollbar schedules no idle callback", () => {
  const { dom, element, callbacks, delays, timers } = fixture();
  try {
    element.setAttribute(HIDDEN_SCROLLER_ATTRIBUTE, "");
    markScrolling(element, timers);
    markScrolling(element, timers);
    expect(delays).toEqual([]);
    expect(callbacks.size).toBe(0);
    expect(element.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(false);
  } finally {
    dom.window.close();
  }
});

test("ordinary scrollbars still reveal and hide after the last scroll", () => {
  const { dom, element, callbacks, delays, timers } = fixture();
  try {
    markScrolling(element, timers);
    markScrolling(element, timers);
    expect(element.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(true);
    expect(delays).toEqual([SCROLLING_HIDE_MS, SCROLLING_HIDE_MS]);
    expect(callbacks.size).toBe(1);
    [...callbacks.values()][0]!();
    expect(element.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(false);
  } finally {
    dom.window.close();
  }
});

test("opting out clears an existing scrollbar timer and mark", () => {
  const { dom, element, callbacks, delays, timers } = fixture();
  try {
    markScrolling(element, timers);
    element.setAttribute(HIDDEN_SCROLLER_ATTRIBUTE, "");
    markScrolling(element, timers);
    expect(callbacks.size).toBe(0);
    expect(delays).toEqual([SCROLLING_HIDE_MS]);
    expect(element.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(false);
    element.removeAttribute(HIDDEN_SCROLLER_ATTRIBUTE);
    markScrolling(element, timers);
    expect(callbacks.size).toBe(1);
    expect(element.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(true);
  } finally {
    dom.window.close();
  }
});

test("default production timers use a trailing deadline with zero churn during scroll bursts", () => {
  const dom = new JSDOM("<!doctype html><div></div>");
  const element = dom.window.document.querySelector("div") as unknown as Element;
  const origSetTimeout = globalThis.setTimeout;
  const origClearTimeout = globalThis.clearTimeout;
  const origDateNow = Date.now;
  let now = 10_000;
  let nextId = 0;
  let setCalls = 0;
  let clearCalls = 0;
  const scheduled = new Map<number, { fn: () => void; at: number }>();
  Date.now = () => now;
  globalThis.setTimeout = ((fn: () => void, ms = 0) => {
    setCalls += 1;
    const id = ++nextId;
    scheduled.set(id, { fn, at: now + ms });
    return id as unknown as ReturnType<typeof setTimeout>;
  }) as typeof setTimeout;
  globalThis.clearTimeout = ((id: unknown) => {
    clearCalls += 1;
    scheduled.delete(id as number);
  }) as typeof clearTimeout;
  const advance = (ms: number) => {
    now += ms;
    for (const [id, entry] of [...scheduled].sort((a, b) => a[1].at - b[1].at)) {
      if (entry.at <= now && scheduled.delete(id)) entry.fn();
    }
  };
  try {
    // 30 consecutive 120Hz ticks (240ms total): should arm only 1 timer with 0 clears.
    for (let i = 0; i < 30; i += 1) {
      markScrolling(element);
      now += 8;
    }
    const lastScrollAt = now - 8;
    expect(element.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(true);
    expect(setCalls).toBe(1);
    expect(clearCalls).toBe(0);

    // Initial timer wakes at t=10_000 + SCROLLING_HIDE_MS: still within burst tail, reschedules once.
    advance(10_000 + SCROLLING_HIDE_MS - now);
    expect(element.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(true);
    expect(setCalls).toBe(2);
    expect(clearCalls).toBe(0);

    // Remainder elapses: attribute clears after exactly SCROLLING_HIDE_MS of quiet.
    advance(lastScrollAt + SCROLLING_HIDE_MS - now - 1);
    expect(element.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(true);
    advance(1);
    expect(element.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(false);
    expect(scheduled.size).toBe(0);

    // unmarkScrolling cancels an armed trailing timer cleanly.
    markScrolling(element);
    expect(element.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(true);
    unmarkScrolling(element);
    expect(element.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(false);
    expect(scheduled.size).toBe(0);
  } finally {
    Date.now = origDateNow;
    globalThis.setTimeout = origSetTimeout;
    globalThis.clearTimeout = origClearTimeout;
    dom.window.close();
  }
});
