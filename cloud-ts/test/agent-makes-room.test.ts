import { expect, test } from "bun:test";
import { existsSync, mkdirSync, readFileSync, renameSync, utimesSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { judge } from "../apps/machine/src/room.ts";
import { PROTOCOL_MIN_VERSION, PROTOCOL_VERSION, speaksProtocol } from "../packages/protocol/src/index.ts";
import { start } from "../server/control/src/main.ts";
import type { MachineDriver } from "../server/control/src/drivers/types.ts";
import { removeDir, tempDir } from "./tmp.ts";

// A new agent laid beside a running one: the running one, the real program, ends by itself when nothing is under way,
// and a message, an answer or a shell of that time is not lost with it.

const MAIN = resolve(import.meta.dir, "../apps/machine/src/main.ts");
const QUIET = 400;

async function until<T>(f: () => T | undefined | false | null, ms = 20_000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
    await Bun.sleep(5);
  }
}

/** A chat on one machine whose agent starts again when it ends, as the machine's service manager has it. */
async function machine(tool = "") {
  const dir = tempDir("makes-room");
  const boot = join(dir, "boot");
  mkdirSync(boot, { recursive: true });
  const pids: number[] = [];
  let over = false;
  let proc: ReturnType<typeof Bun.spawn> | undefined;
  const run = async () => {
    while (!over) {
      proc = Bun.spawn(["bun", MAIN], {
        env: {
          ...process.env,
          BUN_OPTIONS: "",
          CLOUD_TS_LOCAL: "1",
          CLOUD_TS_BOOT_FILE: join(boot, "boot.json"),
          CLOUD_TS_HOME: join(dir, "home"),
          CLOUD_TS_PAUSING_MARK: join(dir, "pausing"),
          CLOUD_TS_WARM: "",
          CLOUD_TS_ROOM: "1",
          FAKE_ACP_TOOL: tool,
          CLOUD_TS_CLAUDE_ACP: `bun ${resolve(import.meta.dir, "fake-acp.ts")}`,
          FAKE_ACP_STATE: join(dir, "acp"),
          CLOUD_TS_ROOM_QUIET_MS: String(QUIET),
        },
        stdout: "ignore",
        stderr: "ignore",
      });
      pids.push(proc.pid);
      await proc.exited;
      // What the launcher does with what lies there.
      if (existsSync(join(boot, "next"))) renameSync(join(boot, "next"), join(boot, `taken-${pids.length}`));
      await Bun.sleep(100);
    }
  };
  const driver = (): MachineDriver => ({
    name: "one",
    capabilities: { pause: true, snapshot: false, resize: false, exec: false },
    create: async (o) => {
      writeFileSync(join(boot, "boot.json"), JSON.stringify(o.boot));
      void run();
      return { providerId: "p-1" };
    },
    pause: async () => {},
    resume: async () => {},
    state: async () => ({ state: "running" }),
    snapshot: async () => ({ snapshotId: "" }),
    destroy: async () => {},
  });
  const app = await start({ port: 0, dataDir: join(dir, "data"), pool: {}, warmAgents: "", idlePauseMs: 0, development: false, features: [], driver });
  const c = app.control;
  const t = c.createThread({ agent: "claude", prompt: "one" });
  const ends = () => c.events(t.id).filter((e) => e.ev.t === "turn_end").length;
  await until(() => ends() === 1);
  return {
    dir,
    c,
    t,
    pids,
    ends,
    text: () => c.events(t.id).map((e) => (e.ev.t === "text" ? e.ev.text : "")).join(""),
    mark: () => readFileSync(join(boot, ".makes-room"), "utf8"),
    next: () => {
      mkdirSync(join(boot, "next"), { recursive: true });
      writeFileSync(join(boot, "next", ".ok"), "x");
    },
    stop: async () => {
      over = true;
      proc?.kill();
      await proc?.exited;
      app.stop();
      removeDir(dir);
    },
  };
}

test("a peer's protocol version is taken from a range, not one number", () => {
  for (let v = PROTOCOL_MIN_VERSION; v <= PROTOCOL_VERSION; v++) expect(speaksProtocol(v)).toBe(true);
  expect(speaksProtocol(PROTOCOL_MIN_VERSION - 1)).toBe(false);
  expect(speaksProtocol(PROTOCOL_VERSION + 1)).toBe(false);
});

test("it stays while nothing lies beside it, and ends for the next one when idle; the next message is answered once", async () => {
  const m = await machine();
  try {
    expect(m.mark()).toBe(`${m.pids[0]} 1\n`);
    await Bun.sleep(3 * QUIET);
    expect(m.pids.length).toBe(1);
    m.next();
    await until(() => m.pids.length === 2);
    await m.c.prompt(m.t.id, "two");
    await until(() => m.ends() === 2);
    expect(m.text().split("two").length).toBe(2);
  } finally {
    await m.stop();
  }
}, 60_000);

test("messages sent all through the change are each answered once", async () => {
  const m = await machine();
  try {
    m.next();
    let n = 1;
    // Closer together than it waits for quiet, then a little further apart, until one falls into the change.
    for (let gap = QUIET - 150; m.pids.length < 2; gap += 40) {
      await Bun.sleep(gap);
      await m.c.prompt(m.t.id, `word-${++n}.`);
    }
    await m.c.prompt(m.t.id, `word-${++n}.`);
    await until(() => m.ends() >= n);
    await Bun.sleep(300);
    expect(m.ends()).toBe(n);
    for (let i = 2; i <= n; i++) expect(m.text().split(`word-${i}.`).length).toBe(2);
  } finally {
    await m.stop();
  }
}, 60_000);

test("a turn under way is finished before the change, and its answer is whole", async () => {
  const m = await machine();
  try {
    const said = m.c.prompt(m.t.id, "!slow 60");
    await until(() => m.c.getThread(m.t.id)!.status === "working");
    m.next();
    await until(() => m.ends() === 2);
    expect(m.pids.length).toBe(1); // it was quiet for longer than QUIET only after the turn
    await said;
    await until(() => m.pids.length === 2);
    expect(m.c.events(m.t.id).filter((e) => e.ev.t === "error")).toEqual([]);
    expect(m.c.events(m.t.id).filter((e) => e.ev.t === "turn_end").every((e) => (e.ev as { stop: string }).stop === "end_turn")).toBe(true);
  } finally {
    await m.stop();
  }
}, 60_000);

test("a turn that waits in silence, here for a permission, is not cut off", async () => {
  const m = await machine();
  try {
    void m.c.prompt(m.t.id, "!perm");
    await until(() => m.c.events(m.t.id).some((e) => e.ev.t === "permission"));
    m.next();
    await Bun.sleep(5 * QUIET);
    expect(m.pids.length).toBe(1);
  } finally {
    await m.stop();
  }
}, 60_000);

/** The agent alone against a plane that answers its hellos (or never says a word). */
function alone(o: { nextAgeMs?: number; answers?: boolean; trial?: boolean; launcher?: boolean } = {}) {
  const dir = tempDir("makes-room-alone");
  const boot = join(dir, "boot");
  mkdirSync(join(boot, "next"), { recursive: true });
  if (o.trial) writeFileSync(join(boot, ".trial"), "x");
  if (o.nextAgeMs !== undefined) {
    writeFileSync(join(boot, "next", ".ok"), "x");
    const at = (Date.now() - o.nextAgeMs) / 1000;
    utimesSync(join(boot, "next", ".ok"), at, at);
  }
  const hellos: { makesRoom?: boolean; nextWaitsMs?: number }[] = [];
  let tell: (m: object) => void = () => {};
  const heard: string[] = [];
  const server = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    fetch: (req, srv) => (srv.upgrade(req) ? undefined : new Response("ok")),
    websocket: {
      message: (ws, raw) => {
        const m = JSON.parse(String(raw));
        heard.push(m.op);
        if (m.op !== "hello") return;
        hellos.push(m);
        tell = (x) => ws.send(JSON.stringify(x));
        if (o.answers !== false) tell({ op: "link.seq", seq: null });
      },
    },
  });
  writeFileSync(join(boot, "boot.json"), JSON.stringify({ machineId: "m_a", token: "t", controlUrl: `ws://127.0.0.1:${server.port}/v1/machine` }));
  const proc = Bun.spawn(["bun", MAIN], {
    env: { ...process.env, BUN_OPTIONS: "", CLOUD_TS_LOCAL: "1", CLOUD_TS_BOOT_FILE: join(boot, "boot.json"), CLOUD_TS_HOME: join(dir, "home"), CLOUD_TS_PAUSING_MARK: join(dir, "pausing"), CLOUD_TS_WARM: "", CLOUD_TS_ROOM: o.launcher === false ? "" : "1", CLOUD_TS_ROOM_QUIET_MS: String(QUIET) },
    stdout: "ignore",
    stderr: "ignore",
  });
  return {
    hellos,
    heard,
    proc,
    tell: (m: object) => tell(m),
    trial: () => existsSync(join(boot, ".trial")),
    /** The machine pauses and wakes. */
    pause: async () => {
      proc.kill("SIGUSR1");
      await Bun.sleep(200);
      proc.kill("SIGSTOP");
      await Bun.sleep(900);
      proc.kill("SIGCONT");
    },
    stop: async () => {
      proc.kill("SIGKILL");
      await proc.exited;
      server.stop(true);
      removeDir(dir);
    },
  };
}
const HOUR = 60 * 60_000;

for (const [age, gives] of [[23 * HOUR, false], [25 * HOUR, true]] as const)
  test(`an open terminal keeps the next agent waiting; at a wake after ${age / HOUR} h it ${gives ? "no longer does, before anything is sent" : "still does"}`, async () => {
    const a = alone({ nextAgeMs: age });
    try {
      await until(() => a.hellos.length === 1);
      expect(a.hellos[0]!.makesRoom).toBe(true);
      expect(Math.round(a.hellos[0]!.nextWaitsMs! / HOUR)).toBe(age / HOUR);
      a.tell({ op: "term.open", termId: "t1", cols: 80, rows: 24, cmd: ["/bin/sh"] });
      await until(() => a.heard.includes("term.data"));
      await Bun.sleep(4 * QUIET + 1_000);
      expect(a.proc.exitCode).toBe(null);
      await a.pause();
      if (gives) {
        await until(() => a.proc.exitCode !== null);
        expect(a.hellos.length).toBe(1);
      } else {
        await until(() => a.hellos.length === 2);
        await Bun.sleep(4 * QUIET);
        expect(a.proc.exitCode).toBe(null);
      }
    } finally {
      await a.stop();
    }
  }, 60_000);

test("under a launcher that starts no next agent it says so, and stays", async () => {
  const a = alone({ nextAgeMs: 25 * HOUR, launcher: false });
  try {
    await until(() => a.hellos.length === 1);
    expect(a.hellos[0]!.makesRoom).toBe(false);
    await Bun.sleep(4 * QUIET + 1_000);
    await a.pause();
    await until(() => a.hellos.length === 2);
    expect(a.proc.exitCode).toBe(null);
  } finally {
    await a.stop();
  }
}, 60_000);

test("a new agent's trial ends when a control plane answers it, not before", async () => {
  const good = alone({ trial: true });
  const mute = alone({ trial: true, answers: false });
  try {
    await until(() => !good.trial());
    await until(() => mute.hellos.length === 1);
    await Bun.sleep(1_000);
    expect(mute.trial()).toBe(true);
  } finally {
    await good.stop();
    await mute.stop();
  }
}, 60_000);

test("a build is refused after three tries that went unanswered where the agent before it was answered, never for a control plane that was away", () => {
  const dir = tempDir("judge");
  const at = (f: string) => join(dir, f);
  mkdirSync(at("next"));
  writeFileSync(at("next/.ok"), "x");
  const NEW = "c".repeat(64);
  const wentBack = (upMs: number, build = NEW) => {
    writeFileSync(at(".went-back"), build);
    judge(dir, upMs);
    return { refused: existsSync(at(".refused")), next: existsSync(at("next/.ok")) };
  };
  // Away for two minutes: the agent before waits for its answer as well, however often.
  for (let i = 0; i < 5; i++) expect(wentBack(90_000)).toEqual({ refused: false, next: true });
  // Two tries of another build are not this one's.
  for (let i = 0; i < 2; i++) expect(wentBack(900, "e".repeat(64))).toEqual({ refused: false, next: true });
  expect(wentBack(900)).toEqual({ refused: false, next: true });
  expect(wentBack(90_000)).toEqual({ refused: false, next: true }); // neither counts nor forgets the first
  expect(wentBack(900)).toEqual({ refused: false, next: true });
  expect(wentBack(900)).toEqual({ refused: true, next: false });
  // A later build that is answered wipes the slate.
  writeFileSync(at(".trial"), "d");
  judge(dir, 900);
  expect([".trial", ".refused", ".strikes", ".went-back"].filter((f) => existsSync(at(f)))).toEqual([]);
  removeDir(dir);
});

// A server that says who it is, as a person has an agent start one. Each shell form leaves another process behind.
const JS = Bun.which("node") ?? process.execPath;
const server = (dir: string) => {
  writeFileSync(join(dir, "server.js"), `require("fs").writeFileSync(${JSON.stringify(join(dir, "pid"))}, String(process.pid)); setInterval(() => {}, 1000);`);
  writeFileSync(join(dir, "package.json"), JSON.stringify({ name: "x", version: "1.0.0", scripts: { dev: `${JS} server.js`, tool: "sleep 1; sleep 1000; true" } }));
  return `${JS} ${join(dir, "server.js")}`;
};
const NPM = `${Bun.which("npm") ?? "npm"} --prefix`;
const FORMS: [string, (dir: string) => string][] = [
  ["put in its shell's place", (dir) => server(dir)],
  ["under npm run", (dir) => (server(dir), `${NPM} ${dir} run dev`)],
  ["with nohup, its shell gone", (dir) => `nohup ${server(dir)} >/dev/null 2>&1 & exit 0`],
  ["with setsid, its shell gone", (dir) => `setsid ${server(dir)} >/dev/null 2>&1 & exit 0`],
];
for (const [how, command] of FORMS)
  test.skipIf(!existsSync("/proc/self/stat"))(`a server the chat left running, ${how}, keeps the next agent waiting until it ends`, async () => {
    const m = await machine();
    let pid = 0;
    try {
      await m.c.prompt(m.t.id, `!run ${command(m.dir)}`);
      await until(() => m.ends() === 2 && existsSync(join(m.dir, "pid")));
      pid = Number(readFileSync(join(m.dir, "pid"), "utf8"));
      m.next();
      await Bun.sleep(6 * QUIET + 1_000);
      expect(m.pids.length).toBe(1);
      process.kill(pid);
      pid = 0;
      await until(() => m.pids.length === 2);
    } finally {
      if (pid) process.kill(pid);
      await m.stop();
    }
  }, 60_000);

test.skipIf(!existsSync("/proc/self/stat"))("a chat's own tool servers, also one that npm starts late, do not", async () => {
  const dir = tempDir("tools");
  server(dir);
  const m = await machine(`${NPM} ${dir} run tool & (sleep 1001 & touch "$TOOL_UP"; wait) & wait`);
  try {
    await Bun.sleep(2_500);
    m.next();
    await until(() => m.pids.length === 2);
  } finally {
    await m.stop();
    removeDir(dir);
  }
}, 60_000);
