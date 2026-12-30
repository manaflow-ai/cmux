#!/usr/bin/env bun
import { chromium, webkit, type Browser, type BrowserType, type CDPSession, type Page } from "playwright";
import pixelmatch from "pixelmatch";
import { PNG } from "pngjs";
import { createHash, randomUUID } from "node:crypto";
import { mkdir, readFile, readdir, rename, writeFile, rm } from "node:fs/promises";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, extname, join, relative, resolve } from "node:path";
import { parseArgs } from "node:util";
import { spawnSync } from "node:child_process";
// RFD 0216 adoption 10: axe-core, run on every rendered gallery case (chromium), advisory in gallery health.
const AXE_SOURCE_PATH = join(import.meta.dir, "../../webviews/node_modules/axe-core/axe.min.js");
let axeSource: string | null | undefined;
const loadAxe = (): string | null => (axeSource ??= existsSync(AXE_SOURCE_PATH) ? readFileSync(AXE_SOURCE_PATH, "utf8") : null);
/** The WCAG A and AA rules (2.0 to 2.2): what a component must meet, without axe's best-practice opinions. */
export const AXE_TAGS = ["wcag2a", "wcag2aa", "wcag21a", "wcag21aa", "wcag22aa"];
export type AxeViolation = { id: string; impact: string | null; nodes: number; targets: string[] };

/** axe's WCAG violations on the page as rendered, or null when axe is missing or threw. */
export async function axeViolations(page: Page): Promise<AxeViolation[] | null> {
  const source = loadAxe();
  if (!source) return null;
  try {
    await page.addScriptTag({ content: source });
    return await page.evaluate(async (tags) => {
      const axe = (window as unknown as { axe: { run: (context: unknown, options: unknown) => Promise<{ violations: { id: string; impact?: string | null; nodes: { target: unknown[] }[] }[] }> } }).axe;
      const { violations } = await axe.run(document, { runOnly: { type: "tag", values: tags }, resultTypes: ["violations"] });
      return violations.map((v) => ({ id: v.id, impact: v.impact ?? null, nodes: v.nodes.length, targets: v.nodes.slice(0, 3).map((n) => n.target.map(String).join(" ")) }));
    }, AXE_TAGS);
  } catch {
    return null;
  }
}
import { collectGeometry, parseSelectorMap, prepareGeometryCapture, type GeometrySelection } from "./geometry-collector";

export type Scalar = string | number | boolean;
export type MatrixCase = {
  id: string;
  path_or_url: string;
  params?: Record<string, Scalar>;
};
export type Engine = "chromium" | "webkit";
export type DiffResult = { differentPixels: number; totalPixels: number; percentage: number; passed: boolean };
export type Ledger = { runId: string; createdAt: string; vmIds: string[]; pausedVmIds?: string[]; deletedVmIds: string[] };

/** The action-to-settled summary shown on each ordinary matrix card. */
export function settleSummary(samples: readonly unknown[]) {
  const values = samples.filter((value): value is number => typeof value === "number" && Number.isFinite(value) && value >= 0).sort((a, b) => a - b);
  if (!values.length) return { count: 0, p50: 0, p95: 0, max: 0 };
  const at = (quantile: number) => values[Math.min(values.length - 1, Math.floor(quantile * values.length))]!;
  const round = (value: number) => Math.round(value * 10) / 10;
  return { count: values.length, p50: round(at(0.5)), p95: round(at(0.95)), max: round(values[values.length - 1]!) };
}

const DEFAULT_WIDTH = 1280;
const DEFAULT_HEIGHT = 800;
/** GALLERY_DEVICE_SCALE sets it (1 to 3): the Mac parity reference draws at its screen's scale, 1 on a fleet Mac's virtual screen. */
const DEFAULT_DEVICE_SCALE = (() => {
  const value = Number(process.env.GALLERY_DEVICE_SCALE ?? "2");
  return Number.isFinite(value) && value >= 1 && value <= 3 ? value : 2;
})();
const DEFAULT_CAPTURE_CONTEXT = 32;
/** A VM pauses itself after this much network idleness (at most 300 s, coordinator rule
 * 2026-10-07); the run's own pause by exact id is the primary path. */
const FREESTYLE_IDLE_SECONDS = 300;
/** A renderer target can stop answering without rejecting its Playwright call. Keep one case
 * from consuming the entire matrix while still allowing the slow syntax-highlighting specimens
 * to finish on a healthy browser. The caller recycles the browser after this bound. */
export const DEFAULT_CASE_TIMEOUT_MS = 30_000;
const BROWSER_CLOSE_TIMEOUT_MS = 5_000;
/** Browsers run only inside a Freestyle VM (or CI), never on a developer laptop. */
const IN_VM = process.env.CMUX_GALLERY_IN_VM === "1";
/** `CMUX_GALLERY_RECORD_VIDEO=1`: one WebM per case and engine (`<case>-<engine>.webm`, `video` in results.json),
 *  for a focused motion review run (undeclared-run.sh); never a gate. */
const RECORD_VIDEO = process.env.CMUX_GALLERY_RECORD_VIDEO === "1";
/** `CMUX_GALLERY_ECHO_TRACE=1`: the page's `motion-trace` console lines go to the runner's output (a frame trace while
 *  finding an undeclared move; undeclared-run.sh). */
const ECHO_TRACE = process.env.CMUX_GALLERY_ECHO_TRACE === "1";
const INPUT_KEYS_PATH = process.env.CMUX_GALLERY_INPUT_KEYS;
const INPUT_KEYS = INPUT_KEYS_PATH && existsSync(INPUT_KEYS_PATH) ? JSON.parse(readFileSync(INPUT_KEYS_PATH, "utf8")) as Record<string, unknown> : undefined;
const LEDGER_PATH = process.env.CMUX_GALLERY_FREESTYLE_LEDGER ?? "/Users/lawrence/fun/cmuxterm-hq/.cmux-scratch/pane-protocol/gallery/freestyle-ledger.json";
/** Published matrix runs (tailnet, every member): https://cmux-lawrences-mac-mini.tail137216.ts.net:18796/matrix/<run>/ */
const PUBLISH_URL = "https://cmux-lawrences-mac-mini.tail137216.ts.net:18796/matrix";
const engines: Record<Engine, BrowserType> = { chromium, webkit };

export function parseManifest(value: unknown): MatrixCase[] {
  if (!Array.isArray(value)) throw new Error("manifest must be a JSON array");
  const ids = new Set<string>();
  return value.map((raw, index) => {
    if (!raw || typeof raw !== "object") throw new Error(`manifest case ${index} must be an object`);
    const item = raw as Record<string, unknown>;
    if (typeof item.id !== "string" || !/^[A-Za-z0-9._-]+$/.test(item.id)) throw new Error(`manifest case ${index} has an invalid id`);
    if (ids.has(item.id)) throw new Error(`manifest has duplicate id: ${item.id}`);
    ids.add(item.id);
    if (typeof item.path_or_url !== "string" || item.path_or_url.length === 0) throw new Error(`manifest case ${item.id} has an invalid path_or_url`);
    if (item.params !== undefined && (!item.params || typeof item.params !== "object" || Array.isArray(item.params))) throw new Error(`manifest case ${item.id} params must be an object`);
    const params = item.params as Record<string, unknown> | undefined;
    if (params) for (const [key, param] of Object.entries(params)) if (!["string", "number", "boolean"].includes(typeof param)) throw new Error(`manifest case ${item.id} param ${key} must be scalar`);
    return { id: item.id, path_or_url: item.path_or_url, params: params as Record<string, Scalar> | undefined };
  });
}

export function shardCases(cases: MatrixCase[], shardCount: number, shardIndex: number): MatrixCase[] {
  if (!Number.isInteger(shardCount) || shardCount < 1) throw new Error("shardCount must be a positive integer");
  if (!Number.isInteger(shardIndex) || shardIndex < 0 || shardIndex >= shardCount) throw new Error("shardIndex must be within shardCount");
  return cases.filter((_, index) => index % shardCount === shardIndex);
}

export function diffPng(actualBytes: Buffer, baselineBytes: Buffer, threshold: number): { png: Buffer; result: DiffResult } {
  const actual = PNG.sync.read(actualBytes);
  const baseline = PNG.sync.read(baselineBytes);
  const width = Math.max(actual.width, baseline.width);
  const height = Math.max(actual.height, baseline.height);
  const a = new PNG({ width, height });
  const b = new PNG({ width, height });
  PNG.bitblt(actual, a, 0, 0, actual.width, actual.height, 0, 0);
  PNG.bitblt(baseline, b, 0, 0, baseline.width, baseline.height, 0, 0);
  const diff = new PNG({ width, height });
  const differentPixels = pixelmatch(a.data, b.data, diff.data, width, height, { threshold: 0.1 });
  const totalPixels = width * height;
  const percentage = totalPixels === 0 ? 0 : (differentPixels / totalPixels) * 100;
  return { png: PNG.sync.write(diff), result: { differentPixels, totalPixels, percentage, passed: percentage <= threshold } };
}

export function readLedger(path: string): Ledger {
  return JSON.parse(readFileSync(path, "utf8")) as Ledger;
}

/** The ids an earlier run created and neither paused nor deleted (a crash, a failed cleanup). */
export function undeletedLedgerIds(path: string): string[] {
  if (!existsSync(path)) return [];
  const ledger = readLedger(path);
  return ledger.vmIds.filter((id) => !ledger.deletedVmIds.includes(id) && !(ledger.pausedVmIds ?? []).includes(id));
}

/** Pauses only IDs already recorded in the ledger, each by its exact id. No list operation. */
export async function pauseLedgerIds(path: string, pauseExact: (id: string) => Promise<void>): Promise<void> {
  const ledger = readLedger(path);
  ledger.pausedVmIds ??= [];
  let firstError: unknown;
  for (const id of ledger.vmIds) {
    if (ledger.pausedVmIds.includes(id) || ledger.deletedVmIds.includes(id)) continue;
    try {
      await pauseExact(id);
      ledger.pausedVmIds.push(id);
      writeLedger(path, ledger);
    } catch (error) {
      firstError ??= error;
    }
  }
  if (firstError) throw firstError;
}

export function writeLedger(path: string, ledger: Ledger): void {
  writeFileSync(path, `${JSON.stringify(ledger, null, 2)}\n`, { mode: 0o600 });
}

/** Rejects a renderer operation that no longer responds; the caller must close its browser. */
export async function withTimeout<T>(operation: Promise<T>, timeoutMs: number, label: string): Promise<T> {
  if (!Number.isFinite(timeoutMs) || timeoutMs <= 0) throw new Error("case timeout must be a positive number");
  let timer: ReturnType<typeof setTimeout> | undefined;
  const timeout = new Promise<never>((_, reject) => {
    timer = setTimeout(() => reject(new Error(`${label} timed out after ${timeoutMs}ms`)), timeoutMs);
  });
  try {
    return await Promise.race([operation, timeout]);
  } finally {
    if (timer) clearTimeout(timer);
  }
}

async function closeBrowser(browser: Browser | undefined): Promise<void> {
  if (!browser) return;
  try {
    await withTimeout(browser.close(), BROWSER_CLOSE_TIMEOUT_MS, "browser close");
  } catch {
    // A crashed target may never acknowledge close. The timeout keeps the next case moving; the
    // browser's own close path still force-kills after its internal grace period.
  }
}

/** Deletes only IDs already recorded in the ledger. It intentionally has no list operation. */
export async function deleteLedgerIds(path: string, deleteExact: (id: string) => Promise<void>): Promise<void> {
  const ledger = readLedger(path);
  let firstError: unknown;
  for (const id of ledger.vmIds) {
    if (ledger.deletedVmIds.includes(id)) continue;
    try {
      await deleteExact(id);
      ledger.deletedVmIds.push(id);
      writeLedger(path, ledger);
    } catch (error) {
      firstError ??= error;
    }
  }
  if (firstError) throw firstError;
}

function parseEngineList(value: string): Engine[] {
  const parsed = value.split(",").filter(Boolean) as Engine[];
  if (parsed.length === 0 || parsed.some((engine) => !(engine in engines))) throw new Error(`engines must be chromium,webkit (got ${value})`);
  return [...new Set(parsed)];
}

function queryUrl(pathOrUrl: string, params: Record<string, Scalar> | undefined): string {
  const url = new URL(pathOrUrl, "http://127.0.0.1");
  // A hash route (the gallery shell, `index.html#/entry/variant?...`) carries its own query, and a
  // hash history reads the page's real query too: params there would leak into the route. Such a
  // case's params only size the viewport.
  if (!url.hash) for (const [key, value] of Object.entries(params ?? {})) url.searchParams.set(key, String(value));
  // The hash stays as written: a hash route (the gallery shell's `#/entry/variant?...`) carries
  // its own query, and the case's params go in the page's real query before it.
  return /^https?:\/\//.test(pathOrUrl) ? url.toString() : `${url.pathname}${url.search}${url.hash}`;
}

function safeFilePart(value: string): string { return value.replace(/[^A-Za-z0-9._-]+/g, "_"); }

async function serveDirectory(root: string): Promise<{ baseUrl: string; close: () => void }> {
  const contentTypes: Record<string, string> = { ".html": "text/html; charset=utf-8", ".css": "text/css; charset=utf-8", ".js": "text/javascript; charset=utf-8", ".mjs": "text/javascript; charset=utf-8", ".wasm": "application/wasm", ".woff": "font/woff", ".ttf": "font/ttf", ".json": "application/json", ".svg": "image/svg+xml", ".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".webp": "image/webp", ".woff2": "font/woff2" };
  const server = Bun.serve({
    port: 0,
    async fetch(request) {
      const requestUrl = new URL(request.url);
      const requested = decodeURIComponent(requestUrl.pathname).replace(/^\/+/, "") || "index.html";
      const file = resolve(root, requested);
      if (!file.startsWith(resolve(root))) return new Response("forbidden", { status: 403 });
      try { return new Response(await readFile(file), { headers: { "content-type": contentTypes[extname(file)] ?? "application/octet-stream" } }); } catch { return new Response("not found", { status: 404 }); }
    },
  });
  return { baseUrl: `http://127.0.0.1:${server.port}`, close: () => server.stop() };
}


/** Capture the named gallery surface with a small context border. Gallery entries can opt into
 * a tighter element using `data-gallery-capture`; the root remains the safe default for stages
 * without a named surface. Coordinates are CSS pixels and Playwright applies the 2x scale. */
export async function captureClip(page: Page): Promise<{ x: number; y: number; width: number; height: number } | undefined> {
  const selector = process.env.CMUX_GALLERY_CAPTURE_SELECTOR;
  const measured = await page.evaluate(({ selector }) => {
    const element = selector
      ? document.querySelector(selector)
      : document.querySelector("[data-gallery-capture]") ?? document.querySelector("#root");
    if (!element) return null;
    const rect = element.getBoundingClientRect();
    return { left: rect.left, top: rect.top, right: rect.right, bottom: rect.bottom, viewportWidth: window.innerWidth, viewportHeight: window.innerHeight };
  }, { selector });
  if (!measured) return undefined;
  const visibleLeft = Math.max(0, measured.left);
  const visibleTop = Math.max(0, measured.top);
  const visibleRight = Math.min(measured.viewportWidth, measured.right);
  const visibleBottom = Math.min(measured.viewportHeight, measured.bottom);
  if (visibleRight <= visibleLeft || visibleBottom <= visibleTop) return undefined;
  const left = Math.max(0, measured.left - DEFAULT_CAPTURE_CONTEXT);
  const top = Math.max(0, measured.top - DEFAULT_CAPTURE_CONTEXT);
  const right = Math.min(measured.viewportWidth, measured.right + DEFAULT_CAPTURE_CONTEXT);
  const bottom = Math.min(measured.viewportHeight, measured.bottom + DEFAULT_CAPTURE_CONTEXT);
  return right > left && bottom > top ? { x: left, y: top, width: right - left, height: bottom - top } : undefined;
}
/** Pauses every running infinite animation at a deterministic loop phase (0% of its loop,
 *  cancelling out any wall-clock negative delay written under `data-cmux-loop-phase`) so
 *  repeated captures of states with spinners, shimmers, or breathing indicators produce
 *  identical pixels. Finite animations and already-paused animations (such as
 *  `freeze=<step>:<ms>` frame strips) are left untouched. */
export async function freezeInfiniteAnimations(page: Page, restore = false): Promise<boolean> {
  const froze = await page.evaluate(async (saveForRestore: boolean) => {
    if (typeof document === "undefined") return false;
    const docs: Document[] = [];
    const visit = (doc: Document) => {
      docs.push(doc);
      if (typeof doc.querySelectorAll !== "function") return;
      for (const frame of doc.querySelectorAll("iframe")) {
        try {
          const child = (frame as HTMLIFrameElement).contentDocument;
          if (child) visit(child);
        } catch {
          // Cross-origin iframes cannot be inspected from the parent document.
        }
      }
    };
    visit(document);
    const saved: { animation: Animation; currentTime: CSSNumberish | null }[] = [];
    const frozenDocs: Document[] = [];
    for (const doc of docs) {
      if (typeof doc.getAnimations !== "function") continue;
      let docFroze = false;
      for (const animation of doc.getAnimations()) {
        if (animation.playState !== "running") continue;
        const timing = animation.effect?.getTiming();
        if (!timing || timing.iterations !== Infinity) continue;
        if (saveForRestore) saved.push({ animation, currentTime: animation.currentTime });
        const target = (animation.effect as { target?: Element | null } | null)?.target;
        const phased = Boolean(target?.closest?.("[data-cmux-loop-phase]"));
        const delay = phased && typeof timing.delay === "number" ? timing.delay : 0;
        const duration = typeof timing.duration === "number" && timing.duration > 0 ? timing.duration : 0;
        let time = 0;
        if (phased && delay < 0 && duration > 0) {
          const cycle = timing.direction === "alternate" || timing.direction === "alternate-reverse" ? duration * 2 : duration;
          time = delay + Math.ceil(-delay / cycle) * cycle;
        }
        animation.pause();
        animation.currentTime = time;
        docFroze = true;
      }
      if (docFroze) frozenDocs.push(doc);
    }
    if (saveForRestore) {
      (window as unknown as { __cmuxGalleryFrozenAnimations?: typeof saved }).__cmuxGalleryFrozenAnimations = saved;
    }
    if (frozenDocs.length > 0) {
      await Promise.all(
        frozenDocs.map((doc) => {
          const raf = doc.defaultView?.requestAnimationFrame;
          if (typeof raf !== "function") return Promise.resolve();
          return new Promise<void>((resolve) => raf(() => raf(() => resolve())));
        }),
      );
    }
    return frozenDocs.length > 0;
  }, restore);
  return Boolean(froze);
}

async function restoreFrozenAnimations(page: Page): Promise<void> {
  await page.evaluate(() => {
    const store = window as unknown as { __cmuxGalleryFrozenAnimations?: { animation: Animation; currentTime: CSSNumberish | null }[] };
    const saved = store.__cmuxGalleryFrozenAnimations;
    delete store.__cmuxGalleryFrozenAnimations;
    if (!saved?.length) return;
    for (const { animation, currentTime } of saved) {
      animation.currentTime = currentTime;
      animation.play();
    }
  });
}

async function withFrozenInfiniteAnimations<T>(page: Page, enabled: boolean, run: () => Promise<T>): Promise<T> {
  if (!enabled) return run();
  const froze = await freezeInfiniteAnimations(page, true);
  try {
    return await run();
  } finally {
    if (froze) await restoreFrozenAnimations(page);
  }
}

/** A CDP session on the page, or undefined when the context has none or refuses one; never throws. */
async function openCpuSession(context: unknown, page: unknown): Promise<CDPSession | undefined> {
  const open = (context as { newCDPSession?: (page: unknown) => Promise<CDPSession> }).newCDPSession;
  if (typeof open !== "function") return undefined;
  return Promise.resolve()
    .then(() => open.call(context, page))
    .catch(() => undefined);
}

async function renderCase(baseUrl: string, item: MatrixCase, engine: Engine, outputDir: string, baselineDir: string | undefined, threshold: number, browser: Browser): Promise<Record<string, unknown>> {
  const params = item.params ?? {};
  const freezeLoops = params.freeze === undefined || params.freeze === "" || params.freeze === false;
  const width = Number(params.width ?? DEFAULT_WIDTH);
  const height = Number(params.height ?? DEFAULT_HEIGHT);
  const flag = (value: Scalar | undefined) => value === true || value === 1 || value === "1" || value === "true";
  // UTC and the gallery's own clock (src/gallery/clock.ts) keep times the same in every run.
  const context = await browser.newContext({ viewport: { width, height }, deviceScaleFactor: DEFAULT_DEVICE_SCALE, colorScheme: params.colorScheme === "dark" ? "dark" : params.colorScheme === "light" ? "light" : "no-preference", locale: typeof params.locale === "string" ? params.locale : undefined, timezoneId: "UTC", reducedMotion: flag(params.reducedMotion) ? "reduce" : "no-preference", contrast: flag(params.highContrast) ? "more" : "no-preference", ...(RECORD_VIDEO ? { recordVideo: { dir: join(outputDir, ".video"), size: { width, height } } } : {}) });
  const videoName = RECORD_VIDEO ? `${safeFilePart(item.id)}-${engine}.webm` : undefined;
  let recording: { path(): Promise<string> } | null = null;
  try {
    const page = await context.newPage();
    // Only a recording context has a video; the runner's tests pass page doubles without `video()`.
    if (RECORD_VIDEO) recording = page.video();
    if (ECHO_TRACE) page.on("console", (message) => { const text = message.text(); if (text.startsWith("motion-trace")) console.log(`${item.id} ${text}`); });
    // The renderer's main-thread CPU time (Chromium's Performance metrics, `ThreadTime`): the work the
    // stage did to get ready, which a loaded runner does not stretch the way it stretches wall time.
    // Optional: a context with no CDP (another engine, a test double) is held to wall time instead.
    const cpu = engine === "chromium" ? await openCpuSession(context, page) : undefined;
    const cpuReady = cpu ? await Promise.resolve().then(() => cpu.send("Performance.enable")).then(() => true, () => false) : false;
    if (engine === "chromium" && !cpuReady) console.warn(`gallery matrix: ${item.id}: no renderer CPU reading; its ready budget uses wall time`);
    /** The renderer main thread's CPU seconds so far, or undefined without a reading. */
    const cpuNow = async (): Promise<number | undefined> =>
      cpuReady
        ? Promise.resolve()
            .then(() => cpu!.send("Performance.getMetrics"))
            .then(({ metrics }) => metrics.find((metric) => metric.name === "ThreadTime")?.value, () => undefined)
        : undefined;
    // The CPU the runner's own captures cost the renderer during the play (a step's still, its
    // clip, the workflow's accessibility snapshots): taken out of `readyCpuMs` as their wall time
    // is taken out of `readyMs`, so a state's budget does not grow with the stills it takes.
    let captureCpuS = 0;
    let captureCpuKnown = true;
    const captured = async (capture: () => Promise<void>) => {
      const before = await cpuNow();
      try { await capture(); } finally {
        const after = await cpuNow();
        if (typeof before === "number" && typeof after === "number") captureCpuS += Math.max(0, after - before);
        else captureCpuKnown = false;
      }
    };
    // Workflow receipts reuse the matrix's synthetic captures. Keep only an AX digest/count,
    // never accessibility text, and leave ordinary matrix timing/capture costs unchanged.
    const workflow = process.env.CMUX_GALLERY_WORKFLOW_EVIDENCE === "1";
    const beforeSteps: Record<string, unknown>[] = [];
    const afterSteps: Record<string, unknown>[] = [];
    let beforeEvidenceMs = 0;
    const axDigest = async () => {
      const snapshot = await page.locator("body").ariaSnapshot();
      return { sha256: createHash("sha256").update(snapshot).digest("hex"), count: snapshot.split("\n").filter((line) => line.trimStart().startsWith("- ")).length };
    };
    if (workflow) {
      await page.exposeFunction("cmuxGalleryBeforeStep", async () => {
        const started = Date.now();
        await captured(async () => {
          const index = beforeSteps.length;
          const screenshot = `${safeFilePart(item.id)}-${engine}--step-${String(index + 1).padStart(2, "0")}-before.png`;
          await withFrozenInfiniteAnimations(page, freezeLoops, async () => {
            const clip = await captureClip(page);
            await page.screenshot({ path: join(outputDir, screenshot), ...(clip ? { clip } : { fullPage: true }) });
          });
          beforeSteps.push({ index, screenshot, axDigest: await axDigest() });
        });
        beforeEvidenceMs += Date.now() - started;
      });
    }
    // Play steps (webviews/src/gallery/play.ts) act through Playwright's trusted mouse and keyboard.
    await page.exposeFunction("cmuxGalleryInput", async (action: { kind: string; x?: number; y?: number; text?: string; width?: number }) => {
      const at = () => page.mouse.move(action.x ?? 0, action.y ?? 0);
      if (action.kind === "click") await page.mouse.click(action.x ?? 0, action.y ?? 0);
      else if (action.kind === "contextmenu") await page.mouse.click(action.x ?? 0, action.y ?? 0, { button: "right" });
      else if (action.kind === "hover" || action.kind === "move") await at();
      else if (action.kind === "down") { await at(); await page.mouse.down(); }
      else if (action.kind === "up") { await at(); await page.mouse.up(); }
      else if (action.kind === "type") await page.keyboard.type(action.text ?? "");
      else if (action.kind === "press") await page.keyboard.press(action.text ?? "");
      // A sidebar toggle resizes the pane: the stage's viewport takes the new width, its height stays.
      else if (action.kind === "resize") await page.setViewportSize({ width: Math.round(action.width ?? width), height });
    });
    // One still per settled play step (frame/playRunner.ts), for the per-PR diff's filmstrips.
    const stills: { index: number; step: string; screenshot: string }[] = [];
    let stillsMs = 0;
    await page.exposeFunction("cmuxGalleryStep", async (step: { index: number; step: string }) => {
      const started = Date.now();
      await captured(async () => {
        const name = `${safeFilePart(item.id)}-${engine}--step-${String(step.index + 1).padStart(2, "0")}.png`;
        await withFrozenInfiniteAnimations(page, freezeLoops, async () => {
          const clip = await captureClip(page);
          await page.screenshot({ path: join(outputDir, name), ...(clip ? { clip } : { fullPage: true }) });
        });
        stills.push({ index: step.index, step: String(step.step).slice(0, 200), screenshot: name });
        if (workflow) afterSteps.push({ index: step.index, screenshot: name, axDigest: await axDigest() });
      });
      stillsMs += Date.now() - started;
    });
    // When the stage first says it is ready, from navigation start (mount, play and settle; the play
    // waits for each step's still, and that time is taken out below): gallery health holds each state to a ready-time budget (health.ts). The script runs
    // before <html> exists, so it watches the document.
    await page.addInitScript(() => {
      const stamp = window as unknown as { cmuxGalleryReadyMs?: number };
      new MutationObserver((_records, observer) => {
        if (document.documentElement?.dataset.galleryReady === undefined) return;
        stamp.cmuxGalleryReadyMs = Math.round(performance.now());
        observer.disconnect();
      }).observe(document, { subtree: true, attributes: true, attributeFilter: ["data-gallery-ready"] });
    });
    const target = /^https?:\/\//.test(item.path_or_url) ? item.path_or_url : `${baseUrl}/${item.path_or_url.replace(/^\/+/, "")}`;
    const url = queryUrl(target, params);
    // The gallery stage reports its own settled/ready state below. Waiting for networkidle here
    // makes pages with a long-lived resource (the markdown showcase is one) look hung even after
    // they have painted, adding a false 30-second stall to every engine.
    await page.goto(url, { waitUntil: "domcontentloaded" });
    // A gallery stage says when it has painted and gone still (frame/main.ts `data-gallery-ready`).
    await page.waitForFunction(() => document.documentElement.dataset.galleryReady !== undefined || !document.querySelector("script[src*='gallery-frame']"), null, { timeout: 20_000 }).catch(() => undefined);
    const threadTime = await cpuNow();
    const ready = await page.evaluate(() => document.documentElement.dataset.galleryReady ?? null);
    const stamped = await page.evaluate(() => (window as unknown as { cmuxGalleryReadyMs?: number }).cmuxGalleryReadyMs ?? null);
    const readyMs = stamped === null ? null : Math.max(0, stamped - stillsMs - beforeEvidenceMs);
    // The CPU the stage spent until ready (mount, play and settle), read once it said so: gallery
    // health holds each state's budget to this, not to wall time (ready-budgets.ts). A play's own
    // waits (a scripted turn's quiet windows, a timer it lets run) cost no CPU, and a runner busy
    // with other shards delays the stage without adding to it. Wall time stays as `readyMs`. The
    // play's captures are taken out (`captured` above); the final screenshot, geometry and
    // invariants run after this reading. A capture that lost its reading leaves wall time in charge.
    const readyCpuMs =
      stamped === null || typeof threadTime !== "number" || !captureCpuKnown
        ? null
        : Math.max(0, Math.round((threadTime - captureCpuS) * 1000));
    const revision = await page.evaluate(() => {
      const root = document.documentElement;
      return {
        sha: root.dataset.galleryRevision ?? "",
        source: root.dataset.gallerySource ?? "",
        entryVersion: root.dataset.galleryEntryVersion ?? "",
        entry: root.dataset.galleryEntry ?? "",
        variant: root.dataset.galleryVariant ?? "",
      };
    });
    // Long frames gate only on Chromium's Long Animation Frames; rAF timing in headless WebKit on a
    // CPU-only VM measures the VM's software rendering, so the stage reports it as a warning.
    const play = await page.evaluate(() => (window as unknown as { cmuxGalleryPlayReport?: unknown }).cmuxGalleryPlayReport ?? null);
    // Opening the stage, measured for layout shift like a play step (frame/main.ts): gallery health's shift gate.
    const load = await page.evaluate(() => (window as unknown as { cmuxGalleryLoadReport?: unknown }).cmuxGalleryLoadReport ?? null);
    // An experiment case (`measure=1`) leaves its frame timings per step (frame/experimentRunner.ts).
    const experiment = await page.evaluate(() => (window as unknown as { cmuxGalleryExperimentReport?: unknown }).cmuxGalleryExperimentReport ?? null);
    // A page that is not a stage (the gallery shell) may ask for time to settle its own frames.
    if (typeof params.settleMs === "number" && params.settleMs > 0) await page.waitForTimeout(Math.min(params.settleMs, 15_000));
    await page.evaluate((p) => { document.documentElement.dataset.galleryParams = JSON.stringify(p); }, params);
    const geometrySelections: GeometrySelection[] | undefined = process.env.CMUX_GEOMETRY_SELECTORS
      ? parseSelectorMap(JSON.parse(readFileSync(process.env.CMUX_GEOMETRY_SELECTORS, "utf8")), process.env.CMUX_GEOMETRY_SELECTORS)[item.id] : undefined;
    if (freezeLoops) await freezeInfiniteAnimations(page);
    if (geometrySelections) await prepareGeometryCapture(page, typeof params.auditScroll === "string" ? params.auditScroll : undefined);
    const clip = await captureClip(page);
    await page.screenshot({ path: join(outputDir, `${safeFilePart(item.id)}-${engine}.png`), ...(clip ? { clip } : { fullPage: true }) });
    const screenshotName = `${safeFilePart(item.id)}-${engine}.png`;
    // The design specs' geometry rules, read from the stage as screenshotted (webviews/src/gallery/invariants.ts): gallery health's geometry gate.
    const invariants = await page.evaluate(() => (window as unknown as { cmuxGalleryInvariants?: () => unknown }).cmuxGalleryInvariants?.() ?? null).catch(() => null);
    // After the screenshot and invariants, so axe's script tag changes nothing they read.
    const axe = engine === "chromium" ? await axeViolations(page) : null;
    const screenshotPath = join(outputDir, screenshotName);
    const result: Record<string, unknown> = { id: item.id, engine, screenshot: screenshotName, params, ready, readyMs, readyCpuMs, readyCaptureCpuMs: cpuReady && captureCpuKnown ? Math.round(captureCpuS * 1000) : null, revision, play, load, invariants, axe, ...(experiment ? { experiment } : {}), ...(videoName ? { video: videoName } : {}) };
    if (workflow) result.workflowEvidence = { beforeSteps, afterSteps, final: { screenshot: screenshotName, axDigest: await axDigest() }, timingIncludesEvidenceCapture: false };
    if (geometrySelections) result.geometry = await collectGeometry(page, geometrySelections, { schemaVersion: 1, revision, capture: { caseId: item.id, engine, theme: String(params.colorScheme), viewport: { width, height }, deviceScaleFactor: DEFAULT_DEVICE_SCALE, screenshot: screenshotName, screenshotSha256: "", coordinateSpace: "css-px" } }, outputDir);
    if (stills.length) result.steps = stills.sort((a, b) => a.index - b.index);
    if (baselineDir) {
      const baselinePath = join(baselineDir, screenshotName);
      if (existsSync(baselinePath)) {
        const { png, result: diff } = diffPng(readFileSync(screenshotPath), readFileSync(baselinePath), threshold);
        const diffName = `${safeFilePart(item.id)}-${engine}-diff.png`;
        await writeFile(join(outputDir, diffName), png);
        result.diff = diff;
        result.diffImage = diffName;
      } else result.diff = { percentage: null, passed: true, missingBaseline: true };
    }
    return result;
  } finally {
    await context.close();
    if (recording && videoName) await rename(await recording.path(), join(outputDir, videoName)).catch(() => undefined);
  }
}

export function renderIndex(results: Record<string, unknown>[]): string {
  const withLatency = results.map((result) => {
    const play = result.play;
    if (!play || typeof play !== "object" || !Array.isArray((play as { steps?: unknown }).steps)) return result;
    const steps = (play as { steps: unknown[] }).steps;
    const latency = settleSummary(steps.map((step) => step && typeof step === "object" ? (step as { settleMs?: unknown }).settleMs : undefined));
    return latency.count ? { ...result, latency } : result;
  });
  const data = JSON.stringify(withLatency).replace(/</g, "\\u003c");
  return `<!doctype html><meta charset="utf-8"><title>cmux gallery matrix</title><style>body{font:14px system-ui;margin:24px;background:#f5f5f5;color:#222}header{position:sticky;top:0;background:#f5f5f5;padding:8px 0;z-index:2}label{margin-right:12px}select{margin-left:4px}.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(360px,1fr));gap:16px}.card{background:white;padding:10px;border-radius:8px;box-shadow:0 1px 4px #0002}.card img{width:100%;image-rendering:auto}.card video{width:100%;margin-top:8px}.meta{display:flex;justify-content:space-between;gap:8px}.diff{color:#a11}.pass{color:#176b2c}.cell{font-size:12px;margin-right:8px}.cell.fail{color:#a11}.cell.warn{color:#9a6700}.cell.pass{color:#176b2c}.play pre{font-size:11px;white-space:pre-wrap}</style><header><strong>cmux gallery matrix</strong> <span id="count"></span><label>entry <select data-filter="entry"><option value="">all</option></select></label><label>variant <select data-filter="variant"><option value="">all</option></select></label><label>locale <select data-filter="locale"><option value="">all</option></select></label><label>theme <select data-filter="theme"><option value="">all</option></select></label><label>engine <select data-filter="engine"><option value="">all</option></select></label></header><main class="grid" id="grid"></main><script>const results=${data};const esc=(s)=>String(s).replace(/[&<>\"]/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','\"':'&quot;'}[c]));function playCells(result){const p=result.play;if(!p||!p.steps)return '';const cls=p.steps.reduce((s,x)=>s+x.layoutShift,0);const frames=p.steps.flatMap(x=>x.longFrames);const raf=p.steps.some(x=>x.frameSource==='raf');const fail=!raf&&frames.some(f=>f>33);const shift=p.steps.some(x=>x.problems.some(m=>m.startsWith('layout')||m.startsWith('anchor')));const latency=result.latency;const cell=(name,state,text)=>'<span class="cell '+state+'">'+name+': '+state+' '+text+'</span>';const latencyCell=latency?.count?cell('settle','pass',latency.p50.toFixed(1)+' / '+latency.p95.toFixed(1)+' / '+latency.max.toFixed(1)+' ms ('+latency.count+')'):'';const detail=p.steps.map(x=>x.status+' '+x.step+(x.problems.length?': '+x.problems.join('; '):'')).join('\\n');return '<details class="play"><summary>'+cell('layout shift',shift?'fail':'pass','CLS '+cls.toFixed(3))+' '+cell('long frames',fail?'fail':frames.length?'warn':'pass',frames.length+(frames.length?' (max '+Math.max(...frames).toFixed(1)+' ms)':'')+(raf?' · software-rendered, not a gate':''))+(latencyCell?' '+latencyCell:'')+'</summary><pre>'+detail.replace(/</g,'&lt;')+(p.error?'\\n'+p.error:'')+'</pre></details>'}const filters=[...document.querySelectorAll('select')];const values=(key)=>[...new Set(results.map(r=>r.params?.[key]??(key==='engine'?r.engine:'' )).filter(Boolean))].sort();for(const s of filters){for(const v of values(s.dataset.filter)){const o=document.createElement('option');o.value=v;o.textContent=v;s.append(o)}s.onchange=render}function render(){const active=Object.fromEntries(filters.map(s=>[s.dataset.filter,s.value]));const shown=results.filter(r=>Object.entries(active).every(([k,v])=>!v||String(k==='engine'?r.engine:r.params?.[k]??'')===v));document.querySelector('#count').textContent=shown.length+'/'+results.length;document.querySelector('#grid').innerHTML=shown.map(r=>{const d=r.diff;const provenance=r.revision?'<small>head '+esc(r.revision.sha||'unknown').slice(0,12)+' · '+esc(r.revision.source||'')+'</small>':'';const video=r.video?'<video controls preload=\"metadata\" src=\"'+esc(r.video)+'\"></video>':'';return '<article class="card"><div class="meta"><strong>'+r.id+'</strong><span>'+r.engine+'</span></div><img loading="lazy" src="'+r.screenshot+'"><small>'+Object.entries(r.params||{}).map(([k,v])=>k+'='+v).join(' · ')+'</small>'+provenance+video+(r.diffImage?'<img loading="lazy" src="'+r.diffImage+'"><span class="'+(d.passed?'pass':'diff')+'">diff '+(d.percentage??0).toFixed(3)+'%</span>':'')+playCells(r)+'</article>'}).join('')}render();</script>`;
}

export async function runLocal(args: { manifest: string; galleryDir: string; outputDir: string; baselineDir?: string; threshold: number; engines: Engine[]; shardCount: number; shardIndex: number; caseTimeoutMs?: number; concurrency?: number }, browserTypes = engines): Promise<Record<string, unknown>[]> {
  const caseTimeoutMs = args.caseTimeoutMs ?? DEFAULT_CASE_TIMEOUT_MS;
  if (!Number.isFinite(caseTimeoutMs) || caseTimeoutMs <= 0) throw new Error("case timeout must be a positive number");
  const concurrency = args.concurrency ?? 1;
  if (!Number.isInteger(concurrency) || concurrency < 1) throw new Error("concurrency must be a positive integer");
  const cases = parseManifest(JSON.parse(await readFile(args.manifest, "utf8")));
  const selected = shardCases(cases, args.shardCount, args.shardIndex);
  await mkdir(args.outputDir, { recursive: true });
  const server = selected.some((item) => !/^https?:\/\//.test(item.path_or_url)) ? await serveDirectory(resolve(args.galleryDir)) : null;
  // One browser per engine per worker: a worker that recycles its crashed browser never closes
  // a page another worker is rendering.
  const workers: Map<Engine, Browser>[] = [];
  const launch = async (engine: Engine): Promise<Browser> => browserTypes[engine].launch({ headless: true, timeout: 30_000, ...(engine === "chromium" ? (process.env.CMUX_CHROME_HEADLESS_SHELL ? { executablePath: process.env.CMUX_CHROME_HEADLESS_SHELL } : { channel: "chrome" }) : {}) });
  const screenshotName = (item: MatrixCase, engine: Engine) => `${safeFilePart(item.id)}-${engine}.png`;
  const inputKey = (engine: Engine): Record<string, unknown> | undefined => {
    const variants = INPUT_KEYS?.variants;
    const value = variants && typeof variants === "object" ? (variants as Record<string, unknown>)[engine] : undefined;
    if (!value || typeof value !== "object") return undefined;
    const raw = value as Record<string, unknown>;
    const family = typeof INPUT_KEYS?.family === "string" ? INPUT_KEYS.family : "desktop-gallery";
    const key = typeof raw.key === "string" ? raw.key : undefined;
    if (!key) return undefined;
    return {
      schema: "cmux.desktop-input-key/v1",
      family,
      runtime: "linux-gallery",
      variant: engine,
      key,
      files: raw.files,
      revision: raw.revision ?? raw.rev ?? INPUT_KEYS?.revision,
      store: `${family}-linux-gallery-${engine}-${key}`,
    };
  };
  const failedResult = (item: MatrixCase, engine: Engine, error: unknown): Record<string, unknown> => {
    const key = inputKey(engine);
    return {
      id: item.id,
      engine,
      screenshot: screenshotName(item, engine),
      params: item.params ?? {},
      ready: "error",
      error: error instanceof Error ? error.message : String(error),
      ...(key ? { input_key: key } : {}),
    };
  };
  const renderOne = async (browsers: Map<Engine, Browser>, item: MatrixCase, engine: Engine): Promise<Record<string, unknown>> => {
    const started = Date.now();
    let result: Record<string, unknown>;
    try {
      if (!browsers.has(engine)) browsers.set(engine, await launch(engine));
      result = await withTimeout(
        renderCase(server?.baseUrl ?? "", item, engine, args.outputDir, args.baselineDir, args.threshold, browsers.get(engine)!),
        caseTimeoutMs,
        `${item.id} ${engine}`,
      );
    } catch (firstError) {
      // A long matrix can lose a renderer process late in the run (Playwright reports
      // "Target crashed" or "browser has been closed"). Recycle that engine once and retry
      // the case so one transient target failure does not discard the entire matrix.
      console.error(`gallery matrix: ${item.id} ${engine} failed; recycling browser and retrying: ${firstError instanceof Error ? firstError.message : String(firstError)}`);
      const previous = browsers.get(engine);
      await closeBrowser(previous);
      try {
        const replacement = await launch(engine);
        browsers.set(engine, replacement);
        result = await withTimeout(
          renderCase(server?.baseUrl ?? "", item, engine, args.outputDir, args.baselineDir, args.threshold, replacement),
          caseTimeoutMs,
          `${item.id} ${engine} retry`,
        );
      } catch (secondError) {
        // A timed-out call may still own its context. Close before the next case so a dead
        // target cannot leave work running in the background or poison later screenshots.
        await closeBrowser(browsers.get(engine));
        browsers.delete(engine);
        // Preserve a broken result and continue the other cases. compareRuns will report this
        // case as broken and the matrix still publishes the useful screenshots it collected.
        console.error(`gallery matrix: ${item.id} ${engine} failed after browser recycle: ${secondError instanceof Error ? secondError.message : String(secondError)}`);
        result = failedResult(item, engine, secondError);
      }
    }
    const key = inputKey(engine);
    if (key) result.input_key = key;
    console.log(`rendered ${item.id} ${engine} ready=${String(result.ready)} ${Date.now() - started}ms`);
    return result;
  };
  try {
    // Every case still gets a fresh context and page. With concurrency N, N workers take the next
    // case in manifest order; results keep that order whichever worker finishes first.
    const jobs = selected.flatMap((item) => args.engines.map((engine) => ({ item, engine })));
    const results: Record<string, unknown>[] = new Array(jobs.length);
    let next = 0;
    // Every browser launches before any case renders: a launch that fails stops the run with no
    // worker still launching or rendering, and the cleanup below closes each one that started.
    for (let worker = 0; worker < (Math.min(concurrency, jobs.length) || 1); worker++) {
      const browsers = new Map<Engine, Browser>();
      workers.push(browsers);
      for (const engine of args.engines) browsers.set(engine, await launch(engine));
    }
    await Promise.all(workers.map(async (browsers) => {
      while (next < jobs.length) {
        const index = next++;
        results[index] = await renderOne(browsers, jobs[index]!.item, jobs[index]!.engine);
      }
    }));
    await writeFile(join(args.outputDir, "results.json"), `${JSON.stringify(results, null, 2)}\n`);
    await writeFile(join(args.outputDir, "index.html"), renderIndex(results));
    if (results.some((r) => (r.diff as DiffResult | undefined)?.passed === false)) process.exitCode = 1;
    if (results.some((r) => (r.play as { status?: string } | null)?.status === "fail")) process.exitCode = 1;
    // A gallery stage that never reported ready (or failed to mount) is a failed case, not a picture.
    const isStage = (r: Record<string, unknown>) => selected.some((item) => item.id === r.id && item.path_or_url.startsWith("frame.html"));
    const unready = results.filter((r) => isStage(r) && r.ready !== "1");
    if (unready.length) {
      console.error(`gallery matrix: ${unready.length} case(s) not ready: ${unready.slice(0, 5).map((r) => r.id).join(", ")}`);
      process.exitCode = 1;
    }
    return results;
  } finally {
    try { await Promise.all(workers.flatMap((browsers) => [...browsers.values()]).map((browser) => closeBrowser(browser))); }
    finally { server?.close(); }
  }
}

function shellQuote(value: string): string { return `'${value.replaceAll("'", "'\\''")}'`; }

/** Finish VM allocation before its caller cleans up the recorded IDs. */
export async function createAllVms<T>(count: number, create: (shard: number) => Promise<T>): Promise<T[]> {
  const results = await Promise.allSettled(Array.from({ length: count }, (_, shard) => create(shard)));
  const failed = results.filter((result): result is PromiseRejectedResult => result.status === "rejected");
  if (failed.length) throw new AggregateError(failed.map((result) => result.reason), "Gallery VM allocation failed");
  return results.map((result) => (result as PromiseFulfilledResult<T>).value);
}

async function runFreestyle(args: { manifest: string; galleryDir: string; outputDir: string; threshold: number; engines: Engine[]; caseTimeoutMs: number; vmCount: number; snapshot: string; keyFile: string; apiUrl?: string }): Promise<void> {
  const { Freestyle } = await import("freestyle");
  // The key is read from its file and only ever sent to the Freestyle API; never printed or logged.
  const key = readFileSync(args.keyFile, "utf8").trim();
  if (!key) throw new Error("Freestyle key file is empty");
  const client = new Freestyle({ apiKey: key, baseUrl: args.apiUrl ?? "https://beta-api.freestyle.sh" });
  const cases = parseManifest(JSON.parse(await readFile(args.manifest, "utf8")));
  const runId = `gallery-${randomUUID().slice(0, 8)}`;
  // The shared Freestyle account holds other cmux work: VMs are created and deleted ONLY by the
  // exact ids this ledger records. Never delete from a list call, by name or by a prefix match.
  const ledgerPath = resolve(LEDGER_PATH);
  await mkdir(dirname(ledgerPath), { recursive: true });
  const leftover = undeletedLedgerIds(ledgerPath);
  if (leftover.length) throw new Error(`the ledger still holds ${leftover.length} undeleted VM id(s) from run ${readLedger(ledgerPath).runId}; run with --freestyle-cleanup first`);
  const ledger: Ledger = { runId, createdAt: new Date().toISOString(), vmIds: [], pausedVmIds: [], deletedVmIds: [] };
  writeLedger(ledgerPath, ledger);
  const vms: Array<{ id: string; vm: any; shard: number }> = [];
  let interrupted = false;
  const onSignal = () => { interrupted = true; };
  process.once("SIGINT", onSignal); process.once("SIGTERM", onSignal);
  const pauseExact = async (id: string) => { await (vms.find((entry) => entry.id === id)?.vm ?? client.vms.ref(id)).pause(); };
  try {
    await createAllVms(args.vmCount, async (shard) => {
      const created = await client.vms.create({ snapshotId: args.snapshot, displayName: `${runId}-${shard}`, idleTimeoutSeconds: FREESTYLE_IDLE_SECONDS, metadata: { cmux: "gallery-matrix", runId }, firewall: { rules: [{ action: "allow", source: {}, destination: { public: true } }] } });
      const entry = { id: created.vmId, vm: created.vm, shard };
      vms.push(entry); ledger.vmIds.push(created.vmId); writeLedger(ledgerPath, ledger);
      console.error(`freestyle: created ${created.vmId} (shard ${shard}, run ${runId})`);
    });
    const remoteRoot = `/tmp/${runId}`;
    const source = readFileSync(new URL(import.meta.url), "utf8");
    const packageJson = readFileSync(new URL("./package.json", import.meta.url), "utf8");
    const manifest = readFileSync(args.manifest, "utf8");
    const galleryFiles: Array<{ path: string; data: Buffer }> = [];
    async function collect(dir: string) { for (const item of await readdir(dir, { withFileTypes: true })) { const path = join(dir, item.name); if (item.isDirectory()) await collect(path); else galleryFiles.push({ path: relative(resolve(args.galleryDir), path), data: readFileSync(path) }); } }
    await collect(resolve(args.galleryDir));
    // Every shard runs to the end: one shard's failure must not drop the others' pictures.
    const failures: string[] = [];
    await Promise.allSettled(vms.map(async ({ vm, shard }) => {
      await vm.fs.writeTextFile(`${remoteRoot}/runner.ts`, source, { mode: 0o644 });
      for (const module of ["geometry-collector.ts", "geometry.ts", "geometry-containers.ts"]) await vm.fs.writeTextFile(`${remoteRoot}/${module}`, await readFile(join(import.meta.dir, module), "utf8"), { mode: 0o644 });
      await vm.fs.writeTextFile(`${remoteRoot}/package.json`, packageJson, { mode: 0o644 });
      await vm.fs.writeTextFile(`${remoteRoot}/manifest.json`, manifest, { mode: 0o644 });
      for (const file of galleryFiles) {
        await vm.exec({ command: `mkdir -p ${shellQuote(dirname(`${remoteRoot}/gallery/${file.path}`))}`, timeoutMs: 30_000, linuxUser: "root" });
        await vm.fs.writeFile(`${remoteRoot}/gallery/${file.path}`, file.data, { mode: 0o644 });
      }
      const selected = shardCases(cases, args.vmCount, shard);
      await vm.fs.writeTextFile(`${remoteRoot}/shard.json`, `${JSON.stringify(selected)}\n`, { mode: 0o644 });
      // Two steps, each under the 5-minute exec cap: the toolchain, then the shard's screenshots.
      // Each step's output is kept beside the run (shard-<n>.log) for a failed shard.
      // Chromium runs as the system Google Chrome (channel "chrome"), never Playwright's bundled build.
      const installNames = args.engines.map((engine) => (engine === "chromium" ? "chrome" : engine));
      const steps = [
        `set -eu; cd ${shellQuote(remoteRoot)}; bun install --no-save; CI=1 bunx playwright install --with-deps ${installNames.join(" ")}`,
        // `timeout` ends the step inside the exec cap, so a slow shard still reports its log.
        `set -eu; cd ${shellQuote(remoteRoot)}; CMUX_BROWSER_TESTS=1 CMUX_GALLERY_IN_VM=1 timeout 280 bun runner.ts --manifest shard.json --gallery-dir gallery --output-dir output --engines ${args.engines.join(",")} --threshold ${args.threshold} --case-timeout-ms ${args.caseTimeoutMs}`,
      ];
      const logPath = join(args.outputDir, `shard-${shard}.log`);
      await mkdir(args.outputDir, { recursive: true });
      for (const [index, command] of steps.entries()) {
        const result = await vm.exec({ command, timeoutMs: 300_000, linuxUser: "root" });
        await writeFile(logPath, `## step ${index + 1} exit ${result.statusCode ?? "?"}\n${result.stdout ?? ""}\n${result.stderr ?? ""}\n`, { flag: "a" });
        if (result.statusCode !== 0) {
          const failure = `Freestyle shard ${shard} step ${index + 1} failed (exit ${result.statusCode ?? "none"}); see ${logPath}`;
          failures.push(failure);
          // The render step fails on a failed check, after it wrote its results: fetch them anyway.
          if (index === 0) throw new Error(failure);
        }
      }
      await vm.exec({ command: `tar -czf ${shellQuote(`${remoteRoot}/output.tar.gz`)} -C ${shellQuote(`${remoteRoot}/output`)} .`, timeoutMs: 30_000, linuxUser: "root" });
      const archive = Buffer.from(await vm.fs.readFile(`${remoteRoot}/output.tar.gz`));
      const shardDir = join(args.outputDir, `shard-${shard}`);
      await mkdir(shardDir, { recursive: true });
      const archivePath = join(args.outputDir, `.shard-${shard}.tar.gz`);
      await writeFile(archivePath, archive);
      const extracted = spawnSync("tar", ["-xzf", archivePath, "-C", shardDir]);
      if (extracted.status !== 0) throw new Error(`could not extract Freestyle shard ${shard}`);
      await rm(archivePath, { force: true });
    })).then((settled) => {
      for (const outcome of settled)
        if (outcome.status === "rejected") failures.push(outcome.reason instanceof Error ? outcome.reason.message : String(outcome.reason));
    });
    if (interrupted) throw new Error("interrupted");
    const combined: Record<string, unknown>[] = [];
    for (let shard = 0; shard < args.vmCount; shard += 1) {
      const shardDir = `shard-${shard}`;
      if (!existsSync(join(args.outputDir, shardDir, "results.json"))) continue;
      const shardResults = JSON.parse(await readFile(join(args.outputDir, shardDir, "results.json"), "utf8")) as Record<string, unknown>[];
      for (const result of shardResults) {
        if (typeof result.screenshot === "string") result.screenshot = `${shardDir}/${result.screenshot}`;
        if (typeof result.diffImage === "string") result.diffImage = `${shardDir}/${result.diffImage}`;
        combined.push(result);
      }
    }
    await writeFile(join(args.outputDir, "results.json"), `${JSON.stringify(combined, null, 2)}\n`);
    await writeFile(join(args.outputDir, "index.html"), renderIndex(combined));
    // The run is published with its failures in it; the exit status says it failed.
    for (const failure of [...new Set(failures)]) console.error(failure);
    if (failures.length) process.exitCode = 1;
  } finally {
    try {
      await pauseLedgerIds(ledgerPath, pauseExact);
      console.error(`freestyle: paused ${ledger.vmIds.join(", ")} (run ${runId}; ledger ${ledgerPath})`);
    } catch (error) { console.error(`Freestyle pause failed: ${error instanceof Error ? error.message : String(error)}`); process.exitCode = 1; }
    process.removeListener("SIGINT", onSignal); process.removeListener("SIGTERM", onSignal);
  }
}

/** Pauses the ledger's unsettled ids (exact ids only), after a crashed or failed run. */
async function cleanupLedger(keyFile: string, apiUrl?: string): Promise<void> {
  const { Freestyle } = await import("freestyle");
  const client = new Freestyle({ apiKey: readFileSync(keyFile, "utf8").trim(), baseUrl: apiUrl ?? "https://beta-api.freestyle.sh" });
  const ledgerPath = resolve(LEDGER_PATH);
  if (!existsSync(ledgerPath)) return;
  await pauseLedgerIds(ledgerPath, async (id) => { await client.vms.ref(id).pause(); });
}

/** Copies a run's output to cmux-lawrence:~/cmux-gallery/matrix/<run>/ (tailnet-only HTTPS). */
export function publishRun(outputDir: string, run: string, host = "cmux-lawrence"): string {
  if (!/^[A-Za-z0-9._-]+$/.test(run)) throw new Error("--publish-run must be a plain name");
  const made = spawnSync("ssh", ["-o", "BatchMode=yes", host, `mkdir -p cmux-gallery/matrix/${run}`], { stdio: "inherit" });
  if (made.status !== 0) throw new Error(`could not create the run folder on ${host}`);
  const copied = spawnSync("rsync", ["-a", "--delete", "--exclude", ".*", `${resolve(outputDir)}/`, `${host}:cmux-gallery/matrix/${run}/`], { stdio: "inherit" });
  if (copied.status !== 0) throw new Error(`rsync to ${host} failed`);
  return `${PUBLISH_URL}/${run}/`;
}

async function main(): Promise<void> {
  const { values } = parseArgs({ options: { "dry-run": { type: "boolean", default: false }, "publish-run": { type: "string" }, "publish-host": { type: "string", default: "cmux-lawrence" }, "freestyle-cleanup": { type: "boolean", default: false }, manifest: { type: "string" }, "gallery-dir": { type: "string" }, "output-dir": { type: "string", default: "gallery-matrix-output" }, baseline: { type: "string" }, threshold: { type: "string", default: "0" }, engines: { type: "string", default: "chromium,webkit" }, "shard-count": { type: "string", default: "1" }, "shard-index": { type: "string", default: "0" }, "case-timeout-ms": { type: "string", default: String(DEFAULT_CASE_TIMEOUT_MS) }, concurrency: { type: "string", default: "1" }, "freestyle-vms": { type: "string" }, "freestyle-snapshot": { type: "string", default: "freestyle/ubuntu-sm" }, "freestyle-key-file": { type: "string", default: "/Users/lawrence/.secrets/freestyle-cmux-next-dev-20261004.key" }, "freestyle-api-url": { type: "string" } } });
  if (values["freestyle-cleanup"]) return cleanupLedger(values["freestyle-key-file"], values["freestyle-api-url"]);
  if (!values.manifest || !values["gallery-dir"]) throw new Error("--manifest and --gallery-dir are required");
  if (values["dry-run"]) {
    const cases = parseManifest(JSON.parse(await readFile(values.manifest, "utf8")));
    for (const item of cases) console.log(queryUrl(item.path_or_url, item.params));
    console.error(`gallery matrix: ${cases.length} cases (dry run, no browser)`);
    return;
  }
  const publish = () => { if (values["publish-run"]) console.log(`matrix: ${publishRun(values["output-dir"], values["publish-run"], values["publish-host"])}`); };
  const threshold = Number(values.threshold); const engines = parseEngineList(values.engines); const caseTimeoutMs = Number(values["case-timeout-ms"]); if (!Number.isFinite(threshold) || threshold < 0) throw new Error("--threshold must be a non-negative number"); if (!Number.isFinite(caseTimeoutMs) || caseTimeoutMs <= 0) throw new Error("--case-timeout-ms must be a positive number"); const concurrency = Number(values.concurrency); if (!Number.isInteger(concurrency) || concurrency < 1) throw new Error("--concurrency must be a positive integer");
  if (values["freestyle-vms"]) {
    await runFreestyle({ manifest: values.manifest, galleryDir: values["gallery-dir"], outputDir: values["output-dir"], threshold, engines, caseTimeoutMs, vmCount: Number(values["freestyle-vms"]), snapshot: values["freestyle-snapshot"], keyFile: values["freestyle-key-file"], apiUrl: values["freestyle-api-url"] });
    return publish();
  }
  // A browser on a developer laptop interrupts its owner: render only inside a VM (or CI, which sets
  // CMUX_GALLERY_IN_VM=1 on its runner). Use --freestyle-vms N, or --dry-run to list the cases.
  if (!IN_VM) throw new Error("the matrix renders only on Freestyle VMs or CI: pass --freestyle-vms N, or --dry-run");
  await runLocal({ manifest: values.manifest, galleryDir: values["gallery-dir"], outputDir: values["output-dir"], baselineDir: values.baseline, threshold, engines, caseTimeoutMs, shardCount: Number(values["shard-count"]), shardIndex: Number(values["shard-index"]), concurrency });
  publish();
}

if (import.meta.main) await main();

/** The URL a case opens (exported for the tests). */
export const stageUrlForTest = queryUrl;
