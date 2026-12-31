// Re-measure of #84175: SealedPages note/get/slice at 400KB/1.5MB/3.2MB pages and 4.8MB oversized reject.
// Usage: bun sealed-bench.ts PATH_TO_sealedPages.ts LABEL
const [modPath, label] = process.argv.slice(2);
const { SealedPages } = await import(modPath!);
const ITER = 15;
const median = (xs: number[]) => [...xs].sort((a, b) => a - b)[xs.length >> 1]!;
const gc = () => (globalThis as any).Bun?.gc?.(true);
function page(n: number, eventBytes: number, startSeq: number) {
  const events = [];
  for (let i = 0; i < n; i++)
    events.push({ seq: startSeq + i, kind: i % 3 ? "tool" : "assistant", at: 1_700_000_000_000 + i, id: `e${startSeq + i}`,
      payload: { text: "x".repeat(eventBytes - 120), meta: { a: i, b: [i, i + 1], c: true } } });
  return { events, lastSeq: startSeq + n + 10_000, createdAt: 1, hasMore: true };
}
const results: Record<string, number> = {};
const sizes: [string, number, number][] = [["400KB", 400, 1000], ["1.5MB", 1500, 1000], ["3.2MB", 3000, 1070], ["4.8MB_reject", 4000, 1200]];
for (const [name, n, eb] of sizes) {
  const bytes = JSON.stringify(page(n, eb, 1)).length;
  const noteT: number[] = [], getT: number[] = [], sliceT: number[] = [], heap: number[] = [];
  for (let it = 0; it < ITER + 3; it++) {
    const sp = new SealedPages();
    // 20 other chats, 100 pages pre-seeded (5 pages each, ~100KB).
    for (let c = 0; c < 20; c++) for (let p = 0; p < 5; p++) {
      const pg = page(100, 1000, 1 + p * 100);
      sp.note({ sessionId: `other${c}`, beforeSeq: 1 + (p + 1) * 100, limit: 100 }, pg);
    }
    const pg = page(n, eb, 1);
    const ask = { sessionId: "chat", beforeSeq: n + 1, limit: n };
    gc();
    const h0 = process.memoryUsage().heapUsed;
    let t = performance.now();
    sp.note(ask, pg);
    const dn = performance.now() - t;
    const dh = process.memoryUsage().heapUsed - h0;
    let dg = NaN, ds = NaN;
    if (!name.includes("reject")) {
      t = performance.now(); sp.get(ask); dg = performance.now() - t;
      const sask = { sessionId: "chat", beforeSeq: Math.floor(n / 2), limit: 100 };
      t = performance.now(); const r = sp.get(sask); ds = performance.now() - t;
      if (!r || (r as any).events.length !== 100) throw new Error(`slice miss ${name}`);
    } else if (sp.get(ask) !== undefined && sp.size > 100) throw new Error("oversized kept");
    if (it >= 3) { noteT.push(dn); getT.push(dg); sliceT.push(ds); heap.push(dh / 1048576); }
  }
  results[`${name}.bytes`] = bytes;
  results[`${name}.note_ms`] = +median(noteT).toFixed(3);
  if (!name.includes("reject")) { results[`${name}.get_ms`] = +median(getT).toFixed(3); results[`${name}.slice100_ms`] = +median(sliceT).toFixed(3); }
  results[`${name}.note_heap_mb`] = +median(heap).toFixed(2);
}
console.log(`SEALED_BENCH ${label} ${JSON.stringify(results)}`);
