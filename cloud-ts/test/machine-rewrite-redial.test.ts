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
const settable = (env: Record<string, string> = {}) => {
  const dir = mkdtempSync(join(tmpdir(), "clock-set-"));
  const hellos: number[] = [];
  const said: { op: string; reqId?: string; stdout?: string }[] = [];
  let link: { send(s: string): unknown } | undefined;
  const keys: (string | null)[] = [];
  const server = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    fetch: (req, srv) => {
      if (srv.upgrade(req)) return;
      if (new URL(req.url).pathname === "/model/v1/messages") keys.push(req.headers.get("authorization"));
      return new Response("ok");
    },
    websocket: {
      message: (ws, m) => {
        if (typeof m !== "string") return;
        const msg = JSON.parse(m);
        said.push(msg);
        if (msg.op !== "hello") return;
        link = ws;
        hellos.push(performance.now());
        ws.send(JSON.stringify({ op: "link.seq", seq: null }));
      },
    },
  });
  mkdirSync(join(dir, "boot"), { recursive: true });
  const bootFile = join(dir, "boot", "boot.json");
  const boot = (more: object = {}) => {
    writeFileSync(join(dir, "boot.next"), JSON.stringify({ machineId: "m_cs", token: "tok", controlUrl: `ws://127.0.0.1:${server.port}/v1/machine`, t0: 1, ...more }));
    renameSync(join(dir, "boot.next"), bootFile);
  };
  boot();
  const ahead = join(dir, "ahead");
  writeFileSync(ahead, "0");
  const clock = join(dir, "clock.ts");
  writeFileSync(clock, `import { readFileSync } from "node:fs"; const now = Date.now.bind(Date); Date.now = () => now() + Number(readFileSync(${JSON.stringify(ahead)}, "utf8") || 0);`);
  const proc = Bun.spawn(["bun", "--preload", clock, MAIN], {
    env: { ...process.env, BUN_OPTIONS: "", CLOUD_TS_LOCAL: "1", CLOUD_TS_BOOT_FILE: bootFile, CLOUD_TS_HOME: join(dir, "home"), CLOUD_TS_PAUSING_MARK: join(dir, "pausing"), CLOUD_TS_WARM: "", CLOUD_TS_INSTANCE_PROBE: "", ...env },
    stdout: "ignore",
    stderr: "ignore",
  });
  const until = async (n: number, ms = 15_000) => {
    const end = performance.now() + ms;
    while (hellos.length < n && performance.now() < end) await Bun.sleep(10);
    return hellos.length;
  };
  const address = (path: string) => `ws://127.0.0.1:${server.port}${path}`;
  return { hellos, said, keys, address, tell: (m: object) => link!.send(JSON.stringify(m)), proc, boot, until, setAhead: (ms: number) => writeFileSync(ahead, String(ms)), stop: () => (proc.kill(9), server.stop(true)) };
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

/** Woken from a pause it was told of, and linked again: where the host writes the boot file. */
const woken = async (a = settable()) => {
  expect(await a.until(1)).toBe(1);
  await Bun.sleep(300);
  a.proc.kill("SIGUSR1"); // a pause is next: the link closes
  await Bun.sleep(200);
  a.proc.kill("SIGSTOP");
  await Bun.sleep(900);
  a.proc.kill("SIGCONT");
  expect(await a.until(2)).toBe(2);
  return a;
};

for (const relay of ["1", "0"])
  test(`a wake's boot file with only a new key keeps the wake's link, and the next model request has the new key (${relay === "1" ? "through the relay" : "from the environment"})`, async () => {
    const a = settable({ CLOUD_TS_MODEL_PROXY: relay });
    const route = (key: string) => ({ env: { ANTHROPIC_BASE_URL: a.address("/model").replace("ws:", "http:"), ANTHROPIC_AUTH_TOKEN: key } });
    /** A process on the machine asks the model route, as a harness started now would. */
    const ask = async (reqId: string) => {
      const js = "await fetch(process.env.ANTHROPIC_BASE_URL + '/v1/messages', { method: 'POST', headers: { authorization: 'Bearer ' + process.env.ANTHROPIC_AUTH_TOKEN } })";
      a.tell({ op: "exec", reqId, cmd: ["bun", "-e", js] });
      const end = performance.now() + 5_000;
      while (!a.said.some((m) => m.reqId === reqId) && performance.now() < end) await Bun.sleep(10);
      return a.keys.at(-1);
    };
    try {
      expect(await a.until(1)).toBe(1);
      a.boot(route("one"));
      await Bun.sleep(500);
      expect(await ask("r1")).toBe("Bearer one");
      const before = a.hellos.length;
      a.proc.kill("SIGUSR1");
      await Bun.sleep(200);
      a.proc.kill("SIGSTOP");
      await Bun.sleep(900);
      a.proc.kill("SIGCONT");
      expect(await a.until(before + 1)).toBe(before + 1); // the wake's link
      a.boot(route("two"));
      await Bun.sleep(1_500);
      expect(a.hellos.length).toBe(before + 1);
      expect(await ask("r2")).toBe("Bearer two");
    } finally {
      a.stop();
    }
  }, 30_000);

for (const [what, more] of [
  ["machine", { machineId: "m_other" }],
  ["token", { token: "tok2" }],
  ["address", { controlUrl: "" }],
] as const)
  test(`a wake's boot file with another ${what} dials again, as before`, async () => {
    const a = await woken();
    try {
      a.boot({ ...more, ...(what === "address" ? { controlUrl: a.address("/v1/other") } : {}), env: { WAKE_KEY: "new" } });
      expect(await a.until(3, 5_000)).toBe(3);
    } finally {
      a.stop();
    }
  }, 30_000);
