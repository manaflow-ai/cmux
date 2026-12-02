import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { rmSync } from "node:fs";
import type { FromControl } from "@cloud-ts/protocol";
import { apiOf, controlSuite, textOf, until } from "../../../test/control-suite.ts";
import { type EdgeStack, startEdge } from "../scripts/stack.ts";

// The edge build (Worker + per-team Durable Object) in the platform's local simulator.
// First the suite shared with the Bun runtime, then what only matters on the edge: memory
// is dropped while sockets stay connected, and timers are alarms.

const root = `/tmp/cloud-ts-edge-test-${process.pid}`;
const base = { CLOUD_TS_POOL: "sm:1", CLOUD_TS_WARM: "echo:0" };
const HIBERNATE_MS = 10_000; // the platform drops an idle object's memory after this long

// Boot the three stacks side by side: start-up is the slow part.
const stacks = {
  suite: startEdge({ dataDir: `${root}/suite`, quiet: true, vars: { ...base, CLOUD_TS_IDLE_PAUSE_MS: "0" } }),
  // Every echo answer waits 13 s before its first token: longer than the hibernation delay.
  slow: startEdge({ dataDir: `${root}/slow`, quiet: true, vars: { ...base, CLOUD_TS_IDLE_PAUSE_MS: "0" }, machineEnv: { ECHO_FIRST_TOKEN_MS: "13000" } }),
  idle: startEdge({ dataDir: `${root}/idle`, quiet: true, vars: { ...base, CLOUD_TS_IDLE_PAUSE_MS: "2000" } }),
};
for (const p of Object.values(stacks)) p.catch(() => {});
// Stop every stack here, not per describe: a filtered or failed run must not leave one running.
afterAll(async () => {
  await Promise.all(Object.values(stacks).map((p) => p.then((s) => s.stop()).catch(() => {})));
  rmSync(root, { recursive: true, force: true });
});

type Status = {
  instance: string;
  adopted: { machines: number; clients: number; resubscribed: number; orphans: number };
  sockets: number;
  alarmAt: number | null;
  alarmsRun: number;
  held: number;
};

controlSuite("control plane on the edge simulator", () => stacks.suite);

describe("edge: hibernation", () => {
  let rt: EdgeStack;
  const api = apiOf(() => rt.url);
  const status = () => api.call<Status>("GET", "/v1/edge/status");
  beforeAll(async () => {
    rt = await stacks.slow;
  }, 120_000);

  test(
    "a stream that goes quiet past the hibernation delay continues at the next seq, to a client that stayed connected",
    async () => {
      await api.pooledReady();
      const t = await api.createThread({ prompt: "alpha beta gamma" });
      const live = await api.live();
      live.send({ op: "sub", threadId: "*" });
      live.send({ op: "sub", threadId: t.id });
      const snap = await until(() => live.got.find((m) => m.op === "snapshot") as Extract<FromControl, { op: "snapshot" }> | undefined);
      // The turn is running on the machine and the object now has nothing to do.
      await until(async () => (await api.thread(t.id)).status === "working");
      const before = await status();
      expect(before.held).toBe(0);
      const quietFrom = Date.now();

      // The first token arrives on the machine's socket. That wakes the object; the client
      // did nothing in between, and gets the rest of the turn on the socket it already had.
      await until(() => live.got.some((m) => m.op === "event" && m.e.ev.t === "turn_end"), 30_000);
      expect(Date.now() - quietFrom).toBeGreaterThan(HIBERNATE_MS);
      const after = await status();
      expect(after.instance).not.toBe(before.instance); // memory really was dropped
      expect(after.adopted.machines).toBeGreaterThanOrEqual(1);
      expect(after.adopted.clients).toBe(1);

      const log = await api.events(t.id);
      expect(log.map((e) => e.seq)).toEqual(log.map((_, i) => i + 1)); // no seq reused, none skipped
      expect(textOf(log)).toBe("echo: alpha beta gamma");
      const tail = live.got.filter((m) => m.op === "event").map((m) => (m as Extract<FromControl, { op: "event" }>).e);
      const seen = [...snap.events.map((e) => e.seq), ...tail.map((e) => e.seq)];
      expect(seen.at(-1)).toBe(log.at(-1)!.seq);
      expect(tail.map((e) => e.seq)).toEqual(tail.map((_, i) => tail[0]!.seq + i));
      expect(textOf(tail)).toBe("echo: alpha beta gamma");
      // The "*" subscription survived too: the thread's status changes kept coming.
      expect(live.got.some((m) => m.op === "thread" && m.thread.id === t.id && m.thread.status === "idle")).toBe(true);
      live.close();
    },
    60_000,
  );

  test(
    "after hibernation: a client resumes by seq, a prompt on the old socket is answered, a terminal still reaches its client",
    async () => {
      const m = (await api.machines()).find((x) => !x.pooled && x.state === "ready")!;
      const t = (await api.call<{ threads: { id: string }[] }>("GET", "/v1/threads")).threads[0]!;
      const seqBefore = (await api.events(t.id)).at(-1)!.seq;
      const live = await api.live();
      live.send({ op: "sub", threadId: t.id, since: seqBefore });
      live.send({ op: "term.open", machineId: m.id, termId: "th1", cols: 80, rows: 24 });
      await until(() => live.got.some((x) => x.op === "snapshot"));
      const before = await status();
      await Bun.sleep(1500);
      expect((await status()).instance).toBe(before.instance); // an object in use keeps its memory
      await Bun.sleep(HIBERNATE_MS + 2500);

      live.send({ op: "prompt", threadId: t.id, text: "Reply with exactly: delta" });
      live.send({ op: "term.input", termId: "th1", data: Buffer.from("echo woke-$((40+2))\n").toString("base64") });
      await until(() => live.got.some((x) => x.op === "event" && x.e.ev.t === "turn_end"), 30_000);
      await until(() =>
        live.got
          .filter((x) => x.op === "term.data")
          .map((x) => Buffer.from((x as { data: string }).data, "base64").toString())
          .join("")
          .includes("woke-42"),
      );
      expect((await status()).instance).not.toBe(before.instance);
      const tail = live.got.filter((x) => x.op === "event").map((x) => (x as Extract<FromControl, { op: "event" }>).e);
      expect(tail[0]!.seq).toBe(seqBefore + 1);
      expect(textOf(tail)).toBe("delta");
      live.close();

      const resumed = await api.live();
      resumed.send({ op: "sub", threadId: t.id, since: seqBefore });
      const snap = await until(() => resumed.got.find((x) => x.op === "snapshot") as Extract<FromControl, { op: "snapshot" }> | undefined);
      resumed.close();
      expect(textOf(snap.events)).toBe("delta");
      const log = await api.events(t.id);
      expect(log.map((e) => e.seq)).toEqual(log.map((_, i) => i + 1));
    },
    60_000,
  );
});

describe("edge: timers are alarms", () => {
  let rt: EdgeStack;
  const api = apiOf(() => rt.url);
  const status = () => api.call<Status>("GET", "/v1/edge/status");
  beforeAll(async () => {
    rt = await stacks.idle;
  }, 120_000);

  test(
    "an idle machine is paused by an alarm, and then no alarm stays armed",
    async () => {
      await api.pooledReady();
      expect((await status()).alarmAt).toBeNull(); // only a pooled machine: nothing to sweep, nothing armed
      const t = await api.startThread({ prompt: "Reply with exactly: ok" });
      expect((await status()).alarmAt).not.toBeNull();
      await until(async () => (await api.machines()).find((m) => m.id === t.machineId)!.state === "paused", 20_000);
      const s = await until(async () => {
        const cur = await status();
        return cur.alarmAt === null && cur;
      });
      expect(s.alarmsRun).toBeGreaterThanOrEqual(1);

      // A prompt resumes the paused machine and is answered.
      await api.call("POST", `/v1/threads/${t.id}/prompt`, { text: "Reply with exactly: again" });
      await until(async () => textOf(await api.events(t.id)) === "okagain");
    },
    60_000,
  );
});
