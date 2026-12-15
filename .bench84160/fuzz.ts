const base = await import(process.argv[2]!); const head = await import(process.argv[3]!);
function rng(seed: number) { let a = seed >>> 0; return () => { a = (a + 0x6d2b79f5) >>> 0; let t = Math.imul(a ^ (a >>> 15), 1 | a); t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t; return ((t ^ (t >>> 14)) >>> 0) / 4294967296; }; }
const r = rng(7); let fail = 0, worse = 0, better = 0, cases = 0;
const edits = (h: any[][]) => h.flat().filter((x) => x.type !== "context").length;
for (let t = 0; t < 20000; t++) {
  const n = Math.floor(r() * (t % 10 === 0 ? 1500 : 60)); const alpha = 2 + Math.floor(r() * 40);
  const a = Array.from({ length: n }, () => "l" + Math.floor(r() * alpha));
  const b = [...a]; const k = Math.floor(r() * (n + 3));
  for (let e = 0; e < k; e++) { const op = r(); const i = Math.floor(r() * (b.length + 1)); if (op < .33) b.splice(i, 1); else if (op < .66) b.splice(i, 0, "l" + Math.floor(r() * alpha)); else b[i] = "l" + Math.floor(r() * alpha); }
  const A = a.join("\n") + (r() < .8 ? "\n" : ""), B = b.join("\n") + (r() < .8 ? "\n" : "");
  const hb = base.lineHunks(A, B, Infinity), hh = head.lineHunks(A, B, Infinity);
  // reconstruct
  const ra: string[] = [], rb: string[] = [];
  for (const x of hh.flat()) { const s = x.text + (x.noNewline ? "" : "\n"); if (x.type !== "add") ra.push(s); if (x.type !== "del") rb.push(s); }
  if ((hh.length ? ra.join("") : A) !== A || (hh.length ? rb.join("") : B) !== B) fail++;
  const eb = edits(hb), eh = edits(hh); if (eh > eb) worse++; if (eh < eb) better++; cases++;
}
console.log({ cases, fail, worse, better });
