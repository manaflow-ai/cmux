// RFD 0199 §5 harness: an index that fails N times, then answers. Before: the client read it at most 3 times on
// its own, and an open card asked once, so the card stayed pending past 3 failures. After: the open card retries
// with capped backoff (indexRetry.ts) until it fills. Virtual time, one harness for both.
import { INDEX_RETRY, retryIndexWhileOpen } from "../../src/agent-session/acpmux/threadMinimap/indexRetry";

async function after(failures: number, openMs: number) {
  let now = 0;
  const queue: { at: number; run: () => void }[] = [];
  const timers = {
    setTimeout: (run: () => void, ms: number) => {
      const t = { at: now + ms, run };
      queue.push(t);
      return t;
    },
    clearTimeout: (t: unknown) => {
      const i = queue.indexOf(t as never);
      if (i >= 0) queue.splice(i, 1);
    },
  };
  let asks = 0;
  let filledAt: number | undefined;
  const stop = retryIndexWhileOpen(
    () => {
      const ok = ++asks > failures;
      if (ok) filledAt = now;
      return Promise.resolve(ok);
    },
    { timers, random: () => 0.5 },
  );
  await Promise.resolve();
  await Promise.resolve();
  while (queue.length) {
    queue.sort((a, b) => a.at - b.at);
    const t = queue.shift()!;
    if (t.at > openMs) break;
    now = t.at;
    t.run();
    await Promise.resolve();
    await Promise.resolve();
  }
  stop();
  return { asks, filledAt };
}

const before = (failures: number) => ({ asks: Math.min(3, failures + 1), filled: failures < 3 });

console.log(`cap ${INDEX_RETRY.capMs} ms, first ${INDEX_RETRY.firstMs} ms; card open 60 s`);
console.log("failures | before: reads, card | after: reads, card fills at");
for (const failures of [1, 2, 3, 5, 10]) {
  const b = before(failures);
  const a = await after(failures, 60_000);
  console.log(
    `${String(failures).padStart(8)} | ${b.asks} reads, ${b.filled ? "fills" : "stays pending"} | ${a.asks} reads, ${a.filledAt === undefined ? "stays pending" : `${(a.filledAt / 1000).toFixed(2)} s`}`,
  );
}
