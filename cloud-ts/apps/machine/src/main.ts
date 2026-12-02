// The machine agent: one process on each Cloud machine. It dials OUT to the control plane
// over a single WebSocket (no inbound port, no tunnel to set up before the first byte), hosts
// agent harnesses with a warm pool, PTYs and exec, and streams everything back on that socket.

import { homedir } from "node:os";
import { join } from "node:path";
import { mkdirSync } from "node:fs";
import type { AgentKind, FromMachine, ToMachine } from "@cloud-ts/protocol";
import { PROTOCOL_VERSION, parse } from "@cloud-ts/protocol";
import { binFrame, binParse } from "../../../packages/protocol/src/ext/bin.ts";
import { AcpHost } from "./agents/acp.ts";
import { EchoHost } from "./agents/echo.ts";
import type { AgentHost, AgentSession, StartOpts } from "./agents/types.ts";
import { MACHINE_EXTS } from "./ext/index.ts";
import type { MachineApi } from "./ext/types.ts";
import { type Identity, ownsIdentity, watchBootFile, watchResume, writePidFile } from "./boot.ts";

let bootT0 = Number(process.env.CLOUD_TS_BOOT_T0 ?? 0) || performance.timeOrigin;
// Who this machine is: from the environment when the host starts one agent per machine, or
// from a boot file that arrives later when the agent starts from an image (see boot.ts).
const bootFile = process.env.CLOUD_TS_BOOT_FILE;
let id: Identity | null = bootFile
  ? null
  : { machineId: must("CLOUD_TS_MACHINE_ID"), token: must("CLOUD_TS_MACHINE_TOKEN"), controlUrl: must("CLOUD_TS_CONTROL") };
const home = process.env.CLOUD_TS_HOME ?? homedir();
const chatsDir = join(home, "chats");
mkdirSync(chatsDir, { recursive: true });

// Warm targets per harness, e.g. CLOUD_TS_WARM="claude:1,codex:0".
function parseWarm(s: string) {
  return new Map<AgentKind, number>(
    s
      .split(",")
      .filter(Boolean)
      .map((p) => {
        const [k, n] = p.split(":");
        return [k as AgentKind, Number(n ?? 1)];
      }),
  );
}
const warmTargets = parseWarm(process.env.CLOUD_TS_WARM ?? "");

const hosts: Record<AgentKind, AgentHost> = {
  echo: new EchoHost(chatsDir),
  claude: new AcpHost("claude", chatsDir, process.env, extMcpServers),
  codex: new AcpHost("codex", chatsDir, process.env, extMcpServers),
};
function extMcpServers(cwd: string) {
  return MACHINE_EXTS.flatMap((e) => e.mcpServers?.(cwd, api) ?? []);
}
for (const k of ["claude", "codex"] as const) (hosts[k] as AcpHost).onWarmChange = () => send({ op: "warm", warm: warmCounts() });
for (const [k, n] of warmTargets) hosts[k].fill(n);

const sessions = new Map<string, AgentSession>();
const terms = new Map<string, { proc: ReturnType<typeof Bun.spawn> }>();

let ws: WebSocket | null = null;
const outbox: string[] = [];
function send(m: FromMachine) {
  const s = JSON.stringify(m);
  if (ws && ws.readyState === WebSocket.OPEN) ws.send(s);
  else outbox.push(s);
}

function warmCounts(): Partial<Record<AgentKind, number>> {
  const out: Partial<Record<AgentKind, number>> = {};
  for (const k of ["claude", "codex"] as const) out[k] = hosts[k].ready;
  return out;
}

const api: MachineApi = {
  get machineId() {
    return id?.machineId ?? "";
  },
  home,
  chatsDir,
  send,
  sendBin: (ns, payload) => {
    if (!ws || ws.readyState !== WebSocket.OPEN) return false;
    ws.send(binFrame(ns, payload));
    return true;
  },
  reply: (req, body) => send({ op: "ext", ns: req.ns, type: `${req.type}.result`, id: req.id, body }),
  sessions,
  endSession: (sessionId) => {
    sessions.get(sessionId)?.close();
    sessions.delete(sessionId);
  },
};
const exts = new Map(MACHINE_EXTS.map((e) => [e.ns, e]));
for (const e of MACHINE_EXTS) void e.init?.(api);

let backoff = 50;
let gen = 0; // bumped on every rebind, park and forced redial, so an older socket stops retrying
let parked = false; // link closed on purpose before a pause; a resume or a boot-file write reopens it
let parkedTicks = 0;
let retry: Timer | null = null;
let boundRaw = "";
let connecting = false; // a dial is in flight (attempts open, no hello yet)
const dbg = (s: string) => {
  if (process.env.CLOUD_TS_DEBUG) process.stderr.write(`[machine ${new Date().toISOString().slice(11, 23)}] ${s}\n`);
};

/** Drop the current socket and dial now. `verify` gates the hello while the handshake runs. */
function dial(verify: Promise<boolean> = Promise.resolve(true)) {
  dbg("dial");
  const g = ++gen;
  if (retry) clearTimeout(retry);
  const old = ws;
  ws = null;
  old?.close();
  backoff = 50;
  parked = false;
  connecting = true;
  connect(g, verify, HEDGE_MS);
}

// A machine that just woke may not reach the network for its first moments, and a lost first
// packet costs a full second before the kernel sends it again. So a dial that follows a wake
// starts a few attempts a little apart and keeps the first that opens.
const HEDGE_MS = process.env.CLOUD_TS_LOCAL ? [0] : [0, 25, 50, 100, 150, 200, 300, 400, 600, 800];

function connect(g: number, verify: Promise<boolean> = Promise.resolve(true), stagger: number[] = [0]) {
  const me = id;
  if (g !== gen || !me || parked) return;
  const url = `${me.controlUrl}?machine=${encodeURIComponent(me.machineId)}&token=${encodeURIComponent(me.token)}`;
  let winner: WebSocket | null = null;
  const tries = new Set<WebSocket>();
  let waiting = stagger.length;
  const timers: Timer[] = [];
  const again = () => {
    // A local-driver machine whose control plane died is an orphan: exit instead of redialing.
    if (process.env.CLOUD_TS_LOCAL && process.ppid === 1) process.exit(0);
    connecting = false; // waiting between tries: a "dial now" may cut the wait short
    retry = setTimeout(() => connect(g, verify), backoff);
    backoff = Math.min(backoff * 2, 5000);
  };
  const attempt = () => {
    waiting--;
    if (winner || g !== gen) return;
    const sock = new WebSocket(url);
    sock.binaryType = "arraybuffer";
    tries.add(sock);
    sock.onopen = async () => {
      if (winner || g !== gen) return sock.close();
      winner = sock;
      for (const t of timers) clearTimeout(t);
      waiting = 0;
      for (const s of tries) if (s !== sock) s.close();
      dbg("socket open");
      if (!(await verify)) {
        // A clone that woke holding its source's identity: say nothing, wait for a boot file.
        if (g === gen) {
          gen++;
          id = null;
          boundRaw = "";
          connecting = false;
        }
        return sock.close();
      }
      if (g !== gen) return sock.close();
      ws = sock;
      backoff = 50;
      sock.send(
        JSON.stringify({
          op: "hello",
          machineId: me.machineId,
          version: PROTOCOL_VERSION,
          warm: warmCounts(),
          bootMs: Math.round(Date.now() - bootT0),
        } satisfies FromMachine),
      );
      connecting = false;
      dbg("hello sent");
      for (const s of outbox.splice(0)) sock.send(s);
    };
    sock.onmessage = (e) => {
      if (typeof e.data === "string") return void handle(parse<ToMachine>(e.data));
      const f = binParse(new Uint8Array(e.data as ArrayBuffer));
      if (f) exts.get(f.ns)?.handleBin?.(f.payload, api);
    };
    sock.onclose = () => {
      tries.delete(sock);
      if (ws === sock) ws = null;
      if (g !== gen) return;
      // Redial when the link is lost, or when every attempt of this round has failed.
      if (winner === sock || (!winner && tries.size === 0 && waiting === 0)) again();
    };
    sock.onerror = () => {};
  };
  for (const ms of stagger) {
    if (ms === 0) attempt();
    else timers.push(setTimeout(attempt, ms));
  }
}

/** Close the link on purpose (the host is about to pause this machine) and wait for a resume. */
function park() {
  dbg("park");
  if (parked) return;
  parked = true;
  parkedTicks = 0;
  connecting = false;
  gen++;
  if (retry) clearTimeout(retry);
  const old = ws;
  ws = null;
  old?.close();
}

/** The host check, started after the caller has opened its sockets (the probe forks). */
const soon = (i: Identity) => new Promise<boolean>((res) => setTimeout(() => void ownsIdentity(i).then(res), 0));

/** An identity without the fields that change on every write. */
const stable = (i: Identity) => JSON.stringify({ ...i, t0: 0 });

/** Take a boot file's identity. A rewrite of the current one only means "dial now". */
function bind(next: Identity) {
  dbg("boot file");
  const key = stable(next);
  if (key === boundRaw) {
    if (parked || (!ws && !connecting)) dial();
    return;
  }
  // Dial at once; whether the file is this host's is checked while the socket connects (a
  // clone starts with its source's file on disk, and must not say hello with it).
  const owns = soon(next);
  boundRaw = key;
  if (next.t0) bootT0 = next.t0;
  id = next;
  dial(owns);
  void owns.then((ok) => {
    if (!ok || id !== next) return;
    dbg("identity is this host's");
    let envChanged = false;
    for (const [k, v] of Object.entries(next.env ?? {})) {
      if (process.env[k] === v) continue;
      process.env[k] = v;
      envChanged = true;
    }
    // Harnesses warmed before the identity arrived lack its env: replace them, off the dial path.
    if (envChanged) for (const k of ["claude", "codex"] as const) hosts[k].shutdown();
    for (const [k, n] of next.warm === undefined ? warmTargets : parseWarm(next.warm)) hosts[k].fill(n);
  });
}

async function handle(m: ToMachine) {
  switch (m.op) {
    case "ping":
      return send({ op: "pong", at: m.at });
    case "session.start": {
      const t = performance.now();
      try {
        let opts: StartOpts = { sessionId: m.sessionId, model: m.model, effort: m.effort, mode: m.mode, cwd: m.cwd, env: m.env };
        for (const e of MACHINE_EXTS) opts = { ...opts, ...((await e.beforeSessionStart?.(opts, api)) ?? {}) };
        sessions.get(m.sessionId)?.close(); // a restart of the same session replaces its harness
        const { session, warmHit } = await hosts[m.agent].start(
          opts,
          (ev) => send({ op: "session.event", sessionId: m.sessionId, ev }),
        );
        sessions.set(m.sessionId, session);
        send({ op: "session.ready", sessionId: m.sessionId, warmHit, ms: Math.round(performance.now() - t) });
        send({ op: "warm", warm: warmCounts() });
        // Pipelined first prompt: no extra round trip between "ready" and "send".
        if (m.prompt) void session.prompt(m.prompt);
      } catch (e) {
        send({ op: "session.event", sessionId: m.sessionId, ev: { t: "error", message: (e as Error).message } });
        send({ op: "session.event", sessionId: m.sessionId, ev: { t: "status", status: "error", detail: (e as Error).message } });
      }
      return;
    }
    case "session.prompt":
      return void sessions.get(m.sessionId)?.prompt(m.text);
    case "session.cancel":
      return sessions.get(m.sessionId)?.cancel();
    case "session.permission":
      return sessions.get(m.sessionId)?.answerPermission(m.requestId, m.optionId);
    case "term.open": {
      const shell = process.env.SHELL ?? "/bin/sh";
      const proc = Bun.spawn(m.cmd ?? [shell, "-l"], {
        cwd: m.cwd ?? home,
        env: { ...process.env, TERM: "xterm-256color" },
        terminal: {
          cols: m.cols,
          rows: m.rows,
          data: (_t, d) => send({ op: "term.data", termId: m.termId, data: Buffer.from(d).toString("base64") }),
        },
      });
      terms.set(m.termId, { proc });
      void proc.exited.then((code) => {
        terms.delete(m.termId);
        send({ op: "term.exit", termId: m.termId, code });
      });
      return;
    }
    case "term.input":
      return terms.get(m.termId)?.proc.terminal?.write(Buffer.from(m.data, "base64"));
    case "term.resize":
      return terms.get(m.termId)?.proc.terminal?.resize(m.cols, m.rows);
    case "term.close":
      return terms.get(m.termId)?.proc.kill();
    case "ext": {
      const e = exts.get(m.ns);
      if (!e) return m.id ? api.reply(m, { error: `no machine extension ${m.ns}` }) : undefined;
      try {
        await e.handle(m, api);
      } catch (err) {
        if (m.id) api.reply(m, { error: (err as Error).message });
      }
      return;
    }
    case "exec": {
      // env: the live process.env, so what a machine extension set there (e.g. git wiring) reaches exec too.
      const p = Bun.spawn(m.cmd, { cwd: m.cwd ?? home, env: process.env, stdout: "pipe", stderr: "pipe" });
      const timer = m.timeoutMs ? setTimeout(() => p.kill(), m.timeoutMs) : null;
      const [stdout, stderr, code] = await Promise.all([new Response(p.stdout).text(), new Response(p.stderr).text(), p.exited]);
      if (timer) clearTimeout(timer);
      return send({ op: "exec.result", reqId: m.reqId, code, stdout, stderr });
    }
  }
}

function must(k: string): string {
  const v = process.env[k];
  if (!v) throw new Error(`missing ${k}`);
  return v;
}

for (const sig of ["SIGTERM", "SIGINT"] as const)
  process.on(sig, () => {
    for (const h of Object.values(hosts)) h.shutdown();
    for (const e of MACHINE_EXTS) e.shutdown?.();
    for (const s of sessions.values()) s.close();
    process.exit(0);
  });

writePidFile();
process.on("SIGUSR1", park);
if (bootFile) {
  watchBootFile(bootFile, (next) => bind(next));
  // A gap in this process's time is a resume from pause, or a clone waking from a memory
  // snapshot. Parked, any gap counts and the link reopens at once; linked, only a long one
  // does. The identity is checked against the host while the socket connects.
  watchResume(
    () => (parked ? 400 : 5000),
    (gap) => {
      dbg(`resume gap ${Math.round(gap)} ms`);
      if (id) dial(soon(id));
    },
  );
} else dial();
// A parked machine that is never paused redials after 30 s.
setInterval(() => {
  if (parked && ++parkedTicks >= 30) dial();
}, 1000);
