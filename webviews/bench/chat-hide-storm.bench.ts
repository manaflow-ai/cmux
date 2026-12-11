// A workspace-switch storm's cost in one chat page: each switch away hides the chat's page and each switch back shows it
// (CEF's hidden/visible flaps add more), and every hide ran the snapshot write (chatSnapshot/live.ts), which measured
// every element and cloned the whole transcript (Leo, 2026-11-30: "when i click around on different workspaces there's
// just a massive queue of lag"). This loads a long chat's painted page (bench/chat-switch.bench.ts DUMP_DOM=path), with
// only live.ts running on it, in real Chromium, then flaps it hidden and visible HIDES times GAP ms apart and reports the
// main-thread time of each hide (p50/p95/max), long tasks, and how many copies were written. `LIVE=path` measures
// another live.ts (an A/B: the same page, the same storm, one module changed). `LOAD=n` keeps n busy processes
// running for the whole storm (duress: a Mac with live agents on every core).
//   bun bench/chat-hide-storm.bench.ts PAGE.html [hides=60] [gap=80]
/// <reference types="bun" />
import { spawn, type ChildProcess } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { chromium } from "./browsers";

const PAGE = process.argv[2];
const HIDES = Number(process.argv[3] ?? 60);
const GAP = Number(process.argv[4] ?? 80);
const LOAD = Number(process.env.LOAD ?? 0);
if (!PAGE || !fs.existsSync(PAGE) || !Number.isInteger(HIDES) || HIDES < 2) {
  console.error("usage: bun bench/chat-hide-storm.bench.ts PAGE.html [hides=60] [gap=80]");
  process.exit(2);
}
const live = path.resolve(
  process.env.LIVE ?? path.join(import.meta.dir, "../src/agent-session/acpmux/chatSnapshot/live.ts"),
);
const out = fs.mkdtempSync(path.join(process.env.TMPDIR ?? os.tmpdir(), "hide-storm-"));
const entry = path.join(out, "entry.ts");
fs.writeFileSync(
  entry,
  `import * as live from ${JSON.stringify(live)};\n(window as unknown as { __live: typeof live }).__live = live;\n`,
);
const built = await Bun.build({
  entrypoints: [entry],
  target: "browser",
  format: "iife",
  minify: true,
});
if (!built.success) throw new Error(built.logs.join("\n"));
const bundle = await built.outputs[0]!.text();

const load: ChildProcess[] = [];
for (let i = 0; i < LOAD; i++) load.push(spawn(process.execPath, ["-e", "for(;;){}"], { stdio: "ignore" }));
const browser = await chromium.launch({ headless: true });
try {
  const page = await (await browser.newContext({ viewport: { width: 1200, height: 800 } })).newPage();
  await page.setContent(fs.readFileSync(PAGE, "utf8"), { waitUntil: "load" });
  await page.addScriptTag({ content: bundle });
  const result = await page.evaluate(
    async ({ hides, gap }) => {
      const live = (
        window as unknown as {
          __live: typeof import("../src/agent-session/acpmux/chatSnapshot/live");
        }
      ).__live;
      let state: "hidden" | "visible" = "visible";
      Object.defineProperty(document, "visibilityState", {
        configurable: true,
        get: () => state,
      });
      Object.defineProperty(document, "hidden", {
        configurable: true,
        get: () => state === "hidden",
      });
      const flip = (to: "hidden" | "visible") => {
        state = to;
        document.dispatchEvent(new Event("visibilitychange"));
      };
      let long = 0;
      let longMs = 0;
      new PerformanceObserver((list) => {
        for (const entry of list.getEntries()) {
          long += 1;
          longMs += entry.duration;
        }
      }).observe({ type: "longtask" });
      live.noteChatTheme("light");
      let writes = 0;
      const stop = live.watchChatSnapshot("chat", async () => {
        writes += 1;
        return { kept: true };
      });
      const hideMs: number[] = [];
      const wait = (ms: number) => new Promise<void>((resolve) => setTimeout(resolve, ms));
      for (let i = 0; i < hides; i++) {
        flip("visible");
        const at = performance.now();
        flip("hidden");
        hideMs.push(performance.now() - at);
        await wait(gap);
      }
      stop();
      const nodes = document.getElementById("root")?.getElementsByTagName("*").length ?? 0;
      return { hideMs, writes, long, longMs, nodes };
    },
    { hides: HIDES, gap: GAP },
  );
  const sorted = [...result.hideMs].sort((a, b) => a - b);
  const at = (q: number) => sorted[Math.min(sorted.length - 1, Math.floor(q * sorted.length))]!;
  const sum = result.hideMs.reduce((a, b) => a + b, 0);
  console.log(
    JSON.stringify({
      live: path.basename(live),
      load: LOAD,
      hides: HIDES,
      gap_ms: GAP,
      root_elements: result.nodes,
      hide_ms: {
        p50: +at(0.5).toFixed(2),
        p95: +at(0.95).toFixed(2),
        max: +sorted.at(-1)!.toFixed(2),
        total: +sum.toFixed(1),
      },
      copies_written: result.writes,
      long_tasks: result.long,
      long_ms: Math.round(result.longMs),
    }),
  );
} finally {
  await browser.close();
  for (const child of load) child.kill();
  fs.rmSync(out, { recursive: true, force: true });
}
