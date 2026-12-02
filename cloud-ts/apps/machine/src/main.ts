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

const bootT0 = Number(process.env.CLOUD_TS_BOOT_T0 ?? 0) || performance.timeOrigin;
const controlUrl = must("CLOUD_TS_CONTROL"); // ws://host:port/v1/machine
const machineId = must("CLOUD_TS_MACHINE_ID");
const token = must("CLOUD_TS_MACHINE_TOKEN");
const home = process.env.CLOUD_TS_HOME ?? homedir();
const chatsDir = join(home, "chats");
mkdirSync(chatsDir, { recursive: true });

// Warm targets per harness, e.g. CLOUD_TS_WARM="claude:1,codex:0".
const warmTargets = new Map<AgentKind, number>(
  (process.env.CLOUD_TS_WARM ?? "")
    .split(",")
    .filter(Boolean)
    .map((p) => {
      const [k, n] = p.split(":");
      return [k as AgentKind, Number(n ?? 1)];
    }),
);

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
  machineId,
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
function connect() {
  const url = `${controlUrl}?machine=${encodeURIComponent(machineId)}&token=${encodeURIComponent(token)}`;
  const sock = new WebSocket(url);
  sock.binaryType = "arraybuffer";
  ws = sock;
  sock.onopen = () => {
    backoff = 50;
    sock.send(
      JSON.stringify({
        op: "hello",
        machineId,
        version: PROTOCOL_VERSION,
        warm: warmCounts(),
        bootMs: Math.round(Date.now() - bootT0),
      } satisfies FromMachine),
    );
    for (const s of outbox.splice(0)) sock.send(s);
  };
  sock.onmessage = (e) => {
    if (typeof e.data === "string") return void handle(parse<ToMachine>(e.data));
    const f = binParse(new Uint8Array(e.data as ArrayBuffer));
    if (f) exts.get(f.ns)?.handleBin?.(f.payload, api);
  };
  sock.onclose = () => {
    if (ws === sock) ws = null;
    // A local-driver machine whose control plane died is an orphan: exit instead of redialing.
    if (process.env.CLOUD_TS_LOCAL && process.ppid === 1) process.exit(0);
    setTimeout(connect, backoff);
    backoff = Math.min(backoff * 2, 5000);
  };
  sock.onerror = () => {};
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

connect();
