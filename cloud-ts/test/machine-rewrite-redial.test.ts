import { expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, renameSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const MAIN = resolve(import.meta.dir, "../apps/machine/src/main.ts");

// A machine the provider froze with its link open wakes holding a socket the control plane dropped meanwhile: no
// close reaches it, and its clocks may not show the pause. The host's boot-file rewrite after the resume was then
// ignored (the agent had a socket), and the resume waited for a dead-link timeout before it linked. A rewrite now
// redials a link from before the pause, and keeps one the resume itself just opened.
test("a same-identity boot-file rewrite redials a link from before the pause, not a fresh one", async () => {
  const dir = mkdtempSync(join(tmpdir(), "rewrite-redial-"));
  const hellos: number[] = [];
  const server = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    fetch: (req, srv) => (srv.upgrade(req) ? undefined : new Response("no", { status: 400 })),
    // Never pings and never closes: a socket that looks alive to the agent, as a frozen VM's does after a resume.
    websocket: {
      message: (_ws, m) => {
        if (typeof m === "string" && JSON.parse(m).op === "hello") hellos.push(performance.now());
      },
    },
  });
  const bootFile = join(dir, "boot", "boot.json");
  const write = (t0: number) => {
    const tmp = `${bootFile}.tmp`;
    writeFileSync(tmp, JSON.stringify({ machineId: "m_rw", token: "tok", controlUrl: `ws://127.0.0.1:${server.port}/v1/machine`, t0 }));
    renameSync(tmp, bootFile);
  };
  const until = async (ok: () => boolean, ms: number) => {
    const end = performance.now() + ms;
    while (!ok() && performance.now() < end) await Bun.sleep(20);
    return ok();
  };
  mkdirSync(join(dir, "boot"), { recursive: true });
  write(1);
  const proc = Bun.spawn(["bun", MAIN], {
    env: {
      ...process.env,
      BUN_OPTIONS: "",
      CLOUD_TS_LOCAL: "1",
      CLOUD_TS_BOOT_FILE: bootFile,
      CLOUD_TS_HOME: join(dir, "home"),
      CLOUD_TS_PAUSING_MARK: join(dir, "pausing"),
      CLOUD_TS_WARM: "",
      CLOUD_TS_REWRITE_FRESH_MS: "1500",
    },
    stdout: "ignore",
    stderr: "ignore",
  });
  try {
    expect(await until(() => hellos.length === 1, 15_000)).toBe(true);
    // A rewrite right after the hello: the link is the resume's own and stays.
    write(2);
    await Bun.sleep(700);
    expect(hellos.length).toBe(1);
    // Later, the same rewrite finds a link from before: it dials again at once.
    await Bun.sleep(1_200);
    const asked = performance.now();
    write(3);
    expect(await until(() => hellos.length === 2, 3_000)).toBe(true);
    expect(hellos[1]! - asked).toBeLessThan(1_000);
  } finally {
    proc.kill();
    server.stop(true);
  }
}, 30_000);

/** The agent with a wall clock the test can set forward, as a host does after it woke the machine from disk. */
const settable = () => {
  const dir = mkdtempSync(join(tmpdir(), "clock-set-"));
  const hellos: number[] = [];
  const server = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    fetch: (req, srv) => (srv.upgrade(req) ? undefined : new Response("no", { status: 400 })),
    websocket: {
      message: (ws, m) => {
        if (typeof m !== "string" || JSON.parse(m).op !== "hello") return;
        hellos.push(performance.now());
        ws.send(JSON.stringify({ op: "link.seq", seq: null }));
      },
    },
  });
  mkdirSync(join(dir, "boot"), { recursive: true });
  const bootFile = join(dir, "boot", "boot.json");
  const boot = () => {
    writeFileSync(join(dir, "boot.next"), JSON.stringify({ machineId: "m_cs", token: "tok", controlUrl: `ws://127.0.0.1:${server.port}/v1/machine`, t0: 1 }));
    renameSync(join(dir, "boot.next"), bootFile);
  };
  boot();
  const ahead = join(dir, "ahead");
  writeFileSync(ahead, "0");
  const clock = join(dir, "clock.ts");
  writeFileSync(clock, `import { readFileSync } from "node:fs"; const now = Date.now.bind(Date); Date.now = () => now() + Number(readFileSync(${JSON.stringify(ahead)}, "utf8") || 0);`);
  const proc = Bun.spawn(["bun", "--preload", clock, MAIN], {
    env: { ...process.env, BUN_OPTIONS: "", CLOUD_TS_LOCAL: "1", CLOUD_TS_BOOT_FILE: bootFile, CLOUD_TS_HOME: join(dir, "home"), CLOUD_TS_PAUSING_MARK: join(dir, "pausing"), CLOUD_TS_WARM: "", CLOUD_TS_INSTANCE_PROBE: "" },
    stdout: "ignore",
    stderr: "ignore",
  });
  const until = async (n: number, ms = 15_000) => {
    const end = performance.now() + ms;
    while (hellos.length < n && performance.now() < end) await Bun.sleep(10);
    return hellos.length;
  };
  return { hellos, proc, boot, until, setAhead: (ms: number) => writeFileSync(ahead, String(ms)), stop: () => (proc.kill(9), server.stop(true)) };
};

test("the clock set forward just after a wake keeps the wake's link, also when the boot file is written then", async () => {
  const a = settable();
  try {
    expect(await a.until(1)).toBe(1);
    await Bun.sleep(300);
    a.proc.kill("SIGUSR1"); // a pause is next: the link closes
    await Bun.sleep(200);
    a.proc.kill("SIGSTOP");
    await Bun.sleep(900);
    a.proc.kill("SIGCONT");
    expect(await a.until(2)).toBe(2); // the wake's link
    a.setAhead(12_700);
    a.boot();
    await Bun.sleep(1_500);
    expect(a.hellos.length).toBe(2);
  } finally {
    a.stop();
  }
}, 30_000);

test("a clock that jumps on a link no pause was announced for is still a wake: the machine dials again", async () => {
  const a = settable();
  try {
    expect(await a.until(1)).toBe(1);
    await Bun.sleep(600);
    a.setAhead(12_700);
    expect(await a.until(2, 5_000)).toBe(2);
  } finally {
    a.stop();
  }
}, 30_000);
