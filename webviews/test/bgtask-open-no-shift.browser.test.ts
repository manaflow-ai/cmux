// cmux-web-test-timeout: 600
// l10n-allow-file: test fixture commands and output, not shipped UI.
// A background task's note opened before acpmux's registry answered (a busy daemon: the click's
// hold ran out, BackgroundTaskNote.tsx OPEN_HOLD_MS) moves nothing on screen when its output lands.
// Leo, 2026-12-09, on a note that opened to a loose column of words beside "Exit code 2" and then
// reflowed into the Shell card: "what the hell loading happened here … like the laoded is good but
// idk", and "prevent layout shifts on all manner of completions".
//
// Per case it opens the note with the registry held, waits for the opened card to rest, then lets the
// registry answer and reads every painted frame until the view rests again: the row under the note,
// the card's last line (the harness's words and Open in terminal) and the card's height. It logs
// `BGTASK-OPEN-NO-SHIFT {...}` with each run's largest move, and asserts none past the motion
// contract's slack (motionContract.ts `SLACK_PX`). Cases: a long output (past the eight-line box) and
// a short one; an exit code the event carried and one only the registry knows. RUNS runs each.
//
// Rerun: cmux-ci test --setup playwright -- \
//   'cd webviews && CMUX_BROWSER_TESTS=1 bun test test/bgtask-open-no-shift.browser.test.ts'
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit, type Browser, type BrowserType, type Page } from "playwright";
import type { Plugin } from "vite";
import { SLACK_PX } from "../src/layout/motionContract";
import { installPaintedFrames } from "./support/paintedFrames";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

const PAGE = "/__bgtask-open-no-shift.html";
const HARNESS = "/__bgtask-open-no-shift.harness.js";
const RUNS = Number(process.env.BGTASK_SHIFT_RUNS ?? 5);
/// Set to report without asserting (the before half of the PR's numbers, run on the base's files).
const REPORT_ONLY = process.env.BGTASK_SHIFT_REPORT_ONLY === "1";

/// One note in a chat-wide column, a row under it, and a registry that answers when told.
const HARNESS_SOURCE = `
import { createElement as h } from "react";
import { flushSync } from "react-dom";
import { createRoot } from "react-dom/client";
import { BackgroundTaskNote } from "/src/agent-session/acpmux/conversation/BackgroundTaskNote.tsx";
import { BackgroundTaskOutputContext } from "/src/agent-session/acpmux/conversation/backgroundTaskOutput.ts";
import "/src/pages/shared/desktop.css";
import "/src/agent-session/shared/styles.css";
import "/src/agent-session/acpmux/styles.css";
import "/src/agent-session/acpmux/conversation/conversation.css";

const root = document.getElementById("root");
document.body.style.margin = "0";
Object.assign(root.style, { width: "760px", padding: "16px" });
const view = createRoot(root);
let run = 0;
let answer;
const bytes = (text) => btoa(String.fromCharCode(...new TextEncoder().encode(text)));
window.__bg = {
  show({ lines, exitKnown }) {
    run += 1;
    const id = "bg-" + run;
    const output = Array.from({ length: lines }, (_, i) => "line " + (i + 1) + " of what the task printed").join("\\n") + "\\n";
    let release;
    const held = new Promise((resolve) => (release = resolve));
    answer = () => release();
    const reader = {
      sessionId: "s-" + run,
      source: {
        listProcesses: async () => {
          await held;
          return { processes: [{ id: "p-" + run, toolCallId: id, harness: "claude", state: "exited", exitCode: 2 }] };
        },
        tailProcess: async () => ({ data: bytes(output), fromByte: 0 }),
      },
    };
    const task = {
      toolCallId: id,
      command: "",
      state: "failed",
      summary: 'Background command "until ssh host grep -q done /tmp/log; do sleep 15; done; ssh host tail -40 /tmp/log" failed with exit code 2',
      ...(exitKnown ? { exitCode: 2 } : {}),
    };
    // Committed before show() returns, so the click that follows finds this run's note.
    flushSync(() => view.render(
      h("div", { className: "acpmux-scroll", style: { overflow: "visible" } },
        h("div", { key: id, className: "cv-turn" },
          h(BackgroundTaskOutputContext.Provider, { value: reader }, h(BackgroundTaskNote, { task })),
          h("p", { className: "next-row", style: { margin: "8px 0", height: "40px" } }, "The reply under the call."),
        ),
      ),
    ));
  },
  answer() {
    answer?.();
  },
};
`;

const harnessPlugin = (): Plugin => ({
  name: "bgtask-open-no-shift-harness",
  resolveId: (id) => (id === HARNESS ? HARNESS : undefined),
  load: (id) => (id === HARNESS ? HARNESS_SOURCE : undefined),
  configureServer(server) {
    server.middlewares.use(async (request, response, next) => {
      if (request.url?.split("?")[0] !== PAGE) return next();
      const html = await server.transformIndexHtml(
        PAGE,
        `<!doctype html><html lang="en"><head><meta charset="UTF-8" /><title>bgtask open no shift</title></head>` +
          `<body><div id="root"></div><script type="module" src="${HARNESS}"></script></body></html>`,
      );
      response.setHeader("Content-Type", "text/html");
      response.end(html);
    });
  },
});

type Frame = { next: number; foot: number; card: number; exit: number };

await requireBrowserLane("bgtask-open-no-shift.browser.test.ts", async () => {
  setDefaultTimeout(120_000);
  const engines: [string, BrowserType][] = [];
  for (const engine of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as [string, BrowserType][]) {
    try {
      await (await engine[1].launch({ headless: true, timeout: 30_000 })).close();
      engines.push(engine);
    } catch {
      console.warn(`bgtask-open-no-shift: skipping ${engine[0]} (run \`bunx playwright install ${engine[0]}\`)`);
    }
  }
  if (engines.length === 0) {
    describe.skip("an early-opened background note shifts nothing", () => test("no engine", () => {}));
    return;
  }
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  const browsers = new Map<string, Browser>();
  beforeAll(async () => {
    vite = await createServer({
      root: webviews,
      configFile: path.join(webviews, "vite.config.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
      plugins: [harnessPlugin()],
    });
    await vite.listen();
    await warmViteServer(vite, PAGE, { timeoutMs: 400_000 });
    for (const [name, type] of engines) browsers.set(name, await type.launch({ headless: true }));
    for (const [name] of engines) {
      const page = await browsers.get(name)!.newPage();
      await page.goto(`http://127.0.0.1:${(vite.httpServer!.address() as { port: number }).port}${PAGE}`);
      await page.waitForFunction(() => "__bg" in window, undefined, { timeout: 400_000 });
      await page.close();
    }
  }, 900_000);
  afterAll(async () => {
    for (const browser of browsers.values()) await browser.close();
    await vite?.close();
  });

  /// Where the watched parts stand in each painted frame, until `until` painted frames have passed
  /// with nothing moving (at least `min` frames).
  const watch = (page: Page, min: number) =>
    page.evaluate(
      (least) =>
        new Promise<Frame[]>((done) => {
          const seen: Frame[] = [];
          let alike = 0;
          const top = (selector: string) => document.querySelector(selector)?.getBoundingClientRect().top ?? -1;
          window.cmuxAfterPaint(() => {
            const card = document.querySelector(".cv-shell, .cv-bgtask__details");
            const frame = {
              next: top(".next-row"),
              foot: top(".cv-bgtask__foot"),
              card: card?.getBoundingClientRect().height ?? -1,
              exit: top(".cv-shell__exit, .cv-bgtask__details .cv-bgtask__detail + .cv-bgtask__detail"),
            };
            const last = seen.at(-1);
            alike = last && JSON.stringify(last) === JSON.stringify(frame) ? alike + 1 : 0;
            seen.push(frame);
            if (seen.length >= least && alike >= 5) {
              done(seen);
              return false;
            }
          });
        }),
      min,
    );

  const open = async (name: string) => {
    const { port } = vite!.httpServer!.address() as { port: number };
    const page = await browsers.get(name)!.newPage({ viewport: { width: 900, height: 1200 } });
    await installPaintedFrames(page);
    await page.goto(`http://127.0.0.1:${port}${PAGE}`);
    await page.waitForFunction(() => "__bg" in window, undefined, { timeout: 60_000 });
    return page;
  };

  const CASES = {
    "long output, exit code on the event": { lines: 30, exitKnown: true },
    "long output, exit code from the registry": { lines: 30, exitKnown: false },
    "short output, exit code on the event": { lines: 3, exitKnown: true },
    "short output, exit code from the registry": { lines: 3, exitKnown: false },
  };

  for (const [name] of engines)
    for (const [kind, spec] of Object.entries(CASES))
      test(`${name}: a note opened before its read, then ${kind}, moves nothing`, async () => {
        const page = await open(name);
        const runs: { next: number; foot: number; card: number; exit: number; moves: number }[] = [];
        for (let run = 0; run < RUNS; run += 1) {
          await page.evaluate(
            (each) => (window as unknown as { __bg: { show(s: unknown): void } }).__bg.show(each),
            spec,
          );
          await page.evaluate(() => document.querySelector<HTMLElement>("button.cv-bgtask")!.click());
          // The click's hold (OPEN_HOLD_MS, 1.5 s) runs out with the registry still silent: it opens.
          await page.waitForSelector(".cv-shell, .cv-bgtask__details", { timeout: 10_000 });
          const [opened] = (await watch(page, 6)).slice(-1);
          await page.evaluate(() => (window as unknown as { __bg: { answer(): void } }).__bg.answer());
          const after = await watch(page, 12);
          let moves = 0;
          const most = { next: 0, foot: 0, card: 0, exit: 0 };
          let previous = opened!;
          for (const frame of after) {
            for (const key of ["next", "foot", "card", "exit"] as const) {
              const by = Math.abs(frame[key] - opened![key]);
              if (by > most[key]) most[key] = by;
            }
            if ((["next", "foot", "card"] as const).some((key) => Math.abs(frame[key] - previous[key]) > SLACK_PX))
              moves += 1;
            previous = frame;
          }
          runs.push({ ...most, moves });
        }
        const report = {
          engine: name,
          kind,
          runs: RUNS,
          runsThatMoved: runs.filter((each) => each.moves > 0).length,
          moves: runs.reduce((sum, each) => sum + each.moves, 0),
          maxNextRowPx: Math.max(...runs.map((each) => Math.round(each.next))),
          maxFootPx: Math.max(...runs.map((each) => Math.round(each.foot))),
          maxCardHeightPx: Math.max(...runs.map((each) => Math.round(each.card))),
        };
        console.log(`BGTASK-OPEN-NO-SHIFT ${JSON.stringify(report)}`);
        if (process.env.FAST_CHECKS_OUT && kind.startsWith("long output, exit code on the event")) {
          await page.evaluate(
            (each) => (window as unknown as { __bg: { show(s: unknown): void } }).__bg.show(each),
            spec,
          );
          await page.evaluate(() => document.querySelector<HTMLElement>("button.cv-bgtask")!.click());
          await page.waitForSelector(".cv-shell, .cv-bgtask__details", { timeout: 10_000 });
          await watch(page, 6);
          console.log(
            `BGTASK-SHOT ${name} ${await page.evaluate(() => {
              const box = document.getElementById("root")!.getBoundingClientRect();
              const style = getComputedStyle(document.body);
              return JSON.stringify({ box, color: style.color, bg: style.backgroundColor, html: document.getElementById("root")!.innerHTML.slice(0, 1500) });
            })}`,
          );
          await page.screenshot({ path: `${process.env.FAST_CHECKS_OUT}/bgtask-${name}-loading.png`, fullPage: true });
          await page.evaluate(() => (window as unknown as { __bg: { answer(): void } }).__bg.answer());
          await watch(page, 12);
          await page.screenshot({ path: `${process.env.FAST_CHECKS_OUT}/bgtask-${name}-loaded.png`, fullPage: true });
        }
        await page.close();
        if (REPORT_ONLY) return;
        expect(report.moves, `frames that moved the row under the note, its last line or its height`).toBe(0);
        expect(report.maxNextRowPx).toBeLessThanOrEqual(SLACK_PX);
        expect(report.maxFootPx).toBeLessThanOrEqual(SLACK_PX);
      });
});
