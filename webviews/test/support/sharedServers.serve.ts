// The broker behind CMUX_WEB_TEST_SHARED_SERVERS (sharedServers.ts says why): scripts/ci/run-webviews-tests.sh
// starts it once per run, from webviews/, and stops it (SIGTERM) when the run ends.
//
//   GET  /chromium  {wsEndpoint}: the run's Chromium (chromium.launchServer, headless, the system Chrome
//                   that test/preload.ts picks for every launch), launched on the first ask.
//   POST /vite      {configFile, root?, mode?, host?} -> {address, family, port}: the run's dev server of that
//                   config, started on the first ask in a process of its own (sharedServers.vite.ts), with a
//                   dependency cache of its own (CMUX_VITE_CACHE_DIR): two configs on one cache re-optimize
//                   under each other's pages (dev-server/plugins.ts).
//   GET  /stats     what it started and how often each was asked for.
//
// Prints `CMUX_WEB_TEST_SHARED_SERVERS=http://127.0.0.1:PORT` once it listens. Exits when its parent does too,
// so a runner killed without its trap leaves no browser or dev server behind.
import { spawn, type ChildProcess } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdirSync, mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { chromium } from "playwright";
import { SHARED_SERVERS_ENV, type SharedAddress, type ViteKey } from "./sharedServers";
import { useSystemChrome } from "./systemChrome";

const cacheRoot = process.env.CMUX_WEB_TEST_SHARED_CACHE_DIR || mkdtempSync(path.join(tmpdir(), "cmux-shared-vite-"));
const children = new Set<ChildProcess>();
const vites = new Map<string, Promise<SharedAddress>>();
const asks = { chromium: 0, vite: {} as Record<string, number> };
let browser: Promise<{ wsEndpoint: () => string; close: () => Promise<void> }> | null = null;

function startVite(key: ViteKey): Promise<SharedAddress> {
  const id = createHash("sha256").update(JSON.stringify(key)).digest("hex").slice(0, 12);
  const cache = path.join(cacheRoot, id);
  mkdirSync(cache, { recursive: true });
  const child = spawn(process.execPath, [path.join(import.meta.dir, "sharedServers.vite.ts"), JSON.stringify(key)], {
    cwd: process.cwd(),
    // NODE_ENV as under `bun test`, where a file's own server read its config.
    env: { ...process.env, NODE_ENV: "test", CMUX_VITE_CACHE_DIR: cache },
    stdio: ["ignore", "pipe", "inherit"],
  });
  children.add(child);
  return new Promise<SharedAddress>((resolve, reject) => {
    let out = "";
    child.stdout!.setEncoding("utf8");
    child.stdout!.on("data", (chunk: string) => {
      out += chunk;
      const line = out.split("\n").find((text) => text.startsWith("LISTENING "));
      if (line) resolve(JSON.parse(line.slice("LISTENING ".length)) as SharedAddress);
    });
    child.on("exit", (code, signal) => {
      children.delete(child);
      vites.delete(JSON.stringify(key));
      reject(new Error(`shared Vite server for ${key.configFile} exited (${code ?? signal}) before it listened`));
    });
  });
}

function startChromium() {
  // The same system Chrome a file's own launch gets (test/preload.ts wraps every launch the same way).
  useSystemChrome(chromium as unknown as Parameters<typeof useSystemChrome>[0]);
  return chromium.launchServer({ headless: true, host: "127.0.0.1" });
}

const json = (value: unknown, status = 200) =>
  new Response(JSON.stringify(value), { status, headers: { "content-type": "application/json" } });

const server = Bun.serve({
  hostname: "127.0.0.1",
  port: 0,
  idleTimeout: 0,
  async fetch(request) {
    const { pathname } = new URL(request.url);
    try {
      if (pathname === "/chromium") {
        asks.chromium++;
        browser ??= startChromium().catch((error: unknown) => {
          browser = null;
          throw error;
        });
        return json({ wsEndpoint: (await browser).wsEndpoint() });
      }
      if (pathname === "/vite" && request.method === "POST") {
        const body = (await request.json()) as ViteKey;
        const key: ViteKey = {
          configFile: String(body.configFile),
          ...(body.root === undefined ? {} : { root: String(body.root) }),
          ...(body.mode === undefined ? {} : { mode: String(body.mode) }),
          ...(body.host === undefined ? {} : { host: String(body.host) }),
        };
        const name = JSON.stringify(key);
        asks.vite[name] = (asks.vite[name] ?? 0) + 1;
        let started = vites.get(name);
        if (!started) {
          started = startVite(key);
          vites.set(name, started);
        }
        return json(await started);
      }
      if (pathname === "/stats") return json({ asks, browser: browser !== null, vite: [...vites.keys()] });
      return json({ error: `no route ${pathname}` }, 404);
    } catch (error) {
      return json({ error: String(error instanceof Error ? (error.stack ?? error.message) : error) }, 500);
    }
  },
});

let stopping = false;
async function stop() {
  if (stopping) return;
  stopping = true;
  for (const child of children) child.kill("SIGTERM");
  await Promise.race([browser?.then((b) => b.close()).catch(() => {}), Bun.sleep(5_000)]);
  server.stop(true);
  process.exit(0);
}
process.on("SIGTERM", stop);
process.on("SIGINT", stop);
const parent = process.ppid;
setInterval(() => {
  if (process.ppid !== parent) void stop();
}, 2_000).unref();

console.log(`${SHARED_SERVERS_ENV}=http://127.0.0.1:${server.port}`);
