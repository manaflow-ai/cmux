import { afterEach, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { isPageHidden, onPageVisibilityChange, startVisibleInterval } from "./visibleInterval";

let dom: JSDOM | undefined;
const scope = globalThis as Record<string, unknown>;
const savedTimers = new Map<string, unknown>();

type FakeTimerEntry = { fn: () => void; ms: number; nextAt: number };

function installEnv() {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { pretendToBeVisual: true });
  const doc = dom.window.document;
  let now = 0;
  let nextId = 1;
  const active = new Map<number, FakeTimerEntry>();
  let totalScheduled = 0;

  for (const key of ["setInterval", "clearInterval"]) savedTimers.set(key, scope[key]);
  scope.setInterval = (fn: () => void, ms: number) => {
    const id = nextId++;
    totalScheduled += 1;
    active.set(id, { fn, ms, nextAt: now + ms });
    return id;
  };
  scope.clearInterval = (id: number) => {
    active.delete(id);
  };

  const advance = (ms: number) => {
    const target = now + ms;
    while (true) {
      let earliestId: number | undefined;
      let earliestAt = Infinity;
      for (const [id, entry] of active) {
        if (entry.nextAt <= target && entry.nextAt < earliestAt) {
          earliestAt = entry.nextAt;
          earliestId = id;
        }
      }
      if (earliestId === undefined) break;
      const entry = active.get(earliestId)!;
      now = entry.nextAt;
      entry.nextAt = now + entry.ms;
      entry.fn();
    }
    now = target;
  };

  let hiddenFlag = false;
  Object.defineProperty(doc, "hidden", {
    get: () => hiddenFlag,
    configurable: true,
  });

  const setDocHidden = (hidden: boolean) => {
    hiddenFlag = hidden;
    doc.dispatchEvent(new dom!.window.Event("visibilitychange"));
  };

  return {
    doc,
    advance,
    activeCount: () => active.size,
    totalScheduled: () => totalScheduled,
    setDocHidden,
  };
}

afterEach(() => {
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of savedTimers) scope[key] = value;
  savedTimers.clear();
});

test("pauses interval while hidden via data-cmux-page-hidden (0 ticks) and catches up immediately on resume", async () => {
  const env = installEnv();
  let ticks = 0;

  const stop = startVisibleInterval(() => void (ticks += 1), 100, { immediate: true, doc: env.doc });
  expect(ticks).toBe(1);
  expect(env.activeCount()).toBe(1);

  env.advance(250);
  expect(ticks).toBe(3);

  // Park tab via data-cmux-page-hidden: timer clears and burns 0 ticks over 60 seconds.
  env.doc.documentElement.setAttribute("data-cmux-page-hidden", "");
  await Promise.resolve();
  expect(isPageHidden(env.doc)).toBe(true);
  expect(env.activeCount()).toBe(0);
  env.advance(60_000);
  expect(ticks).toBe(3);

  // Resume: immediate catch-up tick + interval re-arms.
  env.doc.documentElement.removeAttribute("data-cmux-page-hidden");
  await Promise.resolve();
  expect(isPageHidden(env.doc)).toBe(false);
  expect(ticks).toBe(4);
  expect(env.activeCount()).toBe(1);

  env.advance(200);
  expect(ticks).toBe(6);

  stop();
  expect(env.activeCount()).toBe(0);
  env.advance(10_000);
  expect(ticks).toBe(6);
});

test("starts paused when page is already hidden via document.hidden and deduplicates dual hidden signals", async () => {
  const env = installEnv();
  env.setDocHidden(true);
  let ticks = 0;

  const stop = startVisibleInterval(() => void (ticks += 1), 400, { immediate: true, doc: env.doc });
  expect(ticks).toBe(0);
  expect(env.activeCount()).toBe(0);
  env.advance(10_000);
  expect(ticks).toBe(0);

  // Setting data-cmux-page-hidden while document.hidden is already true stays paused.
  env.doc.documentElement.setAttribute("data-cmux-page-hidden", "");
  await Promise.resolve();
  expect(ticks).toBe(0);

  // Clearing only document.hidden while attribute remains set stays paused.
  env.setDocHidden(false);
  await Promise.resolve();
  expect(ticks).toBe(0);
  expect(env.activeCount()).toBe(0);

  // Clearing the attribute makes the page visible: exactly 1 catch-up tick.
  env.doc.documentElement.removeAttribute("data-cmux-page-hidden");
  await Promise.resolve();
  expect(ticks).toBe(1);
  expect(env.activeCount()).toBe(1);

  stop();
  expect(env.activeCount()).toBe(0);
});

test("stops permanently when tick returns false (including on resume after expiry)", async () => {
  const env = installEnv();
  let ticks = 0;
  let expired = false;

  const stop = startVisibleInterval(
    () => {
      ticks += 1;
      if (expired) return false;
    },
    1000,
    { doc: env.doc },
  );

  env.advance(1000);
  expect(ticks).toBe(1);

  // Hide, let expiry pass while hidden, then resume: catch-up tick returns false and stops permanently.
  env.setDocHidden(true);
  expired = true;
  env.advance(30_000);
  expect(ticks).toBe(1);
  expect(env.activeCount()).toBe(0);

  env.setDocHidden(false);
  expect(ticks).toBe(2);
  expect(env.activeCount()).toBe(0);
  env.advance(10_000);
  expect(ticks).toBe(2);

  stop();
});

test("shares one visibilitychange listener across many subscribers and tears down cleanly", () => {
  const env = installEnv();
  let added = 0;
  let removed = 0;
  const origAdd = env.doc.addEventListener.bind(env.doc);
  const origRemove = env.doc.removeEventListener.bind(env.doc);
  env.doc.addEventListener = ((type: string, listener: EventListenerOrEventListenerObject, opts?: unknown) => {
    if (type === "visibilitychange") added += 1;
    return origAdd(type, listener, opts as AddEventListenerOptions);
  }) as typeof env.doc.addEventListener;
  env.doc.removeEventListener = ((type: string, listener: EventListenerOrEventListenerObject, opts?: unknown) => {
    if (type === "visibilitychange") removed += 1;
    return origRemove(type, listener, opts as EventListenerOptions);
  }) as typeof env.doc.removeEventListener;

  const stops = Array.from({ length: 10 }, () => onPageVisibilityChange(() => {}, env.doc));
  expect(added).toBe(1);
  for (const stop of stops) stop();
  expect(removed).toBe(1);
});
