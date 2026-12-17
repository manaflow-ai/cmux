// Older-page vs streamed-token cost of the two readers that run under every transcript list (the
// default TanStack list included): the thread minimap's turns (threadMinimap/model.ts `minimapTurns`)
// and the bare #number reference scopes (conversation/bareReferences.ts `referenceScopes`), at 10k and
// 100k rows. EVERY: rows per prompt (3: a prompt every 3 rows, the worst case; 30: closer to a real chat).
// Run: cmux-ci test --setup webviews -- 'cd webviews && bun bench/older-page-scale.bench.ts'
// Env: SIZES=10000,100000 EVERY=3,30. Prints one OLDER_PAGE_SCALE JSON line; medians of 9 runs after 2 warm-ups.
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { minimapTurns } from "../src/agent-session/acpmux/threadMinimap/model";
import { newReferenceScopeCache, referenceScopes } from "../src/agent-session/acpmux/conversation/bareReferences";

const PAGE = 200;
const RUNS = 9;
let next = 0;
const row = (i: number, kind: string, text: string): AcpmuxRow => ({
  id: `r${i}-${next++}`,
  version: 1,
  at: i,
  seq: i,
  kind,
  text,
});
// Turns of 3 rows: prompt, tool, reply naming a PR number now and then.
function chat(n: number, start: number, every: number): AcpmuxRow[] {
  const rows: AcpmuxRow[] = [];
  for (let i = start; rows.length < n; i++) {
    const k = i % every;
    rows.push(
      k === 0
        ? row(i, "user", `Prompt ${i} about #${i % 997}`)
        : k === every - 1
          ? row(i, "assistant", `Reply ${i} fixed #${i % 991}`)
          : row(i, "tool", `ran ${i}`),
    );
  }
  return rows;
}
const median = (xs: number[]) => xs.sort((a, b) => a - b)[xs.length >> 1]!;

function measure(n: number, every: number) {
  const out: Record<string, number> = {};
  for (const reader of ["minimap", "references"] as const) {
    const older: number[] = [];
    const stream: number[] = [];
    for (let run = 0; run < RUNS + 2; run++) {
      const base = chat(n, PAGE * 3 * 10, every);
      const page = chat(PAGE, 0, every);
      const prepended = [...page, ...base];
      const last = base.at(-1)!;
      const streamed = [...base.slice(0, -1), { ...last, version: last.version + 1, text: `${last.text} more` }];
      if (reader === "minimap") {
        const prev = minimapTurns(base, "s");
        let t = performance.now();
        minimapTurns(streamed, "s", prev, { base, rows: streamed, from: base.length - 1 });
        const s = performance.now() - t;
        const prev2 = minimapTurns(base, "s2");
        t = performance.now();
        minimapTurns(prepended, "s2", prev2, { base, rows: prepended, from: 0 });
        const o = performance.now() - t;
        if (run >= 2) {
          stream.push(s);
          older.push(o);
        }
      } else {
        const cache = newReferenceScopeCache();
        referenceScopes(base, cache);
        let t = performance.now();
        referenceScopes(streamed, cache);
        const s = performance.now() - t;
        const cache2 = newReferenceScopeCache();
        referenceScopes(base, cache2);
        t = performance.now();
        referenceScopes(prepended, cache2);
        const o = performance.now() - t;
        if (run >= 2) {
          stream.push(s);
          older.push(o);
        }
      }
    }
    out[`${reader}.stream_ms`] = +median(stream).toFixed(3);
    out[`${reader}.older_page_ms`] = +median(older).toFixed(3);
  }
  return out;
}
const sizes = (process.env.SIZES ?? "10000,100000").split(",").map(Number);
const everies = (process.env.EVERY ?? "3,30").split(",").map(Number);
const result: Record<string, Record<string, number>> = {};
for (const every of everies) for (const n of sizes) result[`${n}/every${every}`] = measure(n, every);
console.log("OLDER_PAGE_SCALE " + JSON.stringify(result));
