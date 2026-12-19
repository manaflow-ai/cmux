import { expect, test } from "bun:test";
import { OLDER_VIEWPORTS, OlderAsk, type OlderView } from "./listOlderAsk";

function makeHarness() {
  let now = 1000;
  let recheckCount = 0;
  let onRecheck: (() => void) | undefined;
  const ask = new OlderAsk(
    {
      now: () => now,
      frame: (run) => {
        run();
        return 1;
      },
      timer: (run, ms) => {
        if (ms === 0) run();
        return 1;
      },
      cancelTimer: () => {},
    },
    () => {
      recheckCount += 1;
      onRecheck?.();
    },
  );
  return {
    ask,
    advance: (ms: number) => {
      now += ms;
    },
    setRecheck: (fn: () => void) => {
      onRecheck = fn;
    },
    rechecks: () => recheckCount,
  };
}

test("OlderAsk keeps rising sticky across >150ms pages and clears on downward scroll", async () => {
  const h = makeHarness();
  const calls: { rising: boolean; fill: boolean }[] = [];
  let resolveFirst!: () => void;
  let key = "row-20:200";

  const makeView = (under: number): OlderView => ({
    ask: (rising, fill) => {
      calls.push({ rising, fill });
      if (calls.length === 1) {
        return new Promise<void>((resolve) => {
          resolveFirst = resolve;
        });
      }
      return Promise.resolve();
    },
    under,
    viewHeight: 800,
    fill: false,
    key,
  });

  h.setRecheck(() => {
    h.ask.check(makeView(400), false, false);
  });

  // Upward scroll triggers rising=true ask.
  h.ask.wheeledUp(1500, false);
  h.ask.check(makeView(400), true, true);
  expect(calls).toEqual([{ rising: true, fill: false }]);

  // Page takes 300ms (> 150ms SCROLL_GAP_MS) and shifts key.
  h.advance(300);
  key = "row-10:100";
  resolveFirst();
  await Promise.resolve();
  await Promise.resolve();

  // Continuation ask MUST still be rising=true.
  expect(calls).toEqual([
    { rising: true, fill: false },
    { rising: true, fill: false },
  ]);

  // Genuine downward scroll clears activeRising.
  h.advance(300);
  h.ask.scrolled(50);
  key = "row-5:50";
  h.ask.check(makeView(400), false, false);
  expect(calls[2]).toEqual({ rising: false, fill: false });
});

test("OlderAsk promotes in-flight rest read on upward wheel and warms once per resting key", async () => {
  const h = makeHarness();
  let warms = 0;
  const calls: boolean[] = [];
  let resolveRest!: () => void;
  let key = "row-50:500";

  const view = (under: number): OlderView => ({
    ask: (rising) => {
      calls.push(rising);
      if (calls.length === 1) {
        return new Promise<void>((resolve) => {
          resolveRest = resolve;
        });
      }
      return Promise.resolve();
    },
    warm: () => {
      warms += 1;
    },
    under,
    viewHeight: 800,
    fill: false,
    key,
  });

  // Resting headroom already >= OLDER_VIEWPORTS * viewHeight: warms once for this key.
  h.ask.check(view(OLDER_VIEWPORTS * 800 + 200), false, false);
  h.ask.check(view(OLDER_VIEWPORTS * 800 + 200), false, false);
  expect(warms).toBe(1);
  expect(calls).toEqual([]);

  // Now enter headroom at rest (rising=false).
  h.ask.check(view(400), false, false);
  expect(calls).toEqual([false]);

  // While the rest page is in flight, reader flings upward -> warms to promote readOlderAhead
  // and marks activeRising so the continuation ask stays rising=true even after 300ms.
  h.ask.wheeledUp(1800, false);
  h.ask.check(view(300), true, true);
  expect(warms).toBe(2);

  h.setRecheck(() => {
    h.ask.check(view(300), false, false);
  });
  h.advance(300);
  key = "row-40:400";
  resolveRest();
  await Promise.resolve();
  await Promise.resolve();
  expect(calls).toEqual([false, true]);
});
