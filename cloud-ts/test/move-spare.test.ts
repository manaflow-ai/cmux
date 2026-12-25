import { afterEach, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { newId } from "@cloud-ts/protocol";
import { CloudClient } from "../packages/client/src/index.ts";
import { readyForMove } from "../packages/client/src/move.ts";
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
  override async create(o: Parameters<LocalDriver["create"]>[0]) {
    this.makes++;
    await Bun.sleep(MAKE_MS);
    if (this.broken) {
      this.broken = false;
      throw new Error("provider limit");
    }
    return super.create(o);
  }
}

async function plane(pool: { sm?: number }, features: Feature[] = []) {
  const dataDir = tempDir("move-spare");
  const driver = new SlowDriver(join(dataDir, "machines"));
  const app = await start({ port: 0, dataDir, pool, warmAgents: "", idlePauseMs: 0, development: false, driver: () => driver, features: [moveFeature({ sweepMs: 0 }), ...features] });
  stop = () => {
    app.stop();
    removeDir(dataDir);
    stop = undefined;
  };
  const client = new CloudClient({ baseUrl: app.url });
  const ready = () => readyForMove(client, { cwd: dataDir, agent: "claude", agentSessionId: newId("s"), title: "move" });
  const pooled = () => app.control.listMachines(null).find((m) => m.pooled);
  return { app, driver, ready, pooled };
}

async function until<T>(f: () => T | undefined | false | null, ms = 20_000): Promise<T> {
  for (const end = Date.now() + ms; ; await Bun.sleep(5)) {
    const v = f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
  }
}

test("a move takes the waiting spare, and its chat's start still says it did", async () => {
  const { app, ready, pooled } = await plane({ sm: 1 });
  const spare = await until(() => pooled() && app.control.isLinked(pooled()!.id) && pooled());
  const t0 = performance.now();
  const r = await ready();
  const ms = Math.round(performance.now() - t0);
  console.log(`ready with a spare waiting: ${ms} ms (a machine takes ${MAKE_MS} ms to make)`);
  expect(r.machineId).toBe(spare.id);
  // No machine was made for the move: the only one that is not a spare is the one it was given.
  expect(app.control.listMachines(null).filter((m) => !m.pooled).map((m) => m.id)).toEqual([spare.id]);
  expect(app.control.getMachine(spare.id)!.pooled).toBe(false); // nobody else takes it
  // The host hands a spare over to its person (plan, meter) at the start of a chat whose path is `pool`: once.
  const path = async () => {
    const t = app.control.createThread({ agent: "echo", machineId: spare.id }, null);
    await until(() => t.marks.path);
    return t.marks.path;
  };
  expect(await path()).toBe("pool");
  expect(await path()).toBe("warm");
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
    mkdirSync(repo);
    const git = (...a: string[]) => {
      const r = spawnSync("git", ["-c", "user.name=t", "-c", "user.email=t@example.com", ...a], { cwd: repo, encoding: "utf8" });
      expect(r.status).toBe(0);
      return r.stdout;
    };
    git("init", "-q", "-b", "main");
    writeFileSync(join(repo, "a.txt"), "one\n");
    git("add", ".");
    git("commit", "-qm", "one");
    writeFileSync(join(repo, "a.txt"), "two\n");
    const s = await snapshot(repo);
    // git says each change of a ref to this hook. Two written at once share the refs, and the first to end deletes
    // those the other is about to read ("ambiguous argument"): each must be gone before the next one's is written.
    const log = join(dir, "refs.log");
    writeFileSync(join(repo, ".git/hooks/reference-transaction"), `#!/bin/sh\n[ "$1" = committed ] && cat >> "${log}"\nexit 0\n`, { mode: 0o755 });
    const made = await Promise.all([0, 1, 2, 3].map((i) => makeBundle(s, [], join(dir, `${i}.bundle`))));
    for (const [i, path] of made.entries()) {
      const copy = join(dir, `copy-${i}`);
      await applySnapshot(copy, { ...s, bundle: null }, path);
      expect(await Bun.file(join(copy, "a.txt")).text()).toBe("two\n");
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
