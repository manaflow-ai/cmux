// RFD 0199 §5: a rail card open on a pending tick keeps asking for the prompt index with capped backoff, and
// stops once the index names the tick or the card closes. Fake timers: no wall time, so a loaded runner cannot
// flake it.
import { expect, test } from "bun:test";
import {
  INDEX_RETRY,
  indexRetryDelay,
  retryIndexWhileOpen,
} from "../src/agent-session/acpmux/threadMinimap/indexRetry";

function fakeTimers() {
  let now = 0;
  const queue: { at: number; run: () => void; id: number }[] = [];
  let ids = 0;
  return {
    timers: {
      setTimeout: (run: () => void, ms: number) => {
        const id = ++ids;
        queue.push({ at: now + ms, run, id });
        return id;
      },
      clearTimeout: (id: unknown) => {
        const at = queue.findIndex((t) => t.id === id);
        if (at >= 0) queue.splice(at, 1);
      },
    },
    pending: () => queue.length,
    now: () => now,
    /// Runs the next timer, then lets the ask's promise settle.
    async step() {
      queue.sort((a, b) => a.at - b.at);
      const next = queue.shift();
      if (!next) return false;
      now = next.at;
      next.run();
      await Promise.resolve();
      await Promise.resolve();
      return true;
    },
  };
}

const settle = async () => {
  await Promise.resolve();
  await Promise.resolve();
};

test("retries continue past three while the card is open, and stop when the index names the tick", async () => {
  const clock = fakeTimers();
  let asks = 0;
  const failFor = 7;
  const stop = retryIndexWhileOpen(() => Promise.resolve(++asks > failFor), { timers: clock.timers, random: () => 0 });
  await settle();
  while (await clock.step());
  expect(asks).toBe(failFor + 1);
  expect(asks).toBeGreaterThan(3);
  expect(clock.pending()).toBe(0);
  stop();
});

test("the wait never exceeds the cap, and doubles up to it", async () => {
  const clock = fakeTimers();
  const delays: number[] = [];
  const stop = retryIndexWhileOpen(() => Promise.resolve(false), {
    timers: clock.timers,
    random: Math.random,
    onDelay: (ms) => delays.push(ms),
  });
  await settle();
  for (let i = 0; i < 40; i++) await clock.step();
  stop();
  expect(delays.length).toBeGreaterThanOrEqual(40);
  for (const ms of delays) expect(ms).toBeLessThanOrEqual(INDEX_RETRY.capMs);
  expect(Math.max(...delays)).toBeGreaterThan(INDEX_RETRY.capMs * 0.79);
  for (let a = 0; a < 60; a++) {
    expect(indexRetryDelay(a, () => 0)).toBe(Math.min(INDEX_RETRY.capMs, INDEX_RETRY.firstMs * 2 ** a));
    expect(indexRetryDelay(a, () => 1)).toBeLessThanOrEqual(INDEX_RETRY.capMs);
  }
});

test("no retries after the card closes", async () => {
  const clock = fakeTimers();
  let asks = 0;
  const stop = retryIndexWhileOpen(() => (asks++, Promise.resolve(false)), { timers: clock.timers });
  await settle();
  await clock.step();
  await clock.step();
  const before = asks;
  stop();
  expect(clock.pending()).toBe(0);
  while (await clock.step());
  expect(asks).toBe(before);
});

test("an answer that lands after close schedules nothing", async () => {
  const clock = fakeTimers();
  let answer!: (named: boolean) => void;
  let asks = 0;
  const stop = retryIndexWhileOpen(() => (asks++, new Promise<boolean>((resolve) => (answer = resolve))), {
    timers: clock.timers,
  });
  stop();
  answer(false);
  await settle();
  expect(clock.pending()).toBe(0);
  expect(asks).toBe(1);
});

test("a rejected ask is retried like a failed one, and no index to ask ends it", async () => {
  const clock = fakeTimers();
  let asks = 0;
  const stop = retryIndexWhileOpen(() => (++asks < 3 ? Promise.reject(new Error("cut")) : Promise.resolve(true)), {
    timers: clock.timers,
  });
  await settle();
  while (await clock.step());
  expect(asks).toBe(3);
  stop();
  const none = fakeTimers();
  retryIndexWhileOpen(() => undefined, { timers: none.timers });
  expect(none.pending()).toBe(0);
});
