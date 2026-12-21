#!/usr/bin/env bun
/// <reference types="bun" />
/**
 * Persistent warm headless Chromium + HMR visual-proof daemon & CLI.
 *
 * Eliminates the 2-5s cold Chromium boot and multi-second webviews rebuild tax on every UI
 * iteration by keeping one warm headless Chromium process (+ optional warm Vite HMR server) alive
 * behind a local Unix socket or loopback HTTP endpoint, serving isolated ephemeral-context shots
 * in <1.5s with 2x Retina PNG screenshots, DOM geometry & invariant checks, CDP 120Hz frame-budget
 * telemetry, and optional pixel-diffing.
 *
 * Usage:
 *   bun scripts/visual-proof-daemon.ts start [--socket PATH | --port PORT] [--idle-ms MS] [--vite-url URL | --warm-gallery] [--foreground] [--json]
 *   bun scripts/visual-proof-daemon.ts status [--socket PATH | --port PORT] [--json]
 *   bun scripts/visual-proof-daemon.ts stop [--socket PATH | --port PORT] [--json]
 *   bun scripts/visual-proof-daemon.ts shot (--url URL | --gallery ENTRY[/VARIANT] | --html FILE) [options] [--json]
 *   bun scripts/visual-proof-daemon.ts bench [--shots N] [--html FILE] [--json]
 *   bun scripts/visual-proof-daemon.ts diff --before A.png --after B.png [--diff-out D.png] [--json]
 */
import { spawn } from "node:child_process";
import fs from "node:fs";
import fsp from "node:fs/promises";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { NO_PLAYWRIGHT_ON_MACS, playwrightRefusedHere } from "../test/support/systemChrome";
import {
  DEFAULT_GALLERY_SHOT_TIMEOUT_MS,
  DEFAULT_SHOT_TIMEOUT_MS,
  defaultSocketPath,
  defaultStateFilePath,
  VisualProofDaemon,
} from "./visual-proof/daemon";
import { diffPngBuffers } from "./visual-proof/invariants";
import type {
  DaemonStatus,
  ShotAction,
  VisualProofShotRequest,
  VisualProofShotResponse,
  VisualProofTheme,
} from "./visual-proof/types";

export type DaemonTarget = {
  socketPath?: string;
  host?: string;
  port?: number;
  stateFilePath: string;
};

export type ParsedCliCommand =
  | {
      command: "help";
      json: boolean;
    }
  | {
      command: "start";
      json: boolean;
      foreground: boolean;
      target: DaemonTarget;
      idleTimeoutMs?: number;
      maxConcurrentContexts?: number;
      maxShotsBeforeRecycle?: number;
      maxMemoryMb?: number;
      viteUrl?: string;
      warmGallery: boolean;
      galleryPort?: number;
    }
  | {
      command: "status";
      json: boolean;
      target: DaemonTarget;
    }
  | {
      command: "stop";
      json: boolean;
      target: DaemonTarget;
    }
  | {
      command: "shot";
      json: boolean;
      target: DaemonTarget;
      autoStart: boolean;
      failOnViolation: boolean;
      viteUrl?: string;
      warmGallery: boolean;
      shot: VisualProofShotRequest;
    }
  | {
      command: "bench";
      json: boolean;
      shots: number;
      htmlPath?: string;
      width: number;
      height: number;
      deviceScaleFactor: number;
    }
  | {
      command: "diff";
      json: boolean;
      beforePath: string;
      afterPath: string;
      diffOutPath?: string;
      threshold?: number;
    };

const HELP_TEXT = `cmux-visual-proof — warm headless Chromium + HMR visual-proof daemon (<1.5s shots)

Commands:
  start   Start persistent warm headless Chromium daemon (Unix socket by default)
  status  Inspect daemon health, browser PID, shot latency, and memory stats
  stop    Gracefully shut down daemon and verify zero orphan Chromium processes
  shot    Capture 2x Retina PNG + DOM geometry/invariants + CDP 120Hz telemetry (+ optional pixel-diff)
  bench   Measure cold Chromium launch-per-shot vs warm daemon shot wall-clock ms
  diff    Compute pixel-diff (% changed + diff bounding box) between two PNG files

Common flags:
  --socket PATH           Unix domain socket path (default: $TMPDIR/cmux-visual-proof-$UID.sock)
  --port PORT             Use loopback HTTP 127.0.0.1:PORT instead of Unix socket
  --state-file PATH       Daemon state file path (default: $TMPDIR/cmux-visual-proof-$UID.json)
  --json                  Emit machine-readable JSON output

Shot flags:
  --url URL               Target HTTP(S) URL
  --gallery ID[/VARIANT]  Target gallery entry (requires --vite-url or --warm-gallery on daemon)
  --html FILE             Target local HTML file (served over ephemeral loopback origin)
  --out FILE              Write 2x Retina PNG screenshot to FILE
  --before FILE           Compare against baseline PNG and return % changed + diffBounds
  --diff-out FILE         Write highlighted pixel-diff PNG
  --width N               Viewport width in CSS px (default: 1280)
  --height N              Viewport height in CSS px (default: 800)
  --scale N               Device scale factor (default: 2)
  --theme dark|light|tinted
  --full-page             Capture full scrollable page
  --clip-selector CSS     Capture only a specific element
  --selector CSS          Record bounding rect for selector (repeatable)
  --hit-test CSS          Assert floating element is top-most via elementsFromPoint (repeatable)
  --no-overlap CSS        Assert matched elements do not overlap (repeatable)
  --css-var NAME          Read computed :root CSS custom property (repeatable)
  --expect-css-var K=V    Assert exact :root CSS custom property value (repeatable)
  --hover CSS             Action: hover selector (repeatable)
  --click CSS             Action: click selector (repeatable)
  --fill CSS=VALUE        Action: fill input selector with value (repeatable)
  --scroll-y N            Action: scroll window to Y px
  --action JSON           Raw ShotAction JSON object (repeatable)
  --telemetry / --no-telemetry
  --telemetry-frames N    Number of rAF frames to sample for 120Hz budget (default: 8)
  --telemetry-scroll CSS  Scroll container selector to drive during rAF FSL check
  --no-overflow-check     Disable horizontal overflow check
  --no-clip-check         Disable clipped-text check
  --no-contrast-check     Disable WCAG contrast check
  --no-hygiene-check      Disable console/pageerror/media/i18n hygiene check
  --fail-on-violation     Exit 1 if any invariant violation is detected
  --no-auto-start         Fail if daemon is not already running`;

function parseKeyValue(raw: string, flagName: string): [string, string] {
  const idx = raw.indexOf("=");
  if (idx <= 0) throw new Error(`${flagName} expects KEY=VALUE, got ${JSON.stringify(raw)}`);
  return [raw.slice(0, idx), raw.slice(idx + 1)];
}

function parsePositiveInt(raw: string, flagName: string): number {
  const n = Number(raw);
  if (!Number.isInteger(n) || n <= 0) {
    throw new Error(`Invalid ${flagName}: ${raw}`);
  }
  return n;
}

function parseNonNegativeInt(raw: string, flagName: string): number {
  const n = Number(raw);
  if (!Number.isInteger(n) || n < 0) {
    throw new Error(`Invalid ${flagName}: ${raw}`);
  }
  return n;
}

export function parseCliArgs(argv: readonly string[]): ParsedCliCommand {
  if (argv.length === 0 || argv[0] === "--help" || argv[0] === "-h" || argv[0] === "help") {
    return { command: "help", json: argv.includes("--json") };
  }

  const cmd = argv[0]!;
  let json = false;
  let socketPath: string | undefined;
  let host = "127.0.0.1";
  let port: number | undefined;
  let stateFilePath = defaultStateFilePath();

  const takeValue = (i: number, flag: string): string => {
    const val = argv[i + 1];
    if (val === undefined) throw new Error(`Missing value for ${flag}`);
    return val;
  };

  if (cmd === "status" || cmd === "stop") {
    for (let i = 1; i < argv.length; i += 1) {
      const arg = argv[i]!;
      if (arg === "--json") json = true;
      else if (arg === "--socket") socketPath = takeValue(i++, arg);
      else if (arg === "--port") port = parsePositiveInt(takeValue(i++, arg), arg);
      else if (arg === "--host") host = takeValue(i++, arg);
      else if (arg === "--state-file") stateFilePath = takeValue(i++, arg);
      else if (arg === "--help" || arg === "-h") return { command: "help", json };
      else throw new Error(`Unknown argument for ${cmd}: ${arg}`);
    }
    const target = { socketPath, host, port, stateFilePath };
    return cmd === "status" ? { command: "status", json, target } : { command: "stop", json, target };
  }

  if (cmd === "start") {
    let foreground = false;
    let idleTimeoutMs: number | undefined;
    let maxConcurrentContexts: number | undefined;
    let maxShotsBeforeRecycle: number | undefined;
    let maxMemoryMb: number | undefined;
    let viteUrl: string | undefined;
    let warmGallery = false;
    let galleryPort: number | undefined;

    for (let i = 1; i < argv.length; i += 1) {
      const arg = argv[i]!;
      if (arg === "--json") json = true;
      else if (arg === "--foreground") foreground = true;
      else if (arg === "--socket") socketPath = takeValue(i++, arg);
      else if (arg === "--port") port = parseNonNegativeInt(takeValue(i++, arg), arg);
      else if (arg === "--host") host = takeValue(i++, arg);
      else if (arg === "--state-file") stateFilePath = takeValue(i++, arg);
      else if (arg === "--idle-ms") idleTimeoutMs = parseNonNegativeInt(takeValue(i++, arg), arg);
      else if (arg === "--max-contexts") maxConcurrentContexts = parsePositiveInt(takeValue(i++, arg), arg);
      else if (arg === "--max-shots") maxShotsBeforeRecycle = parsePositiveInt(takeValue(i++, arg), arg);
      else if (arg === "--max-memory-mb") maxMemoryMb = parsePositiveInt(takeValue(i++, arg), arg);
      else if (arg === "--vite-url") viteUrl = takeValue(i++, arg);
      else if (arg === "--warm-gallery") warmGallery = true;
      else if (arg === "--gallery-port") galleryPort = parseNonNegativeInt(takeValue(i++, arg), arg);
      else if (arg === "--help" || arg === "-h") return { command: "help", json };
      else throw new Error(`Unknown argument for start: ${arg}`);
    }
    return {
      command: "start",
      json,
      foreground,
      target: {
        socketPath: port === undefined ? (socketPath ?? defaultSocketPath()) : undefined,
        host,
        port,
        stateFilePath,
      },
      idleTimeoutMs,
      maxConcurrentContexts,
      maxShotsBeforeRecycle,
      maxMemoryMb,
      viteUrl,
      warmGallery,
      galleryPort,
    };
  }

  if (cmd === "shot") {
    let autoStart = true;
    let failOnViolation = false;
    let viteUrl: string | undefined;
    let warmGallery = false;
    const selectors: string[] = [];
    const hitTestSelectors: string[] = [];
    const noOverlapSelectors: string[] = [];
    const cssVars: string[] = [];
    const expectedCssVars: Record<string, string> = {};
    const actions: ShotAction[] = [];
    const shot: VisualProofShotRequest = {};

    for (let i = 1; i < argv.length; i += 1) {
      const arg = argv[i]!;
      if (arg === "--json") json = true;
      else if (arg === "--socket") socketPath = takeValue(i++, arg);
      else if (arg === "--port") port = parsePositiveInt(takeValue(i++, arg), arg);
      else if (arg === "--host") host = takeValue(i++, arg);
      else if (arg === "--state-file") stateFilePath = takeValue(i++, arg);
      else if (arg === "--no-auto-start") autoStart = false;
      else if (arg === "--auto-start") autoStart = true;
      else if (arg === "--fail-on-violation") failOnViolation = true;
      else if (arg === "--vite-url") viteUrl = takeValue(i++, arg);
      else if (arg === "--warm-gallery") warmGallery = true;
      else if (arg === "--url") shot.url = takeValue(i++, arg);
      else if (arg === "--gallery") shot.gallery = takeValue(i++, arg);
      else if (arg === "--html") shot.htmlPath = path.resolve(takeValue(i++, arg));
      else if (arg === "--out") shot.outPath = path.resolve(takeValue(i++, arg));
      else if (arg === "--include-base64") shot.includeBase64 = true;
      else if (arg === "--before") shot.beforePath = path.resolve(takeValue(i++, arg));
      else if (arg === "--diff-out") shot.diffOutPath = path.resolve(takeValue(i++, arg));
      else if (arg === "--diff-threshold") shot.diffThreshold = Number(takeValue(i++, arg));
      else if (arg === "--width") shot.width = parsePositiveInt(takeValue(i++, arg), arg);
      else if (arg === "--height") shot.height = parsePositiveInt(takeValue(i++, arg), arg);
      else if (arg === "--scale") shot.deviceScaleFactor = Number(takeValue(i++, arg));
      else if (arg === "--full-page") shot.fullPage = true;
      else if (arg === "--clip-selector") shot.clipSelector = takeValue(i++, arg);
      else if (arg === "--theme") {
        const t = takeValue(i++, arg);
        if (t !== "dark" && t !== "light" && t !== "tinted") {
          throw new Error(`Invalid --theme: ${t}. Expected dark, light, or tinted`);
        }
        shot.theme = t as VisualProofTheme;
      } else if (arg === "--wait-until") {
        const w = takeValue(i++, arg);
        if (w !== "load" && w !== "domcontentloaded" && w !== "networkidle" && w !== "commit") {
          throw new Error(`Invalid --wait-until: ${w}`);
        }
        shot.waitUntil = w;
      } else if (arg === "--wait-for") shot.waitForSelector = takeValue(i++, arg);
      else if (arg === "--selector") selectors.push(takeValue(i++, arg));
      else if (arg === "--hit-test") hitTestSelectors.push(takeValue(i++, arg));
      else if (arg === "--no-overlap") noOverlapSelectors.push(takeValue(i++, arg));
      else if (arg === "--css-var") cssVars.push(takeValue(i++, arg));
      else if (arg === "--expect-css-var") {
        const [k, v] = parseKeyValue(takeValue(i++, arg), arg);
        expectedCssVars[k] = v;
      } else if (arg === "--hover") actions.push({ type: "hover", selector: takeValue(i++, arg) });
      else if (arg === "--click") actions.push({ type: "click", selector: takeValue(i++, arg) });
      else if (arg === "--fill") {
        const [sel, val] = parseKeyValue(takeValue(i++, arg), arg);
        actions.push({ type: "fill", selector: sel, value: val });
      } else if (arg === "--scroll-y") {
        actions.push({ type: "scroll", y: Number(takeValue(i++, arg)) });
      } else if (arg === "--action") {
        actions.push(JSON.parse(takeValue(i++, arg)) as ShotAction);
      } else if (arg === "--telemetry") shot.telemetry = true;
      else if (arg === "--no-telemetry") shot.telemetry = false;
      else if (arg === "--telemetry-frames") shot.telemetryFrames = parseNonNegativeInt(takeValue(i++, arg), arg);
      else if (arg === "--telemetry-scroll") shot.telemetryScrollSelector = takeValue(i++, arg);
      else if (arg === "--no-overflow-check") shot.checkOverflow = false;
      else if (arg === "--no-clip-check") shot.checkClippedText = false;
      else if (arg === "--no-contrast-check") shot.checkContrast = false;
      else if (arg === "--min-contrast") shot.minContrastRatio = Number(takeValue(i++, arg));
      else if (arg === "--no-hygiene-check") shot.checkRuntimeHygiene = false;
      else if (arg === "--timeout-ms") shot.timeoutMs = parsePositiveInt(takeValue(i++, arg), arg);
      else if (arg === "--help" || arg === "-h") return { command: "help", json };
      else throw new Error(`Unknown argument for shot: ${arg}`);
    }

    if (selectors.length > 0) shot.selectors = selectors;
    if (hitTestSelectors.length > 0) shot.hitTestSelectors = hitTestSelectors;
    if (noOverlapSelectors.length > 0) shot.noOverlapSelectors = noOverlapSelectors;
    if (cssVars.length > 0) shot.cssVars = cssVars;
    if (Object.keys(expectedCssVars).length > 0) shot.expectedCssVars = expectedCssVars;
    if (actions.length > 0) shot.actions = actions;

    return {
      command: "shot",
      json,
      target: { socketPath, host, port, stateFilePath },
      autoStart,
      failOnViolation,
      viteUrl,
      warmGallery,
      shot,
    };
  }

  if (cmd === "bench") {
    let shots = 5;
    let htmlPath: string | undefined;
    let width = 1280;
    let height = 800;
    let deviceScaleFactor = 2;
    for (let i = 1; i < argv.length; i += 1) {
      const arg = argv[i]!;
      if (arg === "--json") json = true;
      else if (arg === "--shots") shots = parsePositiveInt(takeValue(i++, arg), arg);
      else if (arg === "--html") htmlPath = path.resolve(takeValue(i++, arg));
      else if (arg === "--width") width = parsePositiveInt(takeValue(i++, arg), arg);
      else if (arg === "--height") height = parsePositiveInt(takeValue(i++, arg), arg);
      else if (arg === "--scale") deviceScaleFactor = Number(takeValue(i++, arg));
      else if (arg === "--help" || arg === "-h") return { command: "help", json };
      else throw new Error(`Unknown argument for bench: ${arg}`);
    }
    return { command: "bench", json, shots, htmlPath, width, height, deviceScaleFactor };
  }

  if (cmd === "diff") {
    let beforePath = "";
    let afterPath = "";
    let diffOutPath: string | undefined;
    let threshold: number | undefined;
    for (let i = 1; i < argv.length; i += 1) {
      const arg = argv[i]!;
      if (arg === "--json") json = true;
      else if (arg === "--before") beforePath = path.resolve(takeValue(i++, arg));
      else if (arg === "--after") afterPath = path.resolve(takeValue(i++, arg));
      else if (arg === "--diff-out") diffOutPath = path.resolve(takeValue(i++, arg));
      else if (arg === "--threshold") threshold = Number(takeValue(i++, arg));
      else if (arg === "--help" || arg === "-h") return { command: "help", json };
      else throw new Error(`Unknown argument for diff: ${arg}`);
    }
    if (!beforePath || !afterPath) {
      throw new Error("diff requires --before FILE and --after FILE");
    }
    return { command: "diff", json, beforePath, afterPath, diffOutPath, threshold };
  }

  throw new Error(`Unknown command: ${cmd}. Use --help for usage.`);
}

async function resolveConnection(target: DaemonTarget): Promise<{ socketPath?: string; host?: string; port?: number }> {
  if (target.socketPath) return { socketPath: target.socketPath };
  if (target.port !== undefined) return { host: target.host ?? "127.0.0.1", port: target.port };
  try {
    const raw = await fsp.readFile(target.stateFilePath, "utf8");
    const state = JSON.parse(raw) as { socketPath?: string; port?: number };
    if (state.socketPath) return { socketPath: state.socketPath };
    if (typeof state.port === "number") return { host: "127.0.0.1", port: state.port };
  } catch {
    // Fall back to default Unix socket path.
  }
  return { socketPath: defaultSocketPath() };
}

export async function requestDaemon<T>(
  target: DaemonTarget,
  method: "GET" | "POST",
  urlPath: string,
  body?: unknown,
  timeoutMs = 30_000,
): Promise<{ status: number; data: T }> {
  const conn = await resolveConnection(target);
  const payload = body !== undefined ? JSON.stringify(body) : undefined;

  return await new Promise((resolve, reject) => {
    const req = http.request(
      {
        socketPath: conn.socketPath,
        host: conn.socketPath ? undefined : (conn.host ?? "127.0.0.1"),
        port: conn.socketPath ? undefined : conn.port,
        path: urlPath,
        method,
        timeout: timeoutMs,
        headers:
          payload !== undefined
            ? {
                "content-type": "application/json",
                "content-length": Buffer.byteLength(payload),
              }
            : undefined,
      },
      (res) => {
        const chunks: Buffer[] = [];
        res.on("data", (chunk) => chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk)));
        res.on("end", () => {
          const text = Buffer.concat(chunks).toString("utf8");
          try {
            const data = (text ? JSON.parse(text) : {}) as T;
            resolve({ status: res.statusCode ?? 500, data });
          } catch (error) {
            reject(new Error(`Invalid JSON from daemon (${res.statusCode}): ${text.slice(0, 200)}`, { cause: error }));
          }
        });
      },
    );
    req.on("timeout", () => {
      req.destroy(new Error(`Daemon request timed out after ${timeoutMs}ms`));
    });
    req.on("error", reject);
    if (payload !== undefined) req.write(payload);
    req.end();
  });
}

async function getLiveStatus(target: DaemonTarget): Promise<DaemonStatus | null> {
  try {
    const res = await requestDaemon<DaemonStatus>(target, "GET", "/status", undefined, 2500);
    if (res.status === 200 && res.data.running) return res.data;
    return null;
  } catch {
    return null;
  }
}

async function spawnBackgroundDaemon(options: {
  target: DaemonTarget;
  idleTimeoutMs?: number;
  maxConcurrentContexts?: number;
  maxShotsBeforeRecycle?: number;
  maxMemoryMb?: number;
  viteUrl?: string;
  warmGallery?: boolean;
  galleryPort?: number;
}): Promise<DaemonStatus> {
  const selfPath = fileURLToPath(import.meta.url);
  const args = [selfPath, "start", "--foreground", "--state-file", options.target.stateFilePath];
  if (options.target.port !== undefined) {
    args.push("--port", String(options.target.port));
    if (options.target.host) args.push("--host", options.target.host);
  } else {
    args.push("--socket", options.target.socketPath ?? defaultSocketPath());
  }
  if (options.idleTimeoutMs !== undefined) args.push("--idle-ms", String(options.idleTimeoutMs));
  if (options.maxConcurrentContexts !== undefined) args.push("--max-contexts", String(options.maxConcurrentContexts));
  if (options.maxShotsBeforeRecycle !== undefined) args.push("--max-shots", String(options.maxShotsBeforeRecycle));
  if (options.maxMemoryMb !== undefined) args.push("--max-memory-mb", String(options.maxMemoryMb));
  if (options.viteUrl) args.push("--vite-url", options.viteUrl);
  if (options.warmGallery) args.push("--warm-gallery");
  if (options.galleryPort !== undefined) args.push("--gallery-port", String(options.galleryPort));

  const child = spawn(process.execPath, args, {
    detached: true,
    stdio: "ignore",
    env: process.env,
  });
  child.unref();

  const deadline = Date.now() + 25_000;
  while (Date.now() < deadline) {
    const status = await getLiveStatus(options.target);
    if (status) return status;
    await new Promise((resolve) => setTimeout(resolve, 100));
  }
  throw new Error("Timed out waiting for visual-proof daemon to become ready");
}

async function runColdVsWarmBenchmark(options: {
  shots: number;
  htmlPath?: string;
  width: number;
  height: number;
  deviceScaleFactor: number;
  env: Record<string, string | undefined>;
  platform: string;
}): Promise<{
  shots: number;
  coldMs: number[];
  warmMs: number[];
  coldMedianMs: number;
  warmMedianMs: number;
  speedup: number;
}> {
  const fixtureHtml = options.htmlPath
    ? await fsp.readFile(options.htmlPath, "utf8")
    : `<!doctype html><html><head><style>
        body { margin: 0; font-family: system-ui, sans-serif; background: #121216; color: #f4f4f6; padding: 24px; }
        .card { background: #1e1e26; border: 1px solid #323240; border-radius: 10px; padding: 16px; max-width: 480px; }
      </style></head><body><div class="card" data-testid="bench-card"><h1>Visual Proof Benchmark</h1><p>Crisp 2x Retina layout & telemetry verification.</p></div></body></html>`;

  const shotPayload: VisualProofShotRequest = {
    html: fixtureHtml,
    width: options.width,
    height: options.height,
    deviceScaleFactor: options.deviceScaleFactor,
    selectors: ['[data-testid="bench-card"]'],
    telemetry: true,
    telemetryFrames: 0,
  };

  // Cold baseline: cold-start headless Chromium + identical 2x Retina shot + invariants + CDP metrics + teardown.
  const coldMs: number[] = [];
  for (let i = 0; i < options.shots; i += 1) {
    const t0 = performance.now();
    const coldDaemon = new VisualProofDaemon({
      port: 0,
      idleTimeoutMs: 0,
      env: options.env,
      platform: options.platform,
    });
    await coldDaemon.start();
    try {
      await coldDaemon.captureShot(shotPayload);
    } finally {
      await coldDaemon.stop();
    }
    coldMs.push(Math.round((performance.now() - t0) * 100) / 100);
  }

  // Warm daemon: one persistent Chromium process serving isolated ephemeral BrowserContext shots over Unix socket.
  const tmpDir = await fsp.mkdtemp(path.join(os.tmpdir(), "cmux-vp-bench-"));
  const socketPath = path.join(tmpDir, "bench.sock");
  const stateFilePath = path.join(tmpDir, "bench.json");
  const daemon = new VisualProofDaemon({
    socketPath,
    stateFilePath,
    idleTimeoutMs: 0,
    env: options.env,
    platform: options.platform,
  });
  await daemon.start();
  const warmMs: number[] = [];
  try {
    const target: DaemonTarget = { socketPath, stateFilePath };
    for (let i = 0; i < options.shots; i += 1) {
      const t0 = performance.now();
      const res = await requestDaemon<VisualProofShotResponse>(target, "POST", "/shot", shotPayload);
      if (res.status !== 200) {
        throw new Error(`Warm benchmark shot failed (${res.status})`);
      }
      warmMs.push(Math.round((performance.now() - t0) * 100) / 100);
    }
  } finally {
    await daemon.stop();
    await fsp.rm(tmpDir, { recursive: true, force: true }).catch(() => {});
  }

  const median = (arr: number[]) => {
    const s = [...arr].sort((a, b) => a - b);
    return s[Math.floor(s.length / 2)] ?? 0;
  };
  const coldMedianMs = median(coldMs);
  const warmMedianMs = median(warmMs);
  const speedup = warmMedianMs > 0 ? Math.round((coldMedianMs / warmMedianMs) * 100) / 100 : 0;

  return { shots: options.shots, coldMs, warmMs, coldMedianMs, warmMedianMs, speedup };
}

export async function runVisualProofCli(
  argv: readonly string[],
  env: Record<string, string | undefined> = process.env,
  platform: string = process.platform,
): Promise<number> {
  const parsed = parseCliArgs(argv);

  if (parsed.command === "help") {
    console.log(HELP_TEXT);
    return 0;
  }

  if (parsed.command === "diff") {
    const [beforeBuf, afterBuf] = await Promise.all([fsp.readFile(parsed.beforePath), fsp.readFile(parsed.afterPath)]);
    const { summary, diffPngBuffer } = diffPngBuffers(beforeBuf, afterBuf, {
      beforePath: parsed.beforePath,
      diffOutPath: parsed.diffOutPath,
      threshold: parsed.threshold,
    });
    if (parsed.diffOutPath && diffPngBuffer) {
      await fsp.mkdir(path.dirname(parsed.diffOutPath), { recursive: true });
      await fsp.writeFile(parsed.diffOutPath, diffPngBuffer);
    }
    if (parsed.json) {
      console.log(JSON.stringify(summary, null, 2));
    } else {
      console.log(
        `pixel-diff: ${summary.changedPixels}/${summary.totalPixels} (${summary.changedPercent}%) bounds=${JSON.stringify(summary.diffBounds)}`,
      );
    }
    return 0;
  }

  if (parsed.command === "status") {
    const status = await getLiveStatus(parsed.target);
    if (!status) {
      const offline = { running: false };
      if (parsed.json) console.log(JSON.stringify(offline, null, 2));
      else console.log("visual-proof daemon: not running");
      return 1;
    }
    if (parsed.json) {
      console.log(JSON.stringify(status, null, 2));
    } else {
      console.log(
        `visual-proof daemon: running pid=${status.pid} browserPid=${status.browserPid ?? "n/a"} endpoint=${status.endpoint} shots=${status.shotsServed} avg=${status.avgShotMs}ms`,
      );
    }
    return 0;
  }

  if (parsed.command === "stop") {
    const status = await getLiveStatus(parsed.target);
    if (!status) {
      if (parsed.json) console.log(JSON.stringify({ ok: true, wasRunning: false }, null, 2));
      else console.log("visual-proof daemon: not running");
      return 0;
    }
    await requestDaemon(parsed.target, "POST", "/shutdown", undefined, 5000).catch(() => {});
    const deadline = Date.now() + 5000;
    while (Date.now() < deadline) {
      const stillUp = await getLiveStatus(parsed.target);
      if (!stillUp) break;
      await new Promise((resolve) => setTimeout(resolve, 50));
    }
    if (parsed.json) {
      console.log(
        JSON.stringify({ ok: true, wasRunning: true, stoppedPid: status.pid, browserPid: status.browserPid }, null, 2),
      );
    } else {
      console.log(`visual-proof daemon: stopped pid=${status.pid}`);
    }
    return 0;
  }

  if (playwrightRefusedHere(env, platform)) {
    console.error(NO_PLAYWRIGHT_ON_MACS);
    return 2;
  }

  if (parsed.command === "bench") {
    const result = await runColdVsWarmBenchmark({
      shots: parsed.shots,
      htmlPath: parsed.htmlPath,
      width: parsed.width,
      height: parsed.height,
      deviceScaleFactor: parsed.deviceScaleFactor,
      env,
      platform,
    });
    if (parsed.json) {
      console.log(JSON.stringify(result, null, 2));
    } else {
      console.log(
        `visual-proof bench (${result.shots} shots): cold median=${result.coldMedianMs}ms -> warm median=${result.warmMedianMs}ms (${result.speedup}x speedup)`,
      );
    }
    return 0;
  }

  if (parsed.command === "start") {
    const existing = await getLiveStatus(parsed.target);
    if (existing) {
      if (parsed.json) console.log(JSON.stringify(existing, null, 2));
      else console.log(`visual-proof daemon: already running pid=${existing.pid} endpoint=${existing.endpoint}`);
      return 0;
    }

    if (!parsed.foreground) {
      const status = await spawnBackgroundDaemon({
        target: parsed.target,
        idleTimeoutMs: parsed.idleTimeoutMs,
        maxConcurrentContexts: parsed.maxConcurrentContexts,
        maxShotsBeforeRecycle: parsed.maxShotsBeforeRecycle,
        maxMemoryMb: parsed.maxMemoryMb,
        viteUrl: parsed.viteUrl,
        warmGallery: parsed.warmGallery,
        galleryPort: parsed.galleryPort,
      });
      if (parsed.json) console.log(JSON.stringify(status, null, 2));
      else {
        console.log(
          `visual-proof daemon: started pid=${status.pid} browserPid=${status.browserPid ?? "n/a"} endpoint=${status.endpoint} (launch=${status.browserLaunchMs}ms)`,
        );
      }
      return 0;
    }

    const daemon = new VisualProofDaemon({
      socketPath: parsed.target.socketPath,
      host: parsed.target.host,
      port: parsed.target.port,
      stateFilePath: parsed.target.stateFilePath,
      idleTimeoutMs: parsed.idleTimeoutMs,
      maxConcurrentContexts: parsed.maxConcurrentContexts,
      maxShotsBeforeRecycle: parsed.maxShotsBeforeRecycle,
      maxMemoryMb: parsed.maxMemoryMb,
      viteUrl: parsed.viteUrl,
      warmGallery: parsed.warmGallery,
      galleryPort: parsed.galleryPort,
      env,
      platform,
    });

    const status = await daemon.start();
    if (parsed.json) console.log(JSON.stringify(status, null, 2));
    else {
      console.log(
        `visual-proof daemon: listening on ${status.endpoint} pid=${status.pid} browserPid=${status.browserPid ?? "n/a"} (launch=${status.browserLaunchMs}ms)`,
      );
    }

    await new Promise<void>((resolve) => {
      const shutdown = () => {
        void daemon.stop().finally(resolve);
      };
      process.once("SIGINT", shutdown);
      process.once("SIGTERM", shutdown);
    });
    return 0;
  }

  // `shot`
  let live = await getLiveStatus(parsed.target);
  if (!live) {
    if (!parsed.autoStart) {
      console.error("visual-proof daemon is not running (pass --auto-start or run `start` first)");
      return 1;
    }
    const targetToStart: DaemonTarget = {
      ...parsed.target,
      socketPath: parsed.target.port === undefined ? (parsed.target.socketPath ?? defaultSocketPath()) : undefined,
    };
    live = await spawnBackgroundDaemon({
      target: targetToStart,
      viteUrl: parsed.viteUrl,
      warmGallery: parsed.warmGallery,
    });
  }

  const defaultShotTimeoutMs = parsed.shot.gallery ? DEFAULT_GALLERY_SHOT_TIMEOUT_MS : DEFAULT_SHOT_TIMEOUT_MS;
  const res = await requestDaemon<VisualProofShotResponse & { error?: string }>(
    parsed.target,
    "POST",
    "/shot",
    parsed.shot,
    (parsed.shot.timeoutMs ?? defaultShotTimeoutMs) + 15_000,
  );
  if (res.status !== 200) {
    console.error(`visual-proof shot failed (${res.status}): ${res.data.error ?? JSON.stringify(res.data)}`);
    return 1;
  }

  const report = res.data;
  if (parsed.json) {
    console.log(JSON.stringify(report, null, 2));
  } else {
    const tel = report.telemetry
      ? ` layouts=+${report.telemetry.layoutCountDelta} recalcs=+${report.telemetry.recalcStyleCountDelta} p95=${report.telemetry.frameDeltaP95Ms}ms fsl=${report.telemetry.forcedSyncLayouts}`
      : "";
    const diff = report.diff ? ` diff=${report.diff.changedPercent}%` : "";
    console.log(
      `visual-proof shot: ${report.ok ? "PASS" : "FAIL"} ${report.screenshot.width}x${report.screenshot.height} (${report.timings.totalMs}ms; ctx=${report.timings.contextCreateMs}ms nav=${report.timings.navigateMs}ms shot=${report.timings.screenshotMs}ms)${tel}${diff}`,
    );
    if (report.screenshot.outPath) {
      console.log(`  png: ${report.screenshot.outPath} (${fs.statSync(report.screenshot.outPath).size} bytes)`);
    }
    for (const v of report.violations) {
      console.log(`  [${v.kind}] ${v.message}`);
    }
  }

  if (parsed.failOnViolation && !report.ok) {
    return 1;
  }
  return 0;
}

if (import.meta.main) {
  runVisualProofCli(process.argv.slice(2))
    .then((code) => {
      process.exit(code);
    })
    .catch((err) => {
      console.error(err instanceof Error ? err.message : String(err));
      process.exit(1);
    });
}
