import { afterAll, beforeAll, expect, test } from "bun:test";
import type { MachineSize, ThreadInfo } from "@cloud-ts/protocol";
import { LocalDriver } from "../server/control/src/drivers/local.ts";
import type { MachineBoot } from "../server/control/src/drivers/types.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// A chat may take a spare that is still being made (a standby asked for seconds before the send). When that
// spare's create then failed, nothing told the chat: it waited for the agent of a machine that would never exist
// (a hosted backend's start watchdog ended it two minutes later). Now the chat makes its own machine. And a spare
// that was paused is never handed to a chat: only one that dials in again is.

/** The local driver, with a create that can be held and then refused. */
class HeldDriver extends LocalDriver {
  hold?: Promise<void>;
  override async create(opts: { size: MachineSize; boot: MachineBoot; snapshot?: string }) {
    const hold = this.hold;
    this.hold = undefined;
    if (hold) {
      await hold;
      throw new Error("cloud_machine_limit: no room");
    }
    return super.create(opts);
  }
}

type App = Awaited<ReturnType<typeof start>>;
let app: App;
let driver: HeldDriver;
const dir = tempDir("pool-not-made");

beforeAll(async () => {
  app = await start({
    port: 0,
    dataDir: dir,
    pool: {},
    warmAgents: "",
    idlePauseMs: 0,
    development: false,
    driver: (dataDir: string) => (driver = new HeldDriver(`${dataDir}/machines`)),
    env: { ...process.env, CLOUD_TS_WARM: "", CLOUD_TS_API_TOKEN: undefined },
  });
});
afterAll(() => {
  app.stop();
  removeDir(dir);
});

async function until<T>(f: () => T | undefined | false | null, ms = 20_000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
    await Bun.sleep(10);
  }
}

const startThread = async () => {
  const r = await fetch(`${app.url}/v1/threads`, { method: "POST", body: JSON.stringify({ agent: "echo", prompt: "Reply with exactly: ok" }) });
  return ((await r.json()) as { thread: ThreadInfo }).thread;
};
const turnEnd = (id: string) => until(() => (app.control.getThread(id)?.marks.turn_end !== undefined ? app.control.getThread(id) : undefined));

test("a chat that took a spare whose making then failed makes its own machine and answers", async () => {
  let fail!: () => void;
  driver.hold = new Promise<void>((r) => (fail = r));
  const spare = app.control.createMachine({ size: "sm", pooled: true, name: "standby-sm" });
  spare.catch(() => {});
  const made = await until(() => app.control.listMachines(null).find((m) => m.pooled));

  const t = await startThread();
  // It took the spare, which is still being made.
  await until(() => app.control.getThread(t.id)?.machineId === made.id);
  expect(app.control.getThread(t.id)!.marks.path).toBe("pool");

  fail();
  await expect(spare).rejects.toThrow("cloud_machine_limit");
  const done = await turnEnd(t.id);
  expect(done!.status).not.toBe("error");
  expect(done!.marks.path).toBe("cold");
  expect(done!.machineId).not.toBe(made.id);
  expect(app.control.getMachine(done!.machineId!)!.pooled).toBe(false);
  const text = app.store
    .events(t.id)
    .filter((e) => e.ev.t === "text")
    .map((e) => (e.ev as { text: string }).text)
    .join("");
  expect(text).toBe("ok");
});

test("a paused spare is not handed to a chat; woken and dialed in again, it is", async () => {
  const spare = await app.control.createMachine({ size: "sm", pooled: true, name: "standby-sm" });
  await until(() => app.control.isLinked(spare.id));
  await app.control.pauseMachine(spare.id);
  expect(app.control.getMachine(spare.id)!.state).toBe("paused");

  const cold = await turnEnd((await startThread()).id);
  expect(cold!.marks.path).toBe("cold");
  expect(cold!.machineId).not.toBe(spare.id);
  expect(app.control.getMachine(spare.id)).toMatchObject({ pooled: true, state: "paused" });

  await app.control.resumeMachine(spare.id);
  await until(() => app.control.isLinked(spare.id) && app.control.getMachine(spare.id)!.state === "ready");
  const warm = await turnEnd((await startThread()).id);
  expect(warm!.marks.path).toBe("pool");
  expect(warm!.machineId).toBe(spare.id);
});
