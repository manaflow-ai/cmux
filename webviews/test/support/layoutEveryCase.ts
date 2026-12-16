// l10n-allow-file: test names, not shipped UI.
// Every case of the layout-shift case space (src/agent-session/acpmux/sim/layoutCases.ts), played in
// Chromium through the chat simulator's page with motion on (browser/layoutCaseRunner.ts): each content
// kind (streaming text, tables, images, mermaid, code, math, RTL, emoji, very long tokens, subagents,
// compaction, empty, huge) crossed with each perturbation (resize, split, zoom, font and theme swaps, the
// reader parked while it streams, tab and workspace switches, wheel and resize bursts, reconnect replay,
// re-delivery), plus a width sweep. Every move over 1 px the reader's own act did not cause is a flag.
//
// Leo, 2026-11-22: "EVERY POSSIBLE CASE, NO MATTER HOW WILD". The gate is a ratchet on which cases shift:
// a case test/layout-every-case-baseline.json does not list must not flag at all, so a new shift fails now,
// and the list shrinks to empty as fixes land (a listed case that comes back clean is printed, to drop).
// It is not a ratchet on how many flags a listed case has; the listed counts are one run's, for reading.
//
// The page runs on the frames' own clock (support/frames120.ts `clock: "frames"`, browser/frameClock.ts
// `?clock=frames`), at 60 frames a second (`?fps=60`, the rate the runner's frame counts were written for):
// every frame is exactly one slot after the last, and the page's timers and `performance.now` move only with
// frames, so what a frame draws follows from how many frames came before it, not from how busy the host is.
// On real 60 Hz frames the counts moved run to run (huge/zoom flagged 24, 27 and 30 times, table/zoom 36,
// 41 and 44, in three runs of the same tree); layout-every-case-rerun-browser.test.ts holds them still.
// Leo, 2026-12-15: "make sure you have lots of virtual clock and optimized fast meaningful ci".
//
//   CMUX_BROWSER_TESTS=1 bun test test/layout-every-case-browser-1.test.ts   (one part; each plays every PARTS-th case)
//   LAYOUT_CASES=basic/none,table/resize   pick cases within the part (a prefix ending in / takes a content kind)
//   LAYOUT_CASES_OUT=FILE (or $FAST_CHECKS_OUT/layout-every-case-N.json) writes the part's results as JSON
//   LAYOUT_CASES_REPORT=1                  report only, never fail (to refresh the baseline)
//
// Why parts: all 256 runs (240 cases and 16 planted-jump controls) took 1397 s in one Chromium on an 8-core
// lane VM, past the runner's 900 s cap a file can declare (scripts/ci/run-webviews-tests.sh). So PARTS files
// (layout-every-case-browser-N.test.ts), each playing every PARTS-th case of layoutCases() and every
// PARTS-th planted-jump control. On the frames' clock a busy CPU mostly makes a part slower, not its flags
// different; what still runs on wall time (a lazily loaded module, a font) can land a few frames apart
// under load, which moved mermaid/zoom from 3 flags to 4 with four parts at once. Each part file calls requireBrowserLane itself, so the
// runner pools it with the browser files (a quarter of a shard's jobs), not the plain ones: as plain files all
// twelve started at once, each with its own dev server and Chrome, and ran a 96 GiB fleet runner out of memory.
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import { readFileSync, writeFileSync } from "node:fs";
import path from "node:path";
import type { Page } from "playwright";
import { CONTROL, layoutCases, type LayoutCaseResult } from "../../src/agent-session/acpmux/sim/layoutCases";
import { FramesUnsupported, open120Hz, type Frames120 } from "./frames120";
import { warmViteServer } from "./warmDevServer";

/** The parts the case space is split into; layout-every-case-browser-1..PARTS.test.ts each run one. */
export const PARTS = 12;

const PAGE = "/test/browser/chat-sim.html";
/** Frames a second on the frames' clock: the rate the runner's QUIET/MIN/MAX frame counts mean. */
const FPS = 60;

type CaseServer = { origin: string; close(): Promise<void> };

/** A dev server for the chat simulator's page, warmed. Each file optimizes its dependencies into its own
 *  cache: parts that started together in one `.vite-chat-sim` lost the files another part wrote there. */
async function caseServer(file: string): Promise<CaseServer> {
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "../..");
  const vite = await createServer({
    root: webviews,
    configFile: path.join(webviews, "vite.config.ts"),
    mode: "production",
    define: { "process.env.NODE_ENV": JSON.stringify("production") },
    cacheDir: path.join(webviews, `node_modules/.vite-${file.replace(/\.test\.ts$/, "")}`),
    server: { port: 0, host: "127.0.0.1", strictPort: false },
    logLevel: "error",
  });
  await vite.listen();
  await warmViteServer(vite, PAGE, { timeoutMs: 400_000 });
  const { port } = vite.httpServer!.address() as { port: number };
  return { origin: `http://127.0.0.1:${port}`, close: () => vite.close() };
}

/** The chat simulator's page in a fresh browser, drawn only on the frames' clock. */
async function openCasePage(origin: string, label: string): Promise<Frames120> {
  const frames = await open120Hz(`${origin}${PAGE}?clock=frames&fps=${FPS}`, {
    clock: "frames",
    frameMs: 1000 / FPS,
    viewport: { width: 1400, height: 1000 },
  });
  frames.page.on("pageerror", (error) => console.error(`${label} page: ${error.message}`));
  // A fresh browser fetches every module of the page again from the dev server: on a loaded runner that
  // took past Playwright's 30 s default once in nine loads, and past 120 s once with four parts beside it.
  await frames.page.waitForFunction(() => "__chatSim" in window && "__frameIdle" in window, undefined, {
    timeout: 240_000,
  });
  return frames;
}

const playCase = async (page: Page, id: string) =>
  (await page.evaluate(
    (id) => (window as unknown as { __chatSim: { runCase(id: string): Promise<unknown> } }).__chatSim.runCase(id),
    id,
  )) as LayoutCaseResult;

const flagLines = (result: LayoutCaseResult) =>
  result.flags.map((flag) => `step ${flag.step} ${flag.kind} ${flag.label} ${flag.px}px`);

/** False (and the file's tests skipped) where this Chrome cannot draw on the frames' clock, outside CI. */
async function framesClockHere(file: string): Promise<boolean> {
  try {
    await (await open120Hz("about:blank", { clock: "frames" })).close();
    return true;
  } catch (error) {
    if (!(error instanceof FramesUnsupported) || process.env.GITHUB_ACTIONS === "true") throw error;
    console.warn(`${file}: skipping, this Chrome draws no frames on the test's clock (set CMUX_CHROME_HEADLESS_SHELL)`);
    describe.skip("layout every case", () => test("no frames clock", () => {}));
    return false;
  }
}

/** Registers part `part`'s tests. The part file calls it inside its own requireBrowserLane: the CI runner
 *  (scripts/ci/run-webviews-tests.sh) pools a file as a browser file by that call in the file itself. */
export async function layoutEveryCase({ file, part }: { file: string; part: number }): Promise<void> {
  setDefaultTimeout(600_000);
  if (!(await framesClockHere(file))) return;
  const webviews = path.resolve(import.meta.dir, "../..");
  const baseline = JSON.parse(readFileSync(path.join(webviews, "test/layout-every-case-baseline.json"), "utf8")) as {
    flags: Record<string, number>;
  };
  let server: CaseServer | undefined;
  let frames: Frames120 | undefined;
  beforeAll(async () => {
    server = await caseServer(file);
    frames = await openCasePage(server.origin, "layout-every-case");
  });

  const picks = process.env.LAYOUT_CASES?.split(",").filter(Boolean);
  // Every PARTS-th case, and every PARTS-th planted-jump control apart from them, so each part has a control.
  const all = layoutCases();
  const mine = (list: typeof all) => list.filter((_, index) => index % PARTS === part - 1);
  const cases = [
    ...mine(all.filter((spec) => spec.perturbation !== CONTROL)),
    ...mine(all.filter((spec) => spec.perturbation === CONTROL)),
  ].filter(
    (spec) => !picks || picks.some((pick) => (pick.endsWith("/") ? spec.id.startsWith(pick) : spec.id === pick)),
  );
  const results: LayoutCaseResult[] = [];
  const out =
    process.env.LAYOUT_CASES_OUT ??
    (process.env.FAST_CHECKS_OUT
      ? path.join(process.env.FAST_CHECKS_OUT, `layout-every-case-${part}.json`)
      : undefined);
  afterAll(async () => {
    await frames?.close();
    await server?.close();
    const control = results.filter((result) => result.id.split("/")[1] === CONTROL);
    const real = results.filter((result) => !control.includes(result));
    const flagged = real.filter((result) => result.flags.length);
    const total = real.reduce((sum, result) => sum + result.flags.length, 0);
    console.log(
      `layout-every-case part ${part}/${PARTS}: ${real.length} cases run, ${flagged.length} flag a shift, ${total} flags in all, ` +
        `${results.filter((result) => result.error).length} errors; control: ` +
        `${control.filter((result) => result.flags.length).length}/${control.length} planted jumps caught`,
    );
    for (const result of results)
      console.log(
        `  ${result.id.padEnd(40)} steps ${String(result.steps).padStart(3)}  frames ${String(result.frames).padStart(5)}  flags ${String(result.flags.length).padStart(3)}  worst ${result.worst}px${result.error ? `  ERROR ${result.error}` : ""}`,
      );
    if (out)
      writeFileSync(
        out,
        JSON.stringify(
          {
            cases: real.length,
            flagged: flagged.length,
            total,
            control: control.map((result) => [result.id, result.flags.length]),
            results,
          },
          null,
          1,
        ),
      );
  });

  for (const spec of cases)
    test(`layout case ${spec.id}: no unprovoked shift over 1px unless its baseline lists one`, async () => {
      const result = await playCase(frames!.page, spec.id);
      results.push(result);
      const listed = spec.id in baseline.flags;
      const allowed = baseline.flags[spec.id] ?? 0;
      if (result.flags.length)
        console.log(
          `${spec.id}: ${result.flags.length} flags (baseline ${allowed}): ${flagLines(result).slice(0, 6).join("; ")}`,
        );
      if (listed && !result.flags.length)
        console.log(`${spec.id}: no shift now (baseline lists ${allowed}); drop it from the baseline`);
      if (process.env.LAYOUT_CASES_REPORT === "1") return;
      expect(result.error).toBeUndefined();
      // The control plants a jump: a detector that misses it would pass every other case blind.
      if (spec.perturbation === CONTROL) return expect(result.flags.length).toBeGreaterThan(0);
      // A listed case already shifts; one the baseline does not list must not.
      if (!listed) expect(flagLines(result)).toEqual([]);
    });
}

/**
 * Plays each of `ids` `runs` times, each run in a fresh browser, and fails a case whose runs flag differently
 * (layout-every-case-rerun-browser.test.ts): the same tree must give the same flags, step for step, so a
 * count in the baseline means something and a flag a change adds is the change's, not the frames'.
 */
export async function layoutEveryCaseRerun({ file, ids, runs }: { file: string; ids: string[]; runs: number }) {
  setDefaultTimeout(600_000);
  if (!(await framesClockHere(file))) return;
  let server: CaseServer | undefined;
  beforeAll(async () => {
    server = await caseServer(file);
  });
  afterAll(async () => {
    await server?.close();
  });
  for (const id of ids)
    test(`layout case ${id}: ${runs} runs of the same tree flag the same`, async () => {
      const played: { flags: string[]; frames: number }[] = [];
      let onFramesClock = true;
      for (let run = 0; run < runs; run += 1) {
        const frames = await openCasePage(server!.origin, `layout-every-case rerun ${id}`);
        try {
          const result = await playCase(frames.page, id);
          expect(result.error).toBeUndefined();
          played.push({ flags: flagLines(result), frames: result.frames });
          onFramesClock &&= await frames.page.evaluate(() => "__frameIdle" in window);
        } finally {
          await frames.close();
        }
      }
      console.log(
        `layout-every-case rerun ${id}: flags ${played.map((run) => run.flags.length).join(", ")}; ` +
          `frames ${played.map((run) => run.frames).join(", ")}`,
      );
      // The page drew on the frames' clock (frameClock.ts), not the host's.
      expect(onFramesClock).toBe(true);
      for (const run of played.slice(1)) expect(run).toEqual(played[0]!);
    });
}
