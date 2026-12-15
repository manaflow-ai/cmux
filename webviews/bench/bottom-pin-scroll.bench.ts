// l10n-allow-file: benchmark output, not shipped UI.
// A stick-to-bottom scroller (SubagentTranscript, the worktree setup log) while rows stream in and the
// reader scrolls: each frame a row is appended in a task, the reader scrolls, and another view writes
// the DOM in its own frame callback. Arms of the scroll handler:
//   read  scrollHeight - scrollTop - clientHeight in the scroll event (a forced layout per event)
//   pin   ui/bottomPin.ts: scrollTop against the range last read, the range read once a frame
// Per frame: ms of the handler plus the frame's forced layout; layouts per frame (CDP LayoutCount).
// Prints p50/p95 over every frame of RUNS runs (n frames).
//   bun bench/bottom-pin-scroll.bench.ts [frames] [runs]   (default 240 5)
/// <reference types="bun" />
import { chromium } from "./browsers";

const [framesArg, runsArg] = process.argv.slice(2).map(Number);
const FRAMES = framesArg || 240;
const RUNS = runsArg || 5;

const built = await Bun.build({ entrypoints: [`${import.meta.dir}/bottom-pin-scroll.page.ts`], minify: true });
if (!built.success) throw new Error(built.logs.join("\n"));
const script = await built.outputs[0]!.text();

const browser = await chromium.launch();
const pct = (values: number[], p: number) => {
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[Math.min(sorted.length - 1, Math.floor((sorted.length * p) / 100))]!;
};
for (const arm of ["read", "pin"] as const) {
  const ms: number[] = [];
  const layouts: number[] = [];
  let pinnedOk = true;
  for (let run = 0; run < RUNS; run++) {
    const page = await browser.newPage();
    await page.setContent(`<!doctype html><body style="margin:0"></body>`);
    await page.addScriptTag({ content: script });
    const cdp = await page.context().newCDPSession(page);
    await cdp.send("Performance.enable");
    const count = async () =>
      (await cdp.send("Performance.getMetrics")).metrics.find((metric) => metric.name === "LayoutCount")!.value;
    const before = await count();
    const result = await page.evaluate(
      ([a, f]) => window.runBottomPin(a as "read" | "pin", f as number),
      [arm, FRAMES],
    );
    layouts.push(((await count()) - before) / FRAMES);
    ms.push(...result.ms);
    pinnedOk &&= result.pinnedOk;
    await page.close();
  }
  console.log(
    `${arm.padEnd(4)} ms/frame p50 ${pct(ms, 50).toFixed(3)} p95 ${pct(ms, 95).toFixed(3)} (n=${ms.length} frames)` +
      `  layouts/frame p50 ${pct(layouts, 50).toFixed(2)} (n=${RUNS} runs)  pin held at the bottom: ${pinnedOk}`,
  );
}
await browser.close();
