// l10n-allow-file: benchmark output, not shipped UI.
// The artifacts page's line diff (src/pages/artifacts/lineDiff.ts `lineHunks`) on the shapes PR #84160 measured:
// a 1,990-line file with 10 edits (the common case), a 50,000-line file with 3,000 edits, and a 20,000-line full
// rewrite (the worst case for a diff that walks edit distance). Each case: 3 warm-up calls, then 9 timed; p50/p95 ms.
//   cd webviews && bun bench/line-diff.bench.ts
/// <reference types="bun" />
import { lineHunks } from "../src/pages/artifacts/lineDiff";
import { perfRow } from "./perfRow";

const lines = (count: number, tag: string) =>
  Array.from({ length: count }, (_, i) => `${tag} line ${i}: const value${i} = compute(${i % 97}, "${tag}");`);

function edited(base: string[], edits: number): string[] {
  const out = [...base];
  const stride = Math.max(1, Math.floor(base.length / edits));
  for (let i = 0; i < edits; i += 1) out[(i * stride + 7) % out.length] = `edited ${i}: return ${i * 31};`;
  return out;
}

const quantile = (sorted: readonly number[], q: number) =>
  sorted[Math.min(sorted.length - 1, Math.floor(q * sorted.length))]!;

function bench(name: string, before: string[], after: string[]) {
  const a = before.join("\n");
  const b = after.join("\n");
  for (let i = 0; i < 3; i += 1) lineHunks(a, b);
  const samples: number[] = [];
  for (let i = 0; i < 9; i += 1) {
    const t0 = performance.now();
    lineHunks(a, b);
    samples.push(performance.now() - t0);
  }
  samples.sort((x, y) => x - y);
  const p50 = quantile(samples, 0.5);
  const p95 = quantile(samples, 0.95);
  console.log(`${name.padEnd(28)} p50=${p50.toFixed(3)} ms  p95=${p95.toFixed(3)} ms  n=${samples.length}`);
  perfRow({ name: `line_diff.${name}`, p50, p95 });
}

const small = lines(1990, "a");
bench("edits_10.lines_1990", small, edited(small, 10));
const large = lines(50_000, "a");
bench("edits_3000.lines_50k", large, edited(large, 3000));
bench("rewrite.lines_20k", lines(20_000, "a"), lines(20_000, "b"));
