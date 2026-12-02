import { afterAll, beforeAll, expect, test } from "bun:test";
import type { FromControl, ThreadInfo } from "@cloud-ts/protocol";
import { compact } from "../server/control/src/db.ts";
import { start } from "../server/control/src/main.ts";

let app: Awaited<ReturnType<typeof start>>;

beforeAll(async () => {
  app = await start({ port: 0, dataDir: `/tmp/cloud-ts-test-${process.pid}`, pool: { sm: 1 }, warmAgents: "", idlePauseMs: 0, development: false });
});
afterAll(() => app.stop());

async function until<T>(f: () => T | undefined | false, ms = 10_000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
    await Bun.sleep(2);
  }
}

async function startThread(body: object): Promise<ThreadInfo> {
  const r = (await fetch(`${app.url}/v1/threads`, { method: "POST", body: JSON.stringify({ agent: "echo", ...body }) }).then((x) => x.json())) as {
    thread: ThreadInfo;
  };
  return until(() => {
    const t = app.control.getThread(r.thread.id)!;
    return t.marks.turn_end !== undefined && t;
  });
}

test("a thread on the warm pool answers, and the pool refills", async () => {
  await until(() => app.control.listMachines().find((m) => m.pooled && m.state === "ready"));
  const t = await startThread({ prompt: "Reply with exactly: ok" });
  expect(t.marks.path).toBe("pool");
  const text = app.store
    .events(t.id)
    .filter((e) => e.ev.t === "text")
    .map((e) => (e.ev as { text: string }).text)
    .join("");
  expect(text).toBe("ok");
  await until(() => app.control.listMachines().find((m) => m.pooled && m.state === "ready"));
});

test("the first prompt is pipelined into session.start (no round trip between ready and send)", async () => {
  const t = await startThread({ prompt: "Reply with exactly: ok" });
  expect(t.marks.prompt_sent!).toBeLessThanOrEqual(t.marks.session_ready!);
});

test("a paused machine resumes for a new thread", async () => {
  const first = await startThread({ prompt: "Reply with exactly: a" });
  await app.control.pauseMachine(first.machineId!);
  expect(app.control.listMachines().find((m) => m.id === first.machineId)!.state).toBe("paused");
  const t = await startThread({ prompt: "Reply with exactly: b", machineId: first.machineId });
  expect(t.marks.path).toBe("resume");
});

test("a fresh client gets snapshot (compacted) then live events, resumable with since", async () => {
  const t = await startThread({ prompt: "one two three four" });
  const all = app.store.events(t.id);
  const ws = new WebSocket(`${app.url.replace("http", "ws")}/v1/live`);
  const snap = await new Promise<Extract<FromControl, { op: "snapshot" }>>((res) => {
    ws.onopen = () => ws.send(JSON.stringify({ op: "sub", threadId: t.id }));
    ws.onmessage = (e) => {
      const m = JSON.parse(e.data as string) as FromControl;
      if (m.op === "snapshot") res(m);
    };
  });
  ws.close();
  expect(snap.events.length).toBeLessThan(all.length);
  expect(snap.events.at(-1)!.seq).toBe(all.at(-1)!.seq);
  const texts = snap.events.filter((e) => e.ev.t === "text");
  expect(texts).toHaveLength(1);
  expect((texts[0]!.ev as { text: string }).text).toBe("echo: one two three four");
});

test("compact keeps the last seq of each merged run", () => {
  const out = compact([
    { seq: 1, ts: 0, ev: { t: "user", text: "q" } },
    { seq: 2, ts: 0, ev: { t: "text", text: "a" } },
    { seq: 3, ts: 0, ev: { t: "text", text: "b" } },
    { seq: 4, ts: 0, ev: { t: "tool", id: "x", title: "Read", status: "pending" } },
    { seq: 5, ts: 0, ev: { t: "tool", id: "x", title: "", status: "done" } },
  ]);
  expect(out.map((e) => e.seq)).toEqual([1, 3, 5]);
  expect(out[2]!.ev).toEqual({ t: "tool", id: "x", title: "Read", status: "done" });
});

test("exec and a terminal run on the machine", async () => {
  const m = app.control.listMachines().find((x) => !x.pooled && x.state === "ready")!;
  const r = await app.control.exec(m.id, ["/bin/echo", "hi"]);
  expect(r.code).toBe(0);
  expect(r.stdout).toBe("hi\n");
  let out = "";
  await app.control.termOpen(m.id, "t1", 80, 24, {
    principal: null,
    send: (msg) => {
      if (msg.op === "term.data") out += Buffer.from(msg.data, "base64").toString();
    },
  });
  app.control.termInput("t1", Buffer.from("echo marker-$((40+2))\n").toString("base64"));
  await until(() => out.includes("marker-42"));
  app.control.termClose("t1");
});
