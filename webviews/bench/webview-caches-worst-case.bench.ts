// l10n-allow-file: benchmark output, not shipped UI.
// Worst-case inputs for the webview fast paths merged 2026-12-14/15, each timed on the fast path and on
// the pre-rewrite reference kept beside it (*.reference.ts), so a fast path that falls back to the old
// cost reads red here (scripts/measure/worst-case-inputs.md lists the rows).
// Leo, 2026-12-15: "there's more wrt optimizing and good code and verification".
//   sealed.note_3mb_plain      one sealed page whose note is a 3 MB plain string (note + get)
//   sealed.note_3mb_escaped    the same 3 MB of newlines and quotes (every char escapes in JSON)
//   sealed.page_10k_events     one page of 10,000 events, noted then sliced near its end
//   sealed.pages_10k_slice     10,000 kept pages of one shape, a slice that only the oldest holds
//   preset.approvals_5k        2,500 requests and 2,500 decisions of one preset, in shuffled seq order
//   bun bench/webview-caches-worst-case.bench.ts [ROUNDS=5]
/// <reference types="bun" />
import { PresetApprovalFold } from "../src/agent-session/acpmux/conversation/presetApproval";
import { PresetApprovalFoldReference } from "../src/agent-session/acpmux/conversation/presetApproval.reference";
import { SealedPages } from "../src/agent-session/acpmux/direct/sealedPages";
import { SealedPagesReference } from "../src/agent-session/acpmux/direct/sealedPages.reference";
import { perfRow } from "./perfRow";

const ROUNDS = Number(process.argv[2] ?? 5);
type Pages = { note(ask: object, result: unknown): void; get(ask: object): unknown };
const makers: Record<string, () => Pages> = {
  fast: () => new SealedPages() as unknown as Pages,
  reference: () => new SealedPagesReference() as unknown as Pages,
};

function time(rounds: number, run: () => void): { p50: number; p95: number } {
  const times: number[] = [];
  for (let round = 0; round < rounds; round += 1) {
    const started = performance.now();
    run();
    times.push(performance.now() - started);
  }
  times.sort((a, b) => a - b);
  return {
    p50: times[Math.floor(times.length / 2)]!,
    p95: times[Math.min(times.length - 1, Math.floor(times.length * 0.95))]!,
  };
}

function report(name: string, side: string, result: { p50: number; p95: number }, target: number): void {
  console.log(`${name} ${side}: p50 ${result.p50.toFixed(3)} ms, p95 ${result.p95.toFixed(3)} ms`);
  if (side === "fast") perfRow({ name: `webview_caches.${name}`, p50: result.p50, p95: result.p95, target });
}

const events = (from: number, count: number, note?: string) =>
  Array.from({ length: count }, (_, i) => ({
    seq: from + i,
    kind: "transcript",
    msg: { text: `event ${from + i}`, nested: { list: [i, { ok: true }] }, ...(note && i === 0 ? { note } : {}) },
  }));

const plain = "x".repeat(3 * 1024 * 1024);
const escaped = '\n"'.repeat(1.5 * 1024 * 1024);
for (const [name, note] of [
  ["sealed.note_3mb_plain", plain],
  ["sealed.note_3mb_escaped", escaped],
] as const) {
  for (const [side, make] of Object.entries(makers)) {
    // A page past the 4 MB cap once escaped is not kept: both sides must agree (the property test checks it).
    const result = time(ROUNDS, () => {
      const pages = make();
      const ask = { sessionId: "a", beforeSeq: 100, limit: 50, kinds: ["transcript"] };
      pages.note(ask, { events: events(60, 40, note), lastSeq: 500, hasMore: true });
      pages.get(ask);
    });
    report(name, side, result, 50);
  }
}

for (const [side, make] of Object.entries(makers)) {
  const result = time(ROUNDS, () => {
    const pages = make();
    pages.note(
      { sessionId: "a", beforeSeq: 10_001, limit: 10_000 },
      { events: events(1, 10_000), lastSeq: 20_000, hasMore: false },
    );
    pages.get({ sessionId: "a", beforeSeq: 9_990, limit: 50 });
  });
  report("sealed.page_10k_events", side, result, 50);
}

for (const [side, make] of Object.entries(makers)) {
  const pages = make();
  for (let page = 0; page < 10_000; page += 1)
    pages.note(
      { sessionId: "a", beforeSeq: 10 + page * 4, limit: 4 },
      { events: events(6 + page * 4, 4), lastSeq: 50_000, hasMore: true },
    );
  // Inside only the oldest page: a scan in LRU order passes every other one first.
  const result = time(ROUNDS * 20, () => {
    pages.get({ sessionId: "a", beforeSeq: 8, limit: 2 });
  });
  report("sealed.pages_10k_slice", side, result, 5);
}

const shuffled = (count: number) => {
  const order = Array.from({ length: count }, (_, i) => i + 1);
  let seed = 0x9e3779b9;
  for (let i = order.length - 1; i > 0; i -= 1) {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    const j = seed % (i + 1);
    [order[i], order[j]] = [order[j]!, order[i]!];
  }
  return order;
};
const ask = { preset: "lane", digest: "d1", harness: "claude", policy: "never" };
// Each record recomputes its key's cards from every record held (presetApproval.ts), so one key's
// history costs O(n^2) in total even on the fast path; the reference is O(n^2) per record, so it
// runs at 1,000 records (at 10,000 it took 310 s on a fleet runner, the fast path 9.7 s).
for (const [side, make, records] of [
  ["fast", () => new PresetApprovalFold(), 5_000],
  ["reference", () => new PresetApprovalFoldReference(), 1_000],
] as const) {
  const result = time(Math.max(1, Math.floor(ROUNDS / 2)), () => {
    const fold = make();
    for (const seq of shuffled(records)) {
      if (seq % 2) fold.request(seq, seq, ask);
      else fold.decide(seq, { preset: "lane", digest: "d1", outcome: "approved" });
    }
  });
  report(side === "fast" ? "preset.approvals_5k" : "preset.approvals_1k", side, result, 5_000);
}
