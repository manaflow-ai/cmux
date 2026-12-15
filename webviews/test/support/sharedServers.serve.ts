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
import { chromium } from "playwright";
import { SHARED_SERVERS_ENV, type SharedAddress, type ViteKey } from "./sharedServers";
import { useSystemChrome } from "./systemChrome";

type Lent<T> = { value: Promise<T>; holder: number | null; lease: string };

const cacheRoot = process.env.CMUX_WEB_TEST_SHARED_CACHE_DIR || mkdtempSync(path.join(tmpdir(), "cmux-shared-vite-"));
const children = new Set<ChildProcess>();
const vitePools = new Map<string, Lent<SharedAddress>[]>();
const browsers: Lent<{ wsEndpoint: () => string; close: () => Promise<void> }>[] = [];
const leases = new Map<string, Lent<unknown>>();
const counts = { chromium: { asks: 0, started: 0 }, vite: {} as Record<string, { asks: number; started: number }> };

function startVite(key: ViteKey, id: string, index: number): Promise<SharedAddress> {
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
      reject(new Error(`shared Vite server for ${key.configFile} exited (${code ?? signal})`));
    });
  });
}

function startChromium() {
  // The same system Chrome a file's own launch gets (test/preload.ts wraps every launch the same way).
  return chromium.launchServer({ headless: true, host: "127.0.0.1" });
}
useSystemChrome(chromium as unknown as Parameters<typeof useSystemChrome>[0]);

/** An idle member of `pool` lent to `pid`, or a new one from `start`. A member that failed to start is dropped. */
function lend<T>(pool: Lent<T>[], pid: number, prefix: string, start: (index: number) => Promise<T>): Lent<T> {
  let lent = pool.find((member) => member.holder === null);
  if (lent) {
    lent.holder = pid;
    return lent;
  }
  const index = pool.length;
  lent = { value: start(index), holder: pid, lease: `${prefix}#${index}` };
  const member = lent;
  pool.push(member);
  leases.set(member.lease, member as Lent<unknown>);
  member.value.catch(() => {
    pool.splice(pool.indexOf(member), 1);
    leases.delete(member.lease);
  });
  return member;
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
        if (lent) lent.holder = null;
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
  for (const lent of leases.values())
    if (lent.holder !== null && lent.holder > 0 && !alive(lent.holder)) lent.holder = null;
}, 1_000).unref();

let stopping = false;
async function stop() {
  if (stopping) return;
  stopping = true;
  for (const child of children) child.kill("SIGTERM");
  const closing = browsers.map((member) => member.value.then((browser) => browser.close()).catch(() => {}));
  await Promise.race([Promise.all(closing), Bun.sleep(5_000)]);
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
