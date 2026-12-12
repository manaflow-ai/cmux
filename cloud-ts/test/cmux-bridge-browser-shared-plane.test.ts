import { afterAll, beforeAll, expect, test } from "bun:test";
import { createHmac } from "node:crypto";
import { type Server, connect, createServer } from "node:net";
import { SharedBrowser, alive, readShared } from "../apps/cmux-bridge/src/browser-shared.ts";
import { BrowserProxy } from "../apps/cmux-bridge/src/browser.ts";
import { selfCommand, sharedBrowserFromEnv } from "../apps/cmux-bridge/src/config.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// The Cloud browser's shared proxy against a control plane and a machine: the process a bridge starts carries a
// tab's bytes to a port on the machine, and goes on doing so for the next bridge (the chat slept and woke).

const dataDir = tempDir("test-browser-shared");
const stateDir = tempDir("test-browser-shared-state");
let app: Awaited<ReturnType<typeof start>>;
let machineId: string;
let echo: Server;
let echoPort: number;
let proxyPid = 0;

beforeAll(async () => {
  app = await start({ port: 0, dataDir, pool: {}, warmAgents: "", idlePauseMs: 0, development: false });
  const m = await app.control.createMachine({ size: "sm" });
  machineId = m.id;
  await app.control.waitLink(m.id);
  // "A port on the machine": with the local driver the machine is a process on this host.
  echo = createServer((s) => s.pipe(s));
  await new Promise<void>((res) => echo.listen(0, "127.0.0.1", res));
  echoPort = (echo.address() as { port: number }).port;
});
afterAll(() => {
  if (proxyPid && alive(proxyPid)) process.kill(proxyPid, "SIGTERM");
  echo.close();
  app.stop();
  removeDir(dataDir);
  removeDir(stateDir);
});

const hmac = (secret: string, message: string) => createHmac("sha256", secret).update(message).digest("hex");

/** One CONNECT as the app's Cloud browser makes it, then `body` once the proxy proved itself; what came back after the head. */
function tab(route: { port: number; username: string; password: string }, port: number, body: string): Promise<string> {
  const authority = `localhost:${port}`;
  const nonce = "5a".repeat(32);
  return new Promise((resolve) => {
    const sock = connect({ host: "127.0.0.1", port: route.port });
    let got = "";
    let sent = false;
    const done = () => {
      sock.destroy();
      resolve(got);
    };
    sock.on("connect", () =>
      sock.write(`CONNECT ${authority} HTTP/1.1\r\nHost: ${authority}\r\nProxy-Authorization: CMUX ${route.username}:${nonce}:${hmac(route.password, `cmux-client-v1\n${nonce}\n${authority}`)}\r\nConnection: close\r\n\r\n`),
    );
    sock.on("data", (d) => {
      got += d.toString("latin1");
      const head = got.indexOf("\r\n\r\n");
      if (head < 0) return;
      if (!sent) {
        sent = true;
        if (!got.startsWith("HTTP/1.1 200 ") || !got.includes(`Proxy-Authentication-Info: CMUX ${hmac(route.password, `cmux-server-v1\n${nonce}\n${authority}`)}`)) return done();
        sock.write(body);
      }
      if (got.slice(head + 4) === body) done();
    });
    sock.on("close", done);
    sock.on("error", done);
    setTimeout(done, 15_000);
  });
}

test("a tab opened beside a chat still reaches the machine after the chat's bridge is gone, and the next bridge gives the same route", async () => {
  const env = { ...process.env, CMUX_CLOUD_V2_URL: app.url, CMUX_CLOUD_V2_STATE: stateDir, CMUX_CLOUD_V2_TOKEN: undefined, CMUX_CLOUD_V2_TOKEN_COMMAND: undefined, CMUX_BUILD_SPACE: undefined, CMUX_CLOUD_V2_TEAM: undefined };
  const shared = sharedBrowserFromEnv(env, selfCommand())!;
  const bridge = () => new SharedBrowser({ ...shared, fallback: new BrowserProxy(async () => Promise.reject(new Error("the chat's own proxy is not used"))), owner: process.pid, waitMs: 30_000 });

  const first = bridge();
  const route = await first.route(machineId);
  proxyPid = readShared(shared.file)!.pid;
  expect(proxyPid).not.toBe(process.pid);
  expect(route.username).toBe(`v2.${machineId}`);
  expect(await tab(route, echoPort, "hello machine")).toEndWith("\r\n\r\nhello machine");

  // The chat sleeps: its bridge ends. The proxy is not part of it.
  first.close();
  expect(alive(proxyPid)).toBe(true);
  expect(await tab(route, echoPort, "still here")).toEndWith("\r\n\r\nstill here");

  // The chat wakes on a new bridge: the route it announces is the one the tab already has.
  expect(await bridge().route(machineId)).toEqual(route);
  expect(readShared(shared.file)!.pid).toBe(proxyPid);
}, 60_000);
