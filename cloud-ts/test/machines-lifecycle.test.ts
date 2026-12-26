import { afterAll, beforeAll, expect, test } from "bun:test";
import { join, resolve } from "node:path";
import type { MachineInfo, ThreadInfo } from "@cloud-ts/protocol";
import type {
  LimitsResponse,
  MachineLifecycleResponse,
  RestoreMachineResponse,
  SnapshotInfo,
  SparesResponse,
} from "@cloud-ts/protocol/ext/lifecycle";
import type { LocalDriver } from "../server/control/src/drivers/local.ts";
import { SPARE_TEAM, machinesLifecycle } from "../server/control/src/features/machines-lifecycle.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

type App = Awaited<ReturnType<typeof start>>;
let app: App; // paused spares, no running pool, no idle pause
let idle: App; // idle pause on, for keep
const IDLE_MS = 1_000; // more than a loaded computer takes from a machine being up to its `keep` being set
const dirs = [tempDir("lifecycle"), tempDir("lifecycle-idle")] as const;
const feature = machinesLifecycle();

// A harness whose session a machine without it can load or start anew, as every real one's (echo keeps none).
const keptAcp = { CLOUD_TS_CLAUDE_ACP: process.env.CLOUD_TS_CLAUDE_ACP, FAKE_ACP_STATE: process.env.FAKE_ACP_STATE };

beforeAll(async () => {
  process.env.CLOUD_TS_CLAUDE_ACP = `bun ${resolve(import.meta.dir, "fake-acp.ts")}`;
  process.env.FAKE_ACP_STATE = join(dirs[0], "fake-acp"); // machines inherit both
  const env = { ...process.env, CLOUD_TS_WARM: "", CLOUD_TS_LIFECYCLE_SWEEP_MS: "20", CLOUD_TS_API_TOKEN: undefined };
  app = await start({
    port: 0,
    dataDir: dirs[0],
    pool: {},
    warmAgents: "",
    idlePauseMs: 0,
    development: false,
    features: [feature],
    env: { ...env, CLOUD_TS_PAUSED_POOL: "sm:1" },
  });
  idle = await start({ port: 0, dataDir: dirs[1], pool: {}, warmAgents: "", idlePauseMs: IDLE_MS, development: false, features: [machinesLifecycle()], env });
});
afterAll(() => {
  app.stop();
  idle.stop();
  removeDir(...dirs);
  for (const [k, v] of Object.entries(keptAcp)) if (v === undefined) delete process.env[k]; else process.env[k] = v;
});

async function until<T>(f: () => T | undefined | false | null, ms = 10_000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
    await Bun.sleep(5);
  }
}

async function call<T>(a: App, method: string, path: string, body?: unknown): Promise<{ status: number; body: T & { error?: string } }> {
  const r = await fetch(`${a.url}${path}`, { method, body: body === undefined ? undefined : JSON.stringify(body) });
  return { status: r.status, body: (await r.json()) as T & { error?: string } };
}

async function newMachine(a: App, name?: string): Promise<MachineInfo> {
  const r = await call<{ machine: MachineInfo }>(a, "POST", "/v1/machines", { name });
  expect([r.status, r.body.error]).toEqual([200, undefined]);
  return ready(a, r.body.machine.id);
}
const ready = (a: App, id: string) =>
  until(() => {
    const m = a.control.getMachine(id);
    return m?.state === "ready" && m;
  });
const state = (a: App, id: string) => a.control.getMachine(id)?.state;
const sh = async (a: App, id: string, script: string) => (await a.control.exec(id, ["/bin/sh", "-c", script])).stdout;
const spares = async () => (await call<SparesResponse>(app, "GET", "/v1/spares")).body.spares.sm;
/** A spare that is paused and recorded as claimable. */
const pausedSpare = async () => {
  const m = await until(() => app.control.listMachines(null).find((x) => x.teamId === SPARE_TEAM && x.state === "paused"));
  await until(() => app.sql.get("SELECT 1 FROM lifecycle_spares WHERE machine_id = ? AND state = 'paused'", m.id));
  return m;
};
const turnEnd = (id: string) =>
  until(() => {
    const th = app.control.getThread(id)!;
    return th.marks.turn_end !== undefined && th;
  });

test("a paused spare is kept, hidden from the team, and a new thread resumes it; the pool refills", async () => {
  const spare = await pausedSpare();
  expect(await spares()).toEqual({ running: 0, paused: 1, warming: 0, wantPaused: 1 });
  const listed = (await call<{ machines: MachineInfo[] }>(app, "GET", "/v1/machines")).body.machines;
  expect(listed.find((m) => m.id === spare.id)).toBeUndefined();

  const r = await call<{ thread: ThreadInfo }>(app, "POST", "/v1/threads", { agent: "echo", prompt: "Reply with exactly: ok" });
  const t = await turnEnd(r.body.thread.id);
  expect(t.machineId).toBe(spare.id);
  expect(t.status).not.toBe("error");
  const claimed = app.control.getMachine(spare.id)!;
  expect(claimed.teamId).toBe("local");
  expect(claimed.state).toBe("ready");
  const text = app.store
    .events(t.id)
    .filter((e) => e.ev.t === "text")
    .map((e) => (e.ev as { text: string }).text)
    .join("");
  expect(text).toBe("ok");

  const next = await pausedSpare();
  expect(next.id).not.toBe(spare.id);
});

test("a thread that asks for no pool gets a cold machine, not a spare", async () => {
  const spare = await pausedSpare();
  const r = await call<{ thread: ThreadInfo }>(app, "POST", "/v1/threads", { agent: "echo", prompt: "Reply with exactly: ok", usePool: false });
  const t = await turnEnd(r.body.thread.id);
  expect(t.marks.path).toBe("cold");
  expect(t.machineId).not.toBe(spare.id);
  expect(state(app, spare.id)).toBe("paused");
});

test("resize changes the size through the driver, and is refused without the capability", async () => {
  const m = await newMachine(app, "resize-me");
  const driver = app.driver as LocalDriver;
  const providerId = app.control.providerId(m.id)!;
  expect(driver.sizes.get(providerId)).toBe("sm");

  const r = await call<{ machine: MachineInfo }>(app, "POST", `/v1/machines/${m.id}/resize`, { size: "lg" });
  expect(r.status).toBe(200);
  expect(r.body.machine.size).toBe("lg");
  expect(driver.sizes.get(providerId)).toBe("lg");
  expect(app.control.getMachine(m.id)!.size).toBe("lg");

  expect((await call(app, "POST", `/v1/machines/${m.id}/resize`, { size: "huge" })).status).toBe(400);
  expect((await call(app, "POST", "/v1/machines/m_missing/resize", { size: "md" })).status).toBe(404);

  const caps = driver.capabilities as { resize: boolean };
  caps.resize = false;
  try {
    const no = await call(app, "POST", `/v1/machines/${m.id}/resize`, { size: "md" });
    expect(no.status).toBe(501);
    expect(app.control.getMachine(m.id)!.size).toBe("lg");
  } finally {
    caps.resize = true;
  }
});

test("snapshot, list, create from a snapshot, fork, restore and delete", async () => {
  const m = await newMachine(app, "snap-src");
  await sh(app, m.id, "echo one > marker.txt");

  const taken = await call<{ snapshot: SnapshotInfo; snapshotId: string }>(app, "POST", `/v1/machines/${m.id}/snapshot`, { name: "first" });
  expect(taken.status).toBe(200);
  const snap = taken.body.snapshot;
  expect(snap).toMatchObject({ id: taken.body.snapshotId, machineId: m.id, name: "first", size: "sm", teamId: "local", createdBy: "local" });

  const all = await call<{ snapshots: SnapshotInfo[] }>(app, "GET", "/v1/snapshots");
  expect(all.body.snapshots.map((s) => s.id)).toContain(snap.id);
  const ofMachine = await call<{ snapshots: SnapshotInfo[] }>(app, "GET", `/v1/machines/${m.id}/snapshots`);
  expect(ofMachine.body.snapshots.map((s) => s.id)).toEqual([snap.id]);

  // The machine moves on after the snapshot.
  await sh(app, m.id, "echo two > marker.txt");

  // Create from the snapshot: the disk as it was.
  const made = await call<{ machine: MachineInfo }>(app, "POST", `/v1/snapshots/${snap.id}/machines`, { name: "from-snap", size: "md" });
  expect(made.status).toBe(200);
  expect(made.body.machine).toMatchObject({ name: "from-snap", size: "md", teamId: "local" });
  await ready(app, made.body.machine.id);
  expect(await sh(app, made.body.machine.id, "cat marker.txt")).toBe("one\n");

  // Fork: the disk as it is now, and no snapshot left behind.
  const fork = await call<{ machine: MachineInfo }>(app, "POST", `/v1/machines/${m.id}/fork`, {});
  expect(fork.status).toBe(200);
  expect(fork.body.machine.name).toBe("snap-src-fork");
  await ready(app, fork.body.machine.id);
  expect(await sh(app, fork.body.machine.id, "cat marker.txt")).toBe("two\n");
  await sh(app, fork.body.machine.id, "echo forked > marker.txt");
  expect(await sh(app, m.id, "cat marker.txt")).toBe("two\n");
  expect((await call<{ snapshots: SnapshotInfo[] }>(app, "GET", "/v1/snapshots")).body.snapshots.map((s) => s.id)).toEqual([snap.id]);

  // Restore: a machine from the snapshot takes the original's place, keeping its name and settings.
  await call(app, "PATCH", `/v1/machines/${m.id}`, { keep: true });
  const chat = (await call<{ thread: ThreadInfo }>(app, "POST", "/v1/threads", { machineId: m.id, agent: "claude", prompt: "before the restore" })).body.thread;
  await until(() => app.control.getThread(chat.id)?.status === "idle");
  const restored = await call<RestoreMachineResponse>(app, "POST", `/v1/machines/${m.id}/restore`, { snapshotId: snap.id });
  expect(restored.status).toBe(200);
  expect(restored.body.replaced).toBe(m.id);
  expect(restored.body.machine).toMatchObject({ name: "snap-src", size: "sm", keep: true, teamId: "local" });
  expect(app.control.getMachine(m.id)).toBeUndefined();
  await ready(app, restored.body.machine.id);
  expect(await sh(app, restored.body.machine.id, "cat marker.txt")).toBe("one\n");
  // The machine's threads and snapshots follow it to its new id, and a thread still takes a prompt there.
  expect(app.control.getThread(chat.id)?.machineId).toBe(restored.body.machine.id);
  expect((await call<{ snapshots: SnapshotInfo[] }>(app, "GET", `/v1/machines/${restored.body.machine.id}/snapshots`)).body.snapshots.map((x) => x.id)).toContain(snap.id);
  expect((await call(app, "POST", `/v1/threads/${chat.id}/prompt`, { text: "after the restore" })).status).toBe(200);
  // Answered, not only taken: the thread is idle and holds the message before its answer comes.
  const said = () => app.store.events(chat.id).map((e) => e.ev);
  const ends = await until(() => {
    const all = said().filter((ev) => ev.t === "turn_end" || ev.t === "error");
    return all.length >= 2 && all;
  });
  expect(ends.map((ev) => ev.t)).toEqual(["turn_end", "turn_end"]);
  expect(said().flatMap((ev) => (ev.t === "text" ? [ev.text] : [])).join("")).toContain("after the restore");

  expect((await call(app, "POST", `/v1/machines/${restored.body.machine.id}/restore`, { snapshotId: "snap_missing" })).status).toBe(404);
  expect((await call(app, "POST", "/v1/snapshots/snap_missing/machines", {})).status).toBe(404);

  expect((await call(app, "DELETE", `/v1/snapshots/${snap.id}`)).status).toBe(200);
  expect((await call<{ snapshots: SnapshotInfo[] }>(app, "GET", "/v1/snapshots")).body.snapshots).toEqual([]);
  expect((await call(app, "POST", `/v1/snapshots/${snap.id}/machines`, {})).status).toBe(404);
});

test("rename: PATCH sets the name, and refuses an empty or taken one", async () => {
  const a = await newMachine(app, "name-a");
  const b = await newMachine(app, "name-b");
  const r = await call<MachineLifecycleResponse>(app, "PATCH", `/v1/machines/${a.id}`, { name: "  build box " });
  expect(r.status).toBe(200);
  expect(r.body.machine.name).toBe("build box");
  expect(app.store.machines().find((m) => m.id === a.id)!.name).toBe("build box");
  expect((await call(app, "PATCH", `/v1/machines/${b.id}`, { name: "build box" })).status).toBe(409);
  expect((await call(app, "PATCH", `/v1/machines/${b.id}`, { name: "  " })).status).toBe(400);
  expect((await call(app, "PATCH", "/v1/machines/m_missing", { name: "x" })).status).toBe(404);
  expect(app.control.getMachine(b.id)!.name).toBe("name-b");
});

test("TTL: a machine is deleted once its ttlAt passes, and a cleared TTL spares it", async () => {
  const gone = await newMachine(app, "ttl-gone");
  const stays = await newMachine(app, "ttl-stays");
  // No assertion here depends on how fast this process runs: the TTL that is cleared is far
  // away, and the one that fires is checked against the clock only after the fact.
  const far = await call<MachineLifecycleResponse>(app, "PATCH", `/v1/machines/${stays.id}`, { ttlMs: 3_600_000 });
  expect(far.body.machine.ttlAt).toBeGreaterThan(Date.now() + 3_000_000);
  const cleared = await call<MachineLifecycleResponse>(app, "PATCH", `/v1/machines/${stays.id}`, { ttlAt: null });
  expect(cleared.body.machine.ttlAt).toBeNull();
  const asked = Date.now();
  const set = await call<MachineLifecycleResponse>(app, "PATCH", `/v1/machines/${gone.id}`, { ttlMs: 60 });
  expect(set.body.machine.ttlAt).toBeGreaterThanOrEqual(asked + 60);
  await until(() => !app.control.getMachine(gone.id));
  expect(Date.now()).toBeGreaterThanOrEqual(set.body.machine.ttlAt!); // not before its time
  expect(app.store.machines().find((m) => m.id === gone.id)!.state).toBe("deleted");
  await Bun.sleep(100);
  expect(state(app, stays.id)).toBe("ready");
  expect((await call(app, "PATCH", `/v1/machines/${stays.id}`, { ttlMs: -5 })).status).toBe(400);
});

test("keep: a kept machine is not idle-paused, until its keep expires", async () => {
  const kept = await newMachine(idle, "kept");
  // A keep that outlasts any slow run of this test: what follows cannot race its expiry. It is set before
  // the second machine boots, so a slow boot cannot let the idle pause reach this one first.
  const long = await call<MachineLifecycleResponse>(idle, "PATCH", `/v1/machines/${kept.id}`, { keepForMs: 3_600_000 });
  const plain = await newMachine(idle, "plain");
  expect(long.status).toBe(200);
  expect(long.body.machine.keep).toBe(true);
  expect(long.body.keepUntil).toBeGreaterThan(Date.now() + 3_000_000);
  expect((await call(idle, "PATCH", `/v1/machines/${plain.id}`, { keep: false, keepForMs: 50 })).status).toBe(400);

  await until(() => state(idle, plain.id) === "paused");
  expect(state(idle, kept.id)).toBe("ready");
  const life = await call<MachineLifecycleResponse>(idle, "GET", `/v1/machines/${kept.id}/lifecycle`);
  expect(life.body.machine.keep).toBe(true);

  // The expiry clears keep, and the idle pause then applies again. The keep is cut short here,
  // and the clock is read only after it was seen cleared.
  const r = await call<MachineLifecycleResponse>(idle, "PATCH", `/v1/machines/${kept.id}`, { keepForMs: 100 });
  expect(r.body.machine.keep).toBe(true);
  await until(() => idle.control.getMachine(kept.id)!.keep === false);
  expect(Date.now()).toBeGreaterThanOrEqual(r.body.keepUntil!);
  await until(() => state(idle, kept.id) === "paused");
  expect((await call<MachineLifecycleResponse>(idle, "GET", `/v1/machines/${kept.id}/lifecycle`)).body.keepUntil).toBeNull();

  // Keep with no expiry stays.
  const forever = await newMachine(idle, "forever");
  const k = await call<MachineLifecycleResponse>(idle, "PATCH", `/v1/machines/${forever.id}`, { keep: true });
  expect(k.body).toMatchObject({ machine: { keep: true }, keepUntil: null });
  // One made after it is paused: by then the idle pause has passed over this one too.
  const later = await newMachine(idle, "later");
  await until(() => state(idle, later.id) === "paused");
  expect(state(idle, forever.id)).toBe("ready");
}, 30_000); // three idle pauses, each after `IDLE_MS`

test("caps: max machines and max running per team, on create, resume, snapshot routes and threads", async () => {
  const limits = async () => (await call<LimitsResponse>(app, "GET", "/v1/limits")).body;
  const start0 = await limits();
  expect(start0).toMatchObject({ teamId: "local", caps: { maxMachines: null, maxRunning: null } });
  expect(start0.usage.machines).toBe(app.control.listMachines({ kind: "user", userId: "local", teamId: "local", role: "admin" }).length);

  const a = await newMachine(app, "cap-a");
  const n = (await limits()).usage;
  expect(n.machines).toBe(start0.usage.machines + 1);

  // Max machines: at the cap, every way to get one more machine is refused.
  const put = await call<LimitsResponse>(app, "PUT", "/v1/teams/local/limits", { maxMachines: n.machines });
  expect(put.body.caps).toEqual({ maxMachines: n.machines, maxRunning: null });
  const refused = await call(app, "POST", "/v1/machines", { name: "cap-over" });
  expect(refused.status).toBeGreaterThanOrEqual(400);
  expect(refused.body.error).toContain("machine limit reached");
  const fork = await call(app, "POST", `/v1/machines/${a.id}/fork`, {});
  expect(fork.status).toBe(409);
  expect((await call<{ snapshots: SnapshotInfo[] }>(app, "GET", "/v1/snapshots")).body.snapshots).toEqual([]);
  expect((await limits()).usage.machines).toBe(n.machines);

  // A thread that needs a new machine fails with the reason, and takes no spare.
  const spare = await pausedSpare();
  const r = await call<{ thread: ThreadInfo }>(app, "POST", "/v1/threads", { agent: "echo", prompt: "hi" });
  const t = await until(() => {
    const th = app.control.getThread(r.body.thread.id)!;
    return th.status === "error" && th;
  });
  expect(app.store.events(t.id).some((e) => e.ev.t === "error" && e.ev.message.includes("machine limit reached"))).toBe(true);
  expect(app.control.getMachine(spare.id)!.teamId).toBe(SPARE_TEAM);
  // A thread on a machine the team already has still works.
  const onOwn = await call<{ thread: ThreadInfo }>(app, "POST", "/v1/threads", { agent: "echo", prompt: "Reply with exactly: ok", machineId: a.id });
  await turnEnd(onOwn.body.thread.id);

  // Restore replaces a machine, so it works at the cap.
  const snap = (await call<{ snapshot: SnapshotInfo }>(app, "POST", `/v1/machines/${a.id}/snapshot`, {})).body.snapshot;
  const restored = await call<RestoreMachineResponse>(app, "POST", `/v1/machines/${a.id}/restore`, { snapshotId: snap.id });
  expect({ status: restored.status, error: (restored.body as { error?: string }).error }).toEqual({ status: 200, error: undefined }); // a red says why
  const b = await ready(app, restored.body.machine.id);
  expect((await limits()).usage.machines).toBe(n.machines);
  expect((await call(app, "POST", `/v1/snapshots/${snap.id}/machines`, {})).status).toBe(409);
  await call(app, "DELETE", `/v1/snapshots/${snap.id}`);

  // Max running: a paused machine frees a slot; resuming past the cap is refused.
  const running = (await limits()).usage.running;
  await call(app, "PUT", "/v1/teams/local/limits", { maxMachines: null, maxRunning: running });
  expect((await call(app, "POST", "/v1/machines", {})).body.error).toContain("running machine limit reached");
  expect((await call(app, "POST", `/v1/machines/${b.id}/pause`)).status).toBe(200);
  expect((await limits()).usage.running).toBe(running - 1);
  const c = await newMachine(app, "cap-c");
  const resume = await call(app, "POST", `/v1/machines/${b.id}/resume`);
  expect(resume.status).toBe(400);
  expect(resume.body.error).toContain("running machine limit reached");
  expect(state(app, b.id)).toBe("paused");
  await call(app, "POST", `/v1/machines/${c.id}/delete`);
  expect((await call(app, "POST", `/v1/machines/${b.id}/resume`)).status).toBe(200);
  expect(state(app, b.id)).toBe("ready");

  // Two creates at once cannot both take the last slot.
  await call(app, "PUT", "/v1/teams/local/limits", { maxMachines: (await limits()).usage.machines + 1, maxRunning: null });
  const both = await Promise.all([call(app, "POST", "/v1/machines", {}), call(app, "POST", "/v1/machines", {})]);
  expect(both.filter((x) => x.status === 200)).toHaveLength(1);

  expect((await call(app, "PUT", "/v1/teams/local/limits", { maxMachines: -1 })).status).toBe(400);
  const reset = await call<LimitsResponse>(app, "PUT", "/v1/teams/local/limits", { maxMachines: null, maxRunning: null });
  expect(reset.body.caps).toEqual({ maxMachines: null, maxRunning: null });
  expect((await call(app, "POST", "/v1/machines", {})).status).toBe(200);
});

test("only an operator may change limits, and default caps come from the environment", async () => {
  const routes = feature.routes!(app.control.ctx);
  const put = routes["PUT /v1/teams/:teamId/limits"] as (req: Request, rc: { principal: unknown; url: URL }) => Promise<Response>;
  const req = Object.assign(new Request("http://x/v1/teams/t1/limits", { method: "PUT", body: JSON.stringify({ maxMachines: 1 }) }), { params: { teamId: "t1" } });
  const member = { kind: "user", userId: "u1", teamId: "t1", role: "admin" };
  expect((await put(req, { principal: member, url: new URL(req.url) })).status).toBe(403);

  const env = app.control.ctx.env as Record<string, string | undefined>;
  env.CLOUD_TS_MAX_MACHINES = "0";
  try {
    const refused = await call(app, "POST", "/v1/machines", {});
    expect(refused.body.error).toContain("machine limit reached");
  } finally {
    delete env.CLOUD_TS_MAX_MACHINES;
  }
});
