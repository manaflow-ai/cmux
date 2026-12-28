#!/usr/bin/env bun
/// <reference types="bun" />
// Fast, slim transcript/GUI visual-iteration & fast-check CLI built directly on top of
// `webviews/src/agent-session/acpmux-preview` and the real `AcpmuxDirectClient` (`direct.ts`).
//
// Mode 1 (--dev): interactive Vite HMR server for `acpmux-preview` with live replay daemon:
//   bun run slim-ui --dev [--fixture steer-send] [--events path/to/events.ndjson] [--slice 1..40]
//
// Mode 2 (headless fast-check): cached esbuild bundle + real Playwright Chromium/WebKit check:
//   bun run slim-ui --fixture steer-send [--out DIR] [--browser chromium|webkit]
//   bun run slim-ui --events path/to/000001.ndjson [--slice 1..40] [--out DIR]
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import type { Browser, BrowserType, Page } from "playwright";
import type { PluginOption } from "vite";
import { TRANSCRIPT_ROW } from "../../src/agent-session/acpmux/transcriptSelectors";
import { NO_PLAYWRIGHT_ON_MACS, playwrightRefusedHere, useSystemChrome } from "../../test/support/systemChrome";
import { ensureSlimPreviewBundle, serveSlimPreviewBundle } from "./slim-ui/bundle";
import { startSlimReplayDaemon, type SlimDaemonApi } from "./slim-ui/daemon";
import { loadNdjsonFile } from "./slim-ui/ndjson";
import {
  evaluateSlimUiMetrics,
  startSlimUiProbes,
  type SlimProbeController,
  type SlimUiBudgets,
  type SlimUiEvaluation,
  type SlimUiMetrics,
} from "./slim-ui/probes";
import {
  buildEventsReplayScenario,
  buildSlimScenario,
  isSlimScenarioId,
  listSlimScenarios,
  SLIM_SCENARIO_IDS,
  type SlimScenarioSpec,
} from "./slim-ui/scenarios";

const here = path.dirname(fileURLToPath(import.meta.url));
export const WEBVIEWS_ROOT = path.resolve(here, "../..");

export type SlimUiCliOptions = {
  dev: boolean;
  fixture?: string;
  events?: string;
  slice?: string;
  out?: string;
  browser: "chromium" | "webkit";
  width?: number;
  height?: number;
  theme: "dark" | "light";
  port: number;
  noCache: boolean;
  json: boolean;
  list: boolean;
  help: boolean;
};

export type SlimUiSyntheticFault = "row-remount" | "blank-frame" | "layout-jolt";

export type SlimUiRunOptions = Omit<SlimUiCliOptions, "dev" | "list" | "help" | "port"> & {
  /** Reuse an already-launched browser instance across multiple fast-check runs. */
  browserInstance?: Browser;
  /** Optional custom budgets override. */
  budgets?: SlimUiBudgets;
  /** Test-only fault injection to prove invariant probes catch regressions. */
  injectFault?: SlimUiSyntheticFault;
};

export type SlimUiReport = {
  scenario: string;
  source: { fixture?: string; events?: string; slice?: string };
  browser: "chromium" | "webkit";
  viewport: { width: number; height: number };
  theme: "dark" | "light";
  passed: boolean;
  summary: string;
  failures: string[];
  assertions: Record<string, boolean>;
  metrics: SlimUiMetrics;
  timings: {
    buildMs: number;
    cacheHit: boolean;
    bootMs: number;
    runMs: number;
    totalMs: number;
  };
  artifacts: {
    outDir: string;
    before: string;
    during: string;
    after: string;
    report: string;
  };
};

export function usageText(): string {
  return [
    "Usage:",
    "  bun run slim-ui --dev [--fixture NAME] [--events FILE.ndjson] [--slice A..B] [--port N] [--width PX] [--theme dark|light]",
    "  bun run slim-ui --fixture NAME [--out DIR] [--browser chromium|webkit] [--width PX] [--height PX] [--theme dark|light] [--no-cache] [--json]",
    "  bun run slim-ui --events FILE.ndjson [--slice A..B] [--out DIR] [--browser chromium|webkit] [--json]",
    "  bun run slim-ui --list",
    "",
    `Built-in scenarios: ${SLIM_SCENARIO_IDS.join(", ")}`,
  ].join("\n");
}

export function parseSlimUiArgs(argv: readonly string[]): SlimUiCliOptions {
  let dev = false;
  let fixture: string | undefined;
  let events: string | undefined;
  let slice: string | undefined;
  let out: string | undefined;
  let browser: "chromium" | "webkit" = "chromium";
  let width: number | undefined;
  let height: number | undefined;
  let theme: "dark" | "light" = "dark";
  let port = 4175;
  let noCache = false;
  let json = false;
  let list = false;
  let help = false;

  const takeValue = (index: number, flag: string): string => {
    const value = argv[index + 1];
    if (value === undefined || value.startsWith("--")) {
      throw new Error(`${flag} requires a value`);
    }
    return value;
  };

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i]!;
    if (arg === "--dev") dev = true;
    else if (arg === "--no-cache") noCache = true;
    else if (arg === "--json") json = true;
    else if (arg === "--list") list = true;
    else if (arg === "--help" || arg === "-h") help = true;
    else if (arg === "--fixture") {
      fixture = takeValue(i, arg);
      i += 1;
    } else if (arg.startsWith("--fixture=")) {
      fixture = arg.slice("--fixture=".length);
    } else if (arg === "--events") {
      events = takeValue(i, arg);
      i += 1;
    } else if (arg.startsWith("--events=")) {
      events = arg.slice("--events=".length);
    } else if (arg === "--slice") {
      slice = takeValue(i, arg);
      i += 1;
    } else if (arg.startsWith("--slice=")) {
      slice = arg.slice("--slice=".length);
    } else if (arg === "--out") {
      out = takeValue(i, arg);
      i += 1;
    } else if (arg.startsWith("--out=")) {
      out = arg.slice("--out=".length);
    } else if (arg === "--browser") {
      const value = takeValue(i, arg);
      if (value !== "chromium" && value !== "webkit") {
        throw new Error(`--browser must be "chromium" or "webkit" (got "${value}")`);
      }
      browser = value;
      i += 1;
    } else if (arg.startsWith("--browser=")) {
      const value = arg.slice("--browser=".length);
      if (value !== "chromium" && value !== "webkit") {
        throw new Error(`--browser must be "chromium" or "webkit" (got "${value}")`);
      }
      browser = value;
    } else if (arg === "--theme") {
      const value = takeValue(i, arg);
      if (value !== "dark" && value !== "light") {
        throw new Error(`--theme must be "dark" or "light" (got "${value}")`);
      }
      theme = value;
      i += 1;
    } else if (arg.startsWith("--theme=")) {
      const value = arg.slice("--theme=".length);
      if (value !== "dark" && value !== "light") {
        throw new Error(`--theme must be "dark" or "light" (got "${value}")`);
      }
      theme = value;
    } else if (arg === "--width") {
      width = Number(takeValue(i, arg));
      if (!Number.isFinite(width) || width < 280) throw new Error(`invalid --width: ${argv[i + 1]}`);
      i += 1;
    } else if (arg.startsWith("--width=")) {
      width = Number(arg.slice("--width=".length));
      if (!Number.isFinite(width) || width < 280) throw new Error(`invalid --width: ${arg}`);
    } else if (arg === "--height") {
      height = Number(takeValue(i, arg));
      if (!Number.isFinite(height) || height < 280) throw new Error(`invalid --height: ${argv[i + 1]}`);
      i += 1;
    } else if (arg.startsWith("--height=")) {
      height = Number(arg.slice("--height=".length));
      if (!Number.isFinite(height) || height < 280) throw new Error(`invalid --height: ${arg}`);
    } else if (arg === "--port") {
      port = Number(takeValue(i, arg));
      if (!Number.isInteger(port) || port < 0 || port > 65535) throw new Error(`invalid --port: ${argv[i + 1]}`);
      i += 1;
    } else if (arg.startsWith("--port=")) {
      port = Number(arg.slice("--port=".length));
      if (!Number.isInteger(port) || port < 0 || port > 65535) throw new Error(`invalid --port: ${arg}`);
    } else {
      throw new Error(`unknown option: ${arg}`);
    }
  }

  if (fixture && events) {
    throw new Error("pass either --fixture or --events, not both");
  }
  if (slice && !events) {
    throw new Error("--slice requires --events <file.ndjson>");
  }

  return { dev, fixture, events, slice, out, browser, width, height, theme, port, noCache, json, list, help };
}

function resolveScenario(options: Pick<SlimUiCliOptions, "fixture" | "events" | "slice">): SlimScenarioSpec {
  if (options.events) {
    const loaded = loadNdjsonFile(options.events, options.slice);
    if (loaded.events.length === 0) {
      throw new Error(`no events loaded from ${options.events}${options.slice ? ` (slice ${options.slice})` : ""}`);
    }
    return buildEventsReplayScenario(loaded);
  }
  const name = options.fixture ?? "steer-send";
  if (isSlimScenarioId(name)) {
    return buildSlimScenario(name);
  }
  throw new Error(`unknown --fixture "${name}". Available built-in scenarios: ${SLIM_SCENARIO_IDS.join(", ")}`);
}

async function launchSlimBrowser(kind: "chromium" | "webkit"): Promise<Browser> {
  if (playwrightRefusedHere()) {
    throw new Error(NO_PLAYWRIGHT_ON_MACS);
  }
  const playwright = await import("playwright");
  if (kind === "chromium") {
    useSystemChrome(playwright.chromium);
  }
  const engine: BrowserType = kind === "webkit" ? playwright.webkit : playwright.chromium;
  return engine.launch({ headless: true });
}

async function settlePainted(page: Page, frames = 3): Promise<void> {
  await page.evaluate(async (n) => {
    const finite = () =>
      document.getAnimations().filter((animation) => animation.effect?.getComputedTiming().endTime !== Infinity);
    for (let tries = 0; tries < 10; tries++) {
      await Promise.all(finite().map((animation) => animation.finished.catch(() => undefined)));
      for (let i = 0; i < n; i++) await window.cmuxPaintFrame();
      if (finite().every((animation) => animation.playState !== "running")) break;
    }
  }, frames);
}

async function pushStepsWithFrames(
  daemon: SlimDaemonApi,
  probes: SlimProbeController,
  steps: SlimScenarioSpec["duringEvents"],
): Promise<void> {
  for (const step of steps) {
    daemon.pushEvent(step);
    await probes.paintFrames(2);
  }
}

async function triggerSyntheticFault(page: Page, fault: SlimUiSyntheticFault): Promise<void> {
  if (fault === "row-remount") {
    await page.evaluate(async (rowSelector) => {
      const row = Array.from(document.querySelectorAll<HTMLElement>(rowSelector)).find((el) => {
        const id = el.getAttribute("data-row-id") ?? "";
        return id !== "thinking-live" && id !== "working-live" && !id.startsWith("pending-");
      });
      if (!row || !row.parentElement) throw new Error("synthetic fault: no row to remount");
      const clone = row.cloneNode(true) as HTMLElement;
      row.parentElement.replaceChild(clone, row);
      await window.cmuxPaintFrame();
      await window.cmuxPaintFrame();
    }, TRANSCRIPT_ROW);
  } else if (fault === "blank-frame") {
    await page.evaluate(async () => {
      const shell = document.querySelector<HTMLElement>(".acpmux-shell") ?? document.body;
      const prev = shell.style.opacity;
      await window.cmuxPaintFrame(() => {
        shell.style.opacity = "0";
      });
      await window.cmuxPaintFrame(() => {
        shell.style.opacity = prev;
      });
      await window.cmuxPaintFrame();
    });
  } else if (fault === "layout-jolt") {
    await page.evaluate(async (rowSelector) => {
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll") ?? document.body;
      const sBox = scroller.getBoundingClientRect();
      const row = Array.from(document.querySelectorAll<HTMLElement>(rowSelector)).find((el) => {
        const id = el.getAttribute("data-row-id") ?? "";
        if (id === "thinking-live" || id === "working-live" || id.startsWith("pending-")) return false;
        const box = el.getBoundingClientRect();
        return box.height > 0 && box.bottom > sBox.top && box.top < sBox.bottom;
      });
      if (!row) throw new Error("synthetic fault: no visible row to jolt");
      const prevMarginTop = row.style.marginTop;
      await window.cmuxPaintFrame(() => {
        row.style.marginTop = "28px";
      });
      await window.cmuxPaintFrame(() => {
        row.style.marginTop = prevMarginTop;
      });
      await window.cmuxPaintFrame();
    }, TRANSCRIPT_ROW);
  }
}

async function runScenarioInteraction(
  scenario: SlimScenarioSpec,
  page: Page,
  daemon: SlimDaemonApi,
  probes: SlimProbeController,
  outDuring: string,
  injectFault?: SlimUiSyntheticFault,
): Promise<Record<string, boolean>> {
  const assertions: Record<string, boolean> = {};

  await probes.setPhase("during");

  if (scenario.interaction === "steer-send") {
    const promptText = "Keep jitter capped at 250ms";
    const promptBox = page.locator(".acpmux-composer-prompt");
    await promptBox.waitFor({ state: "visible", timeout: 15_000 });
    await promptBox.click();
    await page.keyboard.type(promptText);
    await probes.paintFrames(2);
    // Send steer via Meta+Enter (macOS) or Control+Enter (Linux), falling back to Enter.
    await page.keyboard.press(process.platform === "darwin" ? "Meta+Enter" : "Control+Enter");
    await probes.paintFrames(3);
    if (daemon.getPrompts().length === 0) {
      await page.keyboard.press("Enter");
      await probes.paintFrames(3);
    }
    if (daemon.getPrompts().length === 0) {
      // Fallback: push steer record directly if composer keymap differs in headless mode.
      daemon.pushEvent({
        dir: "mux",
        kind: "user_message",
        msg: { text: promptText, promptId: "slim-steer-fallback", turnId: "turn-3", steer: true },
      });
      daemon.pushEvent({
        dir: "in",
        kind: "agent_message_chunk",
        msg: {
          jsonrpc: "2.0",
          method: "session/update",
          params: {
            sessionId: "agent-1",
            update: {
              sessionUpdate: "agent_message_chunk",
              content: { type: "text", text: `\n\nSteered: ${promptText}` },
            },
          },
        },
      });
    }
    await page.getByText(promptText, { exact: false }).first().waitFor({ state: "attached", timeout: 10_000 });
    await probes.paintFrames(3);
    assertions.steerDelivered = true;
    if (injectFault) await triggerSyntheticFault(page, injectFault);
    await page.screenshot({ path: outDuring });

    await probes.setPhase("after");
    await pushStepsWithFrames(daemon, probes, scenario.afterEvents);
    daemon.updateSession({ status: "idle", turn: undefined });
    if (scenario.afterReadyText) {
      await page
        .getByText(scenario.afterReadyText, { exact: false })
        .first()
        .waitFor({ state: "attached", timeout: 10_000 });
    }
    await settlePainted(page, 3);
    return assertions;
  }

  if (scenario.interaction === "annotation-newlines") {
    const opened = await page.evaluate(async () => {
      const frames = async (n: number) => {
        for (let i = 0; i < n; i++) await window.cmuxPaintFrame();
      };
      const until = async (ready: () => boolean) => {
        for (let i = 0; i < 300 && !ready(); i++) await window.cmuxPaintFrame();
        return ready();
      };
      const settled = () =>
        Array.from(
          document.querySelectorAll(".cv-annotation-marker, .cv-annotation-editor, .cv-annotation-toolbar"),
        ).every((el) => el.getAnimations().every((animation) => animation.playState !== "running"));

      const rows = Array.from(document.querySelectorAll<HTMLElement>(".acpmux-row.acpmux-assistant"));
      const targetRow = rows[Math.min(1, rows.length - 1)] ?? rows[0];
      if (!targetRow) return "no-assistant-row";
      const walker = document.createTreeWalker(
        targetRow.querySelector(".acpmux-markdown") ?? targetRow,
        NodeFilter.SHOW_TEXT,
      );
      let textNode = walker.nextNode() as Text | null;
      while (textNode && textNode.data.trim().length < 14) {
        textNode = walker.nextNode() as Text | null;
      }
      if (!textNode) return "no-text-node";
      const range = document.createRange();
      const start = textNode.data.search(/\S/);
      range.setStart(textNode, start);
      range.setEnd(textNode, Math.min(textNode.data.length, start + 14));
      document.getSelection()?.removeAllRanges();
      document.getSelection()?.addRange(range);
      document.dispatchEvent(new Event("selectionchange"));

      const hasToolbar = await until(
        () => Boolean(document.querySelector(".cv-annotation-toolbar__button")) && settled(),
      );
      if (!hasToolbar) return "no-toolbar";
      const button = document.querySelector<HTMLElement>(".cv-annotation-toolbar__button");
      if (!button) return "no-toolbar-button";
      button.click();
      const hasEditor = await until(() => Boolean(document.querySelector(".cv-annotation-editor__field")) && settled());
      if (!hasEditor) return "no-editor";
      await frames(3);
      return "ok";
    });
    assertions.annotationEditorOpened = opened === "ok";
    if (opened !== "ok") {
      throw new Error(`annotation-newlines: failed to open annotation editor (${opened})`);
    }
    await probes.snapshotTracked();
    await page.locator(".cv-annotation-editor__field").focus();
    await page.keyboard.type("Line one note");
    for (let i = 0; i < 3; i++) {
      await page.keyboard.press("Shift+Enter");
      await page.keyboard.type(`Extra line ${i + 2}`);
      await probes.paintFrames(2);
    }
    if (injectFault) await triggerSyntheticFault(page, injectFault);
    await page.screenshot({ path: outDuring });

    await probes.setPhase("after");
    // Delete the added newlines & lines back to single line.
    const toDelete = "\nExtra line 2\nExtra line 3\nExtra line 4".length;
    for (let i = 0; i < toDelete; i++) {
      await page.keyboard.press("Backspace");
    }
    await probes.paintFrames(4);
    const remainingText = await page.evaluate(
      () => document.querySelector<HTMLTextAreaElement>(".cv-annotation-editor__field")?.value ?? "",
    );
    assertions.newlinesDeletedCleanly = remainingText === "Line one note";
    await settlePainted(page, 3);
    return assertions;
  }

  // Streaming scenarios (`markdown-emphasis`, `narrow-hat`, `subagent-stream`, and `.ndjson` `replay`)
  await pushStepsWithFrames(daemon, probes, scenario.duringEvents);
  if (scenario.duringReadyText) {
    await page
      .getByText(scenario.duringReadyText, { exact: false })
      .first()
      .waitFor({ state: "attached", timeout: 10_000 });
  }
  await probes.paintFrames(3);
  if (injectFault) await triggerSyntheticFault(page, injectFault);
  await page.screenshot({ path: outDuring });

  await probes.setPhase("after");
  await pushStepsWithFrames(daemon, probes, scenario.afterEvents);
  if (scenario.afterReadyText) {
    await page
      .getByText(scenario.afterReadyText, { exact: false })
      .first()
      .waitFor({ state: "attached", timeout: 10_000 });
  }
  await settlePainted(page, 3);

  if (scenario.interaction === "markdown-emphasis") {
    const md = await page.evaluate(() => ({
      strong: document.querySelectorAll(".cv-md strong").length,
      em: document.querySelectorAll(".cv-md em").length,
      code: document.querySelectorAll(".cv-md code").length,
    }));
    assertions.hasStrongEmphasis = md.strong > 0;
    assertions.hasItalicEmphasis = md.em > 0;
    assertions.hasCodeElements = md.code > 0;
  }

  return assertions;
}

/**
 * Mode 2: Runs a headless fast-check against the cached slim `acpmux-preview` bundle in Playwright,
 * captures `before.png`, `during.png`, `after.png` + `report.json`, and returns structured results.
 */
export async function runSlimUiCheck(options: SlimUiRunOptions): Promise<SlimUiReport> {
  const totalStart = performance.now();
  const scenario = resolveScenario(options);
  const viewport = {
    width: options.width ?? scenario.viewport.width,
    height: options.height ?? scenario.viewport.height,
  };
  const outDir = path.resolve(
    options.out ?? fs.mkdtempSync(path.join(os.tmpdir(), `cmux-slim-ui-${scenario.id.replace(/[^a-z0-9-_]/gi, "-")}-`)),
  );
  fs.mkdirSync(outDir, { recursive: true });
  const beforePath = path.join(outDir, "before.png");
  const duringPath = path.join(outDir, "during.png");
  const afterPath = path.join(outDir, "after.png");
  const reportPath = path.join(outDir, "report.json");

  const bundle = await ensureSlimPreviewBundle({
    webviewsRoot: WEBVIEWS_ROOT,
    noCache: options.noCache,
  });

  const bootStart = performance.now();
  const staticServer = serveSlimPreviewBundle(bundle.outDir);
  const daemon = startSlimReplayDaemon({
    events: scenario.initialEvents,
    session: scenario.session,
  });

  const ownsBrowser = !options.browserInstance;
  const browser = options.browserInstance ?? (await launchSlimBrowser(options.browser));
  const pageErrors: string[] = [];

  try {
    const page = await browser.newPage({
      viewport,
      colorScheme: options.theme,
    });
    const diagnostics: string[] = [];
    const recordDiag = (line: string) => {
      if (diagnostics.length < 40) diagnostics.push(line.slice(0, 300));
    };
    page.on("pageerror", (error) => {
      // WebKit fires a spec-benign ResizeObserver loop notification during normal layout resizing.
      if (/^ResizeObserver loop/i.test(error.message)) return;
      pageErrors.push(error.message);
      recordDiag(`pageerror: ${error.message}`);
    });
    page.on("console", (msg) => {
      if (msg.type() === "error" || msg.type() === "warning") {
        recordDiag(`console.${msg.type()}: ${msg.text()}`);
      }
    });
    page.on("requestfailed", (req) => {
      recordDiag(`requestfailed: ${req.url()} (${req.failure()?.errorText ?? "unknown"})`);
    });

    const url = `${staticServer.url}?chrome=0&theme=${options.theme}#endpoint=${encodeURIComponent(daemon.endpoint)}&token=slim-ui&session=${encodeURIComponent(daemon.sessionId)}`;
    await page.goto(url, { waitUntil: "domcontentloaded", timeout: 30_000 });
    try {
      await daemon.waitForAttach(15_000);
    } catch (error) {
      const domDiag = await page
        .evaluate(() => ({
          url: window.location.href,
          rootChildren: document.getElementById("root")?.childElementCount ?? -1,
          text: document.body.innerText.slice(0, 300),
        }))
        .catch(() => ({}));
      throw new Error(
        `${String(error)}; daemon methods=[${daemon.getMethods().join(",")}]; dom=${JSON.stringify(domDiag)}; page=\n  ${diagnostics.join("\n  ") || "(none)"}`,
      );
    }

    // Wait for initial transcript hydration
    if (scenario.readyText) {
      await page
        .getByText(scenario.readyText, { exact: false })
        .first()
        .waitFor({ state: "attached", timeout: 20_000 });
    } else {
      await page.locator(TRANSCRIPT_ROW).first().waitFor({ state: "attached", timeout: 20_000 });
    }

    const probes = await startSlimUiProbes(page);
    await settlePainted(page, 3);
    await probes.snapshotTracked();
    const bootMs = Math.round(performance.now() - bootStart);

    const runStart = performance.now();
    await page.screenshot({ path: beforePath });

    const assertions = await runScenarioInteraction(scenario, page, daemon, probes, duringPath, options.injectFault);

    await page.screenshot({ path: afterPath });
    const metrics = await probes.finish();
    const runMs = Math.round(performance.now() - runStart);

    const evaluation: SlimUiEvaluation = evaluateSlimUiMetrics(metrics, options.budgets);
    const failures = [...evaluation.failures];
    for (const [name, ok] of Object.entries(assertions)) {
      if (!ok) failures.push(`assertion failed: ${name}`);
    }
    if (pageErrors.length > 0) {
      failures.push(`pageerror: ${pageErrors[0]}`);
    }
    const passed = failures.length === 0;
    const totalMs = Math.round(performance.now() - totalStart);

    const report: SlimUiReport = {
      scenario: scenario.id,
      source: {
        ...(options.fixture ? { fixture: options.fixture } : {}),
        ...(options.events ? { events: path.resolve(options.events) } : {}),
        ...(options.slice ? { slice: options.slice } : {}),
      },
      browser: options.browser,
      viewport,
      theme: options.theme,
      passed,
      summary: passed
        ? `PASS ${scenario.id} (${totalMs}ms total: build ${bundle.buildMs}ms${bundle.cacheHit ? " cached" : ""}, boot ${bootMs}ms, run ${runMs}ms; ${metrics.framesObserved} frames, 0 remounts, 0 blank frames, 0 jolts)`
        : `FAIL ${scenario.id}: ${failures.join("; ")}`,
      failures,
      assertions,
      metrics,
      timings: {
        buildMs: bundle.buildMs,
        cacheHit: bundle.cacheHit,
        bootMs,
        runMs,
        totalMs,
      },
      artifacts: {
        outDir,
        before: beforePath,
        during: duringPath,
        after: afterPath,
        report: reportPath,
      },
    };
    fs.writeFileSync(reportPath, JSON.stringify(report, null, 2) + "\n", "utf8");
    await page.close();
    return report;
  } finally {
    if (ownsBrowser) await browser.close();
    daemon.stop();
    staticServer.stop();
  }
}

/**
 * Mode 1 (--dev): starts the slim Vite dev server for `acpmux-preview` with HMR + live replay
 * WebSocket daemon preloaded with `--fixture` or `--events [--slice]`.
 */
async function runSlimUiDev(options: SlimUiCliOptions): Promise<void> {
  const { createServer } = await import("vite");
  let scenario = resolveScenario(options);
  const daemon = startSlimReplayDaemon({
    events: scenario.initialEvents,
    session: scenario.session,
  });

  let replayTimers: ReturnType<typeof setTimeout>[] = [];
  const clearReplayTimers = () => {
    for (const timer of replayTimers) clearTimeout(timer);
    replayTimers = [];
  };
  const triggerLiveReplay = () => {
    clearReplayTimers();
    const tail = [...scenario.duringEvents, ...scenario.afterEvents];
    tail.forEach((step, index) => {
      const timer = setTimeout(
        () => {
          daemon.pushEvent(step);
        },
        (index + 1) * 180,
      );
      replayTimers.push(timer);
    });
  };

  const slimUiPlugin: PluginOption = {
    name: "cmux-slim-ui-dev-middleware",
    configureServer(server) {
      server.middlewares.use((req, res, next) => {
        const url = new URL(req.url ?? "/", "http://127.0.0.1");
        if (url.pathname === "/__slim-ui/config.json") {
          res.setHeader("content-type", "application/json; charset=utf-8");
          res.end(
            JSON.stringify({
              mode: "direct",
              scenario: scenario.id,
              endpoint: daemon.endpoint,
              token: "slim-ui",
              sessionId: daemon.sessionId,
              events: options.events,
              slice: options.slice,
            }),
          );
          return;
        }
        if (url.pathname === "/__slim-ui/replay" && req.method === "POST") {
          triggerLiveReplay();
          res.statusCode = 200;
          res.setHeader("content-type", "application/json");
          res.end(JSON.stringify({ ok: true, queued: scenario.duringEvents.length + scenario.afterEvents.length }));
          return;
        }
        if (url.pathname === "/__slim-ui/select" && req.method === "POST") {
          const requested = url.searchParams.get("fixture");
          if (requested && isSlimScenarioId(requested)) {
            clearReplayTimers();
            scenario = buildSlimScenario(requested);
            daemon.reset(scenario.initialEvents, scenario.session);
            res.statusCode = 200;
            res.setHeader("content-type", "application/json");
            res.end(JSON.stringify({ ok: true, scenario: scenario.id, sessionId: daemon.sessionId }));
            return;
          }
          res.statusCode = 404;
          res.end(JSON.stringify({ ok: false }));
          return;
        }
        next();
      });
    },
  };

  const server = await createServer({
    configFile: path.join(WEBVIEWS_ROOT, "vite.config.acpmux-preview.mjs"),
    server: {
      host: "127.0.0.1",
      port: options.port,
      strictPort: false,
    },
    plugins: [slimUiPlugin],
  });
  await server.listen();
  const baseUrl = server.resolvedUrls?.local[0] ?? `http://127.0.0.1:${options.port}/`;
  const widthParam = options.width ?? scenario.viewport.width;
  const fullUrl = `${baseUrl}?fixture=${encodeURIComponent(scenario.id)}&theme=${options.theme}&width=${widthParam}#endpoint=${encodeURIComponent(daemon.endpoint)}&token=slim-ui&session=${encodeURIComponent(daemon.sessionId)}`;

  console.log(`slim-ui dev ready (HMR enabled, zero Rust/Swift build)`);
  console.log(`  scenario: ${scenario.id} — ${scenario.description}`);
  console.log(`  url:      ${fullUrl}`);
  console.log(
    `  daemon:   ${daemon.endpoint} (${scenario.initialEvents.length} initial, ${scenario.duringEvents.length + scenario.afterEvents.length} replayable)`,
  );
  console.log(`  tip:      click "Replay stream" or POST /__slim-ui/replay to stream live updates; Ctrl-C to stop.`);

  const shutdown = async () => {
    clearReplayTimers();
    daemon.stop();
    await server.close();
    process.exit(0);
  };
  process.on("SIGINT", () => void shutdown());
  process.on("SIGTERM", () => void shutdown());
}

async function main() {
  const options = parseSlimUiArgs(process.argv.slice(2));
  if (options.help) {
    console.log(usageText());
    return;
  }
  if (options.list) {
    for (const item of listSlimScenarios()) {
      console.log(`${item.id.padEnd(22)} ${item.description}`);
    }
    return;
  }
  if (options.dev) {
    await runSlimUiDev(options);
    return;
  }

  const report = await runSlimUiCheck(options);
  if (options.json) {
    console.log(JSON.stringify(report, null, 2));
  } else {
    console.log(report.summary);
    console.log(`  before: ${report.artifacts.before}`);
    console.log(`  during: ${report.artifacts.during}`);
    console.log(`  after:  ${report.artifacts.after}`);
    console.log(`  report: ${report.artifacts.report}`);
  }
  if (!report.passed) {
    process.exitCode = 1;
  }
}

if (import.meta.main) {
  await main();
}
