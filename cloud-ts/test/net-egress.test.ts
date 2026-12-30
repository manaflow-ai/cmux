import { afterAll, beforeAll, expect, test } from "bun:test";
import { createHmac } from "node:crypto";
import { connect } from "node:net";
import { NET_NS, type NetConnected } from "@cloud-ts/protocol/ext/index";
import { BrowserProxy, connectAuthority, dialFailure, egressAsk, streamDial } from "../apps/cmux-bridge/src/browser.ts";
import { egressAllowed, tunnelHost, tunnelTarget } from "../apps/machine/src/ext/net.ts";
import { StreamClient } from "../packages/client/src/streams.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// The Cloud browser is the Cloud's browser (decided 2026-12-05): every request of its tab leaves from the
// machine. A tunnel names a host; the machine resolves it and refuses what a tunnel may not reach.

const dataDir = tempDir("test-net-egress");
let app: Awaited<ReturnType<typeof start>>;
let machineId: string;
let web: ReturnType<typeof Bun.serve>;

beforeAll(async () => {
  app = await start({ port: 0, dataDir, pool: {}, warmAgents: "", idlePauseMs: 0, development: false });
  const m = await app.control.createMachine({ size: "sm" });
  machineId = m.id;
  await app.control.waitLink(m.id);
  web = Bun.serve({ port: 0, hostname: "127.0.0.1", fetch: () => new Response("from-the-machine") });
});
afterAll(() => {
  web.stop(true);
  app.stop();
  removeDir(dataDir);
});

test("where a tunnel may end: not link-local or metadata, loopback only when named outright", () => {
  for (const ip of [
    "169.254.169.254",
    "169.254.0.1",
    "0.0.0.0",
    "224.0.0.1",
    "255.255.255.255",
    "fe80::1",
    "fec0::1",
    "fd00:ec2::254",
    "fc00::1",
    "::",
    "0:0:0:0:0:0:0:0",
    "ff02::1",
    "::ffff:169.254.169.254",
    "::ffff:a9fe:a9fe",
    "0:0:0:0:0:ffff:a9fe:a9fe",
    "::ffff:0:a9fe:a9fe",
    "64:ff9b::a9fe:a9fe",
    "64:ff9b::7f00:1",
    "64:ff9b:1::1",
    "2002:a9fe:a9fe::1",
    "2002:7f00:1::1",
    "::169.254.169.254",
    "not-an-ip",
  ]) {
    expect([ip, egressAllowed(ip, true)]).toEqual([ip, false]);
  }
  for (const ip of ["93.184.216.34", "10.0.0.5", "192.168.1.9", "2606:4700::1111"]) expect([ip, egressAllowed(ip, false)]).toEqual([ip, true]);
  for (const ip of ["127.0.0.1", "127.9.9.9", "::1", "0::1", "0:0:0:0:0:0:0:1", "::ffff:127.0.0.1", "::ffff:7f00:1", "0:0:0:0:0:ffff:7f00:0001"]) {
    expect([ip, egressAllowed(ip, true)]).toEqual([ip, true]);
    expect([ip, egressAllowed(ip, false)]).toEqual([ip, false]);
  }
  expect(tunnelHost("Example.COM.")).toBe("example.com");
  expect(tunnelHost("[::1]")).toBe("::1");
  expect(tunnelHost("a b")).toBeUndefined();
  expect(tunnelHost("evil.com/x")).toBeUndefined();
  expect(tunnelHost(7)).toBeUndefined();
});

test("the machine resolves the name itself and connects to the address it checked", async () => {
  const asked: string[] = [];
  const resolve = (answers: Record<string, string[]>) => async (host: string) => {
    asked.push(host);
    if (!answers[host]) throw new Error("ENOTFOUND");
    return answers[host]!;
  };
  expect(await tunnelTarget(undefined)).toBe("127.0.0.1");
  expect(await tunnelTarget("localhost")).toBe("127.0.0.1");
  expect(await tunnelTarget("app.localhost")).toBe("127.0.0.1");
  expect(await tunnelTarget("127.0.0.1")).toBe("127.0.0.1");
  expect(await tunnelTarget("10.1.2.3")).toBe("10.1.2.3");
  expect(asked).toEqual([]);
  expect(await tunnelTarget("example.com", resolve({ "example.com": ["93.184.216.34"] }))).toBe("93.184.216.34");
  // The first address a tunnel may end at, never one it may not.
  expect(await tunnelTarget("mixed.test", resolve({ "mixed.test": ["169.254.169.254", "93.184.216.34"] }))).toBe("93.184.216.34");
  // DNS rebinding: a public name that answers with this machine's loopback, or the metadata address.
  await expect(tunnelTarget("rebind.test", resolve({ "rebind.test": ["127.0.0.1"] }))).rejects.toThrow("tunnels do not go to rebind.test");
  await expect(tunnelTarget("rebind-v6.test", resolve({ "rebind-v6.test": ["0::1"] }))).rejects.toThrow("tunnels do not go to rebind-v6.test");
  await expect(tunnelTarget("rebind-hex.test", resolve({ "rebind-hex.test": ["::ffff:7f00:1"] }))).rejects.toThrow("tunnels do not go to rebind-hex.test");
  await expect(tunnelTarget("meta.test", resolve({ "meta.test": ["169.254.169.254"] }))).rejects.toThrow("tunnels do not go to meta.test");
  await expect(tunnelTarget("meta-hex.test", resolve({ "meta-hex.test": ["::ffff:a9fe:a9fe"] }))).rejects.toThrow("tunnels do not go to meta-hex.test");
  await expect(tunnelTarget("169.254.169.254")).rejects.toThrow("tunnels do not go to 169.254.169.254");
  await expect(tunnelTarget("[::ffff:a9fe:a9fe]")).rejects.toThrow("tunnels do not go to ::ffff:a9fe:a9fe");
  await expect(tunnelTarget("fd00:ec2::254")).rejects.toThrow("tunnels do not go to");
  await expect(tunnelTarget("nope.test", resolve({}))).rejects.toThrow("ENOTFOUND nope.test");
  await expect(tunnelTarget("a b")).rejects.toThrow("bad host");
});

test("the control plane says it passes the host on, and a tunnel to a host leaves from the machine", async () => {
  const caps = (await fetch(`${app.url}/v1/capabilities`).then((r) => r.json())) as { features: Record<string, unknown> };
  expect(caps.features.netEgress).toBe(true);
  const c = new StreamClient({ baseUrl: app.url });
  // A name the machine's resolver maps to loopback by itself is the machine's own port (`*.localhost`).
  const s = await c.stream<NetConnected>(NET_NS, "connect", { machineId, port: web.port, host: "app.localhost" });
  let text = "";
  s.end.onData((d) => {
    text += new TextDecoder().decode(d);
    s.end.consume(d.length);
  });
  s.end.write(new TextEncoder().encode("GET / HTTP/1.0\r\nHost: app.localhost\r\n\r\n"));
  await s.closed;
  expect(text).toContain("from-the-machine");
  await expect(c.stream(NET_NS, "connect", { machineId, port: 80, host: "169.254.169.254" })).rejects.toThrow("tunnels do not go to 169.254.169.254");
  // Asked of this computer's real resolver: on one CI host that takes 5.4 s to say no, so 5 s for the test is too little.
  await expect(c.stream(NET_NS, "connect", { machineId, port: 80, host: "no-such-name.invalid" })).rejects.toThrow("ENOTFOUND");
  c.close();
}, 30_000);

const hmac = (secret: string, message: string) => createHmac("sha256", secret).update(message).digest("hex");
function ask(port: number, head: string): Promise<string> {
  return new Promise((resolve) => {
    const sock = connect(port, "127.0.0.1");
    let got = "";
    sock.on("connect", () => sock.write(head));
    sock.on("data", (d) => {
      got += d.toString();
      if (got.includes("\r\n\r\n")) {
        sock.destroy();
        resolve(got);
      }
    });
    sock.on("close", () => resolve(got));
    sock.on("error", () => resolve(got));
  });
}

test("the proxy carries a public host to the machine unresolved, and only where the control plane passes it on", async () => {
  expect(connectAuthority("example.com:443")).toEqual({ host: "example.com", port: 443, loopback: false });
  expect(connectAuthority("localhost:3000")).toEqual({ host: "localhost", port: 3000, loopback: true });
  expect(connectAuthority("127.0.0.2:80")?.loopback).toBe(false);
  expect(connectAuthority("[2606:4700::1111]:443")).toEqual({ host: "[2606:4700::1111]", port: 443, loopback: false });
  expect(connectAuthority("exa mple.com:443")).toBeUndefined();
  expect(connectAuthority("example.com:0")).toBeUndefined();

  const seen: { machine: string; port: number; host?: string }[] = [];
  const dial = async (machine: string, port: number, host?: string) => {
    seen.push({ machine, port, ...(host ? { host } : {}) });
    throw new Error(host === "old.test" ? "tunnels go to the machine's own ports only" : host === "gone.test" ? "ENOTFOUND gone.test" : host === "meta.test" ? "tunnels do not go to meta.test (169.254.169.254)" : "connect ECONNREFUSED");
  };
  const head = (route: { username: string; password: string }, authority: string) => {
    const nonce = "ef".repeat(32);
    return `CONNECT ${authority} HTTP/1.1\r\nHost: ${authority}\r\nProxy-Authorization: CMUX ${route.username}:${nonce}:${hmac(route.password, `cmux-client-v1\n${nonce}\n${authority}`)}\r\n\r\n`;
  };

  // No egress: a public host never reaches the dial, and the answer says why.
  const local = new BrowserProxy(dial);
  const lr = await local.route("m_one");
  const refused = await ask(lr.port, head(lr, "example.com:443"));
  expect(refused.startsWith("HTTP/1.1 403 ")).toBe(true);
  expect(refused).toContain("X-Cmux-Reason: unsupported");
  expect(seen).toEqual([]);
  local.close();

  const proxy = new BrowserProxy(dial, undefined, undefined, async () => true);
  const route = await proxy.route("m_one");
  expect(await ask(route.port, head(route, "example.com:443"))).toContain("X-Cmux-Reason: refused");
  expect(await ask(route.port, head(route, "[2606:4700::1111]:443"))).toContain("502");
  expect(await ask(route.port, head(route, "localhost:3000"))).toContain("X-Cmux-Reason: refused");
  expect(await ask(route.port, head(route, "old.test:80"))).toContain("X-Cmux-Reason: unsupported");
  expect(await ask(route.port, head(route, "gone.test:80"))).toContain("X-Cmux-Reason: not-found");
  expect(await ask(route.port, head(route, "meta.test:80"))).toContain("X-Cmux-Reason: forbidden");
  expect(seen).toEqual([
    { machine: "m_one", port: 443, host: "example.com" },
    { machine: "m_one", port: 443, host: "2606:4700::1111" },
    { machine: "m_one", port: 3000 },
    { machine: "m_one", port: 80, host: "old.test" },
    { machine: "m_one", port: 80, host: "gone.test" },
    { machine: "m_one", port: 80, host: "meta.test" },
  ]);
  proxy.close();
  expect(dialFailure(new Error("tunnels go to the machine's own ports only"))).toBe("unsupported");
});

test("a machine is asked once whether it takes hosts: the control plane and the machine's program must both", async () => {
  let asks = 0;
  const dials: string[] = [];
  const words: Record<string, string> = { m_new: "tunnels do not go to 0.0.0.0", m_old: "tunnels go to the machine's own ports only", m_down: "machine is not connected" };
  const dial = async (machine: string, _port: number, host?: string) => {
    dials.push(`${machine} ${host}`);
    throw new Error(words[machine]!);
  };
  const egress = egressAsk(async () => (asks++, { features: { netEgress: true } }), dial, 0);
  expect(await egress("m_new")).toBe(true);
  expect(await egress("m_new")).toBe(true);
  expect(dials).toEqual(["m_new 0.0.0.0"]);
  // A machine from before: no, and asked again later (it may be replaced by a new image under the same id).
  expect(await egress("m_old")).toBe(false);
  words.m_old = words.m_new!;
  await new Promise((r) => setTimeout(r, 5));
  expect(await egress("m_old")).toBe(true);
  expect(await egress("m_down")).toBe(false);
  // A control plane that does not pass hosts on: the machine is not asked.
  const before = dials.length;
  expect(await egressAsk(async () => ({ features: {} }), dial)("m_new")).toBe(false);
  expect(await egressAsk(async () => Promise.reject(new Error("down")), dial)("m_new")).toBe(false);
  expect(dials.length).toBe(before);
});

test("end to end: the proxy, the control plane and the machine carry a named host", async () => {
  const dial = streamDial({ baseUrl: app.url });
  const egress = egressAsk(() => fetch(`${app.url}/v1/capabilities`).then((r) => r.json()) as Promise<{ features?: Record<string, unknown> }>, dial);
  // For real: this control plane passes hosts on and this machine takes them.
  expect(await egress(machineId)).toBe(true);
  const proxy = new BrowserProxy(dial, undefined, undefined, egress);
  const route = await proxy.route(machineId);
  const authority = `app.localhost:${web.port}`;
  // `*.localhost` is the machine's own; a name that is not loopback goes with its host (covered above with a fake dial).
  const nonce = "aa".repeat(32);
  const got = await ask(route.port, `CONNECT ${authority} HTTP/1.1\r\nHost: ${authority}\r\nProxy-Authorization: CMUX ${route.username}:${nonce}:${hmac(route.password, `cmux-client-v1\n${nonce}\n${authority}`)}\r\n\r\n`);
  expect(got.startsWith("HTTP/1.1 200 ")).toBe(true);
  const denied = `169.254.169.254:80`;
  const no = await ask(route.port, `CONNECT ${denied} HTTP/1.1\r\nHost: ${denied}\r\nProxy-Authorization: CMUX ${route.username}:${nonce}:${hmac(route.password, `cmux-client-v1\n${nonce}\n${denied}`)}\r\n\r\n`);
  expect(no).toContain("X-Cmux-Reason: forbidden");
  proxy.close();
});
