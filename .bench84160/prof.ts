const mods: [string, any][] = [];
for (const p of process.argv.slice(2)) mods.push([p, await import(p)]);
function rng(seed: number) { let a = seed >>> 0; return () => { a = (a + 0x6d2b79f5) >>> 0; let t = Math.imul(a ^ (a >>> 15), 1 | a); t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t; return ((t ^ (t >>> 14)) >>> 0) / 4294967296; }; }
const r = rng(3); const al = ["alpha", "beta", "gamma", "delta", "epsilon"]; const g = () => Array.from({ length: 1_500 }, () => al[Math.floor(r() * al.length)]!).join("\n") + "\n";
const A = g(), B = g();
for (let round = 0; round < 3; round++) for (const [p, m] of mods) { m.lineHunks(A, B); const t: number[] = []; for (let i = 0; i < 9; i++) { const s = performance.now(); m.lineHunks(A, B); t.push(performance.now() - s); } t.sort((x, y) => x - y); console.log(p.padEnd(14), "median", t[4]!.toFixed(2), t.map((x) => x.toFixed(1)).join(",")); }
