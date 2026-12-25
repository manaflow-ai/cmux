import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import type { FromControl, MachineInfo, ToMachine } from "@cloud-ts/protocol";
import { LocalDriver } from "../server/control/src/drivers/local.ts";
import type { MachineBoot } from "../server/control/src/drivers/types.ts";
import { start } from "../server/control/src/main.ts";
import { Refused } from "../server/control/src/refusal.ts";
import { removeDir, tempDir } from "./tmp.ts";

// A terminal open on a machine its provider paused unasked: the machine's socket stays open and answers nothing,
// so what was typed went into it and was lost, with no echo and no error. Typed input now asks a quiet link first,
// as a prompt does, wakes a machine that does not answer, and is delivered in the order it was typed.

// Two of these tests need 4 to 5 s of real time, right at Bun's 5 s: on a busy machine they were cut off. Longer than
// `until` waits, so a wait that never ends fails as its own.
setDefaultTimeout(30_000);

/** The local driver, as a provider that pauses unasked would be: it counts its wakes. */
class SleepyDriver extends LocalDriver {
  override readonly capabilities = { pause: true, snapshot: true, resize: true, exec: false, pausesIdle: true };
  resumes = 0;
  /** "deaf": a wake that does nothing (the machine stays paused). "fails": the provider refuses it. */
  wake: "works" | "deaf" | "fails" | "limit" = "works";
  override async resume(providerId: string, boot: MachineBoot) {
    this.resumes++;
    if (this.wake === "fails") throw new Error("provider said no");
    // The plan's machine minutes are used: the provider's own refusal, with the limit on its details.
    if (this.wake === "limit") throw new Refused("cloud_hours_exhausted", "the plan's machine minutes are used", { limit: { kind: "machine_minutes", used: 60, limit: 60 } });
    if (this.wake === "deaf") return;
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

/** The named messages a machine has said it has. */
const heard = new Set<string>();

/** Records what goes out on every machine link made from now on, and what the machine says it has. */
function record(a: App) {
  const take = a.control.onMachineMessage.bind(a.control);
  a.control.onMachineMessage = (id, link, msg) => {
    if (msg.op === "session.got") heard.add(msg.mid);
    return take(id, link, msg);
  };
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

type Refusal = { status: number; body: { error?: string; code?: string; stdout?: string; details?: Record<string, unknown> } };
async function execHttp(a: App, id: string, cmd: string[]): Promise<Refusal> {
  const r = await fetch(`${a.url}/v1/machines/${id}/exec`, { method: "POST", body: JSON.stringify({ cmd }) });
  return { status: r.status, body: (await r.json()) as Refusal["body"] };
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

test("a command for a paused machine whose link is gone: the machine is woken for it", async () => {
  const m = await machine();
  const link = await app.control.waitLink(m.id);
  await driver.pause(app.control.providerId(m.id)!);
  // Its silent link was dropped (the plane's own pings do that, and a restarted plane has none): nothing to ask on.
  link.close!();
  await until(() => !app.control.isLinked(m.id));
  expect(app.control.getMachine(m.id)!.state).toBe("ready");
  const before = driver.resumes;
  const r = await execHttp(app, m.id, ["echo", "linkless"]);
  expect(r.status).toBe(200);
  expect(r.body.stdout!.trim()).toBe("linkless");
  expect(driver.resumes).toBe(before + 1);
});

test("what a person does in a chat on a quiet link (a cancel, an answer) wakes a paused machine and is delivered", async () => {
  process.env.ECHO_TOKEN_MS = "1";
  const r = await fetch(`${app.url}/v1/threads`, { method: "POST", body: JSON.stringify({ agent: "echo", prompt: "Reply with exactly: ok" }) });
  const { thread } = (await r.json()) as { thread: { id: string } };
  await until(() => app.control.events(thread.id, 0).some((e) => e.ev.t === "turn_end"));
  const t = app.control.getThread(thread.id)!;
  const ops = (from: number) => sent.slice(from).filter((s) => "sessionId" in s.msg && s.msg.sessionId === t.sessionId).map((s) => `${s.link}:${s.msg.op}`);
  // Awake and just heard from: at once.
  await app.control.exec(t.machineId!, ["true"]);
  const fast = sent.length;
  app.control.cancel(t.id);
  expect(ops(fast).map((o) => o.split(":")[1])).toEqual(["session.cancel"]);
  const old = Number(ops(fast)[0]!.split(":")[0]);
  // The machine has it before it is paused: one it had not heard would go again on the next link, beside the three below.
  await until(() => sent.slice(fast).some((s) => s.msg.op === "session.cancel" && heard.has(s.msg.mid!)));

  await driver.pause(app.control.providerId(t.machineId!)!);
  await Bun.sleep(QUIET + 150);
  const before = driver.resumes;
  const from = sent.length;
  app.control.cancel(t.id);
  app.control.answer(t.id, "rq-1", "cancel");
  app.control.permission(t.id, "rq-2", "allow");
  expect(ops(from)).toEqual([]);
  await until(() => ops(from).length === 3);
  expect(driver.resumes).toBe(before + 1);
  const link = Number(ops(from)[0]!.split(":")[0]);
  expect(link).not.toBe(old);
  expect(ops(from)).toEqual([`${link}:session.cancel`, `${link}:session.answer`, `${link}:session.permission`]);
});

test("stream bytes for a paused machine (a terminal's keys in the app) wake it", async () => {
  const m = await machine();
  await driver.pause(app.control.providerId(m.id)!);
  await Bun.sleep(QUIET + 150);
  const before = driver.resumes;
  const old = await Promise.race([app.control.waitLink(m.id).then(() => "asked"), Promise.resolve("held")]);
  expect(old).toBe("held");
  // That question woke it; bytes sent while it wakes ask nothing more.
  expect(app.control.ctx.sendBinToMachine(m.id, "streams", new Uint8Array(8))).toBe(true);
  expect(app.control.ctx.sendBinToMachine(m.id, "streams", new Uint8Array(8))).toBe(true);
  await until(() => driver.resumes === before + 1);
  expect((await app.control.exec(m.id, ["echo", "up"])).stdout.trim()).toBe("up");
  expect(driver.resumes).toBe(before + 1);

  // With nothing else asking: the bytes alone wake it.
  await driver.pause(app.control.providerId(m.id)!);
  await Bun.sleep(QUIET + 150);
  expect(app.control.ctx.sendBinToMachine(m.id, "streams", new Uint8Array(8))).toBe(true);
  await until(() => driver.resumes === before + 2);
  expect((await app.control.exec(m.id, ["echo", "up2"])).stdout.trim()).toBe("up2");
});

test("the person writes a chat's next prompt: its sleeping machine is asked to wake at once, once, and an awake one is left alone", async () => {
  const wake = async (id: string) => {
    const r = await fetch(`${app.url}/v1/threads/${id}/wake`, { method: "POST" });
    return { status: r.status, body: (await r.json()) as { ok?: boolean; asked?: boolean; machineId?: string } };
  };
  const r = await fetch(`${app.url}/v1/threads`, { method: "POST", body: JSON.stringify({ agent: "echo", prompt: "Reply with exactly: ok" }) });
  const { thread } = (await r.json()) as { thread: { id: string } };
  await until(() => app.control.events(thread.id, 0).some((e) => e.ev.t === "turn_end"));
  const t = app.control.getThread(thread.id)!;
  expect((await wake("th_none")).status).toBe(404);

  // Awake and just heard from: nothing is asked of the provider.
  await app.control.exec(t.machineId!, ["true"]);
  const awake = driver.resumes;
  expect((await wake(t.id)).body).toEqual({ ok: true, asked: false, machineId: t.machineId! });
  expect(driver.resumes).toBe(awake);

  // Paused by its provider, unasked: the first key asks, and is answered before the machine is up.
  await driver.pause(app.control.providerId(t.machineId!)!);
  await Bun.sleep(QUIET + 150);
  const before = driver.resumes;
  const started = Date.now();
  const first = await wake(t.id);
  expect(first.body).toEqual({ ok: true, asked: true, machineId: t.machineId! });
  expect(Date.now() - started).toBeLessThan(300);
  // More keys while it wakes, and the prompt itself: still one wake.
  await Promise.all([wake(t.id), wake(t.id), wake(t.id)]);
  await until(() => driver.resumes === before + 1);
  const turns = () => app.control.events(t.id, 0).filter((e) => e.ev.t === "turn_end").length;
  const had = turns();
  await app.control.prompt(t.id, "Reply with exactly: ok");
  await until(() => turns() === had + 1);
  await wake(t.id);
  expect(driver.resumes).toBe(before + 1);

  // Paused by this plane: woken the same way, and usable after.
  await until(() => app.control.listMachines().find((m) => m.id === t.machineId)?.state === "ready");
  await app.control.pauseMachine(t.machineId!);
  expect((await wake(t.id)).body.asked).toBe(true);
  await wake(t.id);
  await until(() => app.control.listMachines().find((m) => m.id === t.machineId)?.state === "ready");
  expect(driver.resumes).toBe(before + 2);
  expect((await app.control.exec(t.machineId!, ["echo", "up"])).stdout.trim()).toBe("up");
});

test("a machine that does not come back: a command and a terminal are told so within the wait, not left waiting", async () => {
  const boundDir = tempDir("term-wake-bound");
  let d!: SleepyDriver;
  const logs: string[] = [];
  const bound = await start({
    port: 0,
    dataDir: boundDir,
    pool: {},
    warmAgents: "",
    idlePauseMs: 0,
    development: false,
    linkWaitMs: 1_200,
    driver: (dataDir: string) => (d = new SleepyDriver(`${dataDir}/machines`)),
    log: (l) => logs.push(l),
    env: { ...process.env, CLOUD_TS_WARM: "", CLOUD_TS_API_TOKEN: undefined, CLOUD_TS_LINK_PING_MS: "0", CLOUD_TS_LINK_QUIET_MS: String(QUIET), CLOUD_TS_LINK_PROBE_MS: "300" },
  });
  try {
    // The wake does nothing: the machine stays paused and never dials in.
    const m = await machine(bound);
    const t = await terminal(m.id, bound);
    await d.pause(bound.control.providerId(m.id)!);
    await Bun.sleep(QUIET + 150);
    d.wake = "deaf";
    const started = Date.now();
    t.type("echo lost\n");
    const r = await execHttp(bound, m.id, ["echo", "never"]);
    expect(r.status).toBe(503);
    expect(r.body.code).toBe("cloud_machine_unreachable");
    expect(Date.now() - started).toBeLessThan(5_000);
    expect(d.resumes).toBe(1);
    await until(() => t.errors.length > 0);
    expect(t.errors[0]).toContain("did not answer");
    expect(logs.some((l) => l.includes(`terminal ${t.termId}`) && l.includes("dropped"))).toBe(true);
    // Asked again a moment later: refused again in time, and the provider is not asked on every request.
    const again = await execHttp(bound, m.id, ["echo", "never"]);
    expect(again.status).toBe(503);
    expect(d.resumes).toBe(1);

    // The provider refuses the wake: the reason is said.
    const f = await machine(bound);
    await d.pause(bound.control.providerId(f.id)!);
    await Bun.sleep(QUIET + 150);
    d.wake = "fails";
    const no = await execHttp(bound, f.id, ["echo", "never"]);
    expect(no.status).not.toBe(200);
    expect(no.body.error).toContain("provider said no");
    const noAgain = await execHttp(bound, f.id, ["echo", "never"]);
    expect(noAgain.status).toBe(503);
    expect(noAgain.body.error).toContain("could not be woken");

    // The provider refuses the wake for a limit of the plan: the limit's own code and details reach whoever asked,
    // the first time and again, never "did not answer" (the chat draws the upgrade and credits card from them).
    const l = await machine(bound);
    await d.pause(bound.control.providerId(l.id)!);
    await Bun.sleep(QUIET + 150);
    d.wake = "limit";
    for (let i = 0; i < 2; i++) {
      const limited = await execHttp(bound, l.id, ["echo", "never"]);
      expect(limited.status).toBe(402);
      expect(limited.body.code).toBe("cloud_hours_exhausted");
      expect(limited.body.details?.limit).toEqual({ kind: "machine_minutes", used: 60, limit: 60 });
    }
  } finally {
    bound.stop();
    removeDir(boundDir);
  }
}, 30_000);

test("termOpen registers its async wake with rt.waitUntil so edge runtimes hold the object alive", async () => {
  const held: Promise<unknown>[] = [];
  const rt = (app.control as unknown as { rt: { waitUntil(p: Promise<unknown>): void } }).rt;
  const orig = rt.waitUntil.bind(rt);
  rt.waitUntil = (p) => {
    held.push(p);
    orig(p);
  };
  try {
    const m = await machine();
    await app.control.pauseMachine(m.id);
    const termId = `tw-wu-${++terms}`;
    let opened = false;
    await app.control.termOpen(m.id, termId, 80, 24, {
      id: "sub-wu",
      principal: null,
      send: (msg) => {
        if (msg.op === "term.data" && msg.termId === termId) opened = true;
      },
    });
    expect(held.length).toBeGreaterThan(0);
    await Promise.all(held);
    await until(() => opened);
    app.control.termClose(termId);
  } finally {
    rt.waitUntil = orig;
  }
}, 30_000);
