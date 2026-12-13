import { afterAll, beforeAll, expect, test } from "bun:test";
import { mkdirSync, symlinkSync, writeFileSync } from "node:fs";
import { createServer, type Server } from "node:net";
import { join } from "node:path";
import type { MachineInfo } from "@cloud-ts/protocol";
import { NET_NS, type NetConnected } from "@cloud-ts/protocol/ext/index";
import { parseLsofCwds, parseProcStat, parseProcTcpListeners, probeLinuxWorkload, viewedActiveProcesses } from "../apps/machine/src/workload.ts";
import { StreamClient, TermSession } from "../packages/client/src/streams.ts";
import { netFeature } from "../server/control/src/features/net.ts";
import { termFeature } from "../server/control/src/features/term.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// Keep a Cloud machine awake while it runs a dev server (any non-system listening TCP port),
// while a viewer holds an open `net` tunnel (Cloud browser / port forward), or while a viewed
// terminal runs an active child process — and pause it once that work stops (cmux#76271).

const IDLE_PAUSE_MS = 200;

type App = Awaited<ReturnType<typeof start>>;
let app: App;
const dir = tempDir("idle-dev-server");
let externalEcho: Server;
let externalPort = 0;

beforeAll(async () => {
  externalEcho = createServer((s) => s.pipe(s));
  await new Promise<void>((res) => externalEcho.listen(0, "127.0.0.1", res));
  externalPort = (externalEcho.address() as { port: number }).port;
  app = await start({
    port: 0,
    dataDir: dir,
    pool: {},
    warmAgents: "",
    idlePauseMs: IDLE_PAUSE_MS,
    development: false,
    features: [netFeature, termFeature],
    env: { ...process.env, CLOUD_TS_WARM: "", CLOUD_TS_API_TOKEN: undefined },
  });
});

afterAll(() => {
  externalEcho.close();
  app.stop();
  removeDir(dir);
});

async function until<T>(f: () => T | undefined | false | null, ms = 15_000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
    await Bun.sleep(10);
  }
}

async function newMachine(): Promise<MachineInfo> {
  const r = await fetch(`${app.url}/v1/machines`, { method: "POST", body: "{}" });
  const { machine } = (await r.json()) as { machine: MachineInfo };
  return until(() => {
    const m = app.control.getMachine(machine.id);
    return m?.state === "ready" && app.control.isLinked(m.id) ? m : undefined;
  });
}

test("workload parsers handle proc stat, tcp listeners, viewed terminal children and fake /proc fixtures", async () => {
  expect(parseProcStat(42, "42 (node (dev)) S 10 42 42 0 -1 4194304 0")).toEqual({
    pid: 42,
    ppid: 10,
    comm: "node (dev)",
    kthread: false,
    zombie: false,
  });
  expect(parseProcStat(2, "2 (kthreadd) S 0 0 0 0 -1 2097152 0")?.kthread).toBe(true);
  expect(parseProcStat(99, "99 (defunct) Z 10 99 99 0 -1 0 0")?.zombie).toBe(true);

  const tcp = [
    "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode",
    "   0: 0100007F:0BB8 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 50001 1",
    "   1: 0100007F:1435 00000000:0000 01 00000000:00000000 00:00000000 00000000  1000        0 50002 1",
    "   2: 00000000:0016 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 50003 1",
  ].join("\n");
  expect(parseProcTcpListeners(tcp)).toEqual([
    { port: 3000, inode: 50001 },
    { port: 22, inode: 50003 },
  ]);

  const procs = [
    { pid: 10, ppid: 1, comm: "sh", kthread: false, zombie: false },
    { pid: 20, ppid: 10, comm: "vite", kthread: false, zombie: false },
    { pid: 21, ppid: 10, comm: "defunct", kthread: false, zombie: true },
    { pid: 30, ppid: 1, comm: "bash", kthread: false, zombie: false },
  ];
  expect(viewedActiveProcesses(procs, [30])).toEqual([]);
  expect(viewedActiveProcesses(procs, [10])).toEqual(["vite"]);
  expect(
    [...parseLsofCwds("p100\ncnode\nn/home/m\np200\ncnode\nn/other\np300\ncnode\nn/home/m/project\n", "/home/m")],
  ).toEqual([100, 300]);

  const fakeProc = tempDir("fake-proc");
  try {
    mkdirSync(join(fakeProc, "net"), { recursive: true });
    // Port 3000 (dev server, inode 1001), port 4100 (own model proxy, inode 1002),
    // port 22 (sshd system daemon, inode 1003), port 9999 (unrelated host server, inode 1004).
    writeFileSync(
      join(fakeProc, "net/tcp"),
      [
        "  sl local_address rem_address st tx rx tr tm retrnsmt uid timeout inode",
        "   0: 0100007F:0BB8 00000000:0000 0A 0:0 0:0 0 1000 0 1001",
        "   1: 0100007F:1004 00000000:0000 0A 0:0 0:0 0 1000 0 1002",
        "   2: 00000000:0016 00000000:0000 0A 0:0 0:0 0 0 0 1003",
        "   3: 0100007F:270F 00000000:0000 0A 0:0 0:0 0 1000 0 1004",
      ].join("\n"),
    );
    const mk = (pid: number, ppid: number, comm: string, sockInode?: number, cwd?: string) => {
      mkdirSync(join(fakeProc, String(pid), "fd"), { recursive: true });
      writeFileSync(join(fakeProc, String(pid), "stat"), `${pid} (${comm}) S ${ppid} ${pid} ${pid} 0 -1 0 0\n`);
      if (sockInode) symlinkSync(`socket:[${sockInode}]`, join(fakeProc, String(pid), "fd", "3"));
      if (cwd) symlinkSync(cwd, join(fakeProc, String(pid), "cwd"));
    };
    mk(100, 1, "bun", 1002, "/home/m"); // agent itself (ownPort 4100)
    mk(101, 100, "node", 1001, "/home/m"); // user dev server on 3000
    mk(200, 1, "sshd", 1003, "/"); // system daemon on 22
    mk(300, 1, "bun", 1004, "/other"); // unrelated host process on 9999

    // Real VM mode (no localHome): sees user dev server 3000 and 9999, ignores ownPort 4100 and sshd 22.
    const vm = await probeLinuxWorkload({ procDir: fakeProc, ownPid: 100, ownPorts: new Set([4100]), viewedShellPids: [] });
    expect(vm).toEqual({ busy: true, ports: [3000, 9999], processes: [] });

    // LocalDriver mode (localHome = /home/m): sees only this machine's dev server 3000, ignores unrelated host 9999.
    const local = await probeLinuxWorkload({ procDir: fakeProc, ownPid: 100, ownPorts: new Set([4100]), viewedShellPids: [], localHome: "/home/m" });
    expect(local).toEqual({ busy: true, ports: [3000], processes: [] });
  } finally {
    removeDir(fakeProc);
  }
});

test("a machine stays awake while a dev server listens on a TCP port, and pauses once it stops", async () => {
  const m = await newMachine();
  const c = new StreamClient({ baseUrl: app.url });
  let text = "";
  const term = new TermSession(
    c,
    { machineId: m.id, termId: "t-dev", cols: 80, rows: 24, create: { cmd: ["/bin/sh"] } },
    {
      data(b, done) {
        text += new TextDecoder().decode(b);
        done();
      },
      reset() {
        text = "";
      },
      exit() {},
    },
  );
  try {
    // Start a real loopback HTTP dev server inside the machine, then detach the terminal so
    // only the listening TCP port (no attached viewer or running turn) keeps it awake.
    term.write(
      `bun -e 'const s = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch: () => new Response("ok") }); console.log("DEV_PORT=" + s.port); setInterval(() => {}, 60000);'\n`,
    );
    await until(() => /DEV_PORT=\d+/.test(text));
    c.close();

    // Past several idle windows: the dev server keeps the machine awake.
    await Bun.sleep(IDLE_PAUSE_MS * 4 + 150);
    expect(app.control.getMachine(m.id)?.state).toBe("ready");

    // Stop the dev server terminal -> machine now pauses for idleness.
    await fetch(`${app.url}/v1/machines/${m.id}/terminals/t-dev`, { method: "DELETE" });
    await until(() => app.control.getMachine(m.id)?.state === "paused");
    expect(app.control.getMachine(m.id)?.state).toBe("paused");
  } finally {
    c.close();
    await fetch(`${app.url}/v1/machines/${m.id}/terminals/t-dev`, { method: "DELETE" }).catch(() => {});
  }
});

test("a machine stays awake while a viewer holds an open net tunnel, and pauses once closed", async () => {
  const m = await newMachine();
  const c = new StreamClient({ baseUrl: app.url });
  try {
    // Connect to an external host port not owned by the machine, isolating `netFeature.hasActivity`.
    const tunnel = await c.stream<NetConnected>(NET_NS, "connect", { machineId: m.id, port: externalPort });
    expect(tunnel.result.port).toBe(externalPort);

    await Bun.sleep(IDLE_PAUSE_MS * 4 + 150);
    expect(app.control.getMachine(m.id)?.state).toBe("ready");

    tunnel.close();
    c.close();
    await until(() => app.control.getMachine(m.id)?.state === "paused");
    expect(app.control.getMachine(m.id)?.state).toBe("paused");
  } finally {
    c.close();
  }
});

test("a viewed terminal running an active child process keeps the machine awake; an idle shell pauses", async () => {
  const m = await newMachine();
  const c = new StreamClient({ baseUrl: app.url });
  let text = "";
  const term = new TermSession(
    c,
    { machineId: m.id, termId: "t-proc", cols: 80, rows: 24, create: { cmd: ["/bin/sh"] } },
    {
      data(b, done) {
        text += new TextDecoder().decode(b);
        done();
      },
      reset() {
        text = "";
      },
      exit() {},
    },
  );
  try {
    // Run a non-listening foreground child process (`sleep`) with zero output while viewed.
    term.write("echo START; sleep 60\n");
    await until(() => text.includes("START"));

    await Bun.sleep(IDLE_PAUSE_MS * 4 + 150);
    expect(app.control.getMachine(m.id)?.state).toBe("ready");

    // Interrupt the child process so only the idle shell prompt remains viewed -> pauses.
    term.write("\x03echo IDLE_NOW\n");
    await until(() => text.includes("IDLE_NOW"));
    await until(() => app.control.getMachine(m.id)?.state === "paused");
    expect(app.control.getMachine(m.id)?.state).toBe("paused");
  } finally {
    c.close();
    await fetch(`${app.url}/v1/machines/${m.id}/terminals/t-proc`, { method: "DELETE" }).catch(() => {});
  }
});
