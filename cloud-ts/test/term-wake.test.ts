import { afterAll, beforeAll, expect, test } from "bun:test";
import type { FromControl, MachineInfo, ToMachine } from "@cloud-ts/protocol";
import { LocalDriver } from "../server/control/src/drivers/local.ts";
import type { MachineBoot } from "../server/control/src/drivers/types.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// A terminal open on a machine its provider paused unasked: the machine's socket stays open and answers nothing,
// so what was typed went into it and was lost, with no echo and no error. Typed input now asks a quiet link first,
// as a prompt does, wakes a machine that does not answer, and is delivered in the order it was typed.

/** The local driver, as a provider that pauses unasked would be: it counts its wakes. */
class SleepyDriver extends LocalDriver {
  override readonly capabilities = { pause: true, snapshot: true, resize: true, exec: false, pausesIdle: true };
  resumes = 0;
  override async resume(providerId: string, boot: MachineBoot) {
    this.resumes++;
    return super.resume(providerId, boot);
  }
}

type App = Awaited<ReturnType<typeof start>>;
let app: App;
let driver: SleepyDriver;
const dir = tempDir("term-wake");
const QUIET = 300;
const CAP = 400;
const lines: string[] = [];
/** Everything the plane sent to a machine, with which of its links (in dial order) it went on. */
const sent: { link: number; msg: ToMachine }[] = [];

/** Records what goes out on every machine link made from now on. */
function record(a: App) {
  const open = a.control.onMachineOpen.bind(a.control);
  let n = 0;
  a.control.onMachineOpen = (id, send, ...rest) => {
    const link = ++n;
    return open(
      id,
      (msg) => {
        sent.push({ link, msg });
        send(msg);
      },
      ...rest,
    );
  };
}

beforeAll(async () => {
  app = await start({
    port: 0,
    dataDir: dir,
    pool: {},
    warmAgents: "",
    idlePauseMs: 0,
    development: false,
    driver: (dataDir: string) => (driver = new SleepyDriver(`${dataDir}/machines`)),
    log: (line) => lines.push(line),
    // No pings of the plane's own (an edge object's has none): only the probe finds a paused machine.
    env: {
      ...process.env,
      CLOUD_TS_WARM: "",
      CLOUD_TS_API_TOKEN: undefined,
      CLOUD_TS_LINK_PING_MS: "0",
      CLOUD_TS_LINK_QUIET_MS: String(QUIET),
      CLOUD_TS_LINK_PROBE_MS: "400",
      CLOUD_TS_TERM_QUEUE_BYTES: String(CAP),
    },
  });
  record(app);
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
    await Bun.sleep(5);
  }
}

async function machine(a: App = app): Promise<MachineInfo> {
  const r = await fetch(`${a.url}/v1/machines`, { method: "POST", body: "{}" });
  const { machine } = (await r.json()) as { machine: MachineInfo };
  return until(() => {
    const m = a.control.getMachine(machine.id);
    return m?.state === "ready" && a.control.isLinked(m.id) ? m : undefined;
  });
}

const b64 = (s: string) => Buffer.from(s).toString("base64");
let terms = 0;

/** A terminal open on a machine, its shell answering: what it printed, and what the plane sent the machine for it. */
async function terminal(machineId: string, a: App = app) {
  const termId = `tw-${++terms}`;
  const t = {
    termId,
    out: "",
    errors: [] as string[],
    type: (s: string) => a.control.termInput(termId, b64(s)),
    /** What went to the machine for this terminal from `from` on: "link:op" or "link:input text". */
    wire: (from = 0) =>
      sent
        .slice(from)
        .filter((s) => "termId" in s.msg && s.msg.termId === termId)
        .map((s) => `${s.link}:${s.msg.op === "term.input" ? Buffer.from(s.msg.data, "base64").toString() : s.msg.op}`),
  };
  await a.control.termOpen(machineId, termId, 200, 24, {
    principal: null,
    send: (m: FromControl) => {
      if (m.op === "term.data") t.out += Buffer.from(m.data, "base64").toString();
      else if (m.op === "error") t.errors.push(m.message);
    },
  });
  t.type("echo ready-$((1+1))\n");
  await until(() => t.out.includes("ready-2"));
  return t;
}

const pings = (from: number) => sent.slice(from).filter((s) => s.msg.op === "ping").length;

test("typed on a link that just spoke: sent at once, with no question first", async () => {
  const m = await machine();
  const t = await terminal(m.id);
  const link = sent.at(-1)!.link;
  const from = sent.length;
  t.type("echo fa");
  t.type("st-$((3+4))\n");
  app.control.termResize(t.termId, 120, 30);
  // Nothing waited: all of it is on the wire before this turn ends.
  expect(t.wire(from)).toEqual([`${link}:echo fa`, `${link}:st-$((3+4))\n`, `${link}:term.resize`]);
  expect(pings(from)).toBe(0);
  await until(() => t.out.includes("fast-7"));
  app.control.termClose(t.termId);
});

test("typed on a quiet link of a machine that is awake: asked once, delivered in order, not woken", async () => {
  const m = await machine();
  const t = await terminal(m.id);
  const link = sent.at(-1)!.link;
  await Bun.sleep(QUIET + 150);
  const before = driver.resumes;
  const from = sent.length;
  t.type("echo qu");
  t.type("iet-$((");
  t.type("5+6))\n");
  // Held while the link is asked: one question for the three.
  expect(t.wire(from)).toEqual([]);
  expect(pings(from)).toBe(1);
  await until(() => t.out.includes("quiet-11"));
  expect(t.wire(from)).toEqual([`${link}:echo qu`, `${link}:iet-$((`, `${link}:5+6))\n`]);
  expect(driver.resumes).toBe(before);
  // It spoke: the next keystroke goes at once.
  const next = sent.length;
  t.type("echo again-$((1+2))\n");
  expect(t.wire(next).length).toBe(1);
  await until(() => t.out.includes("again-3"));
  app.control.termClose(t.termId);
});

test("typed on the link of a machine its provider paused: the machine is woken, the terminal asked for again, the input delivered in order", async () => {
  const m = await machine();
  const t = await terminal(m.id);
  const old = sent.at(-1)!.link;
  // The provider pauses it; the plane is told nothing and still holds the link.
  await driver.pause(app.control.providerId(m.id)!);
  await Bun.sleep(QUIET + 150);
  expect(app.control.getMachine(m.id)!.state).toBe("ready");
  expect(app.control.isLinked(m.id)).toBe(true);
  const before = driver.resumes;
  const from = sent.length;
  t.type("echo wo");
  t.type("ke-$((");
  app.control.termResize(t.termId, 100, 40);
  t.type("6*7))\n");
  expect(t.wire(from)).toEqual([]);
  await until(() => t.out.includes("woke-42"));
  expect(driver.resumes).toBe(before + 1);
  const wire = t.wire(from);
  const link = Number(wire[0]!.split(":")[0]);
  expect(link).not.toBe(old);
  // On the machine's next link: the terminal's open first (its shell is still there and is kept), then what was typed.
  expect(wire).toEqual([`${link}:term.open`, `${link}:echo wo`, `${link}:ke-$((`, `${link}:term.resize`, `${link}:6*7))\n`]);
  expect(t.errors).toEqual([]);
  // The same shell as before the pause: what it had is still there.
  t.type("echo $((1+1))-$?-still\n");
  await until(() => t.out.includes("2-0-still"));
  expect(t.wire(from).filter((w) => w.endsWith(":term.open")).length).toBe(1);
  app.control.termClose(t.termId);
});

test("more typed than the cap while the machine wakes: the start is delivered in order, the rest dropped and logged, and the terminal works after", async () => {
  const m = await machine();
  const t = await terminal(m.id);
  await driver.pause(app.control.providerId(m.id)!);
  await Bun.sleep(QUIET + 150);
  const from = sent.length;
  const typed = Array.from({ length: 30 }, (_, i) => `echo cap-${i}-$((${i}+100))\n`);
  // Each waits as its base64 text and 16 bytes: this many fit under the cap.
  let room = CAP;
  const kept = typed.filter((s) => (room -= b64(s).length + 16) >= 0);
  expect(kept.length).toBeGreaterThan(2);
  expect(kept.length).toBeLessThan(typed.length);
  for (const s of typed) t.type(s);
  await until(() => t.out.includes(`cap-${kept.length - 1}-${kept.length - 1 + 100}`));
  t.type("echo after-$((2+3))\n");
  await until(() => t.out.includes("after-5"));
  const link = Number(t.wire(from)[0]!.split(":")[0]);
  expect(t.wire(from)).toEqual([`${link}:term.open`, ...kept.map((s) => `${link}:${s}`), `${link}:echo after-$((2+3))\n`]);
  expect(t.out).not.toContain(`cap-${kept.length}-${kept.length + 100}`);
  expect(lines.some((l) => l.includes(`terminal ${t.termId}`) && l.includes("dropping the rest"))).toBe(true);
  expect(lines.some((l) => l.includes(`terminal ${t.termId}: ${typed.length - kept.length} typed message(s) dropped`))).toBe(true);
  app.control.termClose(t.termId);
});

test("a terminal closed while its machine wakes: nothing typed is delivered, and the close goes on the new link", async () => {
  const m = await machine();
  const t = await terminal(m.id);
  await driver.pause(app.control.providerId(m.id)!);
  await Bun.sleep(QUIET + 150);
  const from = sent.length;
  t.type("echo never\n");
  app.control.termClose(t.termId);
  expect(app.control.termOwner(t.termId)).toBeUndefined();
  await until(() => t.wire(from).length > 0);
  await Bun.sleep(100);
  expect(t.wire(from).map((w) => w.split(":")[1])).toEqual(["term.close"]);
});

test("typing in a terminal keeps its machine from this plane's idle pause; a machine paused as idle wakes for what is typed", async () => {
  const plainDir = tempDir("term-wake-idle");
  const plain = await start({
    port: 0,
    dataDir: plainDir,
    pool: {},
    warmAgents: "",
    idlePauseMs: 800,
    development: false,
    env: { ...process.env, CLOUD_TS_WARM: "", CLOUD_TS_API_TOKEN: undefined, CLOUD_TS_LINK_PING_MS: "0" },
  });
  try {
    const m = await machine(plain);
    const t = await terminal(m.id, plain);
    // Three idle periods of typing, with nothing else on the machine.
    const end = Date.now() + 2_600;
    let n = 0;
    while (Date.now() < end) {
      t.type(`echo k${n}-$((${n}+1))\n`);
      n++;
      await Bun.sleep(150);
      expect(plain.control.getMachine(m.id)!.state).toBe("ready");
    }
    await until(() => t.out.includes(`k${n - 1}-${n}`));
    // Nothing typed: it is paused as idle, under the open terminal.
    await until(() => plain.control.getMachine(m.id)!.state === "paused", 10_000);
    t.type("echo back-$((20+1))\n");
    await until(() => t.out.includes("back-21"));
    expect(plain.control.getMachine(m.id)!.state).toBe("ready");
    expect(t.errors).toEqual([]);
    plain.control.termClose(t.termId);
  } finally {
    plain.stop();
    removeDir(plainDir);
  }
});
