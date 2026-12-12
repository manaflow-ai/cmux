import { expect, test } from "bun:test";
import { createHmac } from "node:crypto";
import { mkdtempSync, readFileSync, statSync } from "node:fs";
import { connect } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { BrowserProxy, type Tunnel, dialFailure, loopbackAuthority } from "../apps/cmux-bridge/src/browser.ts";
import { selfCommand, terminalCommand, terminalLauncher } from "../apps/cmux-bridge/src/config.ts";

const hmac = (secret: string, message: string) => createHmac("sha256", secret).update(message).digest("hex");

/** A tunnel that answers every write with `echo:<bytes>`. */
function echoDial(seen: { machine: string; port: number }[]) {
  return async (machine: string, port: number): Promise<Tunnel> => {
    seen.push({ machine, port });
    let data: (d: Uint8Array, consumed: () => void) => void = () => {};
    let done!: () => void;
    const closed = new Promise<void>((r) => (done = r));
    return {
      write: (d) => {
        queueMicrotask(() => data(Buffer.concat([Buffer.from("echo:"), d]), () => {}));
        return true;
      },
      onDrain() {},
      onData: (cb) => {
        data = cb;
      },
      end() {},
      close: () => done(),
      closed,
    };
  };
}

/** Sends `head`, then `body` once the proxy answered; resolves with everything read until `until` shows or the socket ends. */
function ask(port: number, head: string, body = "", until = "\r\n\r\n"): Promise<string> {
  return new Promise((resolve) => {
    const sock = connect(port, "127.0.0.1");
    let got = "";
    let sent = false;
    sock.on("connect", () => sock.write(head));
    sock.on("data", (d) => {
      got += d.toString();
      if (body && !sent && got.includes("\r\n\r\n")) {
        sent = true;
        sock.write(body);
      }
      if ((!body || sent) && got.includes(until)) {
        sock.destroy();
        resolve(got);
      }
    });
    sock.on("close", () => resolve(got));
    sock.on("error", () => resolve(got));
  });
}

const connectHead = (authority: string, auth?: string) => `CONNECT ${authority} HTTP/1.1\r\nHost: ${authority}\r\n${auth ? `Proxy-Authorization: ${auth}\r\n` : ""}Connection: close\r\n\r\n`;

test("the proxy speaks the app's Cloud browser handshake and tunnels to the route's machine", async () => {
  const seen: { machine: string; port: number }[] = [];
  const proxy = new BrowserProxy(echoDial(seen));
  const route = await proxy.route("m_one");
  expect(route.host).toBe("127.0.0.1");
  expect(route.password).toHaveLength(64);
  expect(await proxy.route("m_one")).toEqual(route);
  expect((await proxy.route("m_two")).username).not.toBe(route.username);
  expect(proxy.known("m_one", route.port)).toEqual(route);
  expect(proxy.known("m_none", route.port)).toBeUndefined();

  const nonce = "ab".repeat(32);
  const authority = "localhost:3000";
  const proof = hmac(route.password, `cmux-client-v1\n${nonce}\n${authority}`);
  const answer = await ask(route.port, connectHead(authority, `CMUX ${route.username}:${nonce}:${proof}`), "ping", "echo:ping");
  expect(answer.startsWith("HTTP/1.1 200 ")).toBe(true);
  // The proxy proves it holds the secret too, bound to this nonce and destination.
  expect(answer).toContain(`Proxy-Authentication-Info: CMUX ${hmac(route.password, `cmux-server-v1\n${nonce}\n${authority}`)}`);
  expect(answer.endsWith("echo:ping")).toBe(true);
  expect(seen).toEqual([{ machine: "m_one", port: 3000 }]);
  proxy.close();
});

test("the proxy refuses a wrong proof, an unknown route, a replayed proof for another destination, and anything but loopback", async () => {
  const seen: { machine: string; port: number }[] = [];
  const proxy = new BrowserProxy(echoDial(seen));
  const route = await proxy.route("m_one");
  const nonce = "cd".repeat(32);
  const good = (authority: string) => hmac(route.password, `cmux-client-v1\n${nonce}\n${authority}`);
  const status = async (head: string) => (await ask(route.port, head)).split("\r\n")[0];

  expect(await status(connectHead("localhost:3000"))).toBe("HTTP/1.1 407 Proxy Authentication Required");
  expect(await status(connectHead("localhost:3000", `CMUX ${route.username}:${nonce}:${"0".repeat(64)}`))).toBe("HTTP/1.1 407 Proxy Authentication Required");
  expect(await status(connectHead("localhost:3000", `CMUX v2-nobody:${nonce}:${good("localhost:3000")}`))).toBe("HTTP/1.1 407 Proxy Authentication Required");
  expect(await status(connectHead("localhost:4000", `CMUX ${route.username}:${nonce}:${good("localhost:3000")}`))).toBe("HTTP/1.1 407 Proxy Authentication Required");
  expect(await status(connectHead("example.com:443", `CMUX ${route.username}:${nonce}:${good("example.com:443")}`))).toBe("HTTP/1.1 403 Forbidden");
  expect(await status(connectHead("169.254.169.254:80", `CMUX ${route.username}:${nonce}:${good("169.254.169.254:80")}`))).toBe("HTTP/1.1 403 Forbidden");
  expect(await status(`GET http://localhost:3000/ HTTP/1.1\r\nHost: localhost:3000\r\n\r\n`)).toBe("HTTP/1.1 405 Method Not Allowed");
  expect(seen).toEqual([]);
  proxy.close();
});

test("only loopback names are a machine's localhost", () => {
  expect(loopbackAuthority("localhost:3000")).toEqual({ host: "localhost", port: 3000 });
  expect(loopbackAuthority("127.0.0.1:8080")).toEqual({ host: "127.0.0.1", port: 8080 });
  expect(loopbackAuthority("[::1]:5173")).toEqual({ host: "[::1]", port: 5173 });
  expect(loopbackAuthority("app.localhost:3000")).toEqual({ host: "app.localhost", port: 3000 });
  for (const bad of ["example.com:80", "localhost", "localhost:0", "localhost:70000", "127.0.0.2:80", "localhost.evil.com:80"]) expect(loopbackAuthority(bad)).toBeUndefined();
});

test("a compiled bridge is its own CLI; a fixed token gets a launcher file, never a token on the command line", () => {
  expect(selfCommand("/Apps/cmux-cloud-v2-bridge", true)).toBe("'/Apps/cmux-cloud-v2-bridge'");
  expect(selfCommand("/usr/local/bin/bun", false)).toMatch(/^'\/usr\/local\/bin\/bun' '.*\/apps\/cmux-bridge\/src\/cli\.ts'$/);
  expect(terminalCommand({ CMUX_CLOUD_V2_URL: "http://127.0.0.1:1", CMUX_CLOUD_V2_TOKEN_COMMAND: `["x"]` }, "/Apps/bridge-real", true)).toBe(
    `env CMUX_CLOUD_V2_URL='http://127.0.0.1:1' CMUX_CLOUD_V2_TOKEN_COMMAND='["x"]' BUN_OPTIONS= '/Apps/bridge-real' term --clear`,
  );

  const dir = join(mkdtempSync(join(tmpdir(), "cv2-term-")), "state");
  expect(terminalLauncher({ CMUX_CLOUD_V2_URL: "http://127.0.0.1:1" }, dir)).toBeUndefined();
  const command = terminalLauncher({ CMUX_CLOUD_V2_URL: "http://127.0.0.1:1", CMUX_CLOUD_V2_TOKEN: "to'ken", CMUX_CLOUD_V2_STATE: dir }, dir, "'/Apps/bridge-real'");
  const file = join(dir, "term");
  expect(command).toBe(`'${file}'`);
  expect(command).not.toContain("to'ken");
  expect(statSync(file).mode & 0o777).toBe(0o700);
  expect(statSync(dir).mode & 0o777).toBe(0o700);
  const text = readFileSync(file, "utf8");
  expect(text).toContain(`export CMUX_CLOUD_V2_TOKEN='to'\\''ken'`);
  expect(text).toContain(`export CMUX_CLOUD_V2_URL='http://127.0.0.1:1'`);
  expect(text).toContain(`exec '/Apps/bridge-real' term --clear "$@"`);
});

test("a tunnel that does not open says why: nothing listens on the port, or the machine did not answer", async () => {
  expect(dialFailure(new Error("connect ECONNREFUSED 127.0.0.1:3999"))).toBe("refused");
  expect(dialFailure(new Error("machine m_one is not connected"))).toBe("unreachable");
  expect(dialFailure("timeout")).toBe("unreachable");

  const proxy = new BrowserProxy(async (_machine, port) => {
    throw new Error(port === 3999 ? "connect ECONNREFUSED 127.0.0.1:3999" : "no such machine");
  });
  const route = await proxy.route("m_one");
  const nonce = "cd".repeat(32);
  const head = (authority: string) => connectHead(authority, `CMUX ${route.username}:${nonce}:${hmac(route.password, `cmux-client-v1\n${nonce}\n${authority}`)}`);
  const refused = await ask(route.port, head("localhost:3999"));
  expect(refused.startsWith("HTTP/1.1 502 ")).toBe(true);
  expect(refused).toContain("\r\nX-Cmux-Reason: refused\r\n");
  const gone = await ask(route.port, head("localhost:3000"));
  expect(gone.startsWith("HTTP/1.1 502 ")).toBe(true);
  expect(gone).toContain("\r\nX-Cmux-Reason: unreachable\r\n");
  // A refusal of the proxy's own (no proof) names no reason.
  expect(await ask(route.port, connectHead("localhost:3000"))).not.toContain("X-Cmux-Reason");
  proxy.close();
});
