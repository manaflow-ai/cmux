import { afterAll, beforeAll, expect, test } from "bun:test";
import { existsSync, mkdirSync, writeFileSync } from "node:fs";
import { connect, createServer, type Server } from "node:net";
import { join, resolve } from "node:path";
import { StreamClient } from "../packages/client/src/streams.ts";
import { NET_NS, type FsEntry, type NetConnected, type SshAccess } from "@cloud-ts/protocol/ext/index";
import { generateSshKey } from "../server/control/src/features/net.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

const dataDir = tempDir("test-net");
const TUNNEL = resolve(import.meta.dir, "../apps/tunnel/src/main.ts");
let app: Awaited<ReturnType<typeof start>>;
let machineId: string;
let home: string;
let echo: Server;
let echoPort: number;
let web: ReturnType<typeof Bun.serve>;

beforeAll(async () => {
  app = await start({ port: 0, dataDir, pool: {}, warmAgents: "", idlePauseMs: 0, development: false });
  const m = await app.control.createMachine({ size: "sm" });
  machineId = m.id;
  await app.control.waitLink(m.id);
  home = ((await fetch(`${app.url}/v1/machines/${machineId}/files/stat?path=~`).then((r) => r.json())) as FsEntry).path;
  // "A port on the machine": with the local driver the machine is a process on this host.
  echo = createServer((s) => s.pipe(s));
  await new Promise<void>((res) => echo.listen(0, "127.0.0.1", res));
  echoPort = (echo.address() as { port: number }).port;
  web = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    fetch: (req) => {
      const u = new URL(req.url);
      if (u.pathname === "/missing") return new Response("nope", { status: 404 });
      return new Response(`<h1>preview ${u.pathname}${u.search}</h1>`, { headers: { "content-type": "text/html", "set-cookie": "a=b" } });
    },
  });
});
afterAll(() => {
  echo.close();
  web.stop(true);
  app.stop();
  removeDir(dataDir);
});

const tunnelEnv = () => ({ ...process.env, BUN_OPTIONS: "", CLOUD_TS_URL: app.url, CLOUD_TS_SSH_DIR: join(dataDir, "client-ssh") });

async function run(cmd: string[], env: Record<string, string | undefined> = tunnelEnv(), stdin?: string) {
  const p = Bun.spawn(cmd, { env, stdin: stdin === undefined ? "ignore" : new Response(stdin), stdout: "pipe", stderr: "pipe" });
  const [stdout, stderr, code] = await Promise.all([new Response(p.stdout).text(), new Response(p.stderr).text(), p.exited]);
  return { code, stdout, stderr };
}

test("a TCP tunnel to a port on the machine carries bytes both ways, in order, under flow control", async () => {
  const c = new StreamClient({ baseUrl: app.url });
  const s = await c.stream<NetConnected>(NET_NS, "connect", { machineId, port: echoPort });
  expect(s.result.port).toBe(echoPort);
  const size = 24 << 20;
  const up = new Bun.CryptoHasher("sha256");
  const down = new Bun.CryptoHasher("sha256");
  let got = 0;
  let done!: () => void;
  const all = new Promise<void>((res) => (done = res));
  s.end.onData((d) => {
    down.update(d);
    s.end.consume(d.length);
    if ((got += d.length) === size) done();
  });
  for (let sent = 0; sent < size; ) {
    const b = new Uint8Array(1 << 18).map((_, i) => (i * 7 + sent) & 0xff);
    up.update(b);
    sent += b.length;
    if (!s.end.write(b)) await s.end.ready();
  }
  await all;
  expect(down.digest("hex")).toBe(up.digest("hex"));
  s.close();
  c.close();
});

test("the far end closing, and a refused port, both reach the client", async () => {
  const once = createServer((sock) => sock.end("bye"));
  await new Promise<void>((res) => once.listen(0, "127.0.0.1", res));
  const port = (once.address() as { port: number }).port;
  const c = new StreamClient({ baseUrl: app.url });
  const s = await c.stream(NET_NS, "connect", { machineId, port });
  let text = "";
  let ended = false;
  s.end.onData(
    (d) => (text += new TextDecoder().decode(d)),
    () => (ended = true),
  );
  expect(await s.closed).toEqual({ chan: s.chan });
  expect(text).toBe("bye");
  expect(ended).toBe(true);
  once.close();
  await expect(c.stream(NET_NS, "connect", { machineId, port })).rejects.toThrow(/ECONNREFUSED|refused|closed/i);
  await expect(c.stream(NET_NS, "connect", { machineId: "m_nope", port })).rejects.toThrow("no such machine");
  c.close();
});

test("`forward` listens locally and tunnels each connection", async () => {
  const probe = createServer();
  await new Promise<void>((res) => probe.listen(0, "127.0.0.1", res));
  const local = (probe.address() as { port: number }).port;
  await new Promise((res) => probe.close(res));
  const p = Bun.spawn(["bun", TUNNEL, "forward", machineId, `${local}:${echoPort}`], { env: tunnelEnv(), stdout: "pipe", stderr: "inherit" });
  try {
    const reader = p.stdout.getReader();
    await reader.read(); // "127.0.0.1:<local> -> …": it is listening
    const reply = await new Promise<string>((res, rej) => {
      const sock = connect(local, "127.0.0.1", () => sock.write("through the forward"));
      sock.on("data", (d) => {
        res(d.toString());
        sock.destroy();
      });
      sock.on("error", rej);
    });
    expect(reply).toBe("through the forward");
  } finally {
    p.kill();
  }
});

test("preview answers a GET from a port on the machine, sandboxed", async () => {
  const base = `${app.url}/v1/machines/${machineId}/preview/${web.port}`;
  const r = await fetch(`${base}?path=${encodeURIComponent("/docs/index.html?x=1")}`);
  expect(r.status).toBe(200);
  expect(await r.text()).toBe("<h1>preview /docs/index.html?x=1</h1>");
  expect(r.headers.get("content-type")).toBe("text/html");
  expect(r.headers.get("content-security-policy")).toContain("sandbox");
  expect(r.headers.get("set-cookie")).toBeNull(); // a machine's page cannot set cookies on the control plane's origin
  expect((await fetch(`${base}?path=/missing`)).status).toBe(404);
  expect((await fetch(`${app.url}/v1/machines/${machineId}/preview/1`)).status).toBe(502);
});

test("preview distinguishes a surviving server from a restart on the same port", async () => {
  async function visitTwice(port: number) {
    const ready = Promise.withResolvers<{ port: number; boot: string }>();
    const child = Bun.spawn([process.execPath, join(import.meta.dir, "preview-server.ts"), String(port)], {
      ipc: (message) => ready.resolve(message),
      timeout: 10_000,
    });
    child.exited.then((code) => ready.reject(new Error(`preview server exited before listening (${code})`)));
    try {
      const started = await ready.promise;
      if (port) expect(started.port).toBe(port);
      const url = `${app.url}/v1/machines/${machineId}/preview/${started.port}`;
      for (const visit of ["1", "2"]) {
        // Consume the whole response and close the viewer connection before the next GET.
        const r = await fetch(url, { keepalive: false, signal: AbortSignal.timeout(3_000) });
        expect([r.status, await r.text(), r.headers.get("x-boot"), r.headers.get("x-visits")])
          .toEqual([200, "same page", started.boot, visit]);
      }
      return started;
    } finally {
      child.kill();
      await child.exited;
    }
  }

  const first = await visitTwice(0);
  const replacement = await visitTwice(first.port);
  expect(replacement.boot).not.toBe(first.boot);
}, 30_000);

test("the generated key pair is a valid OpenSSH key", async () => {
  const k = await generateSshKey("test");
  const f = join(dataDir, "gen-key");
  writeFileSync(f, k.privateKey, { mode: 0o600 });
  const r = await run(["ssh-keygen", "-y", "-f", f]);
  expect(r.stderr).toBe("");
  expect(r.stdout.trim().split(" ").slice(0, 2).join(" ")).toBe(k.publicKey);
});

const hasSshd = ["/usr/sbin/sshd", "/usr/bin/sshd", "/sbin/sshd"].some((p) => existsSync(p));

// A service account's shell is `nologin` (a CI step's user often is one): sshd lets the key in, and that shell then says
// so and ends. What is about the key is checked there too; what runs on the machine needs a user with a shell.
const loginShell = () => Bun.spawnSync(["sh", "-c", "getent passwd $(id -u) | cut -d: -f7"]).stdout.toString().trim();
const noLogin = hasSshd && process.platform === "linux" && /\/nologin$/.test(loginShell());
const LET_IN = noLogin ? "This account is currently not available" : "in-2";

test.skipIf(!hasSshd)("the user a machine names for ssh is the one it runs as, whatever $USER says", async () => {
  const kept = process.env.USER;
  process.env.USER = "somebody-else";
  try {
    const access = (await fetch(`${app.url}/v1/machines/${machineId}/ssh`, { method: "POST", body: "{}" }).then((r) => r.json())) as SshAccess;
    expect(access.user).toBe(Bun.spawnSync(["id", "-un"]).stdout.toString().trim());
  } finally {
    if (kept === undefined) delete process.env.USER;
    else process.env.USER = kept;
  }
}, 60_000);

test.skipIf(!hasSshd || noLogin)("ssh and scp reach the machine through the control plane with a per-request key", async () => {
  const ssh = await run(["bun", TUNNEL, "ssh", machineId, "echo ssh-ok-$((20+2)); echo home=$HOME"]);
  expect(ssh.stderr).toBe("");
  expect(ssh.stdout).toContain("ssh-ok-22");
  expect(ssh.stdout).toContain(`home=${home.replace(/^\/private/, "")}`); // the machine's home, not the host user's
  expect(ssh.code).toBe(0);

  // scp both ways; a relative remote path is in the machine's home.
  const local = join(dataDir, "scp");
  mkdirSync(local, { recursive: true });
  const payload = Buffer.from(new Uint8Array(3 << 20).map((_, i) => (i * 13) & 0xff));
  writeFileSync(join(local, "up.bin"), payload);
  const up = await run(["bun", TUNNEL, "scp", machineId, join(local, "up.bin"), "m:uploaded.bin"]);
  expect(up.stderr).toBe("");
  expect(up.code).toBe(0);
  expect(Buffer.from(await Bun.file(join(home, "uploaded.bin")).arrayBuffer()).equals(payload)).toBe(true);
  const down = await run(["bun", TUNNEL, "scp", machineId, "m:uploaded.bin", join(local, "down.bin")]);
  expect(down.code).toBe(0);
  expect(Buffer.from(await Bun.file(join(local, "down.bin")).arrayBuffer()).equals(payload)).toBe(true);

  // stdin through the tunnel (what `ssh host cmd < file` and rsync rely on).
  const piped = await run(["bun", TUNNEL, "ssh", machineId, "wc -c"], tunnelEnv(), "x".repeat(200_000));
  expect(piped.stdout.trim()).toBe("200000");
}, 60_000);

test.skipIf(!hasSshd)("an ssh key stops working when it expires, and a key that was never authorized is refused", async () => {
  const access = (await fetch(`${app.url}/v1/machines/${machineId}/ssh`, { method: "POST", body: JSON.stringify({ ttlSec: 1 }) }).then((r) =>
    r.json(),
  )) as SshAccess;
  expect(access.mode).toBe("private");
  expect(access.privateKey).toContain("BEGIN OPENSSH PRIVATE KEY");
  expect(access.expiresAt - Date.now()).toBeLessThan(2500);
  const dir = join(dataDir, "expiry");
  mkdirSync(dir, { recursive: true });
  const known = join(dir, "known_hosts");
  writeFileSync(known, access.knownHosts);
  const attempt = (keyFile: string) =>
    run([
      "ssh",
      "-F", "/dev/null",
      "-i", keyFile,
      "-o", "IdentitiesOnly=yes",
      "-o", "IdentityAgent=none",
      "-o", "BatchMode=yes",
      "-o", `UserKnownHostsFile=${known}`,
      "-o", "StrictHostKeyChecking=yes",
      "-o", `HostKeyAlias=${access.host}`,
      "-o", `ProxyCommand=env CLOUD_TS_URL=${app.url} BUN_OPTIONS= bun ${TUNNEL} ssh-proxy ${machineId}`,
      `${access.user}@${access.host}`,
      "echo in-$((1+1))",
    ]);
  const key = join(dir, "key");
  writeFileSync(key, access.privateKey!, { mode: 0o600 });
  const ok = await attempt(key);
  expect(ok.stdout).toContain(LET_IN); // the host key matched and the key was accepted
  const stranger = join(dir, "stranger");
  writeFileSync(stranger, (await generateSshKey("stranger")).privateKey, { mode: 0o600 });
  const no = await attempt(stranger);
  expect(no.code).not.toBe(0);
  expect(no.stderr).toContain("Permission denied");
  await Bun.sleep(Math.max(0, access.expiresAt - Date.now()) + 1100);
  const late = await attempt(key);
  expect(late.code).not.toBe(0);
  expect(late.stderr).toContain("Permission denied");
  // A caller's own public key is accepted too, and nothing but one key line gets into authorized_keys.
  const bad = await fetch(`${app.url}/v1/machines/${machineId}/ssh`, { method: "POST", body: JSON.stringify({ publicKey: 'command="evil" ssh-ed25519 AAAA\nssh-rsa B' }) });
  expect(bad.status).toBe(400);
  const own = await generateSshKey("own");
  const mine = (await fetch(`${app.url}/v1/machines/${machineId}/ssh`, { method: "POST", body: JSON.stringify({ publicKey: `${own.publicKey} me@laptop` }) }).then((r) =>
    r.json(),
  )) as SshAccess;
  expect(mine.privateKey).toBeUndefined();
  writeFileSync(key, own.privateKey, { mode: 0o600 });
  expect((await attempt(key)).stdout).toContain(LET_IN);
}, 60_000);
