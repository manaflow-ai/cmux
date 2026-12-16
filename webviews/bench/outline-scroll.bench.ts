// l10n-allow-file: benchmark output, not shipped UI.
// The Markdown file pane's outline list scrolled a step a frame (EVENTS scroll events, down then up):
//   commits   React commits of the outline (MarkdownOutlineRail, under a Profiler) per EVENTS scroll events
//   ms/frame  the outline's React render time between frames (Profiler actualDuration), p50/p95
// OUTLINE_MODULE: the MarkdownFilePane.tsx to measure (default this checkout's), e.g. a copy from the base.
//   bun bench/outline-scroll.bench.ts [events] [runs]   (default 120 5)
/// <reference types="bun" />
import { resolve } from "node:path";
import { chromium } from "./browsers";

const [eventsArg, runsArg] = process.argv.slice(2).map(Number);
const EVENTS = eventsArg || 120;
const RUNS = runsArg || 5;
const swap = process.env.OUTLINE_MODULE;
const target = resolve(swap ?? `${import.meta.dir}/../src/pages/files/MarkdownFilePane.tsx`);

const built = await Bun.build({
  entrypoints: [`${import.meta.dir}/outline-scroll.page.tsx`],
  minify: true,
  plugins: swap
    ? [
        {
          name: "outline-under-test",
          setup(build) {
            build.onResolve({ filter: /\/pages\/files\/MarkdownFilePane$/ }, () => ({ path: target }));
          },
        },
      ]
    : [],
});
if (!built.success) throw new Error(built.logs.join("\n"));
const script = await built.outputs.find((output) => output.path.endsWith(".js"))!.text();

const browser = await chromium.launch();
const pct = (values: number[], p: number) => {
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[Math.min(sorted.length - 1, Math.floor((sorted.length * p) / 100))]!;
};
const commits: number[] = [];
const ms: number[] = [];
for (let run = 0; run < RUNS; run++) {
  const page = await browser.newPage();
  await page.setContent(`<!doctype html><body style="margin:0"></body>`);
  await page.addScriptTag({ content: script });
  await page.waitForFunction(() => document.querySelector(".fv-outline-list"));
  const result = await page.evaluate((events) => window.runOutlineScroll(events), EVENTS);
  commits.push(result.commits);
  ms.push(...result.ms);
  await page.close();
}
await browser.close();
console.log(
  `outline scroll (${target.split("/").pop()}): commits per ${EVENTS} scroll events p50 ${pct(commits, 50)} p95 ${pct(commits, 95)} (n=${RUNS} runs)` +
    `  render ms/frame p50 ${pct(ms, 50).toFixed(3)} p95 ${pct(ms, 95).toFixed(3)} (n=${ms.length} frames)`,
);
