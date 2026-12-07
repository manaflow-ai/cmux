import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import type { FromControl, MachineInfo, StoredEvent, ThreadInfo, ToControl } from "@cloud-ts/protocol";
import { StreamClient, TermSession } from "../packages/client/src/streams.ts";

// The control plane's behaviour, checked through its public surface only (HTTP and the live
// socket), so the same tests run against every runtime: the Bun process (control.test.ts)
// and the edge build in the local simulator (server/edge/test/edge.test.ts). A runtime is
// expected to boot with a pool of one "sm" machine, no warm harnesses and no idle pause.

export type RuntimeUnderTest = { url: string; stop(): unknown };

export async function until<T>(f: () => T | undefined | false | null | Promise<T | undefined | false | null>, ms = 15_000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = await f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
    await Bun.sleep(5);
  }
}

/** A small client over the public surface, shared by the suites. */
export function apiOf(url: () => string) {
  const call = async <T>(method: string, path: string, body?: unknown): Promise<T> => {
    const r = await fetch(`${url()}${path}`, { method, body: body === undefined ? undefined : JSON.stringify(body) });
    const j = (await r.json()) as T & { error?: string };
    if (!r.ok) throw new Error(`${method} ${path}: ${r.status} ${j.error ?? ""}`);
    return j;
  };
  const api = {
    call,
    machines: () => call<{ machines: MachineInfo[] }>("GET", "/v1/machines").then((r) => r.machines),
    thread: (id: string) => call<{ thread: ThreadInfo }>("GET", `/v1/threads/${id}`).then((r) => r.thread),
    events: (id: string, since = 0) => call<{ events: StoredEvent[] }>("GET", `/v1/threads/${id}/events?since=${since}`).then((r) => r.events),
    createThread: (body: object) => call<{ thread: ThreadInfo }>("POST", "/v1/threads", { agent: "echo", ...body }).then((r) => r.thread),
    /** Start a thread and wait for its first turn to end. */
    async startThread(body: object): Promise<ThreadInfo> {
      const t = await api.createThread(body);
      return until(async () => {
        const cur = await api.thread(t.id);
        if (cur.status === "error") throw new Error(`thread error: ${JSON.stringify((await api.events(t.id)).slice(-2))}`);
        return cur.marks.turn_end !== undefined && cur;
      });
    },
    pooledReady: () => until(async () => (await api.machines()).find((m) => m.pooled && m.state === "ready")),
    /** A live socket that collects everything it receives. */
    async live() {
      const ws = new WebSocket(`${url().replace("http", "ws")}/v1/live`);
      const got: FromControl[] = [];
      ws.onmessage = (e) => got.push(JSON.parse(e.data as string) as FromControl);
      await new Promise<void>((res, rej) => {
        ws.onopen = () => res();
        ws.onerror = () => rej(new Error("live socket failed"));
      });
      return { ws, got, send: (m: ToControl) => ws.send(JSON.stringify(m)), close: () => ws.close() };
    },
  };
  return api;
}

export const textOf = (events: StoredEvent[]) =>
  events
    .filter((e) => e.ev.t === "text")
    .map((e) => (e.ev as { text: string }).text)
    .join("");

export function controlSuite(name: string, boot: () => Promise<RuntimeUnderTest>) {
  describe(name, () => {
    let rt: RuntimeUnderTest;
    const api = apiOf(() => rt.url);

    beforeAll(async () => {
      rt = await boot();
    }, 120_000);
    afterAll(async () => {
      await rt?.stop();
    });

    test("a thread on the warm pool answers, and the pool refills", async () => {
      await api.pooledReady();
      const t = await api.startThread({ prompt: "Reply with exactly: ok" });
      expect(t.marks.path).toBe("pool");
      expect(textOf(await api.events(t.id))).toBe("ok");
      await api.pooledReady();
    });

    test("the first prompt is pipelined into session.start (no round trip between ready and send)", async () => {
      const t = await api.startThread({ prompt: "Reply with exactly: ok" });
      expect(t.marks.prompt_sent!).toBeLessThanOrEqual(t.marks.session_ready!);
    });

    test("a paused machine resumes for a new thread", async () => {
      const first = await api.startThread({ prompt: "Reply with exactly: a" });
      await api.call("POST", `/v1/machines/${first.machineId}/pause`);
      expect((await api.machines()).find((m) => m.id === first.machineId)!.state).toBe("paused");
      const t = await api.startThread({ prompt: "Reply with exactly: b", machineId: first.machineId });
      expect(t.marks.path).toBe("resume");
      // The ops read counts it from the persisted marks.
      const stats = (await api.call("GET", "/v1/stats/starts?hours=1")) as { paths: Record<string, { starts: number; marks: { machine_ready?: { n: number } } }> };
      expect(stats.paths.resume!.starts).toBeGreaterThanOrEqual(1);
      expect(stats.paths.resume!.marks.machine_ready!.n).toBeGreaterThanOrEqual(1);
    });

    test("a fresh client gets snapshot (compacted) then live events, resumable with since", async () => {
      const t = await api.startThread({ prompt: "one two three four" });
      const all = await api.events(t.id);
      const live = await api.live();
      live.send({ op: "sub", threadId: t.id });
      const snap = await until(() => live.got.find((m) => m.op === "snapshot") as Extract<FromControl, { op: "snapshot" }> | undefined);
      expect(snap.events.length).toBeLessThan(all.length);
      expect(snap.events.at(-1)!.seq).toBe(all.at(-1)!.seq);
      const texts = snap.events.filter((e) => e.ev.t === "text");
      expect(texts).toHaveLength(1);
      expect((texts[0]!.ev as { text: string }).text).toBe("echo: one two three four");

      // A second turn arrives live on the same socket; a new client that resumes from the
      // snapshot's seq gets exactly the rest.
      await api.call("POST", `/v1/threads/${t.id}/prompt`, { text: "Reply with exactly: five six" });
      await until(() => live.got.some((m) => m.op === "event" && m.e.ev.t === "turn_end"));
      const tail = live.got.filter((m) => m.op === "event").map((m) => (m as Extract<FromControl, { op: "event" }>).e);
      expect(tail.map((e) => e.seq)).toEqual(tail.map((_, i) => snap.events.at(-1)!.seq + 1 + i));
      live.close();
      const resumed = await api.live();
      resumed.send({ op: "sub", threadId: t.id, since: snap.events.at(-1)!.seq });
      const snap2 = await until(() => resumed.got.find((m) => m.op === "snapshot") as Extract<FromControl, { op: "snapshot" }> | undefined);
      resumed.close();
      expect(textOf(snap2.events)).toBe("five six");
      expect(snap2.events[0]!.seq).toBeGreaterThan(snap.events.at(-1)!.seq);
      const log = await api.events(t.id);
      expect(log.map((e) => e.seq)).toEqual(log.map((_, i) => i + 1));
    });

    test("exec and a terminal run on the machine", async () => {
      const m = (await api.machines()).find((x) => !x.pooled && x.state === "ready")!;
      const r = await api.call<{ code: number; stdout: string }>("POST", `/v1/machines/${m.id}/exec`, { cmd: ["/bin/echo", "hi"] });
      expect(r.code).toBe(0);
      expect(r.stdout).toBe("hi\n");
      const live = await api.live();
      live.send({ op: "term.open", machineId: m.id, termId: "t1", cols: 80, rows: 24 });
      live.send({ op: "term.input", termId: "t1", data: Buffer.from("echo marker-$((40+2))\n").toString("base64") });
      await until(() =>
        live.got
          .filter((x) => x.op === "term.data")
          .map((x) => Buffer.from((x as { data: string }).data, "base64").toString())
          .join("")
          .includes("marker-42"),
      );
      live.send({ op: "term.close", termId: "t1" });
      live.close();
    });

    // ---------- features, through the public surface (the same on every runtime) ----------

    const ready = async () => (await api.machines()).find((x) => !x.pooled && x.state === "ready")!;

    test("term feature: a terminal on the binary stream channel echoes what is typed", async () => {
      const m = await ready();
      const client = new StreamClient({ baseUrl: rt.url, reconnect: false });
      let text = "";
      const dec = new TextDecoder();
      const term = new TermSession(
        client,
        { machineId: m.id, cols: 80, rows: 24, create: { cmd: ["/bin/sh"] }, termId: "suite-t1" },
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
      try {
        await until(() => term.info);
        term.write("echo stream-$((40+2))\n");
        await until(() => text.includes("stream-42"));
        expect(JSON.stringify(await api.call<unknown>("GET", `/v1/machines/${m.id}/terminals`))).toContain("suite-t1");
      } finally {
        await Promise.resolve(term.kill()).catch(() => {});
        client.close();
      }
    });

    test("fs feature: a file is written, read back whole and listed", async () => {
      const m = await ready();
      const files = (op: string, path: string, extra = "") => `${rt.url}/v1/machines/${m.id}/files/${op}?path=${encodeURIComponent(path)}${extra}`;
      const body = "suite file line\n".repeat(8000); // more than one stream frame
      const put = await fetch(files("content", "suite/a/file.txt", "&mkdirs=1"), { method: "PUT", body });
      expect(put.status).toBe(200);
      expect(await (await fetch(files("content", "suite/a/file.txt"))).text()).toBe(body);
      const list = (await (await fetch(files("list", "suite/a"))).json()) as { entries: { name: string }[] };
      expect(list.entries.map((e) => e.name)).toEqual(["file.txt"]);
      expect((await fetch(files("content", "suite/a/missing.txt"))).status).toBe(404);
    });

    test("net feature: a preview reaches a port on the machine, sandboxed", async () => {
      const m = await ready();
      const page = Bun.serve({ port: 0, hostname: "127.0.0.1", fetch: (req) => new Response(`page ${new URL(req.url).pathname}`, { headers: { "content-type": "text/html", "set-cookie": "a=1" } }) });
      try {
        const r = await fetch(`${rt.url}/v1/machines/${m.id}/preview/${page.port}?path=/docs/x`);
        expect(r.status).toBe(200);
        expect(await r.text()).toBe("page /docs/x");
        expect(r.headers.get("content-security-policy")).toContain("sandbox");
        expect(r.headers.get("set-cookie")).toBeNull();
      } finally {
        await page.stop(true);
      }
    });

    test("host feature: a registered host is listed for its owner, and gone when its socket closes", async () => {
      const live = await api.live();
      live.send({ op: "ext", ns: "host", type: "register", id: "r1", body: { hostId: "suite-mac", name: "Suite Mac", operations: [{ name: "notification.create" }] } });
      await until(() => live.got.some((x) => x.op === "ext" && x.type === "register.result"));
      const hosts = () => api.call<{ hosts: { hostId: string }[] }>("GET", "/v1/host/hosts").then((r) => r.hosts.map((h) => h.hostId));
      expect(await hosts()).toContain("suite-mac");
      live.close();
      await until(async () => !(await hosts()).includes("suite-mac"));
    });

    test("move and folders features: a chunk is stored under its own name only, and a folder's arrival is taken once", async () => {
      const data = new TextEncoder().encode(`suite chunk ${Math.random()}`);
      const sha = new Bun.CryptoHasher("sha256").update(data).digest("hex");
      expect((await fetch(`${rt.url}/v1/move/blobs/${"0".repeat(64)}`, { method: "PUT", body: data })).status).toBe(400);
      expect((await fetch(`${rt.url}/v1/move/blobs/${sha}`, { method: "PUT", body: data })).status).toBe(200);
      expect(new Uint8Array(await (await fetch(`${rt.url}/v1/move/blobs/${sha}`)).arrayBuffer())).toEqual(data);
      const missing = await api.call<{ missing: string[] }>("POST", "/v1/move/blobs/missing", { shas: [sha, "f".repeat(64)] });
      expect(missing.missing).toEqual(["f".repeat(64)]);
      const id = `suite${Math.random().toString(36).slice(2, 12)}xx`;
      const projection = { v: 1, name: "work", root: { n: "", t: "d", m: 0o755, s: 0, mt: 0 } };
      expect((await fetch(`${rt.url}/v1/folders/${id}`, { method: "POST", body: JSON.stringify({ projection }) })).status).toBe(200);
      expect((await fetch(`${rt.url}/v1/folders/${id}`, { method: "POST", body: JSON.stringify({ projection }) })).status).toBe(409);
      // A machine's side of both stores takes the machine's link token, never a person's sign-in or nothing.
      expect((await fetch(`${rt.url}/v1/move/machine/blobs/${sha}`)).status).toBe(403);
      expect((await fetch(`${rt.url}/v1/folders/machine/${id}/fetch`, { method: "POST", body: "{}" })).status).toBe(403);
    });

    test("mcp, model route, github and environments answer on this runtime", async () => {
      const m = await ready();
      const rpc = async (body: object) => {
        const r = await fetch(`${rt.url}/mcp`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
        expect(r.status).toBe(200);
        return JSON.parse((await r.text()).trim()) as { result?: { tools?: { name: string }[]; content?: { text: string }[]; isError?: boolean }; error?: unknown };
      };
      expect((await rpc({ jsonrpc: "2.0", id: 1, method: "tools/list" })).result!.tools!.map((t) => t.name)).toContain("machine_list");
      const called = await rpc({ jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "machine_list", arguments: {} } });
      expect(called.error).toBeUndefined();
      expect(called.result!.content!.map((c) => c.text).join("")).toContain(m.id);
      expect(((await (await fetch(`${rt.url}/v1/mcp`)).json()) as { endpoint: string }).endpoint).toBe("/mcp");
      // No route token, no model call.
      const model = await fetch(`${rt.url}/v1/model/anthropic/v1/messages`, { method: "POST", headers: { "x-api-key": "cmr_forged" }, body: "{}" });
      expect([401, 403]).toContain(model.status);
      expect(await api.call<{ totals: { requests: number } }>("GET", "/v1/model-route/usage")).toMatchObject({ totals: { requests: 0 } });
      expect(await api.call<{ configured: boolean }>("GET", "/v1/github/status")).toMatchObject({ configured: false });
      const cb = await fetch(`${rt.url}/v1/github/callback?installation_id=1&state=ghs_forged`, { headers: { accept: "application/json" } });
      expect(cb.status).toBeGreaterThanOrEqual(400);
      expect(await api.call<{ environments: unknown[] }>("GET", "/v1/environments")).toEqual({ environments: [] });
    });
  });
}
