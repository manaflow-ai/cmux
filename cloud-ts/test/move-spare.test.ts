import { afterEach, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { mkdirSync, realpathSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { newId } from "@cloud-ts/protocol";
import { AcpHost } from "../apps/machine/src/agents/acp.ts";
import { CloudClient } from "../packages/client/src/index.ts";
import { moveToCloud, readyForMove } from "../packages/client/src/move.ts";
import { applySnapshot, makeBundle, snapshot } from "../packages/client/src/move-git.ts";
import { LocalDriver } from "../server/control/src/drivers/local.ts";
import type { Feature } from "../server/control/src/features/types.ts";
import { moveFeature } from "../server/control/src/features/move.ts";
import { start } from "../server/control/src/main.ts";
import { Refused } from "../server/control/src/refusal.ts";
import { removeDir, tempDir } from "./tmp.ts";

// Which machine a move's readiness step asks (`POST /v1/move/chats/:id/ready`): the one a start would take. The local
// driver's machines are real agents; a machine is made slowly here, as a real one is, and the makes are counted.

const MAKE_MS = 1500;
let stop: (() => void) | undefined;
afterEach(() => stop?.());

class SlowDriver extends LocalDriver {
  makes = 0;
  /** The next makes fail, as a provider's limit fails them. */
  broken = false;
  /** The next makes answer, and no agent ever dials in from them. */
  mute = 0;
  override async create(o: Parameters<LocalDriver["create"]>[0]) {
    this.makes++;
    await Bun.sleep(MAKE_MS);
    if (this.broken) {
      this.broken = false;
      throw new Error("provider limit");
    }
    if (this.mute > 0) {
      this.mute--;
      return { providerId: `mute-${this.makes}` };
    }
    return super.create(o);
  }
}

async function plane(pool: { sm?: number }, features: Feature[] = [], spareHoldMs?: number, mute = 0) {
  const dataDir = realpathSync(tempDir("move-spare"));
  const kept = process.env.CLOUD_TS_CLAUDE_ACP;
  process.env.CLOUD_TS_CLAUDE_ACP = `bun ${resolve(import.meta.dir, "fake-acp-session.ts")}`;
  const driver = new SlowDriver(join(dataDir, "machines"));
  driver.mute = mute;
  // A silent machine is given up a hundred times sooner here than in use.
  const spareClock = { now: Date.now, after: (ms: number, fn: () => void) => ((t) => () => clearTimeout(t))(setTimeout(fn, ms / (mute ? 100 : 1))) };
  const app = await start({ port: 0, dataDir, pool, warmAgents: "", idlePauseMs: 0, development: false, driver: () => driver, spareHoldMs, spareClock, features: [moveFeature({ sweepMs: 0, ...(mute ? { readyMs: 500 } : {}) }), ...features] });
  stop = () => {
    app.stop();
    if (kept === undefined) delete process.env.CLOUD_TS_CLAUDE_ACP;
    else process.env.CLOUD_TS_CLAUDE_ACP = kept;
    removeDir(dataDir);
    stop = undefined;
  };
  const client = new CloudClient({ baseUrl: app.url });
  const home = join(dataDir, "home");
  /** A chat on "this computer", with a folder and a turn, that can be asked about and moved. */
  const chat = async (name: string) => {
    const cwd = join(dataDir, name);
    makeRepo(cwd);
    const host = new AcpHost("claude", join(home, "chats"), { ...process.env, CLOUD_TS_HOME: home });
    const { session } = await host.start({ sessionId: newId("s"), cwd }, () => {});
    await session.prompt("hello");
    await session.close();
    const s = { cwd, agent: "claude" as const, agentSessionId: session.agentSessionId!, title: name };
    /** `signal`: whoever asks goes away. */
    const asking = (signal?: AbortSignal) => (signal ? new CloudClient({ ...client.o, fetch: ((u: string, i?: RequestInit) => fetch(u, { ...i, signal })) as typeof fetch }) : client);
    return { ready: (signal?: AbortSignal) => readyForMove(asking(signal), s), move: async (machineId: string) => (await moveToCloud(client, s, { home, machineId })).thread! };
  };
  const ready = () => readyForMove(client, { cwd: dataDir, agent: "claude", agentSessionId: newId("s"), title: "move" });
  const pooled = () => app.control.listMachines(null).find((m) => m.pooled);
  const linkedSpare = () => until(() => pooled() && app.control.isLinked(pooled()!.id) && pooled());
  /** The machine and path a chat started here, not moved, gets. */
  const other = async () => {
    const t = app.control.createThread({ agent: "echo" }, null);
    await until(() => t.marks.path && t.machineId);
    return { machineId: t.machineId!, path: t.marks.path! };
  };
  return { app, driver, ready, pooled, linkedSpare, chat, other };
}

function makeRepo(cwd: string) {
  mkdirSync(cwd, { recursive: true });
  const git = (...a: string[]) => {
    const r = spawnSync("git", ["-c", "user.name=t", "-c", "user.email=t@example.com", ...a], { cwd, encoding: "utf8" });
    expect(r.status).toBe(0);
    return r.stdout;
  };
  git("init", "-q", "-b", "main");
  writeFileSync(join(cwd, "a.txt"), "one\n");
  git("add", ".");
  git("commit", "-qm", "one");
  writeFileSync(join(cwd, "a.txt"), "two, not committed\n");
  return git;
}

async function until<T>(f: () => T | undefined | false | null, ms = 20_000): Promise<T> {
  for (const end = Date.now() + ms; ; await Bun.sleep(5)) {
    const v = f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
  }
}

test("a move takes the waiting spare, no machine is made for it, and its chat's start still says it did", async () => {
  const { app, chat, linkedSpare } = await plane({ sm: 1 });
  const c = await chat("one");
  const spare = await linkedSpare();
  const t0 = performance.now();
  const r = await c.ready();
  console.log(`ready with a spare waiting: ${Math.round(performance.now() - t0)} ms (a machine takes ${MAKE_MS} ms to make)`);
  expect(r.machineId).toBe(spare.id);
  // No machine was made for the move: every one there is a spare, the held one too until the chat starts.
  expect(app.control.listMachines(null).filter((m) => !m.pooled)).toEqual([]);
  expect(JSON.stringify(app.control.listMachines(null))).not.toContain("held");
  const t = await c.move(r.machineId);
  expect(t).toMatchObject({ machineId: spare.id });
  // The host hands a spare over to its person (plan, meter) at the start of a chat whose path is `pool`.
  expect(app.control.getThread(t.id)!.marks.path).toBe("pool");
  expect(app.control.getMachine(spare.id)!.pooled).toBe(false);
}, 60_000);

test("asked twice, at once or one after the other, a chat gets one machine: a spare, or its own", async () => {
  const a = await plane({ sm: 2 });
  await until(() => a.app.control.listMachines(null).filter((m) => m.pooled && a.app.control.isLinked(m.id)).length === 2);
  const c = await a.chat("twice");
  const [x, y] = await Promise.all([c.ready(), c.ready()]);
  expect(y.machineId).toBe(x.machineId);
  expect((await c.ready()).machineId).toBe(x.machineId);
  // The second spare is still anybody's.
  const o = await a.other();
  expect(o.path).toBe("pool");
  expect(o.machineId).not.toBe(x.machineId);
  stop!();

  const b = await plane({});
  const d = await b.chat("own");
  const own = await d.ready();
  expect((await d.ready()).machineId).toBe(own.machineId);
  expect(b.driver.makes).toBe(1);
  expect((await d.move(own.machineId)).machineId).toBe(own.machineId);
}, 90_000);

test("a move that does not follow gives its spare back: held for a while, then any start takes it", async () => {
  const { app, chat, linkedSpare, other } = await plane({ sm: 1 }, [], 4000);
  const c = await chat("left");
  const spare = await linkedSpare();
  expect((await c.ready()).machineId).toBe(spare.id);
  // While it is held another start does not get it.
  expect((await other()).machineId).not.toBe(spare.id);
  await Bun.sleep(4200);
  expect(await other()).toEqual({ machineId: spare.id, path: "pool" });
  // The person comes back to the move after all: it starts, and not on the machine that is another chat's now.
  const t = await c.move(spare.id);
  expect(t.machineId).not.toBe(spare.id);
  expect(app.control.getThread(t.id)!.status).not.toBe("error");
}, 90_000);

test("a start that is refused takes no spare, and one that fails on its machine is tried again there: one machine", async () => {
  // A limit reached between the readiness step and the start, asked where any start is asked.
  let limit = false;
  const cap: Feature = {
    name: "test-cap",
    async placeThread(req) {
      expect(req.machineId).toBeUndefined(); // a start that names a machine is not asked for room for a new one
      if (limit) throw new Error("machine limit reached (1 of 1)");
      return null;
    },
  };
  const { app, chat, linkedSpare, pooled } = await plane({ sm: 1 }, [cap]);
  const c = await chat("again");
  const spare = await linkedSpare();
  const taken = () => app.control.listMachines(null).filter((m) => !m.pooled).map((m) => m.id);
  expect((await c.ready()).machineId).toBe(spare.id);
  limit = true;
  await expect(c.move(spare.id)).rejects.toThrow("machine limit reached");
  expect(taken()).toEqual([]);
  expect(pooled()!.id).toBe(spare.id);
  await expect(c.ready()).rejects.toThrow("machine limit reached");
  limit = false;

  // Taken, and then the machine does not answer.
  expect((await c.ready()).machineId).toBe(spare.id);
  const ask = app.control.ctx.requestMachine;
  app.control.ctx.requestMachine = (async () => Promise.reject(new Error("the machine did not answer"))) as never;
  const silent = await c.move(spare.id).then(() => null, (e) => e); // prettier-ignore
  expect(silent.message).toContain("the machine did not answer");
  // It names the machine it leaves behind: the move's own check could not, and one stayed on for hours a day.
  // And that nothing was ever heard of the load there (move-load-report.test.ts).
  expect(silent.refusal?.details).toEqual({ machineId: spare.id, load: { state: "no_report" } });
  app.control.ctx.requestMachine = ask;
  expect(taken()).toEqual([spare.id]);
  expect((await c.ready()).machineId).toBe(spare.id);
  expect(await c.move(spare.id)).toMatchObject({ machineId: spare.id });
  expect(taken()).toEqual([spare.id]);
  // The start that got no machine left no chat behind.
  expect(app.control.listThreads().filter((t) => t.status === "error")).toEqual([]);
}, 90_000);

test("a readiness step that fails gives its spare back at once", async () => {
  const { app, chat, linkedSpare, other } = await plane({ sm: 1 });
  const c = await chat("no");
  const spare = await linkedSpare();
  const ask = app.control.ctx.requestMachine;
  app.control.ctx.requestMachine = (async () => ({ ok: false, code: "harness_unavailable", message: "not installed" })) as never;
  await expect(c.ready()).rejects.toThrow("not installed");
  app.control.ctx.requestMachine = (async () => Promise.reject(new Error("no answer"))) as never;
  await expect(c.ready()).rejects.toThrow("did not answer");
  app.control.ctx.requestMachine = ask;
  expect(await other()).toEqual({ machineId: spare.id, path: "pool" });
}, 60_000);

test("with no spare a move gets a machine of its own, and one whose spare was never made does too", async () => {
  const none = await plane({});
  const own = await none.ready();
  expect(none.driver.makes).toBe(1);
  expect(none.app.control.getMachine(own.machineId)!.pooled).toBe(false);
  stop!();

  const { app, driver, ready, pooled } = await plane({ sm: 1 });
  driver.broken = true;
  const making = await until(() => pooled());
  const r = await ready(); // asked while the spare is being made, which then fails
  expect(r.machineId).not.toBe(making.id);
  expect(app.control.getMachine(r.machineId)!.state).not.toBe("deleted");
}, 60_000);

test("a feature's missing model login does not end a move's readiness; its limit does", async () => {
  let no: Error = new Refused("cloud_setup_required", "no login reaches a machine");
  const gate: Feature = {
    name: "test-gate",
    async placeThread() {
      throw no;
    },
  };
  const { app, driver, ready, pooled } = await plane({ sm: 1 }, [gate]);
  const spare = await until(() => pooled() && app.control.isLinked(pooled()!.id) && pooled());
  // The move brings the person's login with the start that follows, which asks again.
  expect((await ready()).machineId).toBe(spare.id);
  await until(() => pooled() && app.control.isLinked(pooled()!.id));
  const makes = driver.makes;
  no = new Error("machine limit reached (1 of 1)");
  await expect(ready()).rejects.toThrow("machine limit reached");
  expect(driver.makes).toBe(makes);
  expect(pooled()).toBeTruthy(); // the spare was not taken
}, 60_000);

test("a move and a checkpoint of the same folder at once both write a whole bundle", async () => {
  const dir = tempDir("move-spare-git");
  try {
    const repo = join(dir, "repo");
    const git = makeRepo(repo);
    const s = await snapshot(repo);
    // git says each change of a ref to this hook. Two written at once share the refs, and the first to end deletes
    // those the other is about to read ("ambiguous argument"): each must be gone before the next one's is written.
    const log = join(dir, "refs.log");
    writeFileSync(join(repo, ".git/hooks/reference-transaction"), `#!/bin/sh\n[ "$1" = committed ] && cat >> "${log}"\nexit 0\n`, { mode: 0o755 });
    const made = await Promise.all([0, 1, 2, 3].map((i) => makeBundle(s, [], join(dir, `${i}.bundle`))));
    for (const [i, path] of made.entries()) {
      const copy = join(dir, `copy-${i}`);
      await applySnapshot(copy, { ...s, bundle: null }, path);
      expect(await Bun.file(join(copy, "a.txt")).text()).toBe("two, not committed\n");
    }
    expect(git("for-each-ref", "refs/cmux/move/out")).toBe("");
    const heads = (await Bun.file(log).text()).split("\n").filter((l) => l.endsWith(" refs/cmux/move/out/head"));
    const written = heads.map((l) => !/^0+$/.test(l.split(" ")[1]!));
    expect(written.filter(Boolean)).toHaveLength(4);
    expect(written.some((w, i) => w && written[i + 1])).toBe(false);
  } finally {
    removeDir(dir);
  }
}, 60_000);

test("a machine that never connected has a minute to say it is ready, one that did has 15 s", async () => {
  const { app, chat } = await plane({});
  const c = await chat("new");
  const asked: [string, number][] = [];
  let answer: () => Promise<unknown> = async () => ({ ok: true, agent: "claude", cwd: "/" });
  app.control.ctx.requestMachine = (async (id: string, _ns: string, type: string, _body: unknown, ms: number) => {
    asked.push([`${type} ${app.control.getMachine(id)!.state}`, ms]);
    return answer();
  }) as never;
  const { machineId } = await c.ready();
  await until(() => app.control.isLinked(machineId));
  // The same machine, asked again: it is connected now, so silence is its answer after 15 s.
  answer = () => Promise.reject(new Error("move/ready timed out"));
  const no = await c.ready().then(() => null, (e) => e); // prettier-ignore
  expect(asked).toEqual([["ready booting", 60_000], ["ready ready", 15_000]]); // prettier-ignore
  expect(no.refusal.details).toEqual({ cause: "move/ready timed out", machineId });
}, 60_000);

test("a move whose spare never connects goes on to another machine", async () => {
  const { app, chat, pooled } = await plane({ sm: 1 }, [], undefined, 1);
  const c = await chat("one");
  const silent = await until(() => pooled()?.state === "booting" && pooled());
  const r = await c.ready();
  expect(r.machineId).not.toBe(silent.id);
  expect(await c.move(r.machineId)).toMatchObject({ machineId: r.machineId });
  expect(app.control.getMachine(r.machineId)!.pooled).toBe(false);
}, 60_000);

test("a move given up while its machine is made finds that machine at the next try", async () => {
  const { app, driver, chat, pooled } = await plane({ sm: 1 }, [], undefined, 1);
  const c = await chat("one");
  const silent = await until(() => pooled()?.state === "booting" && pooled());
  const gone = new AbortController();
  const first = c.ready(gone.signal).catch((e: Error) => e);
  await until(() => app.control.listMachines(null).some((m) => !m.pooled));
  gone.abort();
  expect(await first).toBeInstanceOf(Error);
  const own = app.control.listMachines(null).find((m) => !m.pooled)!;
  expect(own.id).not.toBe(silent.id);
  const r = await c.ready();
  expect(r.machineId).toBe(own.id);
  expect(app.control.listMachines(null).filter((m) => !m.pooled)).toHaveLength(1);
  expect(await c.move(r.machineId)).toMatchObject({ machineId: own.id });
}, 60_000);

test("no machine connects: the move says so in words, and the chat keeps none of them", async () => {
  const { app, chat, pooled } = await plane({ sm: 1 }, [], undefined, 2);
  const c = await chat("one");
  const silent = await until(() => pooled()?.state === "booting" && pooled());
  const e = await c.ready().then(
    () => undefined,
    (x: Error) => x,
  );
  expect(e?.message).toContain("Your Cloud machine did not answer. This chat stays on your computer. Try again in a moment.");
  // The machine made for it is gone, and so is the spare: the pool has a fresh one, and the next try takes it.
  expect(app.control.listMachines(null).filter((m) => !m.pooled)).toEqual([]);
  expect(app.control.getMachine(silent.id)).toBeUndefined();
  const fresh = await until(() => pooled()?.state === "ready" && pooled());
  const r = await c.ready();
  expect(r.machineId).toBe(fresh.id);
  expect(await c.move(r.machineId)).toMatchObject({ machineId: r.machineId });
}, 60_000);
