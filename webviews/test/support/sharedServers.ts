// Warm Chromiums and Vite dev servers, lent to the browser test files of a run-webviews-tests.sh run one file at a
// time (scripts/ci/run-webviews-tests.sh starts sharedServers.serve.ts and names it in CMUX_WEB_TEST_SHARED_SERVERS).
//
// Each test file runs in its own `bun test` process (state leaks from file to file otherwise), and about 950 of
// them launched a Chromium of their own and about 750 started a Vite dev server of their own, which then
// transformed the page's whole module graph again (warmDevServer.ts, galleryFrame.ts) before the first test.
// Under the runner, test/preload.ts borrows them from the run's pools instead, and gives them back when the file
// closes them or its process ends:
//
// - `chromium.launch()` with nothing but `headless` and `timeout` connects to a pooled browser server. The file
//   has it to itself; its contexts are its own, and they close when it disconnects (`browser.close()`, or the
//   process ending), so the next file starts on an empty browser. A launch with any other option (BeginFrame
//   flags in frames120.ts, `ignoreDefaultArgs`, `args`, a channel) launches as before, as does a file whose source
//   uses what a connected browser lacks (`page.video().path()`, CDP sessions, local upload paths) or declares
//   `// cmux-web-test-own-browser`.
// - Vite's `createServer` with only `configFile`, `root`, `mode`, `logLevel` and the usual `server` options
//   (port 0, a loopback host) returns a stand-in for a pooled server of that config: `listen()` does nothing,
//   `close()` gives it back, `httpServer.address()` is the pooled server's. A config with its own `define`,
//   `plugins`, `cacheDir` or anything else starts its own server, as before, as does a file that declares
//   `// cmux-web-test-own-vite`.
//
// Without CMUX_WEB_TEST_SHARED_SERVERS (a single file run by hand, `bun test FILE`) nothing changes, and
// CMUX_WEB_TEST_SHARED_SERVERS=0 for the runner turns the sharing off (CMUX_WEB_TEST_SHARED_BROWSER=0 or
// CMUX_WEB_TEST_SHARED_VITE=0 only one half). test/shared-servers.test.ts covers it.

import { readFileSync, statSync } from "node:fs";
import path from "node:path";

export const SHARED_SERVERS_ENV = "CMUX_WEB_TEST_SHARED_SERVERS";

/** Source a file whose browser must stay its own: features a connected (remote) browser does not have. */
const OWN_BROWSER_SOURCE =
  /cmux-web-test-own-browser|recordVideo|\.video\(\)|setInputFiles|newBrowserCDPSession|connectOverCDP|launchServer|feel\/report|support\/frames120/;
const OWN_VITE_SOURCE = /cmux-web-test-own-vite/;

const LAUNCH_KEYS = new Set(["headless", "timeout"]);
const VITE_KEYS = new Set(["configFile", "root", "mode", "logLevel", "server"]);
const VITE_SERVER_KEYS = new Set(["port", "host", "strictPort", "watch"]);
const LOOPBACK = new Set([undefined, "127.0.0.1", "localhost"]);

type Env = Record<string, string | undefined>;

/** The shared broker's URL, or null when this run shares nothing. */
export function sharedServersUrl(env: Env = process.env): string | null {
  const url = env[SHARED_SERVERS_ENV]?.trim();
  return url && url !== "0" && /^https?:\/\//.test(url) ? url.replace(/\/+$/, "") : null;
}

const plainObject = (value: unknown): value is Record<string, unknown> =>
  typeof value === "object" && value !== null && Object.getPrototypeOf(value) === Object.prototype;

/** Whether a `chromium.launch(options)` may connect to the shared browser instead. */
export function shareableLaunch(options: unknown): boolean {
  if (options === undefined) return true;
  if (!plainObject(options)) return false;
  for (const [key, value] of Object.entries(options)) {
    if (value === undefined) continue;
    if (!LAUNCH_KEYS.has(key)) return false;
    if (key === "headless" && value !== true) return false;
  }
  return true;
}

/** What names a shared Vite server: the options `createServer(options)` may share, or null when it may not. */
export type ViteKey = { configFile: string; root?: string; mode?: string; host?: string };

export function shareableVite(options: unknown): ViteKey | null {
  if (!plainObject(options)) return null;
  for (const [key, value] of Object.entries(options)) {
    if (value === undefined) continue;
    if (!VITE_KEYS.has(key)) return null;
  }
  const { configFile, root, mode, server } = options;
  if (typeof configFile !== "string" || configFile.length === 0) return null;
  if (root !== undefined && typeof root !== "string") return null;
  if (mode !== undefined && typeof mode !== "string") return null;
  if (server !== undefined) {
    if (!plainObject(server)) return null;
    for (const [key, value] of Object.entries(server)) {
      if (value === undefined) continue;
      if (!VITE_SERVER_KEYS.has(key)) return null;
    }
    if (server.port !== undefined && server.port !== 0) return null;
    if (!LOOPBACK.has(server.host as string | undefined)) return null;
  }
  const host = (server as { host?: string } | undefined)?.host;
  return {
    configFile,
    ...(root === undefined ? {} : { root }),
    ...(mode === undefined ? {} : { mode }),
    ...(host === undefined ? {} : { host }),
  };
}

/** Whether the file `source` may use the shared browser and the shared Vite servers. */
export function sharesFromSource(source: string): { browser: boolean; vite: boolean } {
  return { browser: !OWN_BROWSER_SOURCE.test(source), vite: !OWN_VITE_SOURCE.test(source) };
}

async function ask<T>(url: string, route: string, body: Record<string, unknown>): Promise<T> {
  const response = await fetch(`${url}${route}`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ pid: process.pid, ...body }),
    // The first ask for a config waits for its server to start; a browser ask for its launch.
    signal: AbortSignal.timeout(180_000),
  });
  const text = await response.text();
  if (!response.ok) throw new Error(`shared servers ${route}: ${response.status} ${text.slice(0, 600)}`);
  return JSON.parse(text) as T;
}

export type SharedBrowserEngine = "chromium" | "webkit";

/** A pooled browser this process holds until it gives the lease back (`release`) or exits. */
export function sharedBrowserEndpoint(
  url: string,
  engine: SharedBrowserEngine = "chromium",
): Promise<{ wsEndpoint: string; lease: string }> {
  return ask<{ wsEndpoint: string; lease: string }>(url, `/${engine}`, {});
}

/** Gives a lease back to its pool; with `broken: true`, stops and evicts it instead of returning it to the idle pool. */
export function release(url: string, lease: string, options?: { broken?: boolean }): Promise<void> {
  return ask(url, "/release", { lease, ...(options?.broken ? { broken: true } : {}) }).then(
    () => {},
    () => {},
  );
}

export type SharedAddress = { address: string; family: string; port: number };

/** A pooled Vite server of `key`'s config this process holds until it gives the lease back or exits. */
export function sharedViteAddress(url: string, key: ViteKey): Promise<SharedAddress & { lease: string }> {
  return ask<SharedAddress & { lease: string }>(url, "/vite", key);
}

/** The shared server's control routes (sharedServers.vite.ts), under its own origin. */
export const SHARED_CONTROL = "/__cmux_shared";

/** Whether `server` is a stand-in for a pooled Vite dev server from sharedServers.serve.ts. */
export function isSharedViteServer(server: unknown): boolean {
  return typeof server === "object" && server !== null && (server as { shared?: unknown }).shared === true;
}

/** Control base URL (`http://host:port/__cmux_shared`) for a shared Vite dev server. */
export function sharedControlUrl(server: { httpServer: { address: () => unknown } | null }): string {
  const address = server.httpServer!.address() as Partial<SharedAddress>;
  const host = address.family === "IPv6" ? `[${address.address ?? "::1"}]` : (address.address ?? "127.0.0.1");
  return `http://${host}:${address.port}${SHARED_CONTROL}`;
}

/**
 * What files read of a dev server they started; anything else throws, naming the way out. Its
 * `environments.client` is what galleryFrame.ts's warm-up reads: `waitForRequestsIdle()` waits in the shared
 * server for its requests and dependency optimizer to settle, and every full-page reload the shared server
 * sent since this stand-in was made goes through `hot.send`, where the warm-up counts reloads.
 */
export function viteStandIn(address: SharedAddress, key: ViteKey, reloadsAtStart = 0, giveBack = async () => {}) {
  const { port } = address;
  const host = address.family === "IPv6" ? `[${address.address}]` : address.address;
  const local = `http://${key.host === "localhost" || key.host === undefined ? "localhost" : host}:${port}/`;
  const control = `http://${host}:${port}${SHARED_CONTROL}`;
  let reloadsSeen = reloadsAtStart;
  let closed = false;
  const hot = { send: (..._payload: unknown[]) => {} };
  const client = {
    hot,
    depsOptimizer: undefined,
    waitForRequestsIdle: async () => {
      const response = await fetch(`${control}/settle`, { method: "POST" });
      if (!response.ok) throw new Error(`shared Vite server ${control}/settle: ${response.status}`);
      const { reloads } = (await response.json()) as { reloads: number };
      for (; reloadsSeen < reloads; reloadsSeen++) hot.send({ type: "full-reload", path: "*" });
    },
  };
  const known: Record<string | symbol, unknown> = {
    shared: true,
    listen: async () => proxy,
    close: async () => {
      if (closed) return;
      closed = true;
      await giveBack();
    },
    printUrls: () => {},
    httpServer: { address: () => address, listening: true, on: () => {}, once: () => {}, off: () => {} },
    resolvedUrls: { local: [local], network: [] },
    config: { root: key.root, mode: key.mode, configFile: key.configFile, base: "/", server: { port, host: key.host } },
    environments: { client },
  };
  const proxy: Record<string, unknown> = new Proxy(known, {
    get(target, property) {
      if (property in target) return target[property];
      // Awaiting the server reads `then`; inspecting it reads symbols.
      if (property === "then" || typeof property === "symbol") return undefined;
      throw new Error(
        `shared Vite server (${SHARED_SERVERS_ENV}) for ${key.configFile} has no \`${String(property)}\`: ` +
          "add `// cmux-web-test-own-vite` to the test file to start its own server",
      );
    },
  });
  return proxy;
}

type LaunchingType = {
  launch: (options?: unknown) => Promise<unknown>;
  connect: (wsEndpoint: string, options?: { timeout?: number }) => Promise<unknown>;
};

/**
 * Under the runner: `browserType.launch` connects to a Chromium the run lends this file when it may (shareableLaunch,
 * sharesFromSource). Falls back to its own launch when the broker cannot be reached.
 */
export function shareBrowserLaunches(
  browserType: LaunchingType,
  url: string,
  log = console.warn,
  engine: SharedBrowserEngine = "chromium",
) {
  const launch = browserType.launch.bind(browserType);
  browserType.launch = async (options?: unknown) => {
    if (!shareableLaunch(options)) return launch(options);
    let lent: { wsEndpoint: string; lease: string };
    try {
      lent = await sharedBrowserEndpoint(url, engine);
    } catch (error) {
      log(`shared ${engine} unavailable, launching this file's own: ${String(error)}`);
      return launch(options);
    }
    const timeout = (options as { timeout?: number } | undefined)?.timeout;
    let browser: { on: (event: "disconnected", listener: () => void) => void };
    try {
      browser = (await browserType.connect(lent.wsEndpoint, timeout === undefined ? {} : { timeout })) as {
        on: (event: "disconnected", listener: () => void) => void;
      };
    } catch (error) {
      await release(url, lent.lease, { broken: true });
      log(`shared ${engine} connect failed, launching this file's own: ${String(error)}`);
      return launch(options);
    }
    // Disconnecting (browser.close(), or the connection dropping) closes this file's contexts on the server;
    // the browser then goes back to the pool for the next file.
    browser.on("disconnected", () => void release(url, lent.lease));
    return browser;
  };
}

/** `createServer` that hands out the run's shared server when `options` may share one (shareableVite). */
export function sharedCreateServer<F extends (options?: never) => Promise<unknown>>(createServer: F, url: string): F {
  return (async (options?: unknown) => {
    const key = shareableVite(options);
    if (!key) return createServer(options as never);
    const { lease, ...address } = await sharedViteAddress(url, key);
    const host = address.family === "IPv6" ? `[${address.address}]` : address.address;
    const reloads = await fetch(`http://${host}:${address.port}${SHARED_CONTROL}/reloads`)
      .then((response) => response.json() as Promise<{ reloads: number }>)
      .then((reply) => reply.reloads)
      .catch(() => 0);
    return viteStandIn(address, key, reloads, () => release(url, lease));
  }) as F;
}

/** The test file this `bun test` process runs: its one file argument (/proc/self/cmdline), else Bun.main. */
function testFile(): string | null {
  try {
    const cmdline = readFileSync("/proc/self/cmdline", "utf8").split("\0").filter(Boolean);
    const files = cmdline.slice(cmdline.indexOf("test") + 1).filter((arg) => {
      try {
        return statSync(path.resolve(arg)).isFile();
      } catch {
        return false;
      }
    });
    if (files.length === 1) return path.resolve(files[0]!);
    if (files.length > 1) return null;
  } catch {
    // No /proc (a Mac): Bun.main below.
  }
  return /\.test\.[cm]?[jt]sx?$/.test(Bun.main) ? Bun.main : null;
}

/**
 * Called once from test/preload.ts. Under the runner (CMUX_WEB_TEST_SHARED_SERVERS), routes this file's plain
 * Chromium launches and Vite servers to the run's shared ones; otherwise does nothing.
 */
function readSharedConfig(
  env: Env,
): { url: string; source: string; shares: { browser: boolean; vite: boolean } } | null {
  const url = sharedServersUrl(env);
  if (!url) return null;
  // One file per process, as the runner runs them: with several, one file's needs would decide for all.
  const file = testFile();
  if (!file) return null;
  let source: string;
  try {
    source = readFileSync(file, "utf8");
  } catch {
    return null;
  }
  const shares = sharesFromSource(source);
  // One half alone, to tell which one a file needs its own of.
  if (env.CMUX_WEB_TEST_SHARED_BROWSER === "0") shares.browser = false;
  if (env.CMUX_WEB_TEST_SHARED_VITE === "0") shares.vite = false;
  return { url, source, shares };
}

/** Synchronous half of installSharedServers: wraps Playwright browser launches when Playwright loads. */
export function installSharedBrowserLaunches(chromium: LaunchingType, env: Env = process.env, webkit?: LaunchingType) {
  const config = readSharedConfig(env);
  if (!config?.shares.browser) return;
  shareBrowserLaunches(chromium, config.url, console.warn, "chromium");
  if (webkit && env.CMUX_WEB_TEST_SHARED_WEBKIT !== "0") {
    shareBrowserLaunches(webkit, config.url, console.warn, "webkit");
  }
}

/** Vite half of installSharedServers: does not require importing Playwright eagerly. */
export async function installSharedViteServer(env: Env = process.env) {
  const config = readSharedConfig(env);
  if (!config) return;
  // Only files that drive a browser import Vite for a dev server; a jsdom file never pays for loading it here.
  if (config.shares.vite && /\bcreateServer\b|requireBrowserLane|playwright/.test(config.source)) {
    const { mock } = await import("bun:test");
    const vite = await import("vite");
    const createServer = sharedCreateServer(vite.createServer, config.url);
    await mock.module("vite", () => ({ ...vite, createServer }));
  }
}

export async function installSharedServers(chromium: LaunchingType, env: Env = process.env, webkit?: LaunchingType) {
  installSharedBrowserLaunches(chromium, env, webkit);
  await installSharedViteServer(env);
}
