const head0 = await import("./head0.ts"); const nw = await import("./final.ts");
function mulberry32(seed: number) { let a = seed >>> 0; return () => { a = (a + 0x6d2b79f5) >>> 0; let t = Math.imul(a ^ (a >>> 15), 1 | a); t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t; return ((t ^ (t >>> 14)) >>> 0) / 4294967296; }; }
const rand = mulberry32(0x5eed1234); const alphabet = ["alpha", "beta", "gamma", "delta", "epsilon", "zeta", ""];
const edits = (h: any[][]) => h.flat().filter((x) => x.type !== "context").length;
let shown = 0;
for (let trial = 0; trial < 300; trial++) {
  const lenA = Math.floor(rand() * 35), lenB = Math.floor(rand() * 35); const aL: string[] = [], bL: string[] = [];
  for (let i = 0; i < lenA; i++) aL.push(alphabet[Math.floor(rand() * alphabet.length)]!);
  for (let j = 0; j < lenB; j++) bL.push(alphabet[Math.floor(rand() * alphabet.length)]!);
  const aEnd = rand() < 0.7 ? "\n" : "", bEnd = rand() < 0.7 ? "\n" : "";
  const before = aL.length ? aL.join("\n") + aEnd : "", after = bL.length ? bL.join("\n") + bEnd : "";
  const e0 = edits(head0.lineHunks(before, after, Infinity)), e1 = edits(nw.lineHunks(before, after, Infinity));
  if (e0 !== e1 && shown++ < 3) console.log({ trial, e0, e1, work: nw.lineDiffWork(before, after), before: JSON.stringify(before), after: JSON.stringify(after) });
}
console.log("mismatches", shown);
