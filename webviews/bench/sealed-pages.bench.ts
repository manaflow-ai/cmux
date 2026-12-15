// l10n-allow-file: benchmark output, not shipped UI.
// The sealed older-page cache (src/agent-session/acpmux/direct/sealedPages.ts) on the shapes PR #84175 measured:
// with 20 other chats / 100 pages already kept, a 400 / 1,500 / 3,000-event page (about 1 KB an event) noted,
// read back whole (`get` on its own ask) and sliced (`get` on a `beforeSeq` inside it). 3 warm-ups, 15 timed; p50/p95 ms.
//   cd webviews && bun bench/sealed-pages.bench.ts
/// <reference types="bun" />
import { SealedPages, type SealedPageAsk } from "../src/agent-session/acpmux/direct/sealedPages";
import { perfRow } from "./perfRow";

const TEXT = "The agent explains the change it made to the parser and why the old path was quadratic. ".repeat(10);

function page(sessionId: string, lo: number, count: number) {
  const events = Array.from({ length: count }, (_, i) => ({
    seq: lo + i,
    kind: i % 5 === 0 ? "tool_call" : "agent_message_chunk",
    ts: 1_797_000_000_000 + i,
    sessionId,
    payload: { text: TEXT, index: i, meta: { turn: Math.floor(i / 40), role: "assistant" } },
  }));
  return { lastSeq: lo + count + 10, hasMore: true, events };
}

function seeded(): SealedPages {
  const pages = new SealedPages();
  for (let chat = 0; chat < 20; chat += 1) {
    for (let p = 0; p < 5; p += 1) {
      const lo = p * 200;
      pages.note({ sessionId: `other-${chat}`, beforeSeq: lo + 200, limit: 200 }, page(`other-${chat}`, lo, 200));
    }
  }
  return pages;
}

const quantile = (sorted: readonly number[], q: number) =>
  sorted[Math.min(sorted.length - 1, Math.floor(q * sorted.length))]!;

function time<T>(name: string, setup: () => T, run: (state: T) => unknown) {
  for (let i = 0; i < 3; i += 1) run(setup());
  const samples: number[] = [];
  for (let i = 0; i < 15; i += 1) {
    const state = setup();
    const t0 = performance.now();
    const out = run(state);
    samples.push(performance.now() - t0);
    if (out === undefined) throw new Error(`${name}: the cache answered nothing`);
  }
  samples.sort((x, y) => x - y);
  const p50 = quantile(samples, 0.5);
  const p95 = quantile(samples, 0.95);
  console.log(`${name.padEnd(28)} p50=${p50.toFixed(4)} ms  p95=${p95.toFixed(4)} ms  n=${samples.length}`);
  perfRow({ name: `sealed_pages.${name}`, p50, p95 });
}

for (const count of [400, 1500, 3000]) {
  const lo = 1000;
  const ask: SealedPageAsk = { sessionId: "chat", beforeSeq: lo + count, limit: count };
  const reply = page("chat", lo, count);
  time(`note.events_${count}`, seeded, (pages) => {
    pages.note(ask, reply);
    return pages.size;
  });
  const pages = seeded();
  pages.note(ask, reply);
  const kept = () => pages;
  time(`get.events_${count}`, kept, (p) => p.get(ask));
  time(`slice.events_${count}`, kept, (p) => p.get({ ...ask, beforeSeq: lo + Math.floor(count / 2) }));
}
