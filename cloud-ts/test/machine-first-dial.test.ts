import { expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import { connect, createServer, type Socket } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const MAIN = resolve(import.meta.dir, "../apps/machine/src/main.ts");

/** A control plane that answers hellos after the first `lost`, each `answerMs` later, and a machine agent dialing it. */
const machine = (lost = 0, answerMs = 0) => {
  const hellos: number[] = [];
  const server = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    fetch: (req, srv) => (srv.upgrade(req) ? undefined : new Response("no", { status: 400 })),
    websocket: {
      message: (ws, m) => {
        if (typeof m !== "string" || JSON.parse(m).op !== "hello") return;
        hellos.push(performance.now());
        if (hellos.length > lost) setTimeout(() => ws.send(JSON.stringify({ op: "link.seq", seq: null })), answerMs);
      },
    },
  });
  const run = (through = server.port, stderr: "ignore" | "pipe" = "ignore", instanceFile = "") => {
    const dir = mkdtempSync(join(tmpdir(), "first-dial-"));
    mkdirSync(join(dir, "boot"), { recursive: true });
    const bootFile = join(dir, "boot", "boot.json");
    writeFileSync(bootFile, JSON.stringify({ machineId: "m_fd", token: "tok", controlUrl: `ws://127.0.0.1:${through}/v1/machine`, t0: 1, ...(instanceFile && { instance: "source" }) }));
    return Bun.spawn(["bun", MAIN], {
      env: {
        ...process.env,
        BUN_OPTIONS: "",
        CLOUD_TS_LOCAL: "1",
        CLOUD_TS_BOOT_FILE: bootFile,
        CLOUD_TS_HOME: join(dir, "home"),
        CLOUD_TS_PAUSING_MARK: join(dir, "pausing"),
        CLOUD_TS_WARM: "",
        CLOUD_TS_INSTANCE_PROBE: instanceFile && `cat ${instanceFile}`,
        CLOUD_TS_DIAL_LATE_MS: "300",
        CLOUD_TS_HELLO_WAIT_MS: "500",
      },
      stdout: "ignore",
      stderr,
    });
  };
  return { hellos, server, run };
};
const until = async (ok: () => boolean, ms: number) => {
  const end = performance.now() + ms;
  while (!ok() && performance.now() < end) await Bun.sleep(20);
  return ok();
};

// A new machine's first connections can hang: taken, never answered, never closed. The agent waited for every one of
// them to end (125 s in production) before it dialed again, though a new connection would have opened at once.
test("a first dial that hangs is not waited out: a later attempt links the machine, once", async () => {
  const m = machine();
  const held: Socket[] = [];
  const proxy = createServer((c) => {
    c.on("error", () => {});
    held.push(c);
    if (held.length <= 2) return; // the first two are never answered
    const up = connect(m.server.port!, "127.0.0.1");
    up.on("error", () => {});
    c.pipe(up).pipe(c);
  });
  await new Promise<void>((r) => proxy.listen(0, "127.0.0.1", r));
  const proc = m.run((proxy.address() as { port: number }).port);
  try {
    expect(await until(() => m.hellos.length === 1, 15_000)).toBe(true);
    // Linked: no attempt follows, so no second hello and no fourth connection.
    await Bun.sleep(1_500);
    expect(m.hellos.length).toBe(1);
    expect(held.length).toBe(3);
  } finally {
    proc.kill();
    for (const c of held) c.destroy();
    proxy.close();
    m.server.stop(true);
  }
}, 30_000);

// A control plane that refuses is dialed again on the backoff, as before.
test("a refused dial still redials on its own backoff", async () => {
  const asked: number[] = [];
  const m = machine();
  const proxy = createServer((c) => {
    c.on("error", () => {});
    asked.push(performance.now());
    c.destroy();
  });
  await new Promise<void>((r) => proxy.listen(0, "127.0.0.1", r));
  const proc = m.run((proxy.address() as { port: number }).port);
  try {
    expect(await until(() => asked.length >= 5, 15_000)).toBe(true);
    // 50, 100, 200, 400 ms: the fifth is well inside 3 s, and none is extra beside the backoff's own.
    expect(asked[4]! - asked[0]!).toBeLessThan(3_000);
    expect(asked[4]! - asked[0]!).toBeGreaterThan(600);
  } finally {
    proc.kill();
    proxy.close();
    m.server.stop(true);
  }
}, 30_000);

// The other way such a connection dies: it opens, and then carries nothing. The hello is lost and no close comes.
test("a hello that is never answered is a dead link: the machine dials again, and keeps the link that answers", async () => {
  const m = machine(1);
  const proc = m.run();
  try {
    expect(await until(() => m.hellos.length === 2, 15_000)).toBe(true);
    await Bun.sleep(3_000);
    expect(m.hellos.length).toBe(2);
  } finally {
    proc.kill();
    m.server.stop(true);
  }
}, 30_000);

// No control plane takes a hello and stays silent, but one that did would keep its link, not lose it every few seconds.
test("a control plane that never answers a hello is dialed at most three more times, then keeps its link", async () => {
  const m = machine(Number.POSITIVE_INFINITY);
  const proc = m.run();
  try {
    // 0.5, 1 and 2 s of waiting, each seen by a tick of 1 s.
    expect(await until(() => m.hellos.length === 4, 20_000)).toBe(true);
    await Bun.sleep(8_000);
    expect(m.hellos.length).toBe(4);
  } finally {
    proc.kill();
    m.server.stop(true);
  }
}, 45_000);

// What a slow start's journal says: every step of every dial, and nothing that names or opens the machine.
test("the agent's journal has each dial's steps, with no address and no token", async () => {
  const m = machine(1);
  const proc = m.run(undefined, "pipe");
  try {
    expect(await until(() => m.hellos.length === 2, 15_000)).toBe(true);
    await Bun.sleep(300);
    proc.kill();
    const lines = (await new Response(proc.stderr as ReadableStream).text()).split("\n").filter((l) => l.startsWith("link "));
    const steps = lines.map((l) => l.replace(/(\w+): .*$/, "$1").replace(/^link /, ""));
    expect(steps).toEqual(["dial=1 try=1 start", "dial=1 try=1 opened", "dial=1 try=1 hello", "dial=1 unanswered", "dial=2 try=1 start", "dial=2 try=1 opened", "dial=2 try=1 hello", "dial=2 answered"]);
    expect(lines.join("\n")).not.toMatch(/tok|ws:|127\.0\.0\.1|m_fd/);
  } finally {
    proc.kill();
    m.server.stop(true);
  }
}, 30_000);

test("a clone frozen before its source's hello was answered says none of its own", async () => {
  const m = machine(Number.POSITIVE_INFINITY);
  const instance = join(mkdtempSync(join(tmpdir(), "first-dial-host-")), "instance");
  writeFileSync(instance, "source\n");
  const proc = m.run(undefined, "ignore", instance);
  try {
    expect(await until(() => m.hellos.length === 1, 15_000)).toBe(true);
    writeFileSync(instance, "clone\n"); // it wakes on another host, and no clock says so
    await Bun.sleep(5_000); // past the wait for an answer, twice over
    expect(m.hellos.length).toBe(1);
  } finally {
    proc.kill();
    m.server.stop(true);
  }
}, 30_000);

// The pool pauses its spares; one can be frozen between its hello and the answer.
test("an agent paused before it read the answer keeps its link when it wakes", async () => {
  const m = machine(0, 300);
  const proc = m.run();
  try {
    expect(await until(() => m.hellos.length === 1, 15_000)).toBe(true);
    proc.kill("SIGSTOP"); // before the answer is sent
    await Bun.sleep(4_000); // longer than the wait for one
    proc.kill("SIGCONT");
    await Bun.sleep(3_000);
    expect(m.hellos.length).toBe(1);
  } finally {
    proc.kill("SIGCONT");
    proc.kill();
    m.server.stop(true);
  }
}, 30_000);
