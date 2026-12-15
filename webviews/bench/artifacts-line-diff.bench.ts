// l10n-allow-file: benchmark output, not shipped UI.
// The artifacts page's revision diff (src/pages/artifacts/lineDiff.ts `lineHunks`, run synchronously
// in ArtifactsPage's useMemo) on the worst cases #84160 measured, fast path beside the pre-#84160 LCS
// diff (lineDiff.reference.ts). Exits 1 when a fast-path row passes its bound: the unbudgeted Myers
// first draft took 291 ms on the 20k rewrite where the table took 2.7 ms, and that must read red.
// Leo, 2026-12-15: "there's more wrt optimizing and good code and verification".
//   bun bench/artifacts-line-diff.bench.ts [ROUNDS=5]
/// <reference types="bun" />
import { lineHunks } from "../src/pages/artifacts/lineDiff";
import { lineHunksReference } from "../src/pages/artifacts/lineDiff.reference";
import { perfRow } from "./perfRow";

const ROUNDS = Number(process.argv[2] ?? 5);

/// Mulberry32: the same inputs on every run.
function random(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}
const file = (count: number, tag = "line") => Array.from({ length: count }, (_, i) => `${tag} ${i} of the file`);
function scattered(lines: string[], edits: number, seed: number): string[] {
  const rnd = random(seed);
  const out = lines.slice();
  for (let e = 0; e < edits; e += 1) out[Math.floor(rnd() * out.length)] = `edited ${e}`;
  return out;
}
function dense(count: number, seed: number): [string[], string[]] {
  const rnd = random(seed);
  const pick = () => `w${Math.floor(rnd() * 12)}`;
  return [Array.from({ length: count }, pick), Array.from({ length: count }, pick)];
}

// [row, before lines, after lines, fast-path bound in ms (p50)]
const cases: [string, string[], string[], number][] = [
  ["lines_1990_edits_10", file(1_990), scattered(file(1_990), 10, 1), 20],
  ["lines_4000_edits_3", file(4_000), scattered(file(4_000), 3, 2), 20],
  ["rewrite_20k", file(20_000, "old"), file(20_000, "new"), 50],
  ["rewrite_100k", file(100_000, "old"), file(100_000, "new"), 150],
  ["lines_50k_every_5th", file(50_000), file(50_000).map((line, i) => (i % 5 === 0 ? `changed ${i}` : line)), 100],
  ["lines_50k_edits_3000", file(50_000), scattered(file(50_000), 3_000, 3), 100],
  ["dense_1500_table", ...dense(1_500, 4), 150],
];

function time(run: () => void): { p50: number; p95: number } {
  for (let warm = 0; warm < 2; warm += 1) run();
  const times: number[] = [];
  for (let round = 0; round < ROUNDS; round += 1) {
    const started = performance.now();
    run();
    times.push(performance.now() - started);
  }
  times.sort((a, b) => a - b);
  return { p50: times[Math.floor(times.length / 2)]!, p95: times[times.length - 1]! };
}

let over = false;
for (const [name, beforeLines, afterLines, bound] of cases) {
  const before = `${beforeLines.join("\n")}\n`;
  const after = `${afterLines.join("\n")}\n`;
  const changed = (hunks: ReturnType<typeof lineHunks>) =>
    hunks.reduce((sum, hunk) => sum + hunk.filter((line) => line.type !== "context").length, 0);
  const fast = time(() => lineHunks(before, after));
  const reference = time(() => lineHunksReference(before, after));
  const fastChanged = changed(lineHunks(before, after));
  const referenceChanged = changed(lineHunksReference(before, after));
  console.log(
    `${name}: fast p50 ${fast.p50.toFixed(2)} ms (bound ${bound}), reference p50 ${reference.p50.toFixed(2)} ms; ` +
      `changed lines ${referenceChanged} -> ${fastChanged}`,
  );
  perfRow({ name: `artifacts_line_diff.${name}`, p50: fast.p50, p95: fast.p95, target: bound });
  if (fast.p50 > bound) {
    console.error(`${name}: fast path p50 ${fast.p50.toFixed(2)} ms is over its ${bound} ms bound`);
    over = true;
  }
  if (fastChanged > referenceChanged) {
    console.error(`${name}: ${fastChanged} changed lines, more than the reference's ${referenceChanged}`);
    over = true;
  }
}
process.exit(over ? 1 : 0);
