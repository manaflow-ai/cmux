import { expect, test } from "bun:test";
import { createHmac } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { connect, createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { SharedBrowser, accepts, alive, daemonOf, ownerFromEnv, answers, readShared, serveShared, sharedMachine, sharedProxyFile, sharedUsername } from "../apps/cmux-bridge/src/browser-shared.ts";
import { BrowserProxy, type Tunnel } from "../apps/cmux-bridge/src/browser.ts";
import { selfCommand, sharedBrowserFromEnv } from "../apps/cmux-bridge/src/config.ts";

const hmac = (secret: string, message: string) => createHmac("sha256", secret).update(message).digest("hex");

/** A machine that answers `echo:<what it was sent>`. */
function echoDial(seen: { machine: string; port: number }[]) {
  return async (machine: string, port: number): Promise<Tunnel> => {
    seen.push({ machine, port });
    let data: ((d: Uint8Array, consumed: () => void) => void) | undefined;
    let closed!: () => void;
    return {
      write: (d) => {
        queueMicrotask(() => data?.(new TextEncoder().encode(`echo:${new TextDecoder().decode(d)}`), () => {}));
        return true;
      },
      onDrain: () => {},
      onData: (cb) => {
        data = cb;
      },
      end: () => {},
      close: () => closed(),
      closed: new Promise<void>((r) => {
        closed = r;
      }),
    };
  };
}

/** One CONNECT through `route` as the app makes it, then `body`; the bytes that came back once `until` is in them. */
function through(route: { port: number; username: string; password: string }, authority: string, body: string, until: string, waitMs = 3000): Promise<string> {
  const nonce = "ab".repeat(32);
  const head = `CONNECT ${authority} HTTP/1.1\r\nHost: ${authority}\r\nProxy-Authorization: CMUX ${route.username}:${nonce}:${hmac(route.password, `cmux-client-v1\n${nonce}\n${authority}`)}\r\nConnection: close\r\n\r\n`;
  return new Promise((resolve) => {
    const sock = connect({ host: "127.0.0.1", port: route.port });
    let got = "";
    const done = () => {
      sock.destroy();
      resolve(got);
    };
    sock.on("connect", () => sock.write(head + body));
    sock.on("data", (d) => {
      got += d.toString();
      if (got.includes(until)) done();
    });
    sock.on("close", done);
    sock.on("error", done);
    setTimeout(done, waitMs);
  });
}

const dir = () => mkdtempSync(join(tmpdir(), "cv2-shared-"));

test("a route names its machine and is the same from every bridge: nothing in it is one bridge's", () => {
  expect(sharedUsername("m_adc39ee5b5b9ba43571e")).toBe("v2.m_adc39ee5b5b9ba43571e");
  expect(sharedMachine("v2.m_adc39ee5b5b9ba43571e")).toBe("m_adc39ee5b5b9ba43571e");
  for (const bad of ["", "m:1", "m 1", "a/b", "x".repeat(97)]) expect(sharedUsername(bad)).toBeUndefined();
  for (const bad of ["v2-abc", "v2.", "v2.a:b", "m_1"]) expect(sharedMachine(bad)).toBeUndefined();
  // One proxy per backend, space and team: its tunnels are dialed as that account.
  const a = sharedProxyFile("/s", { baseUrl: "https://a.test", space: "dev:x" });
  expect(a).toMatch(/^\/s\/browser-proxy-[0-9a-f]{12}\.json$/);
  expect(sharedProxyFile("/s", { baseUrl: "https://a.test", space: "dev:x" })).toBe(a);
  expect(sharedProxyFile("/s", { baseUrl: "https://a.test", space: "dev:y" })).not.toBe(a);
  expect(sharedProxyFile("/s", { baseUrl: "https://b.test", space: "dev:x" })).not.toBe(a);
  expect(sharedProxyFile("/s", { baseUrl: "https://a.test", space: "dev:x", team: "t" })).not.toBe(a);
});

test("the shared proxy serves a route two bridges made, and a proxy started again keeps its port and secret", async () => {
  const file = join(dir(), "state", "browser-proxy-x.json");
  const seen: { machine: string; port: number }[] = [];
  const exits: number[] = [];
  const first = await serveShared(file, echoDial(seen), { exit: (c) => exits.push(c) });
  if (first === "served-by-another") throw new Error("the first proxy did not start");
  const state = readShared(file)!;
  expect(state).toEqual({ pid: process.pid, port: first.port, secret: expect.stringMatching(/^[0-9a-f]{64}$/) });
  expect(statSync(file).mode & 0o777).toBe(0o600);

  // Two bridges (two chats, or one chat before and after it slept): no start, the same route.
  const started: string[] = [];
  const bridge = () => new SharedBrowser({ file, start: (f) => started.push(f), fallback: new BrowserProxy(echoDial([])), owner: process.pid });
  const before = bridge();
  const route = await before.route("m_one");
  before.close(); // the chat sleeps: its bridge is gone
  const after = bridge();
  expect(await after.route("m_one")).toEqual(route);
  expect(after.known("m_one", undefined)).toEqual(route);
  expect(route).toEqual({ host: "127.0.0.1", port: first.port, username: "v2.m_one", password: state.secret });
  expect(started).toEqual([]);
  expect(readFileSync(`${file}.owner`, "utf8")).toBe(String(process.pid));

  // The tab opened before the sleep still reaches the machine.
  const answer = await through(route, "localhost:3000", "ping", "echo:ping");
  expect(answer.startsWith("HTTP/1.1 200 ")).toBe(true);
  expect(answer.endsWith("echo:ping")).toBe(true);
  expect(seen).toEqual([{ machine: "m_one", port: 3000 }]);
  // A wrong secret is refused as ever.
  expect((await through({ ...route, password: "0".repeat(64) }, "localhost:3000", "", "\r\n\r\n")).split("\r\n")[0]).toBe("HTTP/1.1 407 Proxy Authentication Required");

  // A second proxy for the same file leaves: the first answers.
  expect(await serveShared(file, echoDial([]), { exit: () => {} })).toBe("served-by-another");

  // The proxy is gone (the computer restarted): the next one takes the same port and secret, so the route still holds.
  first.stop();
  expect(exits).toEqual([0]);
  expect(await answers(first.port, 300)).toBe(false);
  const second = await serveShared(file, echoDial(seen), { exit: () => {} });
  if (second === "served-by-another") throw new Error("the second proxy did not start");
  expect(second.port).toBe(first.port);
  expect(readShared(file)!.secret).toBe(state.secret);
  expect((await through(route, "localhost:3001", "again", "echo:again")).endsWith("echo:again")).toBe(true);
  second.stop();
});

test("the proxy ends by itself: another has its file, the file is gone, or its daemon is gone and no tab uses it", async () => {
  const file = join(dir(), "browser-proxy-x.json");
  let now = 0;
  const exits: number[] = [];
  const served = await serveShared(file, echoDial([]), { exit: (c) => exits.push(c), now: () => now, pollMs: 3_600_000 });
  if (served === "served-by-another") throw new Error("not started");
  // Its daemon lives: it stays, however long.
  writeFileSync(`${file}.owner`, String(process.pid));
  now += 86_400_000;
  await served.check();
  expect(exits).toEqual([]);
  // The daemon is gone (no process has this id): it waits two minutes for a tab it never served, then ends.
  writeFileSync(`${file}.owner`, "2147483646");
  expect(alive(2147483646)).toBe(false);
  now += 119_000;
  await served.check();
  expect(exits).toEqual([]);
  now += 2_000;
  await served.check();
  expect(exits).toEqual([0]);

  // Another proxy took the file.
  const other = await serveShared(file, echoDial([]), { exit: (c) => exits.push(c + 10), pollMs: 3_600_000 });
  if (other === "served-by-another") throw new Error("not started");
  writeFileSync(file, JSON.stringify({ ...readShared(file)!, pid: 2147483646 }));
  await other.check();
  expect(exits).toEqual([0, 10]);

  // The state folder was removed.
  const third = await serveShared(file, echoDial([]), { exit: (c) => exits.push(c + 20), pollMs: 3_600_000 });
  if (third === "served-by-another") throw new Error("not started");
  rmSync(file);
  await third.check();
  expect(exits).toEqual([0, 10, 20]);
});

test("a bridge starts the proxy when none answers, and uses its own when that fails", async () => {
  const file = join(dir(), "browser-proxy-x.json");
  // The start works: the bridge waits for the state file's proxy to answer.
  let served: Awaited<ReturnType<typeof serveShared>> | undefined;
  const good = new SharedBrowser({
    file,
    start: (f) => void serveShared(f, echoDial([]), { exit: () => {} }).then((s) => (served = s)),
    fallback: new BrowserProxy(echoDial([])),
    owner: process.pid,
  });
  expect(good.known("m_one", undefined)).toBeUndefined();
  const route = await good.route("m_one");
  expect(route.username).toBe("v2.m_one");
  expect(route.port).toBe(readShared(file)!.port);
  if (served && served !== "served-by-another") served.stop();

  // The start does nothing: the chat's own proxy serves, as before.
  const lines: string[] = [];
  const own = new BrowserProxy(echoDial([]));
  const bad = new SharedBrowser({ file: join(dir(), "browser-proxy-y.json"), start: () => {}, fallback: own, log: (l) => lines.push(l), waitMs: 300 });
  const fallback = await bad.route("m_one");
  expect(fallback.username).toMatch(/^v2-[0-9a-f]{16}$/);
  expect(bad.known("m_one", fallback.port)).toEqual(fallback);
  expect(lines.join("\n")).toContain("the shared proxy did not start");
  bad.close();
});

test("the bridge's settings name the proxy's file and start it as this program, unless told to keep its own", () => {
  const env = { CMUX_CLOUD_V2_URL: "https://cloud.test", CMUX_BUILD_SPACE: "dev:x", CMUX_CLOUD_V2_STATE: "/state" };
  expect(sharedBrowserFromEnv(env)?.file).toBe(sharedProxyFile("/state", { baseUrl: "https://cloud.test", space: "dev:x" }));
  expect(sharedBrowserFromEnv({ ...env, CMUX_CLOUD_V2_BROWSER_PROXY: "own" })).toBeUndefined();
});

test("started for real: a process of its own, not left under the one that started it", async () => {
  const state = dir();
  const env = { ...process.env, CMUX_CLOUD_V2_URL: "http://127.0.0.1:9", CMUX_CLOUD_V2_TOKEN: "t", CMUX_CLOUD_V2_STATE: state, CMUX_BUILD_SPACE: undefined };
  const shared = sharedBrowserFromEnv(env, selfCommand())!;
  const browser = new SharedBrowser({ ...shared, fallback: new BrowserProxy(echoDial([])), owner: process.pid, waitMs: 20_000 });
  const route = await browser.route("m_one");
  const at = readShared(shared.file)!;
  expect(route.port).toBe(at.port);
  expect(at.pid).not.toBe(process.pid);
  // Its parent is not this process: the daemon's census of what runs under an idle bridge does not find it.
  const ppid = Number((await new Response(Bun.spawn(["ps", "-o", "ppid=", "-p", String(at.pid)], { stdout: "pipe" }).stdout).text()).trim());
  expect(ppid).not.toBe(process.pid);
  // It is the proxy: a proof with another secret is refused, one for a place off the machine is forbidden.
  expect((await through({ ...route, password: "0".repeat(64) }, "localhost:3000", "", "\r\n\r\n")).split("\r\n")[0]).toBe("HTTP/1.1 407 Proxy Authentication Required");
  expect((await through(route, "example.com:443", "", "\r\n\r\n")).split("\r\n")[0]).toBe("HTTP/1.1 403 Forbidden");
  try {
    // Its state folder goes: it ends at its next look (here, told to end so the test does not wait for one).
    rmSync(state, { recursive: true, force: true });
  } finally {
    process.kill(at.pid, "SIGTERM");
  }
  for (let i = 0; i < 50 && alive(at.pid); i++) await new Promise((r) => setTimeout(r, 100));
  expect(alive(at.pid)).toBe(false);
}, 60_000);

test("the proxy follows the daemon, not the agent host a chat's bridge runs under", () => {
  // What `ps` shows for a bridge of the app: bridge -> `cmux acp __agent-host` (ends with the idle chat) -> daemon.
  const table: Record<number, { ppid: number; command: string }> = {
    300: { ppid: 200, command: "/Applications/cmux.app/Contents/Resources/bin/cmux acp __agent-host" },
    200: { ppid: 100, command: "/Applications/cmux.app/Contents/Resources/bin/acpmux daemon run --ready-fd 3" },
    100: { ppid: 1, command: "/Applications/cmux.app/Contents/MacOS/cmux" },
  };
  const lookup = (pid: number) => table[pid];
  expect(daemonOf(300, lookup)).toBe(200);
  // Started by something else (a shell, a test): its parent, as before.
  expect(daemonOf(200, lookup)).toBe(200);
  // An agent host whose parent is gone already (adopted by launchd), and a parent `ps` cannot show: the parent.
  expect(daemonOf(301, (pid) => (pid === 301 ? { ppid: 1, command: "cmux acp __agent-host" } : undefined))).toBe(301);
  expect(daemonOf(999, () => undefined)).toBe(999);
  // For real: this test's parent is no agent host.
  expect(daemonOf(process.ppid)).toBe(process.ppid);
});

test("a bridge of the app names its daemon's socket as the owner, and the proxy lives while that accepts", async () => {
  // The shipped app's agent host is not the daemon's child: only the socket names the daemon.
  expect(ownerFromEnv({ ACPMUX_SOCKET: "/tmp/x/acpmux.sock" }, 300)).toEqual({ socket: "/tmp/x/acpmux.sock" });
  expect(ownerFromEnv({}, process.ppid)).toBe(process.ppid);
  expect(ownerFromEnv({ ACPMUX_SOCKET: "relative.sock" }, process.ppid)).toBe(process.ppid);
  expect(sharedBrowserFromEnv({ CMUX_CLOUD_V2_URL: "https://cloud.test", CMUX_CLOUD_V2_STATE: "/state", ACPMUX_SOCKET: "/tmp/x/acpmux.sock" })?.owner).toEqual({ socket: "/tmp/x/acpmux.sock" });

  const dir = mkdtempSync(join(tmpdir(), "cv2-shared-"));
  const file = join(dir, "browser-proxy-o.json");
  const socket = join(dir, "d.sock");
  const daemon = createServer((c) => c.destroy());
  await new Promise<void>((r) => daemon.listen(socket, r));
  expect(await accepts(socket)).toBe(true);

  const browser = new SharedBrowser({ file, start: () => {}, fallback: new BrowserProxy(echoDial([])), owner: { socket }, waitMs: 50 });
  await browser.route("m_1");
  expect(readFileSync(`${file}.owner`, "utf8")).toBe(`sock:${socket}`);
  browser.close();

  // The chat's bridge and its agent host are long gone; the daemon is up: the proxy stays however long it idles.
  let exited: number | undefined;
  let at = 0;
  const served = await serveShared(file, echoDial([]), { exit: (c) => (exited = c), pollMs: 3_600_000, idleMs: 1000, now: () => at });
  if (served === "served-by-another") throw new Error("not served");
  at = 10_000_000;
  await served.check();
  expect(exited).toBeUndefined();
  // The daemon is gone (the app quit): the proxy ends once nothing has used it for its idle time.
  await new Promise<void>((r) => daemon.close(() => r()));
  expect(await accepts(socket)).toBe(false);
  await served.check();
  expect(exited).toBeUndefined();
  at += 1000;
  await served.check();
  expect(exited).toBe(0);
  rmSync(dir, { recursive: true, force: true });
});
