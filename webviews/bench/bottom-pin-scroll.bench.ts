// l10n-allow-file: benchmark output, not shipped UI.
// A stick-to-bottom panel (SubagentTranscript, the worktree setup log) beside a chat that streams too,
// while the reader scrolls the panel: between frames a row streams into each and the reader scrolls;
// in the frame another view writes the DOM in its own frame callback. Arms of the scroll handler:
//   read  scrollHeight - scrollTop - clientHeight in the scroll event (a forced layout per event)
//   pin   ui/bottomPin.ts: scrollTop against the range last read, the range read once a frame
// Per frame: ms from the scroll event to the frame's layout done; layouts and layout ms per frame (CDP
// LayoutCount, LayoutDuration, per run);
// frames where the pin was wrong (pinned while scrolled up, or not while at the bottom). Prints p50/p95
// over every frame of RUNS runs (n frames). Served cross-origin isolated, so the clock reads to 5 us.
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
  const layoutMs: number[] = [];
  let wrong = 0;
  const parts: Record<string, number[]> = {};
  for (let run = 0; run < RUNS; run++) {
    const page = await browser.newPage();
    await page.route("http://localhost:9/", (route) =>
      route.fulfill({
        contentType: "text/html",
        headers: { "Cross-Origin-Opener-Policy": "same-origin", "Cross-Origin-Embedder-Policy": "require-corp" },
        body: `<!doctype html><body style="margin:0"></body>`,
      }),
    );
    await page.goto("http://localhost:9/");
    await page.addScriptTag({ content: script });
    const cdp = await page.context().newCDPSession(page);
    await cdp.send("Performance.enable");
    const metric = async (name: string) =>
      (await cdp.send("Performance.getMetrics")).metrics.find((m) => m.name === name)!.value;
    const before = await metric("LayoutCount");
    const layoutBefore = await metric("LayoutDuration");
    const result = await page.evaluate(
      ([a, f]) => window.runBottomPin(a as "read" | "pin", f as number),
      [arm, FRAMES],
    );
    layouts.push(((await metric("LayoutCount")) - before) / FRAMES);
    layoutMs.push((((await metric("LayoutDuration")) - layoutBefore) * 1000) / FRAMES);
    ms.push(...result.ms);
    wrong += result.wrong;
    for (const [name, values] of Object.entries(result.parts)) (parts[name] ??= []).push(...values);
    await page.close();
  }
  console.log(
    `${arm.padEnd(4)} ms/frame p50 ${pct(ms, 50).toFixed(3)} p95 ${pct(ms, 95).toFixed(3)} (n=${ms.length} frames)` +
      `  layouts/frame p50 ${pct(layouts, 50).toFixed(2)} p95 ${pct(layouts, 95).toFixed(2)}` +
      `  layout ms/frame p50 ${pct(layoutMs, 50).toFixed(3)} p95 ${pct(layoutMs, 95).toFixed(3)} (n=${RUNS} runs)  wrong pin: ${wrong} frames`,
  );
  for (const [name, values] of Object.entries(parts))
    if (values.length)
      console.log(
        `  ${name.padEnd(9)} ms p50 ${pct(values, 50).toFixed(3)} p95 ${pct(values, 95).toFixed(3)} (n=${values.length})`,
      );
}
await browser.close();
