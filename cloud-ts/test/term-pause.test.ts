import { afterAll, beforeAll, expect, test } from "bun:test";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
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

/** A machine's connection as the control plane holds it. `out`/`in`: what is sent that way now is lost. */
type Wire = { close?: () => void; out: boolean; in: boolean; lostOut: number; lostIn: number };
const wires = new Map<string, Wire>();

/** Every machine connection made from now on can lose what is on it. */
function tap(a: App) {
  const c = a.control;
  const open = c.onMachineOpen.bind(c);
  c.onMachineOpen = (id, send, sendBin, close) => {
    const w: Wire = { close, out: false, in: false, lostOut: 0, lostIn: 0 };
    wires.set(id, w);
    return open(
      id,
      (m: ToMachine) => (w.out ? void w.lostOut++ : send(m)),
      sendBin && ((f: Uint8Array) => (w.out ? void w.lostOut++ : sendBin(f))),
      close,
    );
  };
  const message = c.onMachineMessage.bind(c);
  c.onMachineMessage = (id, link, m: FromMachine) => (wires.get(id)?.in ? void wires.get(id)!.lostIn++ : message(id, link, m));
  const bin = c.onMachineBin.bind(c);
  c.onMachineBin = (id, raw) => (wires.get(id)?.in ? void wires.get(id)!.lostIn++ : bin(id, raw));
}

/** The provider pauses the machine and says nothing: the connection looks open, and what goes on it is lost. */
async function pause(id: string): Promise<Wire> {
  await driver.pause(app.control.providerId(id)!);
  const w = wires.get(id)!;
  w.out = true;
  return w;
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

type Viewer = { out: string; type(s: string): void; hold(): void; release(): void; held(): number; close(): void };

/** The cmux app's terminal: the bridge's own program on a live socket, its keys and screen the test's. */
function appTerminal(machineId: string): Viewer {
  const v = { out: "" };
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
      exit: () => {},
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
  test(`${name}: a line typed just as the machine is paused runs after the wake, once`, async () => {
    const { m, t } = await opened(make);
    const file = join(dir, `hits-${m.id}`);
    const hits = () => (existsSync(file) ? readFileSync(file, "utf8").split("\n").length - 1 : 0);
    const w = await pause(m.id);
    t.type(`echo hit >> ${file}\n`);
    // It went out on the paused machine's connection: nothing kept it back.
    await until(() => w.lostOut > 0, 5_000, "for the line to be sent");
    await wake(m.id);
    await comes(() => hits() > 0, 8_000);
    // The terminal itself is well: what is typed now runs. By then a second copy of the line would have run too.
    t.type("echo after-$((2+3))\n");
    await until(() => t.out.includes("after-5"), 10_000, "for the next line");
    expect(hits()).toBe(1);
    t.close();
  }, 60_000);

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
