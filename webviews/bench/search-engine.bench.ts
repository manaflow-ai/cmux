// l10n-allow-file: benchmark output, not shipped UI.
// The shared list search (src/search/engine.ts) per keystroke at 1,000, 10,000 and 100,000 items
// (CMUX-2092: "redo search ... it is extremely performant"). Each run types queries one letter at a
// time into a fresh index, as a person does, and records each key's time; then the same keys through
// the plain filter most lists used (lowercase every item, `includes`), for the before number. Also
// the index build, and a rebuild of a list where 1% of items changed (`previous` reuse).
// Budget: p50 per key at most the plain filter's on the same host at 10,000 and 100,000 items (fuzzy
// tiers and ranking included, so the shared search never costs more than the filter it replaces). No
// budget in milliseconds: CI runners differ by 2x or more (2026-12-05, the same code: p50 at 10,000
// 0.9-3.9 ms, the plain filter 2.8-8.3 ms; at 100,000 21-34 ms against 40-77 ms), and the ratio to the
// plain filter held on every runner. Fails open: when the host is loaded (bench/hostLoad.ts contention
// factor past 1.5) a miss warns and exits 0.
// Run: cd webviews && bun bench/search-engine.bench.ts
/// <reference types="bun" />
import { SearchIndex, type SearchConfig } from "../src/search/engine";
import { contentionFactor, probe } from "./hostLoad";

type Item = { id: string; name: string; path: string; group: string };

const WORDS = ["opus", "sonnet", "gpt", "gemini", "llama", "qwen", "deepseek", "mistral", "grok", "kimi", "fable"];
const DIRS = ["src", "lib", "test", "agent-session", "acpmux", "pages", "settings", "search", "components", "ui"];
function items(count: number): Item[] {
  return Array.from({ length: count }, (_, index) => {
    const word = WORDS[index % WORDS.length]!;
    const dir = `${DIRS[index % DIRS.length]}/${DIRS[(index * 7) % DIRS.length]}`;
    return {
      id: `${word}-${index % 13}-${index}`,
      name: `${word[0]!.toUpperCase()}${word.slice(1)} ${index % 9}.${index % 7} ${index % 3 ? "mini" : "pro"}`,
      path: `${dir}/${word}${index}.tsx`,
      group: `Group ${index % 17}`,
    };
  });
}

const CONFIG: SearchConfig<Item> = {
  key: (item) => item.id,
  fields: (item) => [item.name, item.path, item.id, item.group],
  weights: [1, 0.8, 0.7, 0.4],
};
// Words that match, a fuzzy one, a typo, a path, and a miss.
const TYPED = ["opus 5.5", "snt pro", "gemni", "acpmux/search", "zzzq"];
const RUNS = 5;
const p50 = (xs: number[]) => [...xs].sort((a, b) => a - b)[Math.floor(xs.length / 2)]!;
const p95 = (xs: number[]) => [...xs].sort((a, b) => a - b)[Math.floor(xs.length * 0.95)]!;

function measure(count: number) {
  const list = items(count);
  Bun.gc(true);
  const heapBefore = process.memoryUsage().heapUsed;
  const cpuBefore = process.cpuUsage();
  const keys: number[] = [];
  const plain: number[] = [];
  const builds: number[] = [];
  let found = 0;
  for (let run = 0; run < RUNS; run += 1) {
    const start = performance.now();
    const index = SearchIndex.build(list, CONFIG);
    builds.push(performance.now() - start);
    for (const typed of TYPED)
      for (let at = 1; at <= typed.length; at += 1) {
        const text = typed.slice(0, at);
        const t = performance.now();
        found = index.search(text).length;
        keys.push(performance.now() - t);
        const p = performance.now();
        const words = text.toLowerCase().split(/\s+/).filter(Boolean);
        list.filter((item) => {
          const hay = `${item.name} ${item.path} ${item.id} ${item.group}`.toLowerCase();
          return words.every((word) => hay.includes(word));
        });
        plain.push(performance.now() - p);
      }
  }
  // A live update: 1% of the items changed, the rest lend their prepared fields.
  const before = SearchIndex.build(list, CONFIG);
  const changed = list.map((item, index) => (index % 100 === 0 ? { ...item, name: `${item.name} new` } : item));
  const t = performance.now();
  SearchIndex.build(changed, CONFIG, before);
  const rebuild = performance.now() - t;
  const cpu = process.cpuUsage(cpuBefore);
  Bun.gc(true);
  const heapDelta = (process.memoryUsage().heapUsed - heapBefore) / 1048576;
  return {
    keyP50: p50(keys),
    keyP95: p95(keys),
    plainP50: p50(plain),
    build: p50(builds),
    rebuild,
    found,
    cpuMs: (cpu.user + cpu.system) / 1000,
    heapDelta,
  };
}

const contention = contentionFactor(probe());
let failed = false;
for (const count of [1_000, 10_000, 100_000]) {
  const m = measure(count);
  console.log(
    `search-engine N=${count}: key p50 ${m.keyP50.toFixed(3)} ms p95 ${m.keyP95.toFixed(3)} ms ` +
      `(plain includes p50 ${m.plainP50.toFixed(3)} ms), build ${m.build.toFixed(1)} ms, ` +
      `rebuild 1% changed ${m.rebuild.toFixed(1)} ms cpu_ms=${m.cpuMs.toFixed(2)} heap_delta_mb=${m.heapDelta.toFixed(3)}`,
  );
  if (count >= 10_000 && m.keyP50 > m.plainP50) {
    console.log(`  over budget: key p50 ${m.keyP50.toFixed(3)} ms > plain filter ${m.plainP50.toFixed(3)} ms`);
    failed = true;
  }
}
if (failed && contention > 1.5) {
  console.log(`host loaded (contention ${contention.toFixed(2)}): misses warn only`);
  failed = false;
}
process.exit(failed ? 1 : 0);
