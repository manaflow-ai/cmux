import { afterAll, beforeAll, expect, test } from "bun:test";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import type { FromControl, FromMachine, MachineInfo, MachineSize, ToControl, ToMachine } from "@cloud-ts/protocol";
import { runTerm } from "../apps/cmux-bridge/src/term.ts";
import { StreamClient, TermSession } from "../packages/client/src/streams.ts";
import { LocalDriver } from "../server/control/src/drivers/local.ts";
import type { MachineBoot } from "../server/control/src/drivers/types.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// An open terminal while its machine is paused and woken, on both ways to one: the cmux app's (`term.*` messages,
// cmux-bridge's runTerm) and the byte streams (the web page and the command line, client/streams.ts). The machine
// agent is the real one in a process of its own; a pause stops that process, and what was on its connection then is
// lost with the connection, as it is when a machine's host drops it.

const dir = tempDir("term-pause");
const clockFile = join(dir, "clock");
const preload = join(dir, "clock.ts");

/** How far the wall clock is ahead, here (the control plane and the viewers) and on the machine alike. */
let skew = 0;
const realNow = Date.now.bind(Date);
function clockAhead(ms: number) {
  skew = ms;
  writeFileSync(clockFile, String(ms));
}

class PausingDriver extends LocalDriver {
  override readonly capabilities = { pause: true, snapshot: true, resize: true, exec: false, pausesIdle: true };
  override create(o: { size: MachineSize; boot: MachineBoot; snapshot?: string }) {
    return super.create({ ...o, boot: { ...o.boot, env: { ...o.boot.env, SHELL: "/bin/sh", ENV: "", PS1: "$ ", BUN_OPTIONS: `--preload ${preload}`, TEST_CLOCK: clockFile } } });
  }
}

type App = Awaited<ReturnType<typeof start>>;
let app: App;
let driver: PausingDriver;

/** A machine's connection as the control plane holds it. `lost`: what is sent on it now never arrives; `in`: what comes. */
type Wire = { close?: () => void; lost: boolean; in: boolean; lostIn: number };
const wires = new Map<string, Wire>();

/** Every machine connection made from now on can lose what is on it. */
function tap(a: App) {
  const c = a.control;
  const open = c.onMachineOpen.bind(c);
  c.onMachineOpen = (id, send, sendBin, close) => {
    const w: Wire = { close, lost: false, in: false, lostIn: 0 };
    wires.set(id, w);
    return open(
      id,
      (m: ToMachine) => w.lost || send(m),
      sendBin && ((f: Uint8Array) => w.lost || sendBin(f)),
      close,
    );
  };
  const message = c.onMachineMessage.bind(c);
  c.onMachineMessage = (id, link, m: FromMachine) => (wires.get(id)?.in ? void wires.get(id)!.lostIn++ : message(id, link, m));
  const bin = c.onMachineBin.bind(c);
  c.onMachineBin = (id, raw) => (wires.get(id)?.in ? void wires.get(id)!.lostIn++ : bin(id, raw));
}

/** The provider pauses the machine and says nothing: the connection looks open, and what goes on it is lost. */
async function pause(id: string) {
  await driver.pause(app.control.providerId(id)!);
  wires.get(id)!.lost = true;
}
/** It wakes, `later` on the clock of everyone; its old connection is gone and it dials again. */
async function wake(id: string, later = 0) {
  const old = wires.get(id)!;
  old.close!();
  await until(() => !app.control.isLinked(id));
  if (later) clockAhead(skew + later);
  await driver.resume(app.control.providerId(id)!, {} as MachineBoot);
  await until(() => wires.get(id) !== old && app.control.isLinked(id));
}

beforeAll(async () => {
  writeFileSync(clockFile, "0");
  writeFileSync(
    preload,
    `import { readFileSync } from "node:fs";
const real = Date.now.bind(Date);
Date.now = () => real() + (Number(readFileSync(process.env.TEST_CLOCK, "utf8")) || 0);
`,
  );
  Date.now = () => realNow() + skew;
  app = await start({
    port: 0,
    dataDir: dir,
    pool: {},
    warmAgents: "",
    idlePauseMs: 0,
    development: false,
    driver: (dataDir: string) => (driver = new PausingDriver(`${dataDir}/machines`)),
    log: () => {},
    env: { ...process.env, CLOUD_TS_WARM: "", CLOUD_TS_API_TOKEN: undefined, CLOUD_TS_LINK_PING_MS: "0" },
  });
  tap(app);
});
afterAll(() => {
  app.stop();
  Date.now = realNow;
  removeDir(dir);
});

async function until<T>(f: () => T | undefined | false | null, ms = 15_000, what = ""): Promise<T> {
  const end = performance.now() + ms;
  for (;;) {
    const v = f();
    if (v) return v;
    if (performance.now() > end) throw new Error(`timeout ${what}`);
    await Bun.sleep(5);
  }
}
/** Whether it came true in time. */
const comes = (f: () => boolean, ms: number) => until(f, ms).then(() => true, () => false);

async function machine(): Promise<MachineInfo> {
  const m = await app.control.createMachine({ size: "sm" });
  await app.control.waitLink(m.id);
  return m;
}

type Viewer = { out: string; ended?: boolean; type(s: string): void; hold(): void; release(): void; held(): number; close(): void };

/** The cmux app's terminal: the bridge's own program on a live socket, its keys and screen the test's. */
function appTerminal(machineId: string): Viewer {
  const v = { out: "", ended: false };
  const dec = new TextDecoder();
  const ws = new WebSocket(`${app.url.replace(/^http/, "ws")}/v1/live`);
  const waiting: string[] = [];
  const send = (m: ToControl) => (ws.readyState === WebSocket.OPEN ? ws.send(JSON.stringify(m)) : waiting.push(JSON.stringify(m)));
  const run = runTerm({
    machineId,
    send,
    newTermId: () => `t_${crypto.randomUUID().slice(0, 12)}`,
    io: {
      tty: true,
      out: (d) => void (v.out += typeof d === "string" ? d : dec.decode(d, { stream: true })),
      err: () => {},
      size: () => ({ cols: 200, rows: 24 }),
      exit: () => void (v.ended = true),
    },
  });
  ws.onopen = () => {
    for (const s of waiting.splice(0)) ws.send(s);
    run.socket("open");
  };
  ws.onmessage = (e) => typeof e.data === "string" && run.message(JSON.parse(e.data) as FromControl);
  const t0 = performance.now();
  const ticks = setInterval(() => run.tick(performance.now() - t0), 100);
  return Object.assign(v, {
    type: (s: string) => run.input(Buffer.from(s)),
    // This way has no confirmation of output to hold back.
    hold() {},
    release() {},
    held: () => 0,
    close() {
      clearInterval(ticks);
      ws.close();
    },
  });
}

/** The web page's and the command line's terminal. */
function streamTerminal(machineId: string): Viewer {
  const v = { out: "" };
  const dec = new TextDecoder();
  const client = new StreamClient({ baseUrl: app.url });
  const pending: (() => void)[] = [];
  let holding = false;
  const s = new TermSession(
    client,
    { machineId, termId: `s_${crypto.randomUUID().slice(0, 12)}`, cols: 200, rows: 24, create: { cmd: ["/bin/sh"] } },
    {
      data(b, done) {
        v.out += dec.decode(b, { stream: true });
        if (holding) pending.push(done);
        else done();
      },
      reset: () => void (v.out = ""),
    },
  );
  return Object.assign(v, {
    type: (t: string) => s.write(t),
    hold: () => void (holding = true),
    release() {
      holding = false;
      for (const d of pending.splice(0)) d();
    },
    held: () => pending.length,
    close: () => client.close(),
  });
}

const ways = { "the app's terminal": appTerminal, "a stream terminal": streamTerminal };

async function opened(make: (machineId: string) => Viewer) {
  const m = await machine();
  const t = make(m.id);
  t.type("echo ready-$((1+1))\n");
  await until(() => t.out.includes("ready-2"), 15_000, "for the shell");
  return { m, t };
}

for (const [name, make] of Object.entries(ways)) {
  for (const [pauseName, later] of [["a short pause", 0], ["a pause of 11 minutes", 11 * 60_000]] as const)
    test(`${name}: output not confirmed before ${pauseName}: the terminal shows what follows and takes keys`, async () => {
      const { m, t } = await opened(make);
      t.hold();
      t.type("echo before-$((3+3))\n");
      await until(() => t.out.includes("before-6"), 10_000, "for the output");
      await pause(m.id);
      // The confirmation is lost with the connection.
      t.release();
      await wake(m.id, later);
      // The agent looks after its viewers twice a second.
      await Bun.sleep(1_500);
      t.type("echo back-$((20+1))\n");
      expect(await comes(() => t.out.includes("back-21"), 10_000)).toBe(true);
      expect(t.out.match(/before-6/g)?.length).toBe(1);
      t.close();
    }, 60_000);

  test(`${name}: numbered lines printed across a pause arrive once each`, async () => {
    const { m, t } = await opened(make);
    const N = 300;
    t.type(`i=0; while [ $i -lt ${N} ]; do i=$((i+1)); echo n-$i-; sleep 0.01; done; echo done-$((4+4))\n`);
    await until(() => t.out.includes("n-80-"), 15_000, "for line 80");
    // The last moments before the pause: the machine still prints, and its bytes never get here.
    const w = wires.get(m.id)!;
    w.in = true;
    await until(() => w.lostIn >= 5, 5_000, "for lines on the way");
    await pause(m.id);
    await Bun.sleep(100);
    await wake(m.id);
    await until(() => t.out.includes("done-8"), 30_000, "for the last line");
    const got = [...t.out.matchAll(/n-(\d+)-/g)].map((x) => Number(x[1]));
    const missing = Array.from({ length: N }, (_, i) => i + 1).filter((n) => !got.includes(n));
    expect({ missing, twice: got.length - new Set(got).size, inOrder: got.every((n, i) => i === 0 || n > got[i - 1]!) }).toEqual({ missing: [], twice: 0, inOrder: true });
    t.close();
  }, 60_000);
}

test("the app: a shell whose last words and end were on the lost connection is seen to end, with all it said", async () => {
  const { m, t } = await opened(appTerminal);
  const w = wires.get(m.id)!;
  w.in = true;
  t.type("echo last-$((3+3)); exit 3\n");
  await until(() => w.lostIn >= 2, 5_000, "for its end to be lost");
  await Bun.sleep(300);
  await pause(m.id);
  await wake(m.id);
  await until(() => t.ended, 10_000, "for its end");
  expect(t.out.match(/last-6/g)?.length).toBe(1);
  t.close();
}, 60_000);

test("the app: a new terminal whose first output was on the lost connection shows it, once", async () => {
  const m = await machine();
  const w = wires.get(m.id)!;
  w.in = true;
  const t = appTerminal(m.id);
  t.type("echo first-$((1+6))\n");
  await until(() => w.lostIn >= 1, 5_000, "for its first output to be lost");
  await Bun.sleep(500); // the prompt, the line and what it says may come as one or as three
  await pause(m.id);
  await wake(m.id);
  await until(() => t.out.includes("first-7"), 10_000, "for the first output");
  t.type("echo next-$((4+5))\n");
  await until(() => t.out.includes("next-9"), 10_000, "for the next line");
  expect(t.out.match(/first-7/g)?.length).toBe(1);
  t.close();
}, 60_000);
