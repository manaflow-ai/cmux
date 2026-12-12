import { afterAll, beforeAll, expect, test } from "bun:test";
import { writeFileSync } from "node:fs";
import type { MachineInfo } from "@cloud-ts/protocol";
import { LocalDriver } from "../server/control/src/drivers/local.ts";
import type { MachineBoot } from "../server/control/src/drivers/types.ts";
import { pauseMarkWatch } from "../apps/machine/src/boot.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// A provider that pauses a machine by itself and says nothing: the machine's socket stays open and nothing
// answers on it. Whatever the control plane sent on that link (a session's start, a prompt, a command) waited
// for ever. With `pausesIdle`, a quiet link is asked first and a machine that does not answer is woken.

/** The local driver, as a provider that pauses unasked would be: it counts its wakes. */
class SleepyDriver extends LocalDriver {
  override readonly capabilities = { pause: true, snapshot: true, resize: true, exec: false, pausesIdle: true };
  resumes = 0;
  /** The next wake is refused, as a provider that did not say in time refuses it. */
  refuseNext = false;
  override async resume(providerId: string, boot: MachineBoot) {
    this.resumes++;
    if (this.refuseNext) {
      this.refuseNext = false;
      throw new Error("mutation.indeterminate: still pending");
    }
    return super.resume(providerId, boot);
  }
}

type App = Awaited<ReturnType<typeof start>>;
let app: App;
let driver: SleepyDriver;
const dir = tempDir("link-probe");
// The platform's pausing mark, where this test's machines (processes of this computer) look for it.
const mark = `${dir}/cmux-pausing`;
process.env.CLOUD_TS_PAUSING_MARK = mark;

beforeAll(async () => {
  app = await start({
    port: 0,
    dataDir: dir,
    pool: {},
    warmAgents: "",
    idlePauseMs: 0,
    development: false,
    driver: (dataDir: string) => (driver = new SleepyDriver(`${dataDir}/machines`)),
    // No pings of the plane's own (an edge object's has none): only the probe finds a paused machine.
    env: { ...process.env, CLOUD_TS_WARM: "", CLOUD_TS_API_TOKEN: undefined, CLOUD_TS_LINK_PING_MS: "0", CLOUD_TS_LINK_QUIET_MS: "200", CLOUD_TS_LINK_PROBE_MS: "400" },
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

async function machine(): Promise<MachineInfo> {
  const r = await fetch(`${app.url}/v1/machines`, { method: "POST", body: "{}" });
  const { machine } = (await r.json()) as { machine: MachineInfo };
  return until(() => {
    const m = app.control.getMachine(machine.id);
    return m?.state === "ready" && app.control.isLinked(m.id) ? m : undefined;
  });
}

const providerOf = (id: string) => app.control.providerId(id)!;

test("a machine its provider paused unasked is woken by the next request that needs it", async () => {
  const m = await machine();
  expect((await app.control.exec(m.id, ["echo", "one"])).stdout.trim()).toBe("one");
  expect(driver.resumes).toBe(0);

  // The provider pauses it; the plane is told nothing and still holds the link.
  await driver.pause(providerOf(m.id));
  await Bun.sleep(300);
  expect(app.control.getMachine(m.id)!.state).toBe("ready");
  expect(app.control.isLinked(m.id)).toBe(true);

  const started = Date.now();
  const r = await app.control.exec(m.id, ["echo", "two"]);
  expect(r.stdout.trim()).toBe("two");
  expect(driver.resumes).toBe(1);
  expect(Date.now() - started).toBeLessThan(15_000);
});

// The platform writes its pausing mark before it pauses: the agent closes its link for it (so nothing sent on the
// link wakes the frozen machine), and the plane, holding no link, wakes the machine for the request that needs it.
test("a machine that closed its link for its provider's pause is woken by the next request that needs it", async () => {
  const m = await machine();
  const before = driver.resumes;
  writeFileSync(mark, String(Date.now()));
  await until(() => !app.control.isLinked(m.id), 5_000);
  await driver.pause(providerOf(m.id));
  await Bun.sleep(700);
  expect(app.control.getMachine(m.id)!.state).toBe("ready");
  expect(app.control.isLinked(m.id)).toBe(false);

  const started = Date.now();
  const [a, b] = await Promise.all([app.control.exec(m.id, ["echo", "three"]), app.control.exec(m.id, ["echo", "four"])]);
  expect([a.stdout.trim(), b.stdout.trim()]).toEqual(["three", "four"]);
  // Two requests, one wake.
  expect(driver.resumes).toBe(before + 1);
  expect(Date.now() - started).toBeLessThan(15_000);
});

test("a wake the provider refused leaves the machine paused, and the next request asks again", async () => {
  const m = await machine();
  await app.control.pauseMachine(m.id);
  expect(app.control.getMachine(m.id)!.state).toBe("paused");
  driver.refuseNext = true;
  await expect(app.control.resumeMachine(m.id)).rejects.toThrow("mutation.indeterminate");
  expect(app.control.getMachine(m.id)!.state).toBe("paused");
  await app.control.resumeMachine(m.id);
  expect(app.control.getMachine(m.id)!.state).toBe("ready");
  expect((await app.control.exec(m.id, ["echo", "five"])).stdout.trim()).toBe("five");
});

test("the pausing mark: only a pause asked for since the watch began, and only while it is new", () => {
  const fresh = pauseMarkWatch(1_000);
  // The mark as it was, and no mark at all: no pause.
  expect(fresh(1_000, 1_100)).toBe(false);
  expect(fresh(null, 1_100)).toBe(false);
  // Written again: a pause, once.
  expect(fresh(5_000, 5_050)).toBe(true);
  expect(fresh(5_000, 5_300)).toBe(false);
  // First seen long after it was written (the machine was frozen in between): that pause has come and gone.
  expect(fresh(9_000, 60_000)).toBe(false);
  expect(fresh(9_000, 60_100)).toBe(false);
  // No mark when the watch began: the first one written is a pause.
  expect(pauseMarkWatch(null)(2_000, 2_010)).toBe(true);
});

test("a quiet machine that is awake answers the question and is not woken; two requests ask once", async () => {
  const m = await machine();
  await Bun.sleep(300);
  const before = driver.resumes;
  const [a, b] = await Promise.all([app.control.exec(m.id, ["echo", "a"]), app.control.exec(m.id, ["echo", "b"])]);
  expect([a.stdout.trim(), b.stdout.trim()]).toEqual(["a", "b"]);
  expect(driver.resumes).toBe(before);
});

test("a driver that does not pause by itself is never asked", async () => {
  const plain = await start({
    port: 0,
    dataDir: tempDir("link-probe-plain"),
    pool: {},
    warmAgents: "",
    idlePauseMs: 0,
    development: false,
    env: { ...process.env, CLOUD_TS_WARM: "", CLOUD_TS_API_TOKEN: undefined, CLOUD_TS_LINK_PING_MS: "0", CLOUD_TS_LINK_QUIET_MS: "1" },
  });
  try {
    const r = await fetch(`${plain.url}/v1/machines`, { method: "POST", body: "{}" });
    const { machine: made } = (await r.json()) as { machine: MachineInfo };
    await until(() => plain.control.isLinked(made.id));
    const link = await plain.control.waitLink(made.id);
    await Bun.sleep(20);
    // The same link at once, with no question on it.
    expect(await plain.control.waitLink(made.id)).toBe(link);
  } finally {
    plain.stop();
  }
});

test("keys typed into an open terminal wake a machine its provider paused under it", async () => {
  const m = await machine();
  let out = "";
  const sub = { principal: { kind: "open" as const }, send: (msg: { op: string; data?: string }) => void (msg.op === "term.data" && (out += Buffer.from(msg.data!, "base64").toString())) };
  await app.control.termOpen(m.id, "t_keys", 80, 24, sub as never);
  const type = (text: string) => app.control.termInput("t_keys", Buffer.from(text).toString("base64"));
  type("echo o''ne\n");
  await until(() => out.includes("one"));
  const before = driver.resumes;

  await driver.pause(providerOf(m.id));
  await Bun.sleep(300);
  // Three keys in a row: one wake, and they arrive in order.
  type("echo t''");
  type("w''");
  type("o\n");
  await until(() => out.includes("two"));
  expect(driver.resumes).toBe(before + 1);
  app.control.termClose("t_keys");
});
