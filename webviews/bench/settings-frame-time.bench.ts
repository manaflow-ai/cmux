// l10n-allow-file: benchmark output, not shipped UI.
// Settings frame time on Chromium, a production build (React Compiler, minified) of
// test/browser/settings-frame-time.html: the real page over the in-memory mock host.
//   switch   ms from a category click to its frame painted, over every category in the list (p50, p95, max, worst 3);
//   scroll   main-thread ms per frame while each section scrolls 24 px a frame (p50, p95, share over 8.3 ms, 120 Hz);
//   split    main-thread ms per switch spent in script, style recalc and layout (CDP Performance metrics);
//   dwell    main-thread ms per second and frames held up while the page sits on Appearance and General (DWELL);
//   toggle   ms from a switch's click to its frame painted (p50, p95; two painted frames are its floor).
// LOAD=perSecond,rooms (default 10,200) runs each pass again while the host pushes its lists that
// often with that many rooms (a busy app); CPU=N (default 4) slows the page's CPU N times.
//   bun bench/settings-frame-time.bench.ts
/// <reference types="bun" />
import type { Page } from "playwright";
import { chromium } from "./browsers";
import { gotoBenchPage, requireProductionReact, serveBenchPage } from "./support/benchPage";
import { installPaintedFrames } from "../test/support/paintedFrames";

declare global {
  interface Window {
    benchReady: boolean;
    benchHostLoad(perSecond: number, rooms: number): void;
  }
}

const CPU = Number(process.env.CPU ?? 4);
const [LOAD_RATE, LOAD_ROOMS] = (process.env.LOAD ?? "10,200").split(",").map(Number);
const SCROLL_SECTIONS = (process.env.SECTIONS ?? "general,appearance,agents,terminal,sidebar").split(",");
const SCROLL_FRAMES = Number(process.env.FRAMES ?? 90);
const ROUNDS = Number(process.env.ROUNDS ?? 2);
const BUDGET = 1000 / 120;
// The sections a dwell pass stays on, and for how long: main-thread busy time and frames over budget
// while nothing is touched (idle: the page's own work; loaded: what each host push costs it).
const DWELL_SECTIONS = (process.env.DWELL ?? "appearance,general").split(",").filter(Boolean);
const DWELL_MS = Number(process.env.DWELL_MS ?? 3000);
// PROFILE=1: an unminified production build, and one more round of switches under the CPU profiler,
// printed as the top self time by function and by source file.
const PROFILE = process.env.PROFILE === "1";
// SELECTORS=1: one more round of switches traced with Chromium's selector stats, printed as the
// selectors that cost the most style recalc time.
const SELECTORS = process.env.SELECTORS === "1";
// PROFILE_SECTIONS=appearance,general: profile and trace only switches to these (default every one).
const PROFILE_SECTIONS = process.env.PROFILE_SECTIONS?.split(",").map((id) => `#/settings/${id}`);

const pct = (values: number[], p: number) => {
  if (!values.length) return 0;
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[Math.min(sorted.length - 1, Math.floor(p * sorted.length))]!;
};
const f = (n: number) => n.toFixed(1);

/** ms from `drive` (in a frame's callbacks) until the frame after it has painted. */
function timedFrame(page: Page, drive: string, arg: string) {
  return page.evaluate(
    ({ drive, arg }) =>
      new Promise<number>((resolve) => {
        requestAnimationFrame(() => {
          const started = performance.now();
          if (drive === "hash") location.hash = arg;
          else document.querySelectorAll<HTMLElement>(arg)[0]?.click();
          // Wait until the page has committed and painted: two painted frames after the change.
          void window
            .cmuxPaintFrame()
            .then(() => window.cmuxPaintFrame().then(() => resolve(performance.now() - started)));
        });
      }),
    { drive, arg },
  );
}

function scrollPass(page: Page, frames: number, step: number) {
  return page.evaluate(
    ({ frames, step }) =>
      new Promise<number[]>((resolve) => {
        const scroller = document.querySelector<HTMLElement>("main.content")!;
        scroller.scrollTop = 0;
        const work: number[] = [];
        let started = 0;
        let frame = 0;
        window.cmuxAfterPaint(
          () => {
            if (frame > 1) work.push(performance.now() - started);
            if (frame <= frames) return true;
            resolve(work);
            return false;
          },
          () => {
            frame++;
            started = performance.now();
            scroller.scrollTop += step;
          },
        );
      }),
    { frames, step },
  );
}

async function settle(page: Page) {
  for (let i = 0; i < 6; i++) await page.evaluate(() => window.cmuxPaintFrame());
}

type Cdp = Awaited<ReturnType<import("playwright").BrowserContext["newCDPSession"]>>;
const SPLIT = ["ScriptDuration", "RecalcStyleDuration", "LayoutDuration", "TaskDuration"] as const;

/** The page's cumulative main-thread seconds by kind (CDP Performance metrics). */
async function metrics(cdp: Cdp): Promise<Record<string, number>> {
  const { metrics } = await cdp.send("Performance.getMetrics");
  return Object.fromEntries(metrics.map((m: { name: string; value: number }) => [m.name, m.value]));
}

type ProfileNode = { id: number; callFrame: { functionName: string; url: string; lineNumber: number } };

/** One round of every switch under the CPU profiler: the top self time by function and by file. */
async function profileSwitches(page: Page, cdp: Cdp, sections: string[], label: string) {
  await cdp.send("Profiler.enable");
  await cdp.send("Profiler.setSamplingInterval", { interval: 100 });
  await cdp.send("Profiler.start");
  for (const section of sections) {
    await timedFrame(page, "hash", section);
    await settle(page);
  }
  const { profile } = (await cdp.send("Profiler.stop")) as {
    profile: { nodes: ProfileNode[]; samples?: number[]; timeDeltas?: number[] };
  };
  const byId = new Map(profile.nodes.map((node) => [node.id, node]));
  const byFunction = new Map<string, number>();
  const byFile = new Map<string, number>();
  (profile.samples ?? []).forEach((id, index) => {
    const frame = byId.get(id)?.callFrame;
    if (!frame || ["(idle)", "(program)", "(root)"].includes(frame.functionName)) return;
    const ms = (profile.timeDeltas?.[index + 1] ?? 0) / 1000;
    const file = frame.url.replace(/^.*\/(assets|src|node_modules)\//, "$1/") || "(native)";
    const name = `${frame.functionName || "(anonymous)"} ${file}:${frame.lineNumber + 1}`;
    byFunction.set(name, (byFunction.get(name) ?? 0) + ms);
    byFile.set(file, (byFile.get(file) ?? 0) + ms);
  });
  const top = (map: Map<string, number>, n: number) =>
    [...map]
      .sort((a, b) => b[1] - a[1])
      .slice(0, n)
      .map(([k, ms]) => `  ${(ms / sections.length).toFixed(2)}ms/switch ${k}`);
  console.log(`settings-frame-time ${label} profile self time by function:\n${top(byFunction, 30).join("\n")}`);
  console.log(`settings-frame-time ${label} profile self time by file:\n${top(byFile, 15).join("\n")}`);
}

type SelectorTiming = { selector: string; "elapsed (us)": number; match_attempts: number; match_count: number };

/** One round of every switch traced with Chromium's selector stats: the costliest selectors. */
async function selectorSwitches(page: Page, sections: string[], label: string) {
  const browser = page.context().browser()!;
  await browser.startTracing(page, { categories: ["disabled-by-default-blink.debug", "devtools.timeline"] });
  for (const section of sections) {
    await timedFrame(page, "hash", section);
    await settle(page);
  }
  const trace = JSON.parse((await browser.stopTracing()).toString()) as {
    traceEvents: Array<{ name: string; args?: { selector_stats?: { selector_timings?: SelectorTiming[] } } }>;
  };
  const totals = new Map<string, { us: number; attempts: number; matches: number }>();
  for (const event of trace.traceEvents) {
    for (const timing of event.args?.selector_stats?.selector_timings ?? []) {
      const total = totals.get(timing.selector) ?? { us: 0, attempts: 0, matches: 0 };
      total.us += timing["elapsed (us)"];
      total.attempts += timing.match_attempts;
      total.matches += timing.match_count;
      totals.set(timing.selector, total);
    }
  }
  const all = [...totals.values()].reduce((sum, t) => sum + t.us, 0);
  const top = [...totals]
    .sort((a, b) => b[1].us - a[1].us)
    .slice(0, 40)
    .map(
      ([selector, t]) =>
        `  ${(t.us / 1000 / sections.length).toFixed(3)}ms/switch attempts=${Math.round(t.attempts / sections.length)} ` +
        `matches=${Math.round(t.matches / sections.length)} ${selector.slice(0, 220)}`,
    );
  console.log(
    `settings-frame-time ${label} selectors: ${totals.size} selectors, ${(all / 1000 / sections.length).toFixed(2)}ms/switch in all; costliest:\n${top.join("\n")}`,
  );
}

/** Frame intervals (ms) while the page sits for `ms` with nothing driven. */
function dwellFrames(page: Page, ms: number) {
  return page.evaluate(
    (ms) =>
      new Promise<number[]>((resolve) => {
        const gaps: number[] = [];
        const until = performance.now() + ms;
        let last = 0;
        const tick = (now: number) => {
          if (last) gaps.push(now - last);
          last = now;
          if (now < until) requestAnimationFrame(tick);
          else resolve(gaps);
        };
        requestAnimationFrame(tick);
      }),
    ms,
  );
}

async function dwell(page: Page, cdp: Cdp, label: string) {
  for (const section of DWELL_SECTIONS) {
    await timedFrame(page, "hash", `#/settings/${section}`);
    await settle(page);
    const before = await metrics(cdp);
    const gaps = await dwellFrames(page, DWELL_MS);
    const after = await metrics(cdp);
    const seconds = DWELL_MS / 1000;
    const busy = (k: string) => f((((after[k] ?? 0) - (before[k] ?? 0)) * 1000) / seconds);
    // A frame interval past two 60 Hz frames is a frame the page itself held up (headless draws at 60 Hz).
    const long = gaps.filter((gap) => gap > 1000 / 60 + BUDGET).length;
    console.log(
      `settings-frame-time ${label} dwell ${section} busy=${busy("TaskDuration")}ms/s script=${busy("ScriptDuration")}ms/s ` +
        `style=${busy("RecalcStyleDuration")}ms/s layout=${busy("LayoutDuration")}ms/s heldFrames=${long}/${gaps.length} ` +
        `maxGap=${f(Math.max(0, ...gaps))}ms`,
    );
  }
}

async function run(page: Page, cdp: Cdp, label: string) {
  const sections = await page.evaluate(() =>
    [...document.querySelectorAll<HTMLAnchorElement>("nav a[href*='/settings/']")]
      .map((a) => a.getAttribute("href")!.replace(/^.*#/, "#"))
      .filter((href, at, all) => all.indexOf(href) === at),
  );
  const switches: Array<{ section: string; ms: number }> = [];
  // Main-thread ms per switch by kind (script, style, layout, all tasks), over the measured rounds.
  const split: Record<string, number> = Object.fromEntries(SPLIT.map((k) => [k, 0]));
  for (let round = 0; round < ROUNDS; round++) {
    for (const section of sections) {
      const before = await metrics(cdp);
      const ms = await timedFrame(page, "hash", section);
      const after = await metrics(cdp);
      if (round > 0 || ROUNDS === 1) {
        switches.push({ section, ms });
        for (const k of SPLIT) split[k]! += ((after[k] ?? 0) - (before[k] ?? 0)) * 1000;
      }
      await settle(page);
    }
  }
  const switchMs = switches.map((s) => s.ms);
  const worst = [...switches].sort((a, b) => b.ms - a.ms).slice(0, 3);
  console.log(
    `settings-frame-time ${label} switch n=${switchMs.length} p50=${f(pct(switchMs, 0.5))}ms ` +
      `p95=${f(pct(switchMs, 0.95))}ms max=${f(Math.max(...switchMs))}ms worst=${worst
        .map((w) => `${w.section.replace("#/settings/", "")}:${f(w.ms)}`)
        .join(",")}`,
  );
  // Each traced switch comes from General, so it mounts the whole section as a click on it would.
  const traced = (PROFILE_SECTIONS ?? sections).flatMap((section) => ["#/settings/general", section]);
  await dwell(page, cdp, label);
  if (PROFILE) await profileSwitches(page, cdp, traced, label);
  if (SELECTORS) await selectorSwitches(page, traced, label);
  const per = (k: string) => f(split[k]! / Math.max(1, switches.length));
  console.log(
    `settings-frame-time ${label} switch-split per switch: script=${per("ScriptDuration")}ms ` +
      `style=${per("RecalcStyleDuration")}ms layout=${per("LayoutDuration")}ms tasks=${per("TaskDuration")}ms`,
  );
  const allScroll: number[] = [];
  for (const section of SCROLL_SECTIONS) {
    await timedFrame(page, "hash", `#/settings/${section}`);
    await settle(page);
    const work = await scrollPass(page, SCROLL_FRAMES, 24);
    allScroll.push(...work);
    const over = work.filter((ms) => ms > BUDGET).length / Math.max(1, work.length);
    console.log(
      `settings-frame-time ${label} scroll ${section} p50=${f(pct(work, 0.5))}ms p95=${f(pct(work, 0.95))}ms ` +
        `over8.3=${Math.round(over * 100)}%`,
    );
  }
  const overAll = allScroll.filter((ms) => ms > BUDGET).length / Math.max(1, allScroll.length);
  console.log(
    `settings-frame-time ${label} scroll all p50=${f(pct(allScroll, 0.5))}ms p95=${f(pct(allScroll, 0.95))}ms over8.3=${Math.round(overAll * 100)}%`,
  );
  await timedFrame(page, "hash", "#/settings/general");
  await settle(page);
  const toggles: number[] = [];
  for (let i = 0; i < 20; i++) {
    toggles.push(await timedFrame(page, "click", "main.content [role='switch']:not([disabled])"));
    await settle(page);
  }
  console.log(`settings-frame-time ${label} toggle p50=${f(pct(toggles, 0.5))}ms p95=${f(pct(toggles, 0.95))}ms`);
}

const browser = await chromium.launch({ headless: true });
const served = await serveBenchPage("/test/browser/settings-frame-time.html", { unminified: PROFILE });
try {
  const context = await browser.newContext({ viewport: { width: 1200, height: 800 } });
  const page = await context.newPage();
  const errors: string[] = [];
  page.on("pageerror", (error) => errors.push(String(error)));
  await installPaintedFrames(page);
  await gotoBenchPage(page, served);
  await requireProductionReact(page, { dev: served.dev });
  await page.waitForFunction(() => window.benchReady === true && !!document.querySelector("main.content"));
  const cdp = await context.newCDPSession(page);
  await cdp.send("Performance.enable");
  if (CPU > 1) await cdp.send("Emulation.setCPUThrottlingRate", { rate: CPU });
  await settle(page);
  await run(page, cdp, `cpu=${CPU}x idle`);
  await page.evaluate(([rate, rooms]) => window.benchHostLoad(rate!, rooms!), [LOAD_RATE, LOAD_ROOMS]);
  await run(page, cdp, `cpu=${CPU}x load=${LOAD_RATE}/s,${LOAD_ROOMS}rooms`);
  await page.evaluate(() => window.benchHostLoad(0, 0));
  if (errors.length) console.log(`page errors: ${errors.slice(0, 3).join(" | ")}`);
  await context.close();
} finally {
  await browser.close();
  await served.close();
}
