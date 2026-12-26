import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import type { Ext } from "@cloud-ts/protocol";
import { FOLDER_NS } from "@cloud-ts/protocol/ext/folder";
import { HOST_NS } from "@cloud-ts/protocol/ext/host";
import { MODEL_ROUTE_THREAD_HEADER } from "@cloud-ts/protocol/ext/model-route";
import { StreamClient, TermSession } from "../../../packages/client/src/streams.ts";
import { apiOf, textOf, until } from "../../../test/control-suite.ts";
import { removeDir, tempDir } from "../../../test/tmp.ts";
import { type EdgeStack, startEdge } from "../scripts/stack.ts";

// The features that used to run on Bun only, on the edge build in the local simulator: the same routes and
// socket messages, through the stateless Worker into the team's object, with a real (local) machine behind.
// What only the edge can get wrong is checked hardest: a request that names no team finds its object by the
// tag on what the object issued, and what a socket registered is still there after memory was dropped.

const root = tempDir("edge-features");
const HIBERNATE_MS = 10_000;
const PLATFORM_KEY = "sk-platform-anthropic-TEST";

type Seen = { path: string; key: string | null; auth: string | null };
const upstreamSeen: Seen[] = [];
const sse = (o: object) => `event: ${(o as { type: string }).type}\ndata: ${JSON.stringify(o)}\n\n`;
const upstream = Bun.serve({
  port: 0,
  hostname: "127.0.0.1",
  async fetch(req) {
    const url = new URL(req.url);
    if (req.method === "HEAD") return new Response(null, { status: 404 });
    upstreamSeen.push({ path: url.pathname, key: req.headers.get("x-api-key"), auth: req.headers.get("authorization") });
    await req.text();
    const body = [
      sse({ type: "message_start", message: { id: "msg_1", model: "claude-test-1", usage: { input_tokens: 25, output_tokens: 1 } } }),
      sse({ type: "content_block_delta", index: 0, delta: { type: "text_delta", text: "hello edge" } }),
      sse({ type: "message_delta", delta: { stop_reason: "end_turn" }, usage: { output_tokens: 42 } }),
      sse({ type: "message_stop" }),
    ];
    return new Response(
      new ReadableStream<Uint8Array>({
        async start(c) {
          for (const b of body) {
            c.enqueue(new TextEncoder().encode(b));
            await Bun.sleep(20);
          }
          c.close();
        },
      }),
      { headers: { "content-type": "text/event-stream" } },
    );
  },
});
const page = Bun.serve({ port: 0, hostname: "127.0.0.1", fetch: (req) => new Response(`<h1>preview ${new URL(req.url).pathname}</h1>`, { headers: { "content-type": "text/html" } }) });

const stack = startEdge({
  dataDir: `${root}/feat`,
  quiet: true,
  vars: {
    CLOUD_TS_POOL: "sm:1",
    CLOUD_TS_WARM: "echo:0",
    CLOUD_TS_IDLE_PAUSE_MS: "0",
    CLOUD_TS_ANTHROPIC_API_KEY: PLATFORM_KEY,
    CLOUD_TS_ANTHROPIC_UPSTREAM: `http://127.0.0.1:${upstream.port}`,
    CLOUD_TS_SEAL_KEY: "test-seal-key",
  },
});
stack.catch(() => {});
afterAll(async () => {
  await stack.then((s) => s.stop()).catch(() => {});
  await upstream.stop(true);
  await page.stop(true);
  removeDir(root);
});

type Status = { instance: string; features: string[]; sticky: number; held: number };
type Boot = { machineId: string; token: string; env: Record<string, string> };
type Owner = { machineId: string; teamId: string | null; ownerId: string | null };

describe("edge: the features that were Bun only", () => {
  let rt: EdgeStack;
  const api = apiOf(() => rt.url);
  const status = () => api.call<Status>("GET", "/v1/edge/status");
  let machineId = "";
  /** What the driver was asked to boot this machine with (its link token and env). */
  const bootOf = (id: string): Boot => {
    const c = rt.calls.find((x) => x.method === "create" && (x.args[0] as { boot: Boot }).boot.machineId === id);
    if (!c) throw new Error(`no create call for ${id}`);
    return (c.args[0] as { boot: Boot }).boot;
  };

  beforeAll(async () => {
    rt = await stack;
    await api.pooledReady();
    const t = await api.startThread({ prompt: "Reply with exactly: ok" });
    machineId = t.machineId!;
  }, 180_000);

  test("every feature is listed, and accounts stays with the platform", async () => {
    const s = await status();
    for (const f of ["folders", "github", "term", "fs", "net", "environments", "move", "model-route", "host", "mcp"]) expect(s.features).toContain(f);
    expect(s.features).not.toContain("accounts");
  });

  test("the driver is told whose machine it acts on, from the stored record", async () => {
    const c = rt.calls.find((x) => x.method === "create" && (x.args[0] as { boot: Boot }).boot.machineId === machineId)!;
    expect((c.args[0] as { owner: Owner }).owner.machineId).toBe(machineId);
    const made = await api.call<{ machine: { id: string } }>("POST", "/v1/machines", { size: "sm" });
    await until(async () => (await api.machines()).find((m) => m.id === made.machine.id)?.state === "ready", 60_000);
    await api.call("POST", `/v1/machines/${made.machine.id}/pause`);
    const paused = rt.calls.find((x) => x.method === "pause" && (x.args.at(-1) as Owner | undefined)?.machineId === made.machine.id);
    expect(paused).toBeDefined();
    await api.call("POST", `/v1/machines/${made.machine.id}/delete`);
    const gone = rt.calls.find((x) => x.method === "destroy" && (x.args.at(-1) as Owner | undefined)?.machineId === made.machine.id);
    expect(gone).toBeDefined();
  }, 90_000);

  test("files: a write and a read go through the machine's stream channel", async () => {
    const files = (op: string, path: string, extra = "") => `${rt.url}/v1/machines/${machineId}/files/${op}?path=${encodeURIComponent(path)}${extra}`;
    const body = "hello files on the edge\n".repeat(4000); // more than one stream frame
    const put = await fetch(files("content", "edge/a/hello.txt", "&mkdirs=1"), { method: "PUT", body });
    expect(put.status).toBe(200);
    expect(((await put.json()) as { size: number }).size).toBe(body.length);
    expect(await (await fetch(files("content", "edge/a/hello.txt"))).text()).toBe(body);
    const list = (await (await fetch(files("list", "edge/a"))).json()) as { entries: { name: string }[] };
    expect(list.entries.map((e) => e.name)).toContain("hello.txt");
  }, 60_000);

  test("net: a preview reaches a port on the machine, and a key pair is made with WebCrypto", async () => {
    const r = await fetch(`${rt.url}/v1/machines/${machineId}/preview/${page.port}?path=/docs/x`);
    expect(r.status).toBe(200);
    expect(await r.text()).toBe("<h1>preview /docs/x</h1>");
    expect(r.headers.get("content-security-policy")).toContain("sandbox");
    const ssh = await fetch(`${rt.url}/v1/machines/${machineId}/ssh`, { method: "POST", body: "{}" });
    // The machine may have no sshd to authorize against (then 400 with its reason); the pair itself is made first.
    expect([200, 400]).toContain(ssh.status);
    const j = (await ssh.json()) as { privateKey?: string; publicKey?: string; error?: string };
    if (ssh.status === 200) {
      expect(j.privateKey).toContain("BEGIN OPENSSH PRIVATE KEY");
      expect(j.publicKey).toStartWith("ssh-ed25519 ");
    } else expect(j.error).not.toMatch(/Ed25519|subtle|generateKey|not supported|not implemented/i);
  }, 60_000);

  test("mcp: tools are listed, and a tool call is answered through this object's own API", async () => {
    const rpc = async (body: object) => {
      const r = await fetch(`${rt.url}/mcp`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
      expect(r.status).toBe(200);
      return JSON.parse((await r.text()).trim()) as { result?: { tools?: { name: string }[]; content?: { text: string }[]; isError?: boolean }; error?: { message: string } };
    };
    const tools = await rpc({ jsonrpc: "2.0", id: 1, method: "tools/list" });
    expect(tools.result!.tools!.map((t) => t.name)).toContain("machine_list");
    const called = await rpc({ jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "machine_list", arguments: {} } });
    expect(called.error).toBeUndefined();
    expect(called.result!.isError ?? false).toBe(false);
    expect(called.result!.content!.map((c) => c.text).join("")).toContain(machineId);
    const info = (await (await fetch(`${rt.url}/v1/mcp`)).json()) as { endpoint: string };
    expect(info.endpoint).toBe("/mcp");
  }, 60_000);

  test("a machine's own HTTP calls find the team by the tag on its link token; anything else is refused", async () => {
    const { token } = bootOf(machineId);
    expect(token).toEndWith("~default");
    const data = new TextEncoder().encode(`chunk ${Math.random()}`);
    const sha = new Bun.CryptoHasher("sha256").update(data).digest("hex");
    const blob = (tok: string, machine = machineId) => `${rt.url}/v1/move/machine/blobs/${sha}?machine=${machine}&token=${encodeURIComponent(tok)}`;
    expect((await fetch(blob(token), { method: "PUT", body: data })).status).toBe(200);
    expect(new Uint8Array(await (await fetch(blob(token))).arrayBuffer())).toEqual(data);
    // The name of the chunk is checked with WebCrypto on this side.
    const wrong = await fetch(blob(token).replace(sha, "0".repeat(64)), { method: "PUT", body: data });
    expect(wrong.status).toBe(400);
    // No tag, a made-up team, a wrong token with the right tag, another machine's name.
    expect((await fetch(blob(token.split("~")[0]!))).status).toBe(403);
    expect((await fetch(blob(`${token.split("~")[0]}~otherteam`))).status).toBe(403);
    expect((await fetch(blob("tok_forged~default"))).status).toBe(403);
    expect((await fetch(blob(token, "m_other"))).status).toBe(403);
  }, 60_000);

  test("model route: a harness's call streams through with the platform's key, by the machine's route token alone", async () => {
    const env = bootOf(machineId).env;
    expect(env.ANTHROPIC_BASE_URL).toBe(`${rt.url}/v1/model/anthropic`);
    const token = env.ANTHROPIC_AUTH_TOKEN!;
    expect(token).toMatch(/^cmr_.+~default$/);
    const call = (tok: string) =>
      fetch(`${env.ANTHROPIC_BASE_URL}/v1/messages`, { method: "POST", headers: { "x-api-key": tok, "content-type": "application/json" }, body: JSON.stringify({ model: "claude-test-1", stream: true, messages: [] }) });
    const r = await call(token);
    expect(r.status).toBe(200);
    expect(await r.text()).toContain("hello edge");
    // The provider saw the platform's key and never the route token.
    const seen = upstreamSeen.at(-1)!;
    expect(seen.path).toBe("/v1/messages");
    expect([seen.key, seen.auth]).toContain(PLATFORM_KEY);
    expect(`${seen.key} ${seen.auth}`).not.toContain("cmr_");
    const n = upstreamSeen.length;
    expect((await call("cmr_forged~default")).status).toBe(401);
    expect((await call("cmr_forged")).status).toBe(403);
    expect(upstreamSeen.length).toBe(n);
    const usage = await until(async () => {
      const u = await api.call<{ totals: { requests: number; outputTokens: number } }>("GET", "/v1/model-route/usage");
      return u.totals.requests >= 1 && u;
    });
    expect(usage.totals.outputTokens).toBe(42);
  }, 60_000);

  test("github: without App credentials it says so, and a callback with no readable state is refused at the front", async () => {
    const s = await api.call<{ configured: boolean; connected: boolean }>("GET", "/v1/github/status");
    expect(s.configured).toBe(false);
    expect((await fetch(`${rt.url}/v1/github/callback?installation_id=1&state=ghs_forged`)).status).toBe(403);
    expect((await fetch(`${rt.url}/v1/github/callback?installation_id=1&state=ghs_forged~default`, { headers: { accept: "application/json" } })).status).not.toBe(403);
  }, 60_000);

  test(
    "after memory is dropped: a terminal still reaches its client, a host is still registered, and a projected folder is still served to its machine",
    async () => {
      // A terminal, on the binary stream channel.
      const client = new StreamClient({ baseUrl: rt.url, reconnect: false });
      let text = "";
      const dec = new TextDecoder();
      const term = new TermSession(
        client,
        { machineId, cols: 80, rows: 24, create: { cmd: ["/bin/sh"] }, termId: "edge-t1" },
        {
          data(b, done) {
            text += dec.decode(b, { stream: true });
            done();
          },
          reset() {
            text = "";
          },
          exit() {},
        },
      );
      await client.ready();
      await until(() => term.info, 30_000);
      term.write("echo before-$((40+2))\n");
      await until(() => text.includes("before-42"), 30_000);

      // A host, and a projected folder served by the same socket.
      const live = await api.live();
      const ext = (type: string) => live.got.filter((m) => m.op === "ext" && (m as Ext).type === type) as Ext[];
      live.send({ op: "ext", ns: HOST_NS, type: "register", id: "r1", body: { hostId: "mac-edge", name: "My Mac", operations: [{ name: "notification.create" }] } });
      await until(() => ext("register.result").length);
      const folderId = `fold${Math.random().toString(36).slice(2, 12)}xx`;
      const put = await fetch(`${rt.url}/v1/folders/${folderId}`, { method: "POST", body: JSON.stringify({ projection: { v: 1, name: "work", root: { n: "", t: "d", m: 0o755, s: 0, mt: 0 } } }) });
      expect(put.status).toBe(200);
      live.send({ op: "ext", ns: FOLDER_NS, type: "serve", body: { ids: [folderId] } });
      // The computer's side of the relay: every question is answered over HTTP, as the client does.
      const answered = new Set<string>();
      const asked: { op: string; path: string }[] = [];
      const serve = setInterval(() => {
        for (const m of ext("fetch")) {
          const b = m.body as { req: string; id: string; op: "list" | "read"; path: string };
          if (answered.has(b.req)) continue;
          answered.add(b.req);
          asked.push({ op: b.op, path: b.path });
          const url = `${rt.url}/v1/folders/${b.id}/answers/${b.req}`;
          if (b.op === "list") void fetch(url, { method: "POST", body: JSON.stringify({ dirs: { [b.path]: b.path === "" ? [{ n: "a.txt", t: "f", m: 0o644, s: 6, mt: 0 }] : [] } }) });
          else if (b.path === "a.txt") void fetch(url, { method: "POST", body: "hello\n" });
          else void fetch(`${url}?error=ENOENT`, { method: "POST" });
        }
      }, 20);
      try {
        // The start binds the folder to the thread's machine and asks the machine to mount it. Only a Linux
        // machine can mount; this simulator's machines are local processes, so off Linux, and on a Linux kernel without 9p and NFSv4 (many a CI container), the start ends there
        // with the machine's own words. The relay under test is the control plane's either way.
        const t = await api.createThread({ prompt: "Reply with exactly: here", machineId, folder: { id: folderId, name: "work", projected: true } });
        const ended = await until(async () => {
          const evs = await api.events(t.id);
          return evs.some((e) => e.ev.t === "turn_end" || e.ev.t === "error") && evs;
        }, 60_000);
        const failed = ended.find((e) => e.ev.t === "error") as { ev: { message: string } } | undefined;
        if (failed) expect(failed.ev.message).toMatch(/needs a Linux machine|mounts neither 9p nor NFSv4|sudo: not in the tests of cloud-ts/);
        else expect(textOf(ended)).toBe("here");
        const before = await status();
        expect(before.sticky).toBeGreaterThanOrEqual(2); // the host and the folder registrations ride with the socket

        const { token } = bootOf(machineId);
        const ask = (body: object, tok = token) =>
          fetch(`${rt.url}/v1/folders/machine/${folderId}/fetch?machine=${machineId}&token=${encodeURIComponent(tok)}`, { method: "POST", body: JSON.stringify(body) });
        expect(await (await ask({ op: "read", path: "a.txt", off: 0, len: 100 })).text()).toBe("hello\n");

        // Nothing happens for longer than the platform keeps an idle object's memory.
        await until(async () => (await status()).held === 0, 30_000);
        const quiet = await status();
        await Bun.sleep(HIBERNATE_MS + 3000);

        // The machine asks first: that request wakes the object, which must still know who serves the folder.
        const n = asked.length;
        const again = await ask({ op: "read", path: "a.txt", off: 0, len: 100 });
        expect(again.status).toBe(200);
        expect(await again.text()).toBe("hello\n");
        expect(asked.length).toBe(n + 1);
        const after = await status();
        expect(after.instance).not.toBe(quiet.instance); // memory really was dropped
        const missing = await ask({ op: "read", path: "nope", off: 0, len: 1 });
        expect([missing.status, ((await missing.json()) as { code: string }).code]).toEqual([404, "ENOENT"]);
        expect((await ask({ op: "list", path: "" }, "tok_forged~default")).status).toBe(403);

        // The host registered before the drop is still the caller's host.
        const hosts = await api.call<{ hosts: { hostId: string; name: string }[] }>("GET", "/v1/host/hosts");
        expect(hosts.hosts.map((h) => [h.hostId, h.name])).toEqual([["mac-edge", "My Mac"]]);

        // The terminal opened before the drop: input goes in and output comes back on the same socket.
        term.write("echo after-$((50+5))\n");
        await until(() => text.includes("after-55"), 30_000);
        expect(client.connected).toBe(true);
      } finally {
        clearInterval(serve);
        live.close();
        term.detach();
        client.close();
      }
    },
    180_000,
  );
});

describe("edge: a turn on the person's own model login, kept in memory only", () => {
  const OWN = "own-login-TEST";
  const NEXT_CALL_MS = HIBERNATE_MS + 3000;
  // The agent says nothing for 20 s, as under a long command. No sealing key: the login is in the object's memory alone.
  const quiet = startEdge({
    dataDir: `${root}/own`,
    quiet: true,
    machineEnv: { ECHO_FIRST_TOKEN_MS: "20000" },
    vars: {
      CLOUD_TS_POOL: "sm:1",
      CLOUD_TS_WARM: "echo:0",
      CLOUD_TS_IDLE_PAUSE_MS: "0",
      CLOUD_TS_ANTHROPIC_API_KEY: PLATFORM_KEY,
      CLOUD_TS_ANTHROPIC_UPSTREAM: `http://127.0.0.1:${upstream.port}`,
      CLOUD_TS_MODEL_LOGIN_WAIT_MS: "1000",
    },
  });
  quiet.catch(() => {});
  afterAll(() => quiet.then((s) => s.stop()).catch(() => {}));

  test("its next model call is answered after a long quiet command, with no client there; memory goes once the turn ends", async () => {
    const rt = await quiet;
    const api = apiOf(() => rt.url);
    const status = () => api.call<Status>("GET", "/v1/edge/status");
    await api.pooledReady();
    const { thread } = await api.call<{ thread: { id: string } }>("POST", "/v1/threads", { agent: "echo", prompt: "build it", credentials: { env: { CLAUDE_CODE_OAUTH_TOKEN: OWN } } });
    const t = await until(async () => {
      const now = await api.thread(thread.id);
      return now.status === "working" && now;
    }, 60_000);
    const boot = (rt.calls.find((c) => c.method === "create" && (c.args[0] as { boot: Boot }).boot.machineId === t.machineId)!.args[0] as { boot: Boot }).boot;
    const model = () =>
      fetch(`${rt.url}/v1/model/anthropic/v1/messages`, {
        method: "POST",
        headers: { "x-api-key": boot.env.ANTHROPIC_AUTH_TOKEN!, "content-type": "application/json", [MODEL_ROUTE_THREAD_HEADER]: t.id },
        body: JSON.stringify({ model: "claude-test-1", stream: true, messages: [] }),
      });
    const first = await model();
    expect([first.status, (await first.text()).includes("hello edge")]).toEqual([200, true]);
    const before = await status();

    await Bun.sleep(NEXT_CALL_MS); // no request and no socket message: the platform drops an idle object's memory
    const next = await model();
    expect([next.status, (await next.text()).includes("hello edge")]).toEqual([200, true]);
    expect(upstreamSeen.at(-1)!.auth).toBe(`Bearer ${OWN}`);
    const after = await status();
    expect([after.instance, after.held]).toEqual([before.instance, 1]);

    const log = await until(async () => {
      const evs = await api.events(t.id);
      return evs.some((e) => e.ev.t === "turn_end") && evs;
    }, 60_000);
    expect(log.filter((e) => e.ev.t === "error" || e.ev.t === "raw")).toEqual([]);
    expect(JSON.stringify(log)).not.toContain(OWN);
    await until(async () => (await status()).held === 0, 10_000);
    await Bun.sleep(NEXT_CALL_MS);
    expect((await status()).instance).not.toBe(after.instance);
  }, 180_000);
});
