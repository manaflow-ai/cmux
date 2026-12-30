import { afterAll, beforeAll, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { newId } from "@cloud-ts/protocol";
import type { Ext, FromMachine } from "@cloud-ts/protocol";
import type { MachineLoadReport } from "@cloud-ts/protocol/ext/move";
import { AcpHost } from "../apps/machine/src/agents/acp.ts";
import { type LoadClock, LoadReport } from "../apps/machine/src/ext/move-load.ts";
import { move as machineMove, reportLoad } from "../apps/machine/src/ext/move.ts";
import type { MachineApi } from "../apps/machine/src/ext/types.ts";
import { CloudClient, CloudError } from "../packages/client/src/index.ts";
import { moveToCloud } from "../packages/client/src/move.ts";
import { loadReportOf, loadStateOf, moveFeature } from "../server/control/src/features/move.ts";
import { start } from "../server/control/src/main.ts";

// A machine that loads a moved chat's session says which step it is in, while somebody waits for it and only then:
// a packet keeps a machine awake, and one after its pause mark wakes it again.

/** Virtual time: `pass` runs the timers due on the way, as a machine that runs does; `frozen` passes with none run. */
function clockOf() {
  let now = 1_000_000;
  let timers: { at: number; f: () => void }[] = [];
  const clock: LoadClock = {
    now: () => now,
    after(ms, f) {
      const t = { at: now + ms, f };
      timers.push(t);
      return () => void (timers = timers.filter((x) => x !== t));
    },
  };
  const run = (to: number, asleep: boolean) => {
    for (;;) {
      const next = timers.filter((t) => t.at <= to).sort((a, b) => a.at - b.at)[0];
      if (!next) break;
      timers = timers.filter((t) => t !== next);
      now = asleep ? to : next.at;
      next.f();
    }
    now = to;
  };
  return { clock, now: () => now, waiting: () => timers.length, pass: (ms: number) => run(now + ms, false), frozen: (ms: number) => run(now + ms, true) };
}

function watched(reportAt: number[]) {
  const c = clockOf();
  const said: MachineLoadReport[] = [];
  const r = new LoadReport("s_1", reportAt, (b) => (said.push(b), true), undefined, c.clock);
  return { ...c, said, r };
}
const ASKED = [0, 30_000, 60_000, 115_000];

test("a load that hangs is told about at the moments asked for: the step, the time in it, the time since the harness last printed", () => {
  const { said, r, pass, now, waiting } = watched(ASKED);
  pass(4_000);
  r.step("files_unpacked");
  pass(1_000);
  const program = { lastOutputAt: null as number | null };
  r.step("program_started", program);
  pass(2_000);
  program.lastOutputAt = now();
  r.step("program_answered", program);
  r.step("load_requested");
  pass(10 * 60_000);
  expect(said).toEqual([
    { sessionId: "s_1", step: "restoring", atMs: 0, inStepMs: 0, outputAgoMs: null },
    { sessionId: "s_1", step: "load_requested", atMs: 30_000, inStepMs: 23_000, outputAgoMs: 23_000 },
    { sessionId: "s_1", step: "load_requested", atMs: 60_000, inStepMs: 53_000, outputAgoMs: 53_000 },
    { sessionId: "s_1", step: "load_requested", atMs: 115_000, inStepMs: 108_000, outputAgoMs: 108_000 },
  ]);
  expect(waiting()).toBe(0); // and never again: it is not a heartbeat
});

test("a load that ends says nothing more", () => {
  const { said, r, pass, waiting } = watched(ASKED);
  pass(6_000);
  r.end();
  pass(10 * 60_000);
  expect(said.length).toBe(1);
  expect(waiting()).toBe(0);
});

test("a machine that slept through its moments says nothing when it wakes: nobody waits any more", () => {
  const { said, pass, frozen, waiting } = watched(ASKED);
  pass(31_000);
  expect(said.length).toBe(2);
  frozen(3_600_000);
  pass(3_600_000);
  expect(said.length).toBe(2);
  expect(waiting()).toBe(0);
});

test("no asker can make it periodic: at most four, none later than two minutes, none when no moment is named", () => {
  const many = watched(Array.from({ length: 500 }, (_, i) => i * 1_000));
  many.pass(3_600_000);
  expect(many.said.length).toBe(4);
  const late = watched([121_000, 3_600_000, Number.NaN, -1]);
  late.pass(7_200_000);
  expect(late.said).toEqual([]);
  expect(watched([]).r.ended).toBe(true);
});

test("the machine that is told it is about to pause stops every report, and one without a link is dropped, not kept", async () => {
  const now: FromMachine[] = [];
  const queued: FromMachine[] = [];
  let linked = true;
  const api = { send: (m) => void queued.push(m), sendNow: (m) => linked && !!now.push(m) } as MachineApi;
  reportLoad("s_a", [0, 40, 80], api);
  reportLoad("s_b", [0, 40, 80], api);
  expect(now.map((m) => (m as Ext).type)).toEqual(["load", "load"]);
  machineMove.park!();
  machineMove.unpark?.();
  await Bun.sleep(160);
  expect(now.length).toBe(2);
  linked = false;
  reportLoad("s_c", [0, 40], api);
  await Bun.sleep(100);
  expect([now.length, queued.length]).toEqual([2, 0]);
  // Nobody waits: a request that names no moments makes no report.
  linked = true;
  expect(reportLoad("s_d", undefined, api)).toBeUndefined();
  expect(now.length).toBe(2);
});

test("the control plane keeps fixed words and whole numbers of a report, and nothing else", () => {
  const good = { sessionId: "s", step: "load_requested", atMs: 30_000.4, inStepMs: 2, outputAgoMs: null };
  expect(loadReportOf({ ...good, path: "/home/person/work", text: "hello" })).toEqual({ ...good, atMs: 30_000 } as MachineLoadReport);
  for (const bad of [null, "x", {}, { ...good, step: "/home/person" }, { ...good, atMs: "1" }, { ...good, inStepMs: -1 }, { ...good, sessionId: 7 }])
    expect(loadReportOf(bad)).toBeUndefined();
  expect(loadReportOf({ ...good, outputAgoMs: "secret" })!.outputAgoMs).toBeNull();
});

test("a failed load says whether the step hung, the machine went silent, or nothing was ever heard", () => {
  const marks = [30_000, 60_000, 115_000];
  const report = { sessionId: "s", step: "load_requested", atMs: 0, inStepMs: 9, outputAgoMs: 8 } as MachineLoadReport;
  const at = (ms: number) => ({ since: 0, marks, asked: true, last: { report, at: ms } });
  const rest = { step: "load_requested", inStepMs: 9, outputAgoMs: 8 };
  expect(loadStateOf(at(115_100), 120_000)).toEqual({ state: "reported", ...rest, saidAtMs: 115_100 });
  expect(loadStateOf(at(60_100), 120_000)).toEqual({ state: "machine_silent", ...rest, saidAtMs: 60_100 });
  expect(loadStateOf(at(5_000), 20_000).state).toBe("reported"); // failed before the first moment: nothing is missing
  expect(loadStateOf({ since: 0, marks, asked: true }, 120_000)).toEqual({ state: "no_report" });
  expect(loadStateOf({ since: 0, marks }, 120_000)).toEqual({ state: "not_asked" });
});

// ---------- end to end: the local driver's machine, and a harness whose session/load never answers ----------

let app: Awaited<ReturnType<typeof start>>;
let client: CloudClient;
const tmp = realpathSync(mkdtempSync(join(tmpdir(), "cloud-ts-load-")));
const localHome = join(tmp, "home");
const had = { acp: process.env.CLOUD_TS_CLAUDE_ACP, hang: process.env.CLOUD_TS_FAKE_HANG_LOAD, mark: process.env.CLOUD_TS_PAUSING_MARK };
const mark = join(tmp, "pausing");
const WAIT_MS = 6_000;
const lines: Record<string, unknown>[] = [];
const log = console.log;

beforeAll(async () => {
  process.env.CLOUD_TS_CLAUDE_ACP = `bun ${resolve(import.meta.dir, "fake-acp-session.ts")}`;
  process.env.CLOUD_TS_FAKE_HANG_LOAD = "1";
  process.env.CLOUD_TS_PAUSING_MARK = mark;
  console.log = (...a: unknown[]) => {
    if (typeof a[0] === "string" && a[0].includes("cloud_v2.move_load")) lines.push(JSON.parse(a[0]) as Record<string, unknown>);
    else log(...a);
  };
  const feature = moveFeature({ sweepMs: 0, startTimeoutMs: WAIT_MS, loadReportMs: [WAIT_MS - 1_500, WAIT_MS - 500] });
  app = await start({ port: 0, dataDir: join(tmp, "data"), pool: {}, warmAgents: "", idlePauseMs: 0, development: false, features: [feature] });
  client = new CloudClient({ baseUrl: app.url });
});
afterAll(() => {
  console.log = log;
  for (const [k, v] of [["CLOUD_TS_CLAUDE_ACP", had.acp], ["CLOUD_TS_FAKE_HANG_LOAD", had.hang], ["CLOUD_TS_PAUSING_MARK", had.mark]] as const) if (v === undefined) delete process.env[k]; else process.env[k] = v; // prettier-ignore
  app.stop();
  rmSync(tmp, { recursive: true, force: true });
});

/** A chat of this computer in a new repository, with one turn. */
async function localChat(name: string) {
  const repo = join(tmp, name);
  mkdirSync(repo, { recursive: true });
  const git = (...a: string[]) => expect(spawnSync("git", ["-c", "user.name=me", "-c", "user.email=me@example.invalid", ...a], { cwd: repo }).status).toBe(0);
  git("init", "-q", "-b", "main");
  writeFileSync(join(repo, "a.txt"), "a\n");
  git("add", "-A");
  git("commit", "-q", "-m", "first");
  const host = new AcpHost("claude", join(localHome, "chats"), { ...process.env, CLOUD_TS_HOME: localHome });
  const { session } = await host.start({ sessionId: newId("s"), cwd: repo }, () => {});
  await session.prompt("hello");
  const agentSessionId = session.agentSessionId!;
  session.close();
  return { cwd: repo, agent: "claude" as const, agentSessionId, title: name, home: localHome, hostId: "mac-1" };
}
const refusedBy = async (p: Promise<unknown>): Promise<CloudError> => {
  const e = await p.then(() => undefined, (x: unknown) => x);
  expect(e).toBeDefined();
  return (e instanceof CloudError ? e : (e as { cause?: unknown }).cause) as CloudError;
};

test("a move whose session never loads fails with the step it hung in, and its reports count as no use of the machine", async () => {
  const chat = await localChat("proj");
  lines.length = 0;
  const active: number[] = [];
  const see = setInterval(() => active.push(...app.control.listMachines().map((m) => m.lastActiveAt)), 50);
  const failed = await refusedBy(moveToCloud(client, chat));
  clearInterval(see);
  expect(failed.message).toContain("did not load the session in time");
  const load = failed.refusal!.details!.load as Record<string, unknown>;
  expect(load).toMatchObject({ state: "reported", step: "load_requested" });
  expect(load.outputAgoMs as number).toBeGreaterThan(0); // the harness printed once, then nothing
  expect(Object.keys(load).sort()).toEqual(["inStepMs", "outputAgoMs", "saidAtMs", "state", "step"]);
  expect(lines.map((l) => l.step)).toEqual(["restoring", "load_requested", "load_requested"]);
  // The last two came 1.5 s and 0.5 s before the end: neither moved the machine's last use, which the idle pause reads.
  expect(Math.max(...active)).toBeLessThan(Date.now() - 1_600);
}, 60_000);

test("a machine that gets its pause mark while the session loads sends no report after it", async () => {
  const chat = await localChat("proj-paused");
  lines.length = 0;
  const moving = refusedBy(moveToCloud(client, chat));
  for (const end = Date.now() + 20_000; !lines.length && Date.now() < end; ) await Bun.sleep(10);
  expect(lines.map((l) => l.step)).toEqual(["restoring"]);
  writeFileSync(mark, ""); // what the platform does just before it pauses a machine
  await moving;
  await Bun.sleep(1_500); // past every moment that was asked for
  expect(lines.map((l) => l.step)).toEqual(["restoring"]);
}, 60_000);
