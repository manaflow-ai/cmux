/// <reference types="bun" />
// l10n-allow-file: benchmark output labels, not shipped UI.
//
// Deterministic pure-Bun micro-suite measuring webviews line-diff & hunk engine hot paths:
//   1. acpmux.large_single_edit    5,000-line file, 3-line edit in middle (fileEdit / diffTextToHunks)
//   2. acpmux.large_multi_hunk     3,000-line file, 8 scattered hunks (Myers + hunk splitting)
//   3. acpmux.dense_myers_200      600-line file, 200 mixed edits (flat-trace + interned Myers)
//   4. acpmux.diff_hunks_sparse    5,000-op diffHunks() with 2 sparse edits
//   5. artifact.large_single_edit  5,000-line artifact revision, 3-line edit (lineHunks)
//   6. artifact.multi_hunk_4k      4,000-line artifact, edits near both ends (interned linear Myers)
//   7. artifact.dense_lcs_800      800-line dense rewrite hitting bounded LCS fallback
//
// Run on the CI fleet:
//   cd webviews && cmux-ci test -- "bun bench/diff-hotpaths.bench.ts"

import { diffHunks, diffLines, diffTextToHunks } from "../src/agent-session/acpmux/diff";
import { lineHunks } from "../src/pages/artifacts/lineDiff";
import { perfRow } from "./perfRow";

function mulberry32(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function makeCodeLines(count: number): string[] {
  return Array.from(
    { length: count },
    (_, i) =>
      `export function computeMetric_${i}(input: number, scale = ${(i % 7) + 1}): number { return input * scale + ${i}; }`,
  );
}

// 1. 5,000-line file with a single localized 3-line edit in the middle
const largeBase = makeCodeLines(5_000);
const largeSingleNext = [...largeBase];
largeSingleNext[2_500] =
  "export function computeMetric_2500(input: number, scale = 9): number { return input * scale + 25000; }";
largeSingleNext.splice(2_501, 0, "  // added calibration comment", "  const adjusted = input + 1;");
const largeOldText = `${largeBase.join("\n")}\n`;
const largeSingleNewText = `${largeSingleNext.join("\n")}\n`;

// 1b. 20,000-line file with a single localized 3-line edit in the middle
const hugeBase = makeCodeLines(20_000);
const hugeSingleNext = [...hugeBase];
hugeSingleNext[10_000] =
  "export function computeMetric_10000(input: number, scale = 9): number { return input * scale + 100000; }";
hugeSingleNext.splice(10_001, 0, "  // added calibration comment", "  const adjusted = input + 1;");
const hugeOldText = `${hugeBase.join("\n")}\n`;
const hugeSingleNewText = `${hugeSingleNext.join("\n")}\n`;

// 2. 3,000-line file with 8 scattered hunks
const multiBase = makeCodeLines(3_000);
const multiNext = [...multiBase];
for (let k = 0; k < 8; k += 1) {
  const idx = 200 + k * 340;
  multiNext[idx] = `export function computeMetric_${idx}(input: number): number { return input + ${idx * 2}; }`;
  multiNext.splice(idx + 1, 0, `// updated hunk ${k}`);
}
const multiOldText = `${multiBase.join("\n")}\n`;
const multiNewText = `${multiNext.join("\n")}\n`;

// 3. 600-line file with ~200 mixed edits (exercises deep Myers trace & snake walking)
const denseBase = makeCodeLines(600);
const denseNext = [...denseBase];
const randDense = mulberry32(0x15a001);
for (let i = 0; i < 600; i += 6) {
  denseNext[i] = `const replaced_${i} = ${Math.floor(randDense() * 1000)};`;
}
for (let i = 3; i < 600; i += 12) {
  denseNext.splice(i, 0, `const inserted_${i} = true;`);
}
const denseOldText = `${denseBase.join("\n")}\n`;
const denseNewText = `${denseNext.join("\n")}\n`;

// 4. Pre-built 5,000-op array for diffHunks()
const sparseOps = diffLines(largeOldText, largeSingleNewText);

// 5. 4,000-line artifact with edits near both ends
const artBase = makeCodeLines(4_000);
const artMulti = [...artBase];
artMulti[10] = "export const item_10 = updated(10);";
artMulti[2_000] = "export const item_2000 = updated(2000);";
artMulti[3_990] = "export const item_3990 = updated(3990);";
const artMultiOld = `${artBase.join("\n")}\n`;
const artMultiNew = `${artMulti.join("\n")}\n`;

// 6. 800-line dense rewrite hitting bounded LCS fallback
const randLcs = mulberry32(0xd1ff02);
const lcsAlphabet = [
  "alpha_line_value",
  "beta_line_value",
  "gamma_line_value",
  "delta_line_value",
  "epsilon_line_value",
];
const lcsOld = `${Array.from({ length: 800 }, () => lcsAlphabet[Math.floor(randLcs() * lcsAlphabet.length)]!).join("\n")}\n`;
const lcsNew = `${Array.from({ length: 800 }, () => lcsAlphabet[Math.floor(randLcs() * lcsAlphabet.length)]!).join("\n")}\n`;

type Case = { name: string; iters: number; run: () => number };

const cases: Case[] = [
  { name: "acpmux.large_single_edit", iters: 400, run: () => diffTextToHunks(largeOldText, largeSingleNewText).length },
  { name: "acpmux.huge_single_edit", iters: 120, run: () => diffTextToHunks(hugeOldText, hugeSingleNewText).length },
  { name: "acpmux.large_multi_hunk", iters: 100, run: () => diffTextToHunks(multiOldText, multiNewText).length },
  { name: "acpmux.dense_myers_200", iters: 60, run: () => diffLines(denseOldText, denseNewText).length },
  { name: "acpmux.diff_hunks_sparse", iters: 1_000, run: () => diffHunks(sparseOps).length },
  { name: "artifact.large_single_edit", iters: 400, run: () => lineHunks(largeOldText, largeSingleNewText).length },
  { name: "artifact.huge_single_edit", iters: 120, run: () => lineHunks(hugeOldText, hugeSingleNewText).length },
  { name: "artifact.multi_hunk_4k", iters: 150, run: () => lineHunks(artMultiOld, artMultiNew).length },
  { name: "artifact.dense_lcs_800", iters: 20, run: () => lineHunks(lcsOld, lcsNew).length },
];

const ROUNDS = Number(process.argv[2] ?? 7);
let sink = 0;

function median(values: number[]): number {
  const s = [...values].sort((a, b) => a - b);
  return s[s.length >> 1]!;
}

for (const c of cases) {
  for (let w = 0; w < 5; w += 1) sink += c.run();
  const samples: number[] = [];
  for (let r = 0; r < ROUNDS; r += 1) {
    const t0 = performance.now();
    for (let i = 0; i < c.iters; i += 1) sink += c.run();
    samples.push((performance.now() - t0) / c.iters);
  }
  const p50 = median(samples);
  const sorted = [...samples].sort((a, b) => a - b);
  const p95 = sorted[Math.min(sorted.length - 1, Math.floor(sorted.length * 0.95))]!;
  perfRow({ name: c.name, p50, p95, unit: "ms", samples });
}
console.log(JSON.stringify({ sink }));
