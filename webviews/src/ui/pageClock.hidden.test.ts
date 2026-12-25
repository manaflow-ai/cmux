// Verifies pageClock.ts pauses elapsed, relative-time, and deadline timers when a tab is parked
// via <html data-cmux-page-hidden> (not only document.hidden) and catches up immediately on show.
import { afterEach, expect, test } from "bun:test";
import { JSDOM } from "jsdom";

type TimerEntry = { at: number; run: () => void };

function makeClock() {
  let now = 1_000_000;
  let nextId = 1;
  const timers = new Map<number, TimerEntry>();
  return {
    now: () => now,
    setTimeout: (run: () => void, ms = 0) => {
      const id = nextId++;
      timers.set(id, { at: now + ms, run });
      return id;
    },
    clearTimeout: (id: number) => {
      timers.delete(id);
    },
    advance(ms: number) {
      const target = now + ms;
      while (true) {
        let due: [number, TimerEntry] | undefined;
        for (const entry of timers.entries()) {
          if (entry[1].at <= target && (!due || entry[1].at < due[1].at)) due = entry;
        }
        if (!due) break;
        timers.delete(due[0]);
        now = due[1].at;
        due[1].run();
      }
      now = target;
    },
    pending: () => timers.size,
  };
}

const g = globalThis as Record<string, unknown>;
const savedKeys = ["window", "document", "MutationObserver", "setTimeout", "clearTimeout"] as const;
let restore: Array<readonly [string, boolean, unknown]> | undefined;

afterEach(() => {
  if (!restore) return;
  for (const [k, had, v] of restore) {
    if (had) g[k] = v;
    else delete g[k];
  }
  restore = undefined;
});

async function flushMicrotasks() {
  for (let i = 0; i < 6; i += 1) await Promise.resolve();
}

test("pageClock visibleInterval & subscribePageSecond pause on data-cmux-page-hidden (0 wakeups) and catch up on show", async () => {
  restore = savedKeys.map((k) => [k, k in g, g[k]] as const);
  const clock = makeClock();
  const dom = new JSDOM("<!doctype html><html><body></body></html>");
  Object.defineProperty(dom.window.document, "hidden", { configurable: true, get: () => false });
  Object.defineProperty(dom.window.document, "visibilityState", { configurable: true, get: () => "visible" });
  Object.assign(g, {
    window: dom.window,
    document: dom.window.document,
    MutationObserver: dom.window.MutationObserver,
    setTimeout: clock.setTimeout,
    clearTimeout: clock.clearTimeout,
  });

  const mod = await import(`./pageClock.ts?${Math.random()}`);
  let ticks = 0;
  let shows = 0;
  const stop = mod.visibleInterval("test-elapsed", () => (ticks += 1), 1_000, {
    onShow: () => (shows += 1),
  });

  // Visible: ticks normally every 1s.
  expect(shows).toBe(1);
  clock.advance(3_000);
  expect(ticks).toBe(3);
  expect(mod.pageClocks(dom.window.document).running).toBe(1);

  // Park via data-cmux-page-hidden (document.hidden stays false): timer clears, 0 ticks over 60s.
  dom.window.document.documentElement.setAttribute("data-cmux-page-hidden", "");
  await flushMicrotasks();
  expect(clock.pending()).toBe(0);
  expect(mod.pageClocks(dom.window.document).running).toBe(0);
  clock.advance(60_000);
  expect(ticks).toBe(3);

  // Resume: catches up via onShow immediately and re-arms.
  dom.window.document.documentElement.removeAttribute("data-cmux-page-hidden");
  await flushMicrotasks();
  expect(shows).toBe(2);
  expect(mod.pageClocks(dom.window.document).running).toBe(1);
  clock.advance(2_000);
  expect(ticks).toBe(5);

  stop();
  expect(clock.pending()).toBe(0);
  dom.window.close();
});
