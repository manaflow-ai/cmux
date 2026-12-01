import { test } from "bun:test";
import { chatReopen } from "../../webviews/bench/stateGrowth";
test("time", async () => {
  const gc = Bun.gc; let gcMs = 0, n = 0;
  (Bun as any).gc = (f: boolean) => { const t = performance.now(); const r = gc(f); gcMs += performance.now() - t; n++; return r; };
  const t = performance.now();
  const g = await chatReopen({ scale: "small" });
  console.log("total", (performance.now()-t).toFixed(0), "gc", gcMs.toFixed(0), "calls", n, "ops", g.ops, g.failures);
}, 120000);
