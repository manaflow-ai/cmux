// The broker behind CMUX_WEB_TEST_SHARED_SERVERS (sharedServers.ts says why): scripts/ci/run-webviews-tests.sh
// starts it once per run, from webviews/, and stops it (SIGTERM) when the run ends.
//
// It keeps pools of warm servers and lends each to one test file at a time: a file gets a Chromium and a Vite
// dev server of its own for as long as it holds them, as when it started its own, but one that an earlier file
// already started and warmed. One server shared by files at once was slower and failed files that passed on
// their own: Vite's dependency optimizer waits for its requests to go idle before it commits, and another
// file's page loads kept it busy (a gallery frame never mounted in 100 s, harnesses-hover).
//
//   POST /chromium {pid}                         -> {wsEndpoint, lease}: an idle Chromium (chromium.launchServer,
//                                                   headless, the system Chrome test/preload.ts picks), or a new one.
//   POST /vite {configFile, root?, mode?, host?, pid} -> {address, family, port, lease}: an idle dev server of that
//                                                   config, or a new one in a process of its own
//                                                   (sharedServers.vite.ts) on a copy of the first one's dependency
//                                                   cache (CMUX_VITE_CACHE_DIR).
//   POST /release {lease}                         the file is done with it (its browser.close() or server.close()).
//   GET  /stats                                   what it started and lent.
//
// A lease whose file's process has exited returns to its pool too: a file that never closes, or is killed at
// its time limit, does not keep a server from the rest. Prints `CMUX_WEB_TEST_SHARED_SERVERS=http://127.0.0.1:PORT`
// once it listens, and exits when its parent does, so a runner killed without its trap leaves nothing behind.
import { spawn, type ChildProcess } from "node:child_process";
import { createHash } from "node:crypto";
import { cpSync, existsSync, mkdirSync, mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { chromium, webkit } from "playwright";
import { SHARED_SERVERS_ENV, type SharedAddress, type ViteKey } from "./sharedServers";
import { useSystemChrome } from "./systemChrome";

type Lent<T> = {
  value: Promise<T>;
  holder: number | null;
  lease: string;
  pool: Lent<T>[];
  lastUsed: number;
  stop: () => void;
};

// Idle servers kept warm for the next file, past which the least recently used one stops. Each Vite server holds
// its config's module graph (hundreds of MB) and each Chromium its own processes: kept without a bound, every
// config times every width the run ever reached stayed alive, and a 6 GB fleet slot ran out of memory.
const idleMax = (name: string, fallback: number) => {
  const value = Number(process.env[name]);
  return Number.isInteger(value) && value >= 0 ? value : fallback;
};
const VITE_IDLE_MAX = idleMax("CMUX_WEB_TEST_SHARED_VITE_IDLE", 3);
const CHROMIUM_IDLE_MAX = idleMax("CMUX_WEB_TEST_SHARED_CHROMIUM_IDLE", 2);
const WEBKIT_IDLE_MAX = idleMax("CMUX_WEB_TEST_SHARED_WEBKIT_IDLE", 2);

const cacheRoot = process.env.CMUX_WEB_TEST_SHARED_CACHE_DIR || mkdtempSync(path.join(tmpdir(), "cmux-shared-vite-"));
const children = new Set<ChildProcess>();
const vitePools = new Map<string, Lent<SharedAddress>[]>();
const browsers: Lent<{ wsEndpoint: () => string; close: () => Promise<void> }>[] = [];
const webkitBrowsers: Lent<{ wsEndpoint: () => string; close: () => Promise<void> }>[] = [];
const leases = new Map<string, Lent<unknown>>();
const counts = {
  chromium: { asks: 0, started: 0 },
  webkit: { asks: 0, started: 0 },
  vite: {} as Record<string, { asks: number; started: number }>,
};

function startVite(key: ViteKey, id: string, index: number): { value: Promise<SharedAddress>; stop: () => void } {
  const cache = path.join(cacheRoot, `${id}-${index}`);
  // The first server's optimized dependencies, once it has them: a later one starts warm, as the runner seeds a
  // file's own cache from its config's warming file.
  const first = path.join(cacheRoot, `${id}-0`);
  if (index > 0 && existsSync(path.join(first, "deps/_metadata.json"))) {
    try {
      cpSync(first, cache, { recursive: true });
    } catch {
      // A cold cache of its own instead.
    }
  }
  mkdirSync(cache, { recursive: true });
  const child = spawn(process.execPath, [path.join(import.meta.dir, "sharedServers.vite.ts"), JSON.stringify(key)], {
    cwd: process.cwd(),
    // NODE_ENV as under `bun test`, where a file's own server read its config.
    env: { ...process.env, NODE_ENV: "test", CMUX_VITE_CACHE_DIR: cache },
    stdio: ["ignore", "pipe", "inherit"],
  });
  children.add(child);
  const value = new Promise<SharedAddress>((resolve, reject) => {
    let out = "";
    child.stdout!.setEncoding("utf8");
    child.stdout!.on("data", (chunk: string) => {
      out += chunk;
      const line = out.split("\n").find((text) => text.startsWith("LISTENING "));
      if (line) resolve(JSON.parse(line.slice("LISTENING ".length)) as SharedAddress);
    });
    child.on("exit", (code, signal) => {
      children.delete(child);
      reject(new Error(`shared Vite server for ${key.configFile} exited (${code ?? signal})`));
    });
  });
  return { value, stop: () => child.kill("SIGTERM") };
}

function startChromium() {
  // The same system Chrome a file's own launch gets (test/preload.ts wraps every launch the same way).
  const value = chromium.launchServer({ headless: true, host: "127.0.0.1" });
  return { value, stop: () => void value.then((browser) => browser.close()).catch(() => {}) };
}

function startWebkit() {
  const value = webkit.launchServer({ headless: true, host: "127.0.0.1" });
  return { value, stop: () => void value.then((browser) => browser.close()).catch(() => {}) };
}
useSystemChrome(chromium as unknown as Parameters<typeof useSystemChrome>[0]);

let started = 0;
/** An idle member of `pool` lent to `pid`, or a new one from `start`. A member that failed to start is dropped. */
function lend<T>(
  pool: Lent<T>[],
  pid: number,
  prefix: string,
  start: (index: number) => { value: Promise<T>; stop: () => void },
): Lent<T> {
  const idle = pool.find((member) => member.holder === null);
  if (idle) {
    idle.holder = pid;
    idle.lastUsed = Date.now();
    return idle;
  }
  const index = started++;
  const { value, stop } = start(index);
  const member: Lent<T> = { value, stop, holder: pid, lease: `${prefix}#${index}`, pool, lastUsed: Date.now() };
  pool.push(member);
  leases.set(member.lease, member as unknown as Lent<unknown>);
  value.catch(() => drop(member as unknown as Lent<unknown>));
  return member;
}

function drop(member: Lent<unknown>) {
  const at = member.pool.indexOf(member);
  if (at >= 0) member.pool.splice(at, 1);
  leases.delete(member.lease);
}

/** Stops the least recently used idle members past `max`, across `pools`. */
function trim(pools: Iterable<Lent<unknown>[]>, max: number) {
  const idle = [...pools].flat().filter((member) => member.holder === null);
  idle.sort((a, b) => a.lastUsed - b.lastUsed);
  for (const member of idle.slice(0, Math.max(0, idle.length - max))) {
    drop(member);
    member.stop();
  }
}

function giveBack(member: Lent<unknown>) {
  member.holder = null;
  member.lastUsed = Date.now();
  if (member.lease.startsWith("chromium")) trim([browsers as unknown as Lent<unknown>[]], CHROMIUM_IDLE_MAX);
  else if (member.lease.startsWith("webkit")) trim([webkitBrowsers as unknown as Lent<unknown>[]], WEBKIT_IDLE_MAX);
  else trim(vitePools.values() as unknown as Iterable<Lent<unknown>[]>, VITE_IDLE_MAX);
}

function alive(pid: number) {
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return (error as NodeJS.ErrnoException).code === "EPERM";
  }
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
      if (pathname === "/stats") {
        const lent = [...leases.values()].filter((member) => member.holder !== null).length;
        return json({ ...counts, lent });
      }
      if (request.method !== "POST") return json({ error: `no route ${request.method} ${pathname}` }, 404);
      const body = (await request.json()) as Record<string, unknown>;
      const pid = Number(body.pid) || 0;
      if (pathname === "/chromium") {
        counts.chromium.asks++;
        const lent = lend(browsers, pid, "chromium", () => {
          counts.chromium.started++;
          return startChromium();
        });
        return json({ wsEndpoint: (await lent.value).wsEndpoint(), lease: lent.lease });
      }
      if (pathname === "/webkit") {
        counts.webkit.asks++;
        const lent = lend(webkitBrowsers, pid, "webkit", () => {
          counts.webkit.started++;
          return startWebkit();
        });
        return json({ wsEndpoint: (await lent.value).wsEndpoint(), lease: lent.lease });
      }
      if (pathname === "/vite") {
        const key: ViteKey = {
          configFile: String(body.configFile),
          ...(body.root === undefined ? {} : { root: String(body.root) }),
          ...(body.mode === undefined ? {} : { mode: String(body.mode) }),
          ...(body.host === undefined ? {} : { host: String(body.host) }),
        };
        const name = JSON.stringify(key);
        const id = createHash("sha256").update(name).digest("hex").slice(0, 12);
        const count = (counts.vite[name] ??= { asks: 0, started: 0 });
        count.asks++;
        let pool = vitePools.get(name);
        if (!pool) vitePools.set(name, (pool = []));
        const lent = lend(pool, pid, `vite-${id}`, (index) => {
          count.started++;
          return startVite(key, id, index);
        });
        return json({ ...(await lent.value), lease: lent.lease });
      }
      if (pathname === "/release") {
        const lent = leases.get(String(body.lease));
        if (lent) giveBack(lent);
        return json({ released: Boolean(lent) });
      }
      return json({ error: `no route ${pathname}` }, 404);
    } catch (error) {
      return json({ error: String(error instanceof Error ? (error.stack ?? error.message) : error) }, 500);
    }
  },
});

// A lease whose file has exited goes back to its pool.
setInterval(() => {
  for (const lent of [...leases.values()])
    if (lent.holder !== null && lent.holder > 0 && !alive(lent.holder)) giveBack(lent);
}, 1_000).unref();

let stopping = false;
async function stop() {
  if (stopping) return;
  stopping = true;
  for (const child of children) child.kill("SIGTERM");
  const closing = [...browsers, ...webkitBrowsers].map((member) =>
    member.value.then((browser) => browser.close()).catch(() => {}),
  );
  // fixed-wait: a deadline for browsers that do not close, not a wait; closed ones end it at once.
  await Promise.race([Promise.all(closing), Bun.sleep(5_000)]);
  await server.stop(true);
  process.exit(0);
}
process.on("SIGTERM", stop);
process.on("SIGINT", stop);
const parent = process.ppid;
setInterval(() => {
  if (process.ppid !== parent) void stop();
}, 2_000).unref();

console.log(`${SHARED_SERVERS_ENV}=http://127.0.0.1:${server.port}`);
