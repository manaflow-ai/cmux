// The visible-only list measure: a list's case (test/browser/visible-lists/*.case.tsx) in a
// production build of the harness (React's production build, the React Compiler on, `minify:
// false` so component names survive for the render counts), in headless Chromium.
//
// For each case at N items it reads
// - mounted rows and the list's DOM nodes;
// - row renders per step (typing one key, one scroll step of one row, a hover onto the next row,
//   one item changed, one resize step of 1 px), from the commit hook (visibleListsHook.ts);
// - main-thread time per step: the renderer's TaskDuration (CDP Performance.getMetrics) across the
//   step and the two frames after it. Waiting for the display's next frame is idle, not counted,
//   so this is the work a key, scroll or resize costs. The timing passes run with the commit hook
//   off, so its fiber walk is not timed.
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { chromium, type Browser, type CDPSession, type Page } from "playwright";

export type VisibleStep = "type" | "scroll" | "hover" | "changeOne" | "resize";

export interface StepNumbers {
  /** Row renders per step: the largest seen, and the mean. */
  rowRendersMax: number;
  rowRendersMean: number;
  /** Main-thread milliseconds per step: p95 and median. */
  taskMsP95: number;
  taskMsP50: number;
  steps: number;
}

export interface KeyNumbers {
  /** Main-thread milliseconds per key, in the order typed. */
  ms: number[];
  p50: number;
  p95: number;
  max: number;
  /** Keys after which the field's text was not what the keys so far typed (a dropped or reordered letter). */
  wrongText: { key: number; want: string; got: string }[];
  /** Each key's milliseconds of script, style and layout (of `ms`), so a slow key names its cost. */
  parts: { script: number; style: number; layout: number }[];
}

/** Row renders from mounting a case through two frames after: in all, and in the one commit with
 * the most (a list that mounted every row for one commit before windowing them shows it here). */
export interface MountCounts {
  renders: number;
  mounts: number;
  peakRenders: number;
  peakMounts: number;
}

export interface VisibleListOpen {
  page: Page;
  mountCounts: MountCounts;
  /** Mounted rows and the DOM nodes under the list. */
  counts(): Promise<{ rows: number; domNodes: number }>;
  measure(step: VisibleStep, steps?: number): Promise<StepNumbers>;
  /** Each key of the case's typing step in turn: its main-thread milliseconds (the key and the two
   * frames after it) and the field's text after it, against the text the keys so far make. */
  measureKeys(steps?: number): Promise<KeyNumbers>;
  close(): Promise<void>;
}

export interface VisibleListsServer {
  open(caseName: string, n: number, viewport?: { width: number; height: number }): Promise<VisibleListOpen>;
  stop(): Promise<void>;
}

const webviews = path.resolve(import.meta.dir, "../..");

export async function startVisibleLists(): Promise<VisibleListsServer> {
  const { build } = await import("vite");
  const out = fs.mkdtempSync(path.join(process.env.TMPDIR ?? os.tmpdir(), "visible-lists-"));
  const input = path.join(webviews, "test/browser/visible-lists.html");
  // `bun test` runs with NODE_ENV=test, which would build dev JSX against production React.
  const environment = process.env.NODE_ENV;
  process.env.NODE_ENV = "production";
  await build({
    configFile: path.join(webviews, "vite.config.ts"),
    mode: "production",
    logLevel: "error",
    build: {
      outDir: out,
      emptyOutDir: true,
      minify: false,
      rollupOptions: { input },
      rolldownOptions: { input },
    } as Record<string, unknown>,
  });
  if (environment === undefined) delete process.env.NODE_ENV;
  else process.env.NODE_ENV = environment;
  const html = path.relative(webviews, input);
  const statics = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    async fetch(request) {
      const pathname = decodeURIComponent(new URL(request.url).pathname);
      const file = Bun.file(path.join(out, pathname === "/" ? html : pathname));
      return (await file.exists()) ? new Response(file) : new Response("not found", { status: 404 });
    },
  });
  const browser: Browser = await chromium.launch({ headless: true });
  return {
    async open(caseName, n, viewport = { width: 900, height: 700 }) {
      const page = await browser.newPage({ viewport });
      const errors: string[] = [];
      page.on("pageerror", (error) => errors.push(String(error)));
      // The page's chunks are relative to it (`./chunks/...`): it is served at the root.
      await page.goto(`http://127.0.0.1:${statics.port}/?case=${caseName}&n=${n}`);
      await page.waitForFunction(() => "__visibleList" in window);
      const { rowSelector, rowComponents, keys, mountCounts } = await page.evaluate(
        () =>
          (
            window as unknown as {
              __visibleList: {
                ready: Promise<{
                  rowSelector: string;
                  rowComponents: string[];
                  keys?: string[];
                  mountCounts: MountCounts;
                }>;
              };
            }
          ).__visibleList.ready,
      );
      const typed = keys ?? [...TYPED.split(""), ...TYPED.split("").map(() => "Backspace")];
      if (errors.length) throw new Error(errors.join("\n"));
      await frames(page);
      const cdp = await page.context().newCDPSession(page);
      await cdp.send("Performance.enable");
      return {
        page,
        mountCounts,
        counts: () =>
          page.evaluate((selector) => {
            const controls = (window as unknown as { __visibleListControls: { list(): HTMLElement } })
              .__visibleListControls;
            const list = controls.list();
            return {
              rows: list.querySelectorAll(selector).length,
              domNodes: list.querySelectorAll("*").length,
            };
          }, rowSelector),
        measure: (step, steps = 20) => measure(page, cdp, step, steps, rowSelector, rowComponents, typed),
        measureKeys: (steps = 24) => measureKeys(page, cdp, steps, typed),
        close: () => page.close(),
      };
    },
    async stop() {
      await browser.close();
      await statics.stop(true);
      fs.rmSync(out, { recursive: true, force: true });
    },
  };
}

/** Two painted frames: what a step waits for its renders and measurements to land. */
export const frames = (page: Page) =>
  page.evaluate(() => new Promise<void>((done) => requestAnimationFrame(() => requestAnimationFrame(() => done()))));

async function taskSeconds(cdp: CDPSession): Promise<number> {
  return (await mainThread(cdp)).task;
}

/** The renderer's main-thread seconds so far: in all, and its script, style and layout. */
async function mainThread(cdp: CDPSession) {
  const { metrics } = await cdp.send("Performance.getMetrics");
  const read = (name: string) => metrics.find((metric) => metric.name === name)?.value ?? 0;
  return {
    task: read("TaskDuration"),
    script: read("ScriptDuration"),
    style: read("RecalcStyleDuration"),
    layout: read("LayoutDuration"),
  };
}

const TYPED = "item 0123";

async function doStep(page: Page, step: VisibleStep, index: number, rowSelector: string, keys: readonly string[]) {
  switch (step) {
    case "type": {
      // Type the query, then take it back: every step is one key. Steps count from 1, so the first
      // step types the query's first key.
      await page.keyboard.press(keys[(index - 1) % keys.length]!);
      return;
    }
    case "scroll":
      await page.evaluate((selector) => {
        const controls = (window as unknown as { __visibleListControls: { scroller(): HTMLElement } })
          .__visibleListControls;
        const scroller = controls.scroller();
        const row = scroller.querySelector<HTMLElement>(selector);
        scroller.scrollTop += row?.getBoundingClientRect().height || 28;
      }, rowSelector);
      return;
    case "hover": {
      // The next row below the one under the pointer, among those in view.
      const box = await page.evaluate(
        ({ selector, index }) => {
          const controls = (window as unknown as { __visibleListControls: { scroller(): HTMLElement } })
            .__visibleListControls;
          const scroller = controls.scroller();
          const view = scroller.getBoundingClientRect();
          const rows = [...scroller.querySelectorAll<HTMLElement>(selector)]
            .map((row) => row.getBoundingClientRect())
            .filter((rect) => rect.top >= view.top && rect.bottom <= view.bottom)
            .sort((a, b) => a.top - b.top);
          const rect = rows[index % Math.max(1, rows.length)];
          return rect ? { x: rect.left + rect.width / 2, y: rect.top + rect.height / 2 } : null;
        },
        { selector: rowSelector, index },
      );
      if (box) await page.mouse.move(box.x, box.y);
      return;
    }
    case "changeOne":
      await page.evaluate(() =>
        (window as unknown as { __visibleListControls: { changeOne?(): void } }).__visibleListControls.changeOne?.(),
      );
      return;
    case "resize":
      await page.evaluate((index) => {
        const controls = (window as unknown as { __visibleListControls: { resizeTarget?(): HTMLElement } })
          .__visibleListControls;
        const target = controls.resizeTarget?.() ?? document.getElementById("root")!;
        target.style.width = `${420 - (index % 20)}px`;
      }, index);
      return;
  }
}

async function measure(
  page: Page,
  cdp: CDPSession,
  step: VisibleStep,
  steps: number,
  rowSelector: string,
  rowComponents: readonly string[],
  keys: readonly string[],
): Promise<StepNumbers> {
  if (step === "type")
    await page.evaluate(() =>
      (window as unknown as { __visibleListControls: { filter?(): HTMLElement } }).__visibleListControls
        .filter?.()
        .focus(),
    );
  // A step that only places the pointer first, so hover steps move from row to row.
  if (step === "hover") await doStep(page, step, 0, rowSelector, keys);
  await frames(page);
  // Counting pass.
  const renders: number[] = [];
  for (let index = 1; index <= steps; index++) {
    await page.evaluate(() =>
      (window as unknown as { __visibleList: { renderCounts: { start(): void } } }).__visibleList.renderCounts.start(),
    );
    await doStep(page, step, index, rowSelector, keys);
    await frames(page);
    renders.push(
      await page.evaluate((names) => {
        const counts = (
          window as unknown as {
            __visibleList: {
              renderCounts: { stop(): void; read(names: readonly string[]): { renders: number } };
            };
          }
        ).__visibleList.renderCounts;
        counts.stop();
        return counts.read(names).renders;
      }, rowComponents),
    );
  }
  // Timing pass, the hook off.
  const times: number[] = [];
  for (let index = steps + 1; index <= steps * 2; index++) {
    const before = await taskSeconds(cdp);
    await doStep(page, step, index, rowSelector, keys);
    await frames(page);
    times.push((await taskSeconds(cdp)) - before);
  }
  const ms = times.map((seconds) => seconds * 1000).sort((a, b) => a - b);
  const at = (quantile: number) => ms[Math.min(ms.length - 1, Math.ceil(quantile * ms.length) - 1)] ?? 0;
  return {
    rowRendersMax: Math.max(0, ...renders),
    rowRendersMean: renders.reduce((a, b) => a + b, 0) / Math.max(1, renders.length),
    taskMsP95: round(at(0.95)),
    taskMsP50: round(at(0.5)),
    steps,
  };
}

const round = (value: number) => Math.round(value * 10) / 10;

/** The text `keys` leave in an empty field: letters append, Backspace removes the last. */
function textAfter(keys: readonly string[]): string {
  let text = "";
  for (const key of keys) text = key === "Backspace" ? text.slice(0, -1) : key.length === 1 ? text + key : text;
  return text;
}

async function measureKeys(page: Page, cdp: CDPSession, steps: number, keys: readonly string[]): Promise<KeyNumbers> {
  const field = () =>
    page.evaluate(() => {
      const input = (
        window as unknown as { __visibleListControls: { filter?(): HTMLElement } }
      ).__visibleListControls.filter?.() as HTMLInputElement | undefined;
      input?.focus();
      return input?.value ?? "";
    });
  await field();
  await frames(page);
  const ms: number[] = [];
  const wrongText: KeyNumbers["wrongText"] = [];
  const parts: KeyNumbers["parts"] = [];
  const pressed: string[] = [];
  for (let index = 0; index < steps; index++) {
    const key = keys[index % keys.length]!;
    const before = await mainThread(cdp);
    await page.keyboard.press(key);
    await frames(page);
    const after = await mainThread(cdp);
    ms.push((after.task - before.task) * 1000);
    parts.push({
      script: round((after.script - before.script) * 1000),
      style: round((after.style - before.style) * 1000),
      layout: round((after.layout - before.layout) * 1000),
    });
    pressed.push(key);
    const want = textAfter(pressed);
    const got = await field();
    if (got !== want) wrongText.push({ key: index, want, got });
  }
  const sorted = [...ms].sort((a, b) => a - b);
  const at = (quantile: number) => sorted[Math.min(sorted.length - 1, Math.ceil(quantile * sorted.length) - 1)] ?? 0;
  return {
    ms: ms.map(round),
    p50: round(at(0.5)),
    p95: round(at(0.95)),
    max: round(sorted.at(-1) ?? 0),
    wrongText,
    parts,
  };
}
