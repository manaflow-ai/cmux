import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import type { FromControl, MachineInfo, StoredEvent, ThreadInfo, ToControl } from "@cloud-ts/protocol";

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
  });
}
