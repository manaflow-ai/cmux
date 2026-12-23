// l10n-allow-file: bench output.
// What the app's Metal rows cost the page's main thread in a real browser (src/agent-session/acpmux/metalRows,
// test/browser/metal-rows.harness.tsx): a chat of about 1,000 and 10,000 transcript rows, folded and with every turn
// open, then a reply streamed into it, without the app asking for the rows, asking for them with a reply's source, and
// asking for them with its Markdown as drawn (`page md`). `page md, bare`: the page has let go of its own rows by then, as a
// hidden page does (transcript/useHiddenRelease.ts): what the rows under the app's cost it while they stay. `page md, covered`:
// the app alone draws the transcript, and the page's rows take a streaming reply on a slow beat (metalRows/useCoveredRows.ts).
//   open     the tasks from the ask until the app has the whole list;
//   stream   the tasks while the reply streams (its commits and layout are the page's in both arms).
// `task` is every task of the page's main thread (Chromium trace); `own` the source's own code in the tasks it ran in.
// The bar: no task over 4 ms that the page does not run without it.
//   bun bench/metal-rows-page.bench.ts [turns=160,1600] [--dev] [--profile]
// `--profile` says where the source's time went in each of its tasks over 4 ms.
/// <reference types="bun" />
import type { CDPSession } from "playwright";
import type { MetalRowsPage } from "../test/browser/metal-rows.harness";
import { chromium } from "./browsers";
import { benchPositionals, gotoBenchPage, requireProductionReact, serveBenchPage } from "./support/benchPage";

const TURNS = (benchPositionals()[0] ?? "160,1600").split(",").map(Number);
const CHUNKS = 200;
const EVERY_MS = 40;
type Event = { name: string; ph: string; ts: number; dur?: number; pid: number; tid: number; args?: { name?: string } };
type Page = { __metalRows: MetalRowsPage };

/// The main-thread tasks, ms, while `work` runs.
async function tasks(cdp: CDPSession, work: () => Promise<void>): Promise<number[]> {
  const events: Event[] = [];
  const collect = ({ value }: { value: unknown[] }) => events.push(...(value as Event[]));
  cdp.on("Tracing.dataCollected", collect);
  await cdp.send("Tracing.start", {
    transferMode: "ReportEvents",
    traceConfig: { includedCategories: ["toplevel", "disabled-by-default-devtools.timeline", "__metadata"] },
  });
  await work();
  const done = new Promise((resolve) => cdp.once("Tracing.tracingComplete", resolve));
  await cdp.send("Tracing.end");
  await done;
  cdp.off("Tracing.dataCollected", collect);
  const mains = new Set(
    events.filter((e) => e.name === "thread_name" && e.args?.name === "CrRendererMain").map((e) => `${e.pid}:${e.tid}`),
  );
  const ran = events.filter((e) => e.ph === "X" && mains.has(`${e.pid}:${e.tid}`));
  const named = (name: string) => ran.filter((e) => e.name === name).map((e) => (e.dur ?? 0) / 1000);
  const run = named("ThreadControllerImpl::RunTask");
  return run.length ? run : named("RunTask");
}

type Profile = {
  nodes: { id: number; callFrame: { functionName: string; url: string; lineNumber: number }; children?: number[] }[];
  samples: number[];
  timeDeltas: number[];
};
const profiles = process.argv.includes("--profile");

/// Each stretch of `profile` over 4 ms inside the source's own code, by the functions it was spent in.
function stretches({ nodes, samples, timeDeltas }: Profile): string[] {
  const parent = new Map(nodes.flatMap((node) => (node.children ?? []).map((child) => [child, node.id] as const)));
  const frame = new Map(nodes.map((node) => [node.id, node.callFrame]));
  const inside = (id: number) => {
    for (let at: number | undefined = id; at !== undefined; at = parent.get(at))
      if (frame.get(at)!.functionName === "metalRowsOwn") return true;
    return false;
  };
  const out: string[] = [];
  let spent = new Map<string, number>();
  const close = () => {
    const ms = [...spent.values()].reduce((a, b) => a + b, 0);
    const most = [...spent].sort((a, b) => b[1] - a[1]).slice(0, 10);
    if (ms > 4) out.push(`${ms.toFixed(1)} ms: ${most.map(([name, part]) => `${name} ${part.toFixed(1)}`).join(", ")}`);
    spent = new Map();
  };
  samples.forEach((id, at) => {
    const { functionName, url, lineNumber } = frame.get(id)!;
    const collects = functionName === "(garbage collector)";
    if (!inside(id) && !(collects && spent.size)) return close();
    const name = collects
      ? "gc"
      : `${functionName || "anonymous"} ${url.split("/").at(-1)?.split("?")[0]}:${lineNumber + 1}`;
    spent.set(name, (spent.get(name) ?? 0) + (timeDeltas[at + 1] ?? 0) / 1000);
  });
  close();
  return out;
}

const line = (all: number[]) => {
  const ms = all.filter((one) => one >= 0.05).sort((a, b) => a - b);
  const at = (part: number) => (ms[Math.min(ms.length - 1, Math.floor(ms.length * part))] ?? 0).toFixed(2);
  const over = ms.filter((one) => one > 4);
  return (
    `${ms.length} tasks, ${ms.reduce((a, b) => a + b, 0).toFixed(0)} ms, p50 ${at(0.5)} p95 ${at(0.95)} max ${at(1)} ms, ` +
    `${over.length} over 4 ms (${over
      .slice(-6)
      .map((one) => one.toFixed(1))
      .join(", ")})`
  );
};

// A profile is read by its functions' names, which a minified page has none of.
const served = await serveBenchPage("/test/browser/metal-rows.html", { unminified: profiles });
const browser = await chromium.launch({ headless: true });
try {
  for (const turns of TURNS)
    for (const everyTurn of [false, true])
      for (const arm of ["", "page", "page md", "page md, bare", "page md, covered"]) {
        const asks = arm.replace(/, .*/, "");
        const page = await browser.newPage({ viewport: { width: 900, height: 700 } });
        await gotoBenchPage(page, served);
        await requireProductionReact(page, { dev: served.dev });
        await page.waitForFunction(() => "__metalRows" in window, null, { timeout: 60_000 });
        const rows = await page.evaluate(
          ([turns, everyTurn, chunks]) =>
            (window as unknown as Page).__metalRows.open(turns as number, everyTurn as boolean, chunks as number),
          [turns, everyTurn, CHUNKS],
        );
        await page.locator(".acpmux-row").first().waitFor();
        // fixed-wait: the page's own first work ends before the ask is measured.
        await page.waitForTimeout(3_000);
        const cdp = await page.context().newCDPSession(page);
        const name = `${rows} rows, ${everyTurn ? "every turn open" : "turns folded"}, ${arm || "rows not asked"}`;
        const take = () => page.evaluate(() => (window as unknown as Page).__metalRows.take());
        if (asks) {
          if (profiles) {
            await cdp.send("Profiler.enable");
            await cdp.send("Profiler.setSamplingInterval", { interval: 100 });
            await cdp.send("Profiler.start");
          }
          const open = await tasks(cdp, () =>
            page.evaluate((asks) => (window as unknown as Page).__metalRows.ask(asks), asks),
          );
          if (profiles) {
            const { profile } = (await cdp.send("Profiler.stop")) as unknown as { profile: Profile };
            for (const one of stretches(profile)) console.log(`${name}: open profile: ${one}`);
          }
          const app = await take();
          console.log(`${name}: open: ${line(open)}`);
          console.log(
            `${name}: open own: ${line(app.own)}; ${app.rows} drawn rows, ${app.posts} posts, ${app.bytes >> 10} KB`,
          );
        }
        if (arm.endsWith("covered"))
          await page.evaluate(() => {
            document.documentElement.dataset.metalTranscript = "solo";
          });
        if (arm.endsWith("bare")) {
          await page.evaluate(() => {
            Object.defineProperty(document, "visibilityState", { get: () => "hidden" });
            document.dispatchEvent(new Event("visibilitychange"));
          });
          await page.locator(".acpmux-row").first().waitFor({ state: "detached" });
        }
        if (asks && profiles) await cdp.send("Profiler.start");
        const stream = await tasks(cdp, () =>
          page.evaluate((every) => (window as unknown as Page).__metalRows.stream(every), EVERY_MS),
        );
        if (asks && profiles) {
          const { profile } = (await cdp.send("Profiler.stop")) as unknown as { profile: Profile };
          for (const one of stretches(profile)) console.log(`${name}: stream profile: ${one}`);
        }
        const app = await take();
        console.log(`${name}: stream: ${line(stream)}`);
        if (asks)
          console.log(`${name}: stream own: ${line(app.own)}; ${app.posts} posts, ${app.bytes / CHUNKS} bytes a chunk`);
        await page.close();
      }
} finally {
  await browser.close();
  await served.close();
}
