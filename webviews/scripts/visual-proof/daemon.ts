import { createHash, randomBytes } from "node:crypto";
import fs from "node:fs";
import fsp from "node:fs/promises";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { chromium, type Browser, type BrowserContext, type CDPSession, type Page } from "playwright";
import { NO_PLAYWRIGHT_ON_MACS, playwrightRefusedHere, useSystemChrome } from "../../test/support/systemChrome";
import {
  buildBrowserInvariantInitScript,
  evaluateHitTestSamples,
  evaluateLayoutShifts,
  evaluateRuntimeHygiene,
  evaluateScrollFsl,
} from "../ui-invariants/engine";
import type {
  HitTestPointSample,
  LayoutShiftEntrySample,
  MediaAuditEntry,
  RuntimeEvent,
  ScrollFslEvent,
  VisibleTextSample,
} from "../ui-invariants/types";
import {
  diffPngBuffers,
  evaluateClippedText,
  evaluateContrastSamples,
  evaluateCssVarParity,
  evaluateElementOverlaps,
  evaluateHorizontalOverflow,
  summarizeFrameDeltas,
} from "./invariants";
import type {
  ClippedTextSample,
  ContrastSample,
  DaemonStatus,
  FrameBudgetTelemetry,
  OverlapRectSample,
  PixelDiffSummary,
  SelectorGeometry,
  ShotAction,
  VisualProofDaemonOptions,
  VisualProofShotRequest,
  VisualProofShotResponse,
  VisualProofTheme,
  VisualProofViolation,
} from "./types";

const DEFAULT_IDLE_TIMEOUT_MS = 10 * 60 * 1000;
const DEFAULT_MAX_CONCURRENT_CONTEXTS = 4;
const DEFAULT_MAX_SHOTS_BEFORE_RECYCLE = 150;
const DEFAULT_MAX_MEMORY_MB = 1536;
const DEFAULT_VIEWPORT_WIDTH = 1280;
const DEFAULT_VIEWPORT_HEIGHT = 800;
const DEFAULT_DEVICE_SCALE_FACTOR = 2;
export const DEFAULT_SHOT_TIMEOUT_MS = 15_000;
export const DEFAULT_GALLERY_SHOT_TIMEOUT_MS = 60_000;
const DEFAULT_TELEMETRY_FRAMES = 8;

const MIME_TYPES: Record<string, string> = {
  ".html": "text/html; charset=utf-8",
  ".htm": "text/html; charset=utf-8",
  ".css": "text/css; charset=utf-8",
  ".js": "text/javascript; charset=utf-8",
  ".mjs": "text/javascript; charset=utf-8",
  ".json": "application/json; charset=utf-8",
  ".svg": "image/svg+xml",
  ".png": "image/png",
  ".jpg": "image/jpeg",
  ".jpeg": "image/jpeg",
  ".webp": "image/webp",
  ".woff2": "font/woff2",
  ".woff": "font/woff",
  ".txt": "text/plain; charset=utf-8",
};

export function defaultStateFilePath(): string {
  const uid = typeof process.getuid === "function" ? process.getuid() : 0;
  return path.join(os.tmpdir(), `cmux-visual-proof-${uid}.json`);
}

export function defaultSocketPath(): string {
  const uid = typeof process.getuid === "function" ? process.getuid() : 0;
  return path.join(os.tmpdir(), `cmux-visual-proof-${uid}.sock`);
}

function readPngDimensions(buf: Buffer): { width: number; height: number } {
  // PNG signature (8 bytes) + IHDR length (4) + "IHDR" (4) + width (4 BE) + height (4 BE)
  if (buf.length < 24 || buf.readUInt32BE(0) !== 0x89504e47) {
    return { width: 0, height: 0 };
  }
  return {
    width: buf.readUInt32BE(16),
    height: buf.readUInt32BE(20),
  };
}

function roundMs(ms: number): number {
  return Math.round(ms * 100) / 100;
}

function buildThemeInitScript(theme: VisualProofTheme): string {
  const scheme = theme === "light" ? "light" : "dark";
  const tinted = theme === "tinted";
  return `(() => {
  const apply = () => {
    const root = document.documentElement;
    if (!root) return;
    root.dataset.cmuxTheme = ${JSON.stringify(theme)};
    root.dataset.colorScheme = ${JSON.stringify(scheme)};
    root.style.colorScheme = ${JSON.stringify(scheme)};
    if (${JSON.stringify(tinted)}) {
      root.dataset.cmuxTinted = "true";
      root.classList.add("cmux-tinted");
    }
  };
  if (document.documentElement) apply();
  document.addEventListener("DOMContentLoaded", apply, { once: true });
})();`;
}

function parseGallerySpec(spec: string): { entry: string; variant?: string } {
  const trimmed = spec.trim();
  const slash = trimmed.indexOf("/");
  if (slash === -1) return { entry: trimmed };
  const entry = trimmed.slice(0, slash).trim();
  const variant = trimmed.slice(slash + 1).trim();
  return { entry, variant: variant || undefined };
}

/** Build the gallery stage frame URL using the `gallery/env.ts` query contract (`colorScheme`, `variant`, `background`). */
export function buildGalleryFrameUrl(
  viteUrl: string,
  entry: string,
  entryPath: string,
  theme: VisualProofTheme,
  variant?: string,
): string {
  const colorScheme = theme === "light" ? "light" : "dark";
  const params = new URLSearchParams({
    entry,
    entryPath,
    colorScheme,
    scheme: colorScheme,
  });
  if (theme === "tinted") {
    params.set("background", "painting");
  }
  if (variant) params.set("variant", variant);
  return `${viteUrl}/gallery/frame.html?${params.toString()}`;
}

async function resolveGalleryEntryPath(entryId: string, webviewsRoot: string): Promise<string> {
  const srcRoot = path.join(webviewsRoot, "src");
  const escaped = entryId.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const matcher = new RegExp(`^\\s*id:\\s*"${escaped}",?\\s*$`, "m");
  const matches: string[] = [];

  const walk = async (dir: string): Promise<void> => {
    const entries = await fsp.readdir(dir, { withFileTypes: true }).catch(() => []);
    for (const entry of entries) {
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) {
        await walk(full);
      } else if (/\.gallery\.tsx?$/.test(entry.name)) {
        const text = await fsp.readFile(full, "utf8");
        if (matcher.test(text)) {
          matches.push(`src/${path.relative(srcRoot, full).split(path.sep).join("/")}`);
        }
      }
    }
  };

  await walk(srcRoot);
  if (matches.length !== 1) {
    throw new Error(`gallery entry ${JSON.stringify(entryId)} matched ${matches.length} files under ${srcRoot}`);
  }
  return matches[0]!;
}

type FixtureRegistration = {
  html?: string;
  baseDir?: string;
  entryFile?: string;
};

type DomInspectionResult = {
  documentWidth: number;
  documentHeight: number;
  viewportWidth: number;
  viewportHeight: number;
  overflowingElements: Array<{ selector: string; right: number; width: number }>;
  selectors: SelectorGeometry[];
  hitTestSamples: Array<{ selector: string; samples: HitTestPointSample[] }>;
  overlapSamples: OverlapRectSample[];
  clippedTextSamples: ClippedTextSample[];
  contrastSamples: ContrastSample[];
  cssVars: Record<string, string>;
  mediaAudit: MediaAuditEntry[];
  visibleTexts: VisibleTextSample[];
  layoutShifts: LayoutShiftEntrySample[];
  scrollFslEvents: ScrollFslEvent[];
};

async function collectCdpMetrics(cdp: CDPSession): Promise<Record<string, number>> {
  const res = (await cdp.send("Performance.getMetrics")) as {
    metrics: Array<{ name: string; value: number }>;
  };
  const out: Record<string, number> = {};
  for (const m of res.metrics) {
    out[m.name] = m.value;
  }
  return out;
}

async function detectBrowserPid(browser: Browser): Promise<number | null> {
  try {
    const session = await browser.newBrowserCDPSession();
    try {
      const info = (await session.send("SystemInfo.getProcessInfo")) as {
        processInfo?: Array<{ type?: string; id?: number }>;
      };
      const main = info.processInfo?.find((proc) => proc.type === "browser");
      if (typeof main?.id === "number" && main.id > 0) return main.id;
    } finally {
      await session.detach().catch(() => {});
    }
  } catch {
    // Fallback below if SystemInfo.getProcessInfo is disabled on this Chromium build.
  }
  const maybeProcess = (browser as unknown as { process?: () => { pid?: number } | null }).process?.();
  return typeof maybeProcess?.pid === "number" && maybeProcess.pid > 0 ? maybeProcess.pid : null;
}

function isPidAlive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

async function waitForPidExit(pid: number, timeoutMs: number): Promise<boolean> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (!isPidAlive(pid)) return true;
    await new Promise((resolve) => setTimeout(resolve, 25));
  }
  return !isPidAlive(pid);
}

async function readRequestBody(req: http.IncomingMessage, maxBytes = 16 * 1024 * 1024): Promise<string> {
  const chunks: Buffer[] = [];
  let total = 0;
  for await (const chunk of req) {
    const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
    total += buf.length;
    if (total > maxBytes) {
      throw new Error(`Request body exceeded ${maxBytes} bytes`);
    }
    chunks.push(buf);
  }
  return Buffer.concat(chunks).toString("utf8");
}

function sendJson(res: http.ServerResponse, status: number, body: unknown): void {
  const payload = JSON.stringify(body);
  res.writeHead(status, {
    "content-type": "application/json; charset=utf-8",
    "content-length": Buffer.byteLength(payload),
    "cache-control": "no-store",
  });
  res.end(payload);
}

async function runShotActions(page: Page, actions: readonly ShotAction[], timeoutMs: number): Promise<void> {
  for (const action of actions) {
    switch (action.type) {
      case "hover":
        await page.locator(action.selector).first().hover({ timeout: timeoutMs });
        break;
      case "click":
        await page.locator(action.selector).first().click({ timeout: timeoutMs });
        break;
      case "fill":
        await page.locator(action.selector).first().fill(action.value, { timeout: timeoutMs });
        break;
      case "type":
        await page.locator(action.selector).first().pressSequentially(action.text, { timeout: timeoutMs });
        break;
      case "press":
        if (action.selector) {
          await page.locator(action.selector).first().press(action.key, { timeout: timeoutMs });
        } else {
          await page.keyboard.press(action.key);
        }
        break;
      case "scroll":
        await page.evaluate(
          ({ selector, x, y }) => {
            if (selector) {
              const el = document.querySelector(selector);
              if (el) el.scrollTo({ left: x ?? el.scrollLeft, top: y ?? el.scrollTop, behavior: "instant" });
            } else {
              window.scrollTo({ left: x ?? window.scrollX, top: y ?? window.scrollY, behavior: "instant" });
            }
          },
          { selector: action.selector, x: action.x, y: action.y },
        );
        break;
      case "waitForSelector":
        await page.waitForSelector(action.selector, { timeout: action.timeoutMs ?? timeoutMs });
        break;
      case "waitMs":
        await page.waitForTimeout(Math.max(0, Math.min(action.ms, timeoutMs)));
        break;
    }
  }
}

/** Whether a TCP request came from the CLI rather than a web page: browsers always send `Origin` or a
 * `Sec-Fetch-*` header on a POST, and a DNS-rebound page puts the attacker domain in `Host`. */
export function isCliRequest(req: Pick<http.IncomingMessage, "headers">, port: number): boolean {
  const headers = req.headers;
  if (
    headers.origin !== undefined ||
    headers["sec-fetch-site"] !== undefined ||
    headers["sec-fetch-mode"] !== undefined
  ) {
    return false;
  }
  const host = (headers.host ?? "").toLowerCase();
  return host === `127.0.0.1:${port}` || host === `localhost:${port}` || host === `[::1]:${port}`;
}

export class VisualProofDaemon {
  private readonly options: Required<
    Pick<
      VisualProofDaemonOptions,
      "idleTimeoutMs" | "maxConcurrentContexts" | "maxShotsBeforeRecycle" | "maxMemoryMb" | "webviewsRoot"
    >
  > &
    VisualProofDaemonOptions;

  private browser: Browser | null = null;
  private browserPid: number | null = null;
  private browserLaunchMs = 0;
  private apiServer: http.Server | null = null;
  private fixtureServer: http.Server | null = null;
  private fixtureBaseUrl = "";
  private readonly fixtures = new Map<string, FixtureRegistration>();
  private endpoint = "";
  private boundPort: number | undefined;
  private boundSocketPath: string | undefined;
  private startedAt = 0;
  private shotsServed = 0;
  private shotsSinceRecycle = 0;
  private recycledCount = 0;
  private totalShotMs = 0;
  private lastShotMs: number | null = null;
  private activeContexts = 0;
  private readonly activeContextSet = new Set<BrowserContext>();
  private readonly waitQueue: Array<() => void> = [];
  private recyclePromise: Promise<void> | null = null;
  private idleTimer: ReturnType<typeof setTimeout> | null = null;
  private stopping = false;
  private stopped = false;
  private readonly stoppedPromise: Promise<void>;
  private resolveStopped!: () => void;
  private viteUrl: string | null = null;
  private ownedViteServer: { close(): Promise<void> } | null = null;

  constructor(options: VisualProofDaemonOptions = {}) {
    this.stoppedPromise = new Promise<void>((resolve) => {
      this.resolveStopped = resolve;
    });
    const defaultWebviewsRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
    this.options = {
      ...options,
      idleTimeoutMs: options.idleTimeoutMs ?? DEFAULT_IDLE_TIMEOUT_MS,
      maxConcurrentContexts: Math.max(1, options.maxConcurrentContexts ?? DEFAULT_MAX_CONCURRENT_CONTEXTS),
      maxShotsBeforeRecycle: Math.max(1, options.maxShotsBeforeRecycle ?? DEFAULT_MAX_SHOTS_BEFORE_RECYCLE),
      maxMemoryMb: Math.max(256, options.maxMemoryMb ?? DEFAULT_MAX_MEMORY_MB),
      webviewsRoot: options.webviewsRoot ?? defaultWebviewsRoot,
    };
    this.viteUrl = options.viteUrl ? options.viteUrl.replace(/\/$/, "") : null;
  }

  async start(): Promise<DaemonStatus> {
    const env = this.options.env ?? process.env;
    const platform = this.options.platform ?? process.platform;
    if (playwrightRefusedHere(env, platform)) {
      throw new Error(NO_PLAYWRIGHT_ON_MACS);
    }

    this.startedAt = Date.now();
    await this.launchBrowser(env);
    await this.startFixtureServer();

    if (this.options.warmGallery && !this.viteUrl) {
      await this.startManagedGalleryVite();
    }

    await this.startApiServer();
    await this.writeStateFile();
    this.resetIdleTimer();
    return this.getStatus();
  }

  private async launchBrowser(env: Record<string, string | undefined>): Promise<void> {
    useSystemChrome(chromium, env);
    const t0 = performance.now();
    this.browser = await chromium.launch({
      headless: true,
      args: ["--disable-dev-shm-usage", "--font-render-hinting=none"],
    });
    this.browserLaunchMs = roundMs(performance.now() - t0);
    this.browserPid = await detectBrowserPid(this.browser);
    this.shotsSinceRecycle = 0;
  }

  private async startManagedGalleryVite(): Promise<void> {
    const { createServer } = await import("vite");
    const galleryConfigPath = path.join(this.options.webviewsRoot, "vite.config.gallery-dev.ts");
    const server = await createServer({
      configFile: galleryConfigPath,
      root: this.options.webviewsRoot,
      server: {
        host: "127.0.0.1",
        port: this.options.galleryPort ?? 0,
        strictPort: false,
      },
      logLevel: "error",
    });
    await server.listen();
    const addr = server.httpServer?.address();
    if (!addr || typeof addr === "string") {
      await server.close();
      throw new Error("Failed to bind warm gallery Vite server");
    }
    this.ownedViteServer = server;
    this.viteUrl = `http://127.0.0.1:${addr.port}`;
  }

  private async startFixtureServer(): Promise<void> {
    const server = http.createServer(async (req, res) => {
      try {
        const parsed = new URL(req.url ?? "/", "http://127.0.0.1");
        const match = /^\/__vp_fixture\/([a-f0-9]+)\/(.*)$/.exec(parsed.pathname);
        if (!match) {
          res.writeHead(404, { "content-type": "text/plain" });
          res.end("Not found");
          return;
        }
        const token = match[1]!;
        const rel = decodeURIComponent(match[2] || "index.html");
        const reg = this.fixtures.get(token);
        if (!reg) {
          res.writeHead(404, { "content-type": "text/plain" });
          res.end("Unknown fixture token");
          return;
        }
        if ((rel === "index.html" || rel === "") && reg.html !== undefined) {
          res.writeHead(200, { "content-type": "text/html; charset=utf-8", "cache-control": "no-store" });
          res.end(reg.html);
          return;
        }
        if (reg.baseDir) {
          const targetFile = rel === "index.html" && reg.entryFile ? reg.entryFile : path.resolve(reg.baseDir, rel);
          const resolvedBase = path.resolve(reg.baseDir);
          if (targetFile !== resolvedBase && !targetFile.startsWith(resolvedBase + path.sep)) {
            res.writeHead(403, { "content-type": "text/plain" });
            res.end("Forbidden");
            return;
          }
          const data = await fsp.readFile(targetFile);
          const ext = path.extname(targetFile).toLowerCase();
          res.writeHead(200, {
            "content-type": MIME_TYPES[ext] ?? "application/octet-stream",
            "cache-control": "no-store",
          });
          res.end(data);
          return;
        }
        res.writeHead(404, { "content-type": "text/plain" });
        res.end("Not found");
      } catch (error) {
        res.writeHead(500, { "content-type": "text/plain" });
        res.end(error instanceof Error ? error.message : String(error));
      }
    });

    await new Promise<void>((resolve, reject) => {
      server.once("error", reject);
      server.listen(0, "127.0.0.1", () => resolve());
    });
    const addr = server.address();
    if (!addr || typeof addr === "string") {
      throw new Error("Failed to bind local fixture server");
    }
    this.fixtureServer = server;
    this.fixtureBaseUrl = `http://127.0.0.1:${addr.port}`;
  }

  private async startApiServer(): Promise<void> {
    const server = http.createServer((req, res) => {
      void this.handleRequest(req, res);
    });

    if (this.options.socketPath) {
      const sock = this.options.socketPath;
      await fsp.mkdir(path.dirname(sock), { recursive: true });
      await fsp.unlink(sock).catch(() => {});
      await new Promise<void>((resolve, reject) => {
        server.once("error", reject);
        server.listen(sock, () => resolve());
      });
      await fsp.chmod(sock, 0o600).catch(() => {});
      this.boundSocketPath = sock;
      this.endpoint = `unix://${sock}`;
    } else {
      const host = this.options.host ?? "127.0.0.1";
      const port = this.options.port ?? 0;
      await new Promise<void>((resolve, reject) => {
        server.once("error", reject);
        server.listen(port, host, () => resolve());
      });
      const addr = server.address();
      if (!addr || typeof addr === "string") {
        throw new Error("Failed to bind daemon HTTP server");
      }
      this.boundPort = addr.port;
      this.endpoint = `http://${host}:${addr.port}`;
    }
    this.apiServer = server;
  }

  private async writeStateFile(): Promise<void> {
    if (!this.options.stateFilePath) return;
    await fsp.mkdir(path.dirname(this.options.stateFilePath), { recursive: true });
    const state = {
      pid: process.pid,
      browserPid: this.browserPid,
      endpoint: this.endpoint,
      socketPath: this.boundSocketPath,
      port: this.boundPort,
      startedAt: new Date(this.startedAt).toISOString(),
    };
    const tmp = `${this.options.stateFilePath}.${process.pid}.tmp`;
    await fsp.writeFile(tmp, JSON.stringify(state, null, 2), { mode: 0o600 });
    await fsp.rename(tmp, this.options.stateFilePath);
  }

  private resetIdleTimer(): void {
    if (this.idleTimer) {
      clearTimeout(this.idleTimer);
      this.idleTimer = null;
    }
    if (this.options.idleTimeoutMs > 0 && !this.stopping) {
      this.idleTimer = setTimeout(() => {
        if (this.activeContexts === 0 && !this.stopping) {
          void this.stop();
        } else {
          this.resetIdleTimer();
        }
      }, this.options.idleTimeoutMs);
      this.idleTimer.unref?.();
    }
  }

  getStatus(): DaemonStatus {
    return {
      running: !this.stopped && !this.stopping && this.browser !== null,
      pid: process.pid,
      browserPid: this.browserPid,
      endpoint: this.endpoint,
      socketPath: this.boundSocketPath,
      port: this.boundPort,
      startedAt: new Date(this.startedAt).toISOString(),
      uptimeMs: Math.max(0, Date.now() - this.startedAt),
      browserLaunchMs: this.browserLaunchMs,
      shotsServed: this.shotsServed,
      activeContexts: this.activeContexts,
      maxConcurrentContexts: this.options.maxConcurrentContexts,
      maxShotsBeforeRecycle: this.options.maxShotsBeforeRecycle,
      recycledCount: this.recycledCount,
      avgShotMs: this.shotsServed > 0 ? roundMs(this.totalShotMs / this.shotsServed) : 0,
      lastShotMs: this.lastShotMs,
      rssBytes: process.memoryUsage().rss,
      idleTimeoutMs: this.options.idleTimeoutMs,
      viteUrl: this.viteUrl,
      ownedVite: this.ownedViteServer !== null,
    };
  }

  private async handleRequest(req: http.IncomingMessage, res: http.ServerResponse): Promise<void> {
    this.resetIdleTimer();
    // Any web page can send a request to a loopback port (a form POST, or DNS rebinding), and `/shot` and `/diff`
    // write files at paths the request names. On a TCP port, serve only the CLI: no browser Origin or Sec-Fetch
    // header, and a Host that names this listener.
    if (this.boundPort !== undefined && !isCliRequest(req, this.boundPort)) {
      sendJson(res, 403, { error: "visual-proof daemon: browser or foreign-host request refused" });
      return;
    }
    const urlPath = new URL(req.url ?? "/", "http://127.0.0.1").pathname;

    try {
      if (req.method === "GET" && (urlPath === "/status" || urlPath === "/health")) {
        sendJson(res, 200, this.getStatus());
        return;
      }

      if (req.method === "POST" && urlPath === "/shutdown") {
        const status = this.getStatus();
        sendJson(res, 200, { ok: true, stopping: true, pid: status.pid, browserPid: status.browserPid });
        setImmediate(() => {
          void this.stop();
        });
        return;
      }

      if (req.method === "POST" && urlPath === "/shot") {
        const raw = await readRequestBody(req);
        const payload = (raw ? JSON.parse(raw) : {}) as VisualProofShotRequest;
        const result = await this.captureShot(payload);
        sendJson(res, 200, result);
        return;
      }

      if (req.method === "POST" && urlPath === "/diff") {
        const raw = await readRequestBody(req);
        const payload = JSON.parse(raw) as {
          beforePath: string;
          afterPath: string;
          diffOutPath?: string;
          threshold?: number;
        };
        const [beforeBuf, afterBuf] = await Promise.all([
          fsp.readFile(payload.beforePath),
          fsp.readFile(payload.afterPath),
        ]);
        const { summary, diffPngBuffer } = diffPngBuffers(beforeBuf, afterBuf, {
          beforePath: payload.beforePath,
          diffOutPath: payload.diffOutPath,
          threshold: payload.threshold,
        });
        if (payload.diffOutPath && diffPngBuffer) {
          await fsp.mkdir(path.dirname(payload.diffOutPath), { recursive: true });
          await fsp.writeFile(payload.diffOutPath, diffPngBuffer);
        }
        sendJson(res, 200, summary);
        return;
      }

      sendJson(res, 404, { error: `Unknown endpoint: ${req.method} ${urlPath}` });
    } catch (error) {
      sendJson(res, 500, {
        error: error instanceof Error ? error.message : String(error),
      });
    }
  }

  private async acquireSlot(): Promise<void> {
    if (this.recyclePromise) {
      await this.recyclePromise;
    }
    if (this.activeContexts < this.options.maxConcurrentContexts) {
      this.activeContexts += 1;
      return;
    }
    await new Promise<void>((resolve) => {
      this.waitQueue.push(resolve);
    });
    if (this.recyclePromise) {
      await this.recyclePromise;
    }
    this.activeContexts += 1;
  }

  private releaseSlot(): void {
    this.activeContexts = Math.max(0, this.activeContexts - 1);
    const shouldRecycle =
      !this.stopping &&
      this.activeContexts === 0 &&
      (this.shotsSinceRecycle >= this.options.maxShotsBeforeRecycle ||
        process.memoryUsage().rss > this.options.maxMemoryMb * 1024 * 1024);

    if (shouldRecycle && !this.recyclePromise) {
      this.recyclePromise = this.recycleBrowser().finally(() => {
        this.recyclePromise = null;
        const next = this.waitQueue.shift();
        if (next) next();
      });
      return;
    }

    const next = this.waitQueue.shift();
    if (next) next();
  }

  private async recycleBrowser(): Promise<void> {
    const oldBrowser = this.browser;
    const oldPid = this.browserPid;
    await this.launchBrowser(this.options.env ?? process.env);
    this.recycledCount += 1;
    if (oldBrowser) {
      await oldBrowser.close().catch(() => {});
      if (oldPid) {
        const exited = await waitForPidExit(oldPid, 1500);
        if (!exited) {
          try {
            process.kill(oldPid, "SIGKILL");
          } catch {
            // Already exited.
          }
        }
      }
    }
  }

  async captureShot(request: VisualProofShotRequest): Promise<VisualProofShotResponse> {
    if (this.stopping || !this.browser) {
      throw new Error("VisualProofDaemon is not running");
    }

    const totalStart = performance.now();
    this.resetIdleTimer();
    await this.acquireSlot();

    const width = request.width ?? DEFAULT_VIEWPORT_WIDTH;
    const height = request.height ?? DEFAULT_VIEWPORT_HEIGHT;
    const deviceScaleFactor = request.deviceScaleFactor ?? DEFAULT_DEVICE_SCALE_FACTOR;
    const theme: VisualProofTheme = request.theme ?? "dark";

    let fixtureToken: string | null = null;
    let context: BrowserContext | null = null;
    let page: Page | null = null;
    let cdp: CDPSession | null = null;

    try {
      const { targetLabel, resolvedUrl, isGallery } = await this.resolveTarget(request, theme);
      const timeoutMs = request.timeoutMs ?? (isGallery ? DEFAULT_GALLERY_SHOT_TIMEOUT_MS : DEFAULT_SHOT_TIMEOUT_MS);
      if (resolvedUrl.startsWith(`${this.fixtureBaseUrl}/__vp_fixture/`)) {
        const match = /\/__vp_fixture\/([a-f0-9]+)\//.exec(resolvedUrl);
        fixtureToken = match?.[1] ?? null;
      }

      const ctxStart = performance.now();
      context = await this.browser.newContext({
        viewport: { width, height },
        deviceScaleFactor,
        colorScheme: theme === "light" ? "light" : "dark",
      });
      this.activeContextSet.add(context);
      await context.addInitScript(`${buildBrowserInvariantInitScript()}\n${buildThemeInitScript(theme)}`);
      const contextCreateMs = roundMs(performance.now() - ctxStart);

      const runtimeEvents: RuntimeEvent[] = [];
      const failedRequests: string[] = [];
      const collectTelemetry = request.telemetry !== false;

      const isTransientGalleryNavError = (msg: string): boolean =>
        /ERR_NETWORK_CHANGED|ERR_CONNECTION_RESET|ERR_ABORTED|Execution context was destroyed|frame was detached/i.test(
          msg,
        ) || failedRequests.some((entry) => /ERR_NETWORK_CHANGED|ERR_CONNECTION_RESET/i.test(entry));

      const formatNavDiagnostics = async (targetPage: Page | null): Promise<string> => {
        const parts: string[] = [`url=${resolvedUrl}`];
        if (targetPage && !targetPage.isClosed()) {
          const domDiag = await targetPage
            .evaluate(() => ({
              ready: document.documentElement?.dataset?.galleryReady ?? "",
              body: (document.body?.innerText ?? "").trim().replace(/\s+/g, " ").slice(0, 200),
            }))
            .catch(() => null);
          if (domDiag) {
            if (isGallery) parts.push(`galleryReady=${JSON.stringify(domDiag.ready || "unset")}`);
            if (domDiag.body) parts.push(`body=${JSON.stringify(domDiag.body)}`);
          }
        }
        if (runtimeEvents.length > 0) {
          parts.push(
            `runtimeErrors=${JSON.stringify(runtimeEvents.slice(0, 3).map((e) => `${e.kind}: ${e.text.slice(0, 180)}`))}`,
          );
        }
        if (failedRequests.length > 0) {
          parts.push(`failedRequests=${JSON.stringify(failedRequests.slice(0, 3))}`);
        }
        return parts.join("; ");
      };

      const navStart = performance.now();
      const maxNavAttempts = isGallery ? 3 : 1;
      for (let attempt = 1; attempt <= maxNavAttempts; attempt += 1) {
        runtimeEvents.length = 0;
        failedRequests.length = 0;
        if (cdp) {
          await cdp.detach().catch(() => {});
          cdp = null;
        }
        if (page) {
          await page.close().catch(() => {});
          page = null;
        }
        const currentPage = await context.newPage();
        page = currentPage;

        let abortForTransientNetwork: ((err: Error) => void) | null = null;
        const transientNetworkAbort = new Promise<never>((_resolve, reject) => {
          abortForTransientNetwork = reject;
        });
        // Prevent unhandledRejection when navigation succeeds without triggering abort.
        transientNetworkAbort.catch(() => {});

        currentPage.on("console", (msg) => {
          if (msg.type() === "error") {
            const locUrl = msg.location()?.url;
            const baseText = msg.text();
            const enriched =
              locUrl && !baseText.includes(locUrl) && /Failed to load resource/i.test(baseText)
                ? `${baseText} (${locUrl})`
                : baseText;
            runtimeEvents.push({ kind: "console-error", text: enriched });
          }
        });
        currentPage.on("pageerror", (err) => {
          runtimeEvents.push({ kind: "page-error", text: err.message || String(err) });
        });
        currentPage.on("requestfailed", (req) => {
          const errText = req.failure()?.errorText ?? "failed";
          const entry = `${req.method()} ${req.url()} (${errText})`;
          if (failedRequests.length < 10) {
            failedRequests.push(entry);
          }
          if (isGallery && /ERR_NETWORK_CHANGED|ERR_CONNECTION_RESET/i.test(errText)) {
            abortForTransientNetwork?.(new Error(`transient Vite module fetch error: ${entry}`));
          }
        });
        currentPage.on("response", (res) => {
          if (res.status() >= 400 && failedRequests.length < 10) {
            failedRequests.push(`HTTP ${res.status()} ${res.url()}`);
          }
        });

        if (collectTelemetry) {
          cdp = await context.newCDPSession(currentPage);
          await cdp.send("Performance.enable");
        }

        try {
          await Promise.race([
            (async () => {
              await currentPage.goto(resolvedUrl, {
                waitUntil: request.waitUntil ?? "load",
                timeout: timeoutMs,
              });
              if (isGallery) {
                await currentPage.waitForFunction(
                  () => Boolean(document.documentElement.dataset.galleryReady),
                  undefined,
                  { timeout: timeoutMs },
                );
                const readyState = await currentPage.evaluate(() => ({
                  ready: document.documentElement.dataset.galleryReady ?? "",
                  body: (document.body?.innerText ?? "").trim().replace(/\s+/g, " ").slice(0, 260),
                }));
                if (readyState.ready !== "1") {
                  throw new Error(
                    `gallery stage failed to render (galleryReady=${JSON.stringify(readyState.ready)}): ${readyState.body || "no details"}`,
                  );
                }
                // Flush initial gallery loading-placeholder swap CLS before measuring post-ready interactions & stability.
                await currentPage.evaluate(
                  () =>
                    new Promise<void>((resolve) => {
                      requestAnimationFrame(() => {
                        requestAnimationFrame(() => {
                          (
                            globalThis as unknown as { __cmuxResetLayoutShifts?: () => void }
                          ).__cmuxResetLayoutShifts?.();
                          resolve();
                        });
                      });
                    }),
                );
              }
              if (request.waitForSelector) {
                await currentPage.waitForSelector(request.waitForSelector, { timeout: timeoutMs });
              }
            })(),
            ...(isGallery ? [transientNetworkAbort] : []),
          ]);
          break;
        } catch (navErr) {
          const msg = navErr instanceof Error ? navErr.message : String(navErr);
          if (isGallery && attempt < maxNavAttempts && isTransientGalleryNavError(msg)) {
            await new Promise((resolve) => setTimeout(resolve, 250 * attempt));
            continue;
          }
          const diag = await formatNavDiagnostics(currentPage);
          throw new Error(`${msg} [${diag}]`);
        }
      }
      if (!page) {
        throw new Error("VisualProofDaemon failed to initialize page");
      }
      const navigateMs = roundMs(performance.now() - navStart);

      const cdpMetricsBefore = cdp ? await collectCdpMetrics(cdp) : {};

      const interactStart = performance.now();
      if (request.actions && request.actions.length > 0) {
        await runShotActions(page, request.actions, timeoutMs);
      }
      const interactMs = roundMs(performance.now() - interactStart);

      let telemetry: FrameBudgetTelemetry | undefined;
      let telemetryMs = 0;
      if (collectTelemetry && cdp) {
        const telStart = performance.now();
        const defaultFrames = request.telemetryScrollSelector ? DEFAULT_TELEMETRY_FRAMES : 0;
        const frames = Math.max(0, Math.min(request.telemetryFrames ?? defaultFrames, 60));
        const frameDeltas =
          frames > 0
            ? await page.evaluate(
                async ({ frameCount, scrollSelector }) => {
                  const g = globalThis as unknown as { __cmuxTrackScrollFsl?: boolean };
                  const scroller = scrollSelector ? document.querySelector(scrollSelector) : null;
                  if (scroller) g.__cmuxTrackScrollFsl = true;
                  const deltas: number[] = [];
                  let prev = performance.now();
                  try {
                    for (let i = 0; i < frameCount; i += 1) {
                      await new Promise<void>((resolve) => {
                        requestAnimationFrame((now) => {
                          if (scroller) {
                            scroller.scrollTop += 24;
                          }
                          if (i > 0) deltas.push(Math.max(0, now - prev));
                          prev = now;
                          resolve();
                        });
                      });
                    }
                  } finally {
                    g.__cmuxTrackScrollFsl = false;
                  }
                  return deltas;
                },
                { frameCount: frames, scrollSelector: request.telemetryScrollSelector ?? null },
              )
            : [];

        const cdpMetricsAfter = await collectCdpMetrics(cdp);
        const frameStats = summarizeFrameDeltas(frameDeltas);
        const delta = (key: string) => Math.max(0, (cdpMetricsAfter[key] ?? 0) - (cdpMetricsBefore[key] ?? 0));
        const layoutDurationDeltaMs = roundMs(delta("LayoutDuration") * 1000);
        const recalcStyleDurationDeltaMs = roundMs(delta("RecalcStyleDuration") * 1000);
        const scriptDurationDeltaMs = roundMs(delta("ScriptDuration") * 1000);
        const displayRefreshHz = frameStats.frameCount > 0 ? (frameStats.frameDeltaP50Ms < 11 ? 120 : 60) : undefined;
        const vsyncPeriodMs = displayRefreshHz ? roundMs(1000 / displayRefreshHz) : undefined;
        const mainThreadWorkPerFrameMs =
          frameStats.frameCount > 0
            ? roundMs(
                (layoutDurationDeltaMs + recalcStyleDurationDeltaMs + scriptDurationDeltaMs) / frameStats.frameCount,
              )
            : undefined;
        telemetry = {
          cdpMetricsBefore,
          cdpMetricsAfter,
          layoutCountDelta: Math.round(delta("LayoutCount")),
          recalcStyleCountDelta: Math.round(delta("RecalcStyleCount")),
          layoutDurationDeltaMs,
          recalcStyleDurationDeltaMs,
          scriptDurationDeltaMs,
          jsHeapUsedBytes: Math.round(cdpMetricsAfter.JSHeapUsedSize ?? 0),
          domNodes: Math.round(cdpMetricsAfter.Nodes ?? 0),
          frameCount: frameStats.frameCount,
          frameDeltaP50Ms: frameStats.frameDeltaP50Ms,
          frameDeltaP95Ms: frameStats.frameDeltaP95Ms,
          frameDeltaMaxMs: frameStats.frameDeltaMaxMs,
          framesOver8_33ms: frameStats.framesOver8_33ms,
          framesOver16_67ms: frameStats.framesOver16_67ms,
          forcedSyncLayouts: 0,
          clsScore: 0,
          displayRefreshHz,
          vsyncPeriodMs,
          mainThreadWorkPerFrameMs,
        };
        telemetryMs = roundMs(performance.now() - telStart);
      }

      const geoStart = performance.now();
      const allCssVars = Array.from(
        new Set([...(request.cssVars ?? []), ...Object.keys(request.expectedCssVars ?? {})]),
      );
      const inspection = await this.inspectDom(page, {
        selectors: request.selectors ?? [],
        hitTestSelectors: request.hitTestSelectors ?? [],
        noOverlapSelectors: request.noOverlapSelectors ?? [],
        cssVars: allCssVars,
        checkClippedText: request.checkClippedText !== false,
        checkContrast: request.checkContrast !== false,
        checkRuntimeHygiene: request.checkRuntimeHygiene !== false,
      });
      const geometryMs = roundMs(performance.now() - geoStart);

      const violations: VisualProofViolation[] = [];
      if (request.checkOverflow !== false) {
        violations.push(
          ...evaluateHorizontalOverflow(
            inspection.documentWidth,
            inspection.viewportWidth,
            inspection.overflowingElements,
          ),
        );
      }
      if (request.checkClippedText !== false) {
        violations.push(...evaluateClippedText(inspection.clippedTextSamples));
      }
      if ((request.noOverlapSelectors?.length ?? 0) > 0) {
        violations.push(...evaluateElementOverlaps(inspection.overlapSamples));
      }
      if (request.checkContrast !== false) {
        violations.push(...evaluateContrastSamples(inspection.contrastSamples, request.minContrastRatio ?? 4.5));
      }
      if (request.expectedCssVars && Object.keys(request.expectedCssVars).length > 0) {
        violations.push(...evaluateCssVarParity(inspection.cssVars, request.expectedCssVars));
      }
      for (const hit of inspection.hitTestSamples) {
        for (const v of evaluateHitTestSamples("visual-proof", hit.selector, hit.samples)) {
          violations.push({ kind: v.kind, selector: v.selector, message: v.message, details: v.details });
        }
      }
      const clsEval = evaluateLayoutShifts("visual-proof", inspection.layoutShifts, []);
      for (const v of clsEval.violations) {
        violations.push({ kind: v.kind, selector: v.selector, message: v.message, details: v.details });
      }
      const fslEval = evaluateScrollFsl("visual-proof", inspection.scrollFslEvents);
      for (const v of fslEval.violations) {
        violations.push({ kind: v.kind, selector: v.selector, message: v.message, details: v.details });
      }
      if (request.checkRuntimeHygiene !== false) {
        for (const v of evaluateRuntimeHygiene(
          "visual-proof",
          runtimeEvents,
          inspection.mediaAudit,
          inspection.visibleTexts,
        )) {
          violations.push({ kind: v.kind, selector: v.selector, message: v.message, details: v.details });
        }
      }

      if (telemetry) {
        telemetry.forcedSyncLayouts = fslEval.totalFsl;
        telemetry.clsScore = Math.round(clsEval.clsScore * 10_000) / 10_000;
      }

      const shotStart = performance.now();
      let pngBuffer: Buffer;
      if (request.clipSelector) {
        pngBuffer = await page.locator(request.clipSelector).first().screenshot({ type: "png", timeout: timeoutMs });
      } else {
        pngBuffer = await page.screenshot({
          type: "png",
          fullPage: request.fullPage ?? false,
          timeout: timeoutMs,
        });
      }
      const screenshotMs = roundMs(performance.now() - shotStart);

      if (request.outPath) {
        await fsp.mkdir(path.dirname(request.outPath), { recursive: true });
        await fsp.writeFile(request.outPath, pngBuffer);
      }

      const dims = readPngDimensions(pngBuffer);
      const sha256 = createHash("sha256").update(pngBuffer).digest("hex");

      let diff: PixelDiffSummary | undefined;
      let diffMs = 0;
      if (request.beforePath) {
        const diffStart = performance.now();
        const beforeBuf = await fsp.readFile(request.beforePath);
        const diffResult = diffPngBuffers(beforeBuf, pngBuffer, {
          beforePath: request.beforePath,
          diffOutPath: request.diffOutPath,
          threshold: request.diffThreshold,
        });
        if (request.diffOutPath && diffResult.diffPngBuffer) {
          await fsp.mkdir(path.dirname(request.diffOutPath), { recursive: true });
          await fsp.writeFile(request.diffOutPath, diffResult.diffPngBuffer);
        }
        diff = diffResult.summary;
        diffMs = roundMs(performance.now() - diffStart);
      }

      const totalMs = roundMs(performance.now() - totalStart);
      this.shotsServed += 1;
      this.shotsSinceRecycle += 1;
      this.totalShotMs += totalMs;
      this.lastShotMs = totalMs;

      return {
        ok: violations.length === 0,
        target: targetLabel,
        resolvedUrl,
        viewport: { width, height, deviceScaleFactor },
        theme,
        screenshot: {
          outPath: request.outPath,
          width: dims.width,
          height: dims.height,
          bytes: pngBuffer.length,
          sha256,
          base64: request.includeBase64 ? pngBuffer.toString("base64") : undefined,
        },
        geometry: {
          documentWidth: inspection.documentWidth,
          documentHeight: inspection.documentHeight,
          viewportWidth: inspection.viewportWidth,
          viewportHeight: inspection.viewportHeight,
          horizontalOverflowPx: Math.max(0, roundMs(inspection.documentWidth - inspection.viewportWidth)),
          selectors: inspection.selectors,
          cssVars: inspection.cssVars,
        },
        violations,
        telemetry,
        diff,
        timings: {
          contextCreateMs,
          navigateMs,
          interactMs,
          screenshotMs,
          geometryMs,
          telemetryMs,
          diffMs,
          totalMs,
        },
        daemon: {
          pid: process.pid,
          browserPid: this.browserPid,
          shotIndex: this.shotsServed,
          warm: true,
        },
      };
    } finally {
      if (cdp) {
        await cdp.detach().catch(() => {});
      }
      if (page) {
        await page.close().catch(() => {});
      }
      if (context) {
        this.activeContextSet.delete(context);
        await context.close().catch(() => {});
      }
      if (fixtureToken) {
        this.fixtures.delete(fixtureToken);
      }
      this.releaseSlot();
      this.resetIdleTimer();
    }
  }

  private async resolveTarget(
    request: VisualProofShotRequest,
    theme: VisualProofTheme,
  ): Promise<{ targetLabel: string; resolvedUrl: string; isGallery: boolean }> {
    const provided = [
      Boolean(request.url),
      Boolean(request.gallery),
      Boolean(request.htmlPath),
      request.html !== undefined,
    ].filter(Boolean).length;
    if (provided !== 1) {
      throw new Error("Provide exactly one shot target: url, gallery, htmlPath, or html");
    }

    if (request.url) {
      return { targetLabel: request.url, resolvedUrl: request.url, isGallery: false };
    }

    if (request.gallery) {
      if (!this.viteUrl) {
        throw new Error(
          `Gallery shot "${request.gallery}" requires a warm Vite server (--vite-url http://127.0.0.1:4210 or start daemon with --warm-gallery)`,
        );
      }
      const { entry, variant } = parseGallerySpec(request.gallery);
      const entryPath = await resolveGalleryEntryPath(entry, this.options.webviewsRoot);
      return {
        targetLabel: `gallery:${request.gallery}`,
        resolvedUrl: buildGalleryFrameUrl(this.viteUrl, entry, entryPath, theme, variant),
        isGallery: true,
      };
    }

    const token = randomBytes(12).toString("hex");
    if (request.htmlPath) {
      const abs = path.resolve(request.htmlPath);
      const stat = await fsp.stat(abs);
      if (!stat.isFile()) {
        throw new Error(`htmlPath is not a file: ${abs}`);
      }
      this.fixtures.set(token, {
        baseDir: path.dirname(abs),
        entryFile: abs,
      });
      return {
        targetLabel: abs,
        resolvedUrl: `${this.fixtureBaseUrl}/__vp_fixture/${token}/index.html`,
        isGallery: false,
      };
    }

    this.fixtures.set(token, { html: request.html ?? "" });
    return {
      targetLabel: "inline:html",
      resolvedUrl: `${this.fixtureBaseUrl}/__vp_fixture/${token}/index.html`,
      isGallery: false,
    };
  }

  private async inspectDom(
    page: Page,
    args: {
      selectors: string[];
      hitTestSelectors: string[];
      noOverlapSelectors: string[];
      cssVars: string[];
      checkClippedText: boolean;
      checkContrast: boolean;
      checkRuntimeHygiene: boolean;
    },
  ): Promise<DomInspectionResult> {
    return await page.evaluate((cfg) => {
      const describe = (el: Element): string => {
        const tag = el.tagName.toLowerCase();
        const testId = el.getAttribute("data-testid");
        if (testId) return `${tag}[data-testid="${testId}"]`;
        if (el.id) return `${tag}#${el.id}`;
        const cls =
          typeof el.className === "string" && el.className.trim()
            ? `.${el.className.trim().split(/\s+/).slice(0, 2).join(".")}`
            : "";
        return `${tag}${cls}`;
      };

      const isVisible = (el: Element): boolean => {
        const style = getComputedStyle(el);
        if (style.display === "none" || style.visibility === "hidden" || Number(style.opacity) === 0) return false;
        const rect = el.getBoundingClientRect();
        return rect.width > 0 && rect.height > 0;
      };

      const viewportWidth = window.innerWidth;
      const viewportHeight = window.innerHeight;
      const documentWidth = Math.max(
        document.documentElement.scrollWidth,
        document.body ? document.body.scrollWidth : 0,
      );
      const documentHeight = Math.max(
        document.documentElement.scrollHeight,
        document.body ? document.body.scrollHeight : 0,
      );

      const overflowingElements: Array<{ selector: string; right: number; width: number }> = [];
      const clippedTextSamples: ClippedTextSample[] = [];
      const contrastSamples: ContrastSample[] = [];
      const mediaAudit: MediaAuditEntry[] = [];
      const visibleTexts: VisibleTextSample[] = [];

      const findEffectiveBg = (el: Element): string => {
        let cur: Element | null = el;
        while (cur) {
          const bg = getComputedStyle(cur).backgroundColor;
          if (bg && bg !== "transparent" && bg !== "rgba(0, 0, 0, 0)") return bg;
          cur = cur.parentElement;
        }
        const rootScheme = getComputedStyle(document.documentElement).colorScheme;
        return rootScheme.includes("dark") ? "rgb(18, 18, 20)" : "rgb(255, 255, 255)";
      };

      const hasDirectText = (el: Element): boolean => {
        for (const node of el.childNodes) {
          if (node.nodeType === Node.TEXT_NODE && (node.textContent ?? "").trim().length > 0) {
            return true;
          }
        }
        return false;
      };

      const NON_RENDERED_SVG_TAGS = new Set([
        "defs",
        "filter",
        "clippath",
        "mask",
        "symbol",
        "pattern",
        "marker",
        "lineargradient",
        "radialgradient",
        "style",
        "title",
        "desc",
        "metadata",
      ]);

      const isEffectivelyHidden = (el: Element): boolean => {
        let cur: Element | null = el;
        while (cur) {
          if (cur.hasAttribute("hidden")) return true;
          const st = getComputedStyle(cur);
          if (st.display === "none" || st.visibility === "hidden" || Number(st.opacity) === 0) return true;
          cur = cur.parentElement;
        }
        return false;
      };

      const isNonRenderedSvgDefsHolder = (el: Element, style: CSSStyleDeclaration): boolean => {
        const explicitZero =
          (el.getAttribute("width") === "0" && el.getAttribute("height") === "0") ||
          (el.getAttribute("aria-hidden") === "true" && style.width === "0px" && style.height === "0px");
        if (!explicitZero) return false;
        for (const child of Array.from(el.children)) {
          if (!NON_RENDERED_SVG_TAGS.has(child.tagName.toLowerCase())) return false;
        }
        return true;
      };

      const allElements = Array.from(document.querySelectorAll("body *")).slice(0, 600);
      for (const el of allElements) {
        const tag = el.tagName.toLowerCase();
        if (tag === "script" || tag === "style" || tag === "noscript" || tag === "template") continue;
        const style = getComputedStyle(el);
        const rect = el.getBoundingClientRect();
        const visible = !isEffectivelyHidden(el);

        if (visible && rect.width > 0 && rect.height > 0) {
          if (rect.right > viewportWidth + 1 && overflowingElements.length < 15) {
            // Only flag leaf or explicit elements if parent isn't already intentionally scrolling horizontally.
            let insideHorizontalScroller = false;
            let parent = el.parentElement;
            while (parent) {
              const pStyle = getComputedStyle(parent);
              if (pStyle.overflowX === "auto" || pStyle.overflowX === "scroll" || pStyle.overflowX === "hidden") {
                insideHorizontalScroller = true;
                break;
              }
              parent = parent.parentElement;
            }
            if (!insideHorizontalScroller) {
              overflowingElements.push({
                selector: describe(el),
                right: Math.round(rect.right * 100) / 100,
                width: Math.round(rect.width * 100) / 100,
              });
            }
          }

          if (hasDirectText(el)) {
            const text = (el.textContent ?? "").trim().replace(/\s+/g, " ");
            if (text.length > 0) {
              if (cfg.checkClippedText && clippedTextSamples.length < 40) {
                const clipsX =
                  (style.overflowX === "hidden" || style.overflowX === "clip") && el.scrollWidth > el.clientWidth + 1;
                const clipsY =
                  (style.overflowY === "hidden" || style.overflowY === "clip") && el.scrollHeight > el.clientHeight + 1;
                if (clipsX || clipsY) {
                  clippedTextSamples.push({
                    selector: describe(el),
                    text: text.slice(0, 120),
                    scrollWidth: el.scrollWidth,
                    clientWidth: el.clientWidth,
                    scrollHeight: el.scrollHeight,
                    clientHeight: el.clientHeight,
                    overflowX: style.overflowX,
                    overflowY: style.overflowY,
                    textOverflow: style.textOverflow,
                    allowClip: el.hasAttribute("data-allow-clip"),
                  });
                }
              }

              if (cfg.checkContrast && contrastSamples.length < 60 && !el.hasAttribute("data-skip-contrast")) {
                const fontWeightRaw = Number.parseInt(style.fontWeight, 10);
                contrastSamples.push({
                  selector: describe(el),
                  text: text.slice(0, 80),
                  color: style.color,
                  backgroundColor: findEffectiveBg(el),
                  fontSizePx: Number.parseFloat(style.fontSize) || 14,
                  fontWeight: Number.isFinite(fontWeightRaw) ? fontWeightRaw : 400,
                });
              }

              if (cfg.checkRuntimeHygiene && visibleTexts.length < 100) {
                visibleTexts.push({ selector: describe(el), text: text.slice(0, 200) });
              }
            }
          }
        }

        if (
          cfg.checkRuntimeHygiene &&
          visible &&
          (tag === "img" || (tag === "svg" && !isNonRenderedSvgDefsHolder(el, style))) &&
          mediaAudit.length < 60
        ) {
          const img = tag === "img" ? (el as HTMLImageElement) : null;
          mediaAudit.push({
            tag: tag as "img" | "svg",
            selector: describe(el),
            visible: true,
            complete: img ? img.complete : undefined,
            naturalWidth: img ? img.naturalWidth : undefined,
            width: Math.round(rect.width * 100) / 100,
            height: Math.round(rect.height * 100) / 100,
          });
        }
      }

      const selectors: SelectorGeometry[] = cfg.selectors.map((sel) => {
        const matches = Array.from(document.querySelectorAll(sel));
        const first = matches[0];
        if (!first) {
          return { selector: sel, found: false, count: 0, visible: false, rect: null };
        }
        const r = first.getBoundingClientRect();
        return {
          selector: sel,
          found: true,
          count: matches.length,
          visible: isVisible(first),
          rect: {
            x: Math.round(r.x * 100) / 100,
            y: Math.round(r.y * 100) / 100,
            width: Math.round(r.width * 100) / 100,
            height: Math.round(r.height * 100) / 100,
          },
          text: (first.textContent ?? "").trim().replace(/\s+/g, " ").slice(0, 120) || undefined,
        };
      });

      const hitTestSamples = cfg.hitTestSelectors.map((sel) => {
        const target = document.querySelector(sel);
        if (!target || !isVisible(target)) {
          return { selector: sel, samples: [] as HitTestPointSample[] };
        }
        const r = target.getBoundingClientRect();
        const points: Array<[string, number, number]> = [
          ["center", r.left + r.width / 2, r.top + r.height / 2],
          ["top-left", r.left + Math.min(4, r.width / 4), r.top + Math.min(4, r.height / 4)],
          ["bottom-right", r.right - Math.min(4, r.width / 4), r.bottom - Math.min(4, r.height / 4)],
        ];
        const samples: HitTestPointSample[] = points.map(([label, x, y]) => {
          const stack = document.elementsFromPoint(x, y).map((node) => {
            const st = getComputedStyle(node);
            return {
              tag: node.tagName.toLowerCase(),
              id: node.id || undefined,
              classes:
                typeof node.className === "string" && node.className.trim() ? node.className.trim().split(/\s+/) : [],
              zIndex: st.zIndex,
              withinTarget: node === target || target.contains(node),
            };
          });
          return { label, x, y, stack };
        });
        return { selector: sel, samples };
      });

      const overlapSamples: OverlapRectSample[] = [];
      for (const sel of cfg.noOverlapSelectors) {
        const matches = Array.from(document.querySelectorAll(sel));
        matches.forEach((el, idx) => {
          if (!isVisible(el)) return;
          const r = el.getBoundingClientRect();
          overlapSamples.push({
            selector: sel,
            label: matches.length > 1 ? `${describe(el)}[${idx}]` : describe(el),
            rect: { x: r.x, y: r.y, width: r.width, height: r.height },
          });
        });
      }

      const rootStyle = getComputedStyle(document.documentElement);
      const cssVars: Record<string, string> = {};
      for (const varName of cfg.cssVars) {
        cssVars[varName] = rootStyle.getPropertyValue(varName).trim();
      }

      const g = globalThis as unknown as {
        __cmuxLayoutShifts?: LayoutShiftEntrySample[];
        __cmuxScrollFslEvents?: ScrollFslEvent[];
      };

      return {
        documentWidth,
        documentHeight,
        viewportWidth,
        viewportHeight,
        overflowingElements,
        selectors,
        hitTestSamples,
        overlapSamples,
        clippedTextSamples,
        contrastSamples,
        cssVars,
        mediaAudit,
        visibleTexts,
        layoutShifts: Array.isArray(g.__cmuxLayoutShifts) ? g.__cmuxLayoutShifts : [],
        scrollFslEvents: Array.isArray(g.__cmuxScrollFslEvents) ? g.__cmuxScrollFslEvents : [],
      };
    }, args);
  }

  async stop(): Promise<void> {
    if (this.stopping || this.stopped) return;
    this.stopping = true;

    if (this.idleTimer) {
      clearTimeout(this.idleTimer);
      this.idleTimer = null;
    }

    for (const ctx of Array.from(this.activeContextSet)) {
      await ctx.close().catch(() => {});
    }
    this.activeContextSet.clear();

    const browser = this.browser;
    const browserPid = this.browserPid;
    this.browser = null;
    this.browserPid = null;
    if (browser) {
      await browser.close().catch(() => {});
    }
    if (browserPid && isPidAlive(browserPid)) {
      const exited = await waitForPidExit(browserPid, 1500);
      if (!exited) {
        try {
          process.kill(browserPid, "SIGTERM");
        } catch {
          // Process exited concurrently.
        }
        const afterTerm = await waitForPidExit(browserPid, 1000);
        if (!afterTerm) {
          try {
            process.kill(browserPid, "SIGKILL");
          } catch {
            // Process exited concurrently.
          }
        }
      }
    }

    if (this.ownedViteServer) {
      await this.ownedViteServer.close().catch(() => {});
      this.ownedViteServer = null;
    }

    if (this.fixtureServer) {
      await new Promise<void>((resolve) => this.fixtureServer!.close(() => resolve()));
      this.fixtureServer = null;
    }

    if (this.apiServer) {
      await new Promise<void>((resolve) => this.apiServer!.close(() => resolve()));
      this.apiServer = null;
    }

    if (this.boundSocketPath && fs.existsSync(this.boundSocketPath)) {
      await fsp.unlink(this.boundSocketPath).catch(() => {});
    }

    if (this.options.stateFilePath) {
      try {
        const raw = await fsp.readFile(this.options.stateFilePath, "utf8");
        const parsed = JSON.parse(raw) as { pid?: number };
        if (parsed.pid === process.pid) {
          await fsp.unlink(this.options.stateFilePath).catch(() => {});
        }
      } catch {
        // State file missing or replaced by a newer daemon.
      }
    }

    this.stopped = true;
    this.resolveStopped();
  }

  whenStopped(): Promise<void> {
    return this.stoppedPromise;
  }
}
