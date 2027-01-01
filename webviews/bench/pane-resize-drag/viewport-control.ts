// Control for pane-resize-drag --driver=viewport: the same Playwright page.setViewportSize sweep
// against an empty page. Frame gaps here are the harness and engine resize path, not the chat.
//   bun bench/pane-resize-drag/viewport-control.ts
import { chromium, webkit } from "../browsers";

const WIDE = 900,
  NARROW = 320,
  HEIGHT = 800,
  TOTAL_MS = 4000;
const widthAt = (ms: number) => {
  const t = (ms % 2000) / 2000;
  const k = t < 0.5 ? t * 2 : 2 - t * 2;
  return Math.round(WIDE - (WIDE - NARROW) * k);
};
const pct = (xs: number[], p: number) => xs[Math.min(xs.length - 1, Math.floor(xs.length * p))] ?? 0;

for (const [name, engine] of [
  ["chromium", chromium],
  ["webkit", webkit],
] as const) {
  const browser = await engine.launch({ headless: true, timeout: 60_000 });
  const page = await browser.newPage({ viewport: { width: WIDE, height: HEIGHT } });
  await page.setContent("<!doctype html><body style='margin:0'><div style='height:100vh;background:#ccc'></div>");
  for (const mode of ["still", "resize"] as const) {
    await page.evaluate((total) => {
      (window as any).__gaps = new Promise<number[]>((done) => {
        const gaps: number[] = [];
        let prev = performance.now();
        const start = prev;
        const tick = (now: number) => {
          gaps.push(now - prev);
          prev = now;
          if (now - start < total) requestAnimationFrame(tick);
          else done(gaps);
        };
        requestAnimationFrame(tick);
      });
    }, TOTAL_MS);
    let calls = 0;
    const callMs: number[] = [];
    if (mode === "resize") {
      const began = performance.now();
      let last = WIDE;
      for (;;) {
        const ms = performance.now() - began;
        if (ms >= TOTAL_MS) break;
        const width = widthAt(ms);
        if (width !== last) {
          const t0 = performance.now();
          await page.setViewportSize({ width, height: HEIGHT });
          callMs.push(performance.now() - t0);
          calls++;
          last = width;
        } else await Bun.sleep(4);
      }
    }
    const gaps = ((await page.evaluate(() => (window as any).__gaps)) as number[]).sort((a, b) => a - b);
    callMs.sort((a, b) => a - b);
    console.log(
      `VIEWPORT_CONTROL engine=${name} mode=${mode} frames=${gaps.length} p50=${pct(gaps, 0.5).toFixed(1)} p95=${pct(gaps, 0.95).toFixed(1)} max=${gaps[gaps.length - 1]?.toFixed(1)} over50=${gaps.filter((g) => g > 50).length} setViewportSize calls=${calls} call_ms p50=${pct(callMs, 0.5).toFixed(1)} p95=${pct(callMs, 0.95).toFixed(1)}`,
    );
  }
  await browser.close();
}
