// Usage: bun bench.ts <path-to-lineDiff.ts> [runs]
const mod = await import(process.argv[2]!);
const runs = Number(process.argv[3] ?? 3);
const lines = (n: number, tag = "v") => Array.from({ length: n }, (_, i) => `export const item_${i} = ${tag}(${i});`);
const text = (l: string[]) => l.join("\n") + "\n";
function rng(seed: number) { let a = seed >>> 0; return () => { a = (a + 0x6d2b79f5) >>> 0; let t = Math.imul(a ^ (a >>> 15), 1 | a); t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t; return ((t ^ (t >>> 14)) >>> 0) / 4294967296; }; }
function edited(n: number, count: number, seed: number) { const b = lines(n); const a = [...b]; const r = rng(seed); for (let e = 0; e < count; e++) { const i = Math.floor(r() * n); a[i] = `changed_${e}_${i}`; } return [text(b), text(a)] as const; }
const cases: [string, string, string][] = [];
{ const [b, a] = edited(1_990, 10, 1); cases.push(["1,990 lines, 10 edits", b, a]); }
{ const b = lines(4_000); const a = [...b]; a[10] = "x10"; a[2000] = "x2000"; a[3990] = "x3990"; cases.push(["4,000 lines, 3 edits", text(b), text(a)]); }
cases.push(["20k full rewrite", text(lines(20_000)), text(lines(20_000, "w"))]);
cases.push(["100k full rewrite", text(lines(100_000)), text(lines(100_000, "w"))]);
{ const b = lines(50_000); const a = b.map((l, i) => (i % 5 === 0 ? `changed ${i}` : l)); cases.push(["50k, every 5th changed", text(b), text(a)]); }
{ const [b, a] = edited(50_000, 3_000, 2); cases.push(["50k, 3,000 edits", b, a]); }
{ const r = rng(3); const al = ["alpha", "beta", "gamma", "delta", "epsilon"]; const g = () => Array.from({ length: 1_500 }, () => al[Math.floor(r() * al.length)]!); cases.push(["1,500 lines, dense random", text(g()), text(g())]); }
for (const [name, b, a] of cases) {
  for (let w = 0; w < 5; w++) mod.lineHunks(b, a); // warm the JIT
  const t: number[] = [];
  let edits = 0;
  for (let r = 0; r < runs; r++) { const s = performance.now(); const h = mod.lineHunks(b, a); t.push(performance.now() - s); edits = h.flat().filter((x: any) => x.type !== "context").length; }
  t.sort((x, y) => x - y);
  console.log(`${name.padEnd(26)} median ${t[Math.floor(runs / 2)]!.toFixed(2).padStart(8)} ms  runs ${t.map((x) => x.toFixed(1)).join(",")}  edit lines ${edits}${mod.lineDiffWork ? `  steps ${JSON.stringify(mod.lineDiffWork(b, a))}` : ""}`);
}
