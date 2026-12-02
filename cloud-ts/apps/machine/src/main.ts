// The machine agent: one process on each Cloud machine. It dials OUT to the control plane
// over a single WebSocket (no inbound port, no tunnel to set up before the first byte), hosts
// agent harnesses with a warm pool, PTYs and exec, and streams everything back on that socket.

import { homedir } from "node:os";
import { join } from "node:path";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import type { AgentKind, ChatEvent, FromMachine, HarnessInfo, SessionResume, ToMachine } from "@cloud-ts/protocol";
import { PROTOCOL_VERSION, parse } from "@cloud-ts/protocol";
import { binFrame, binParse } from "../../../packages/protocol/src/ext/bin.ts";
import { AcpHost } from "./agents/acp.ts";
import { EchoHost } from "./agents/echo.ts";
import { ACP_KINDS, type AcpKind } from "./agents/registry.ts";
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

// One host per harness in the registry (agents/registry.ts), plus the built-in echo.
const acpHosts = Object.fromEntries(
  ACP_KINDS.map((k) => {
    const h = new AcpHost(k, chatsDir, process.env, extMcpServers);
    h.onWarmChange = sendWarm;
    return [k, h];
  }),
) as Record<AcpKind, AcpHost>;
const hosts: Record<AgentKind, AgentHost> = { echo: new EchoHost(chatsDir), ...acpHosts };
/** The MCP servers machine extensions configure every ACP session with, whatever its harness. */
function extMcpServers(cwd: string) {
  return MACHINE_EXTS.flatMap((e) => e.mcpServers?.(cwd, api) ?? []);
}
for (const [k, n] of warmTargets) hosts[k]?.fill(n);

const sessions = new Map<string, AgentSession>();

// What loads each session again after this process is gone (a machine restart from disk):
// the harness's own session id, its folder and the thread's settings. `null` is a session that
// was ended here (its chat moved off this machine): it is not loaded again by a later prompt,
// only started again by a session.start.
const indexPath = join(chatsDir, ".sessions.json");
let index: Record<string, SessionResume | null> = {};
try {
  index = JSON.parse(readFileSync(indexPath, "utf8")) as Record<string, SessionResume | null>;
} catch {
  // first boot
}
function remember(sessionId: string) {
  const info = sessions.get(sessionId)?.resumeInfo?.();
  if (!info || JSON.stringify(index[sessionId]) === JSON.stringify(info)) return;
  index[sessionId] = info;
  writeFileSync(indexPath, JSON.stringify(index));
}
/** Stops a session's harness and forgets it, so nothing loads it again by itself. */
function endSession(sessionId: string) {
  sessions.get(sessionId)?.close();
  sessions.delete(sessionId);
  if (index[sessionId] === null) return;
  const known = sessionId in index;
  index[sessionId] = null;
  if (known) writeFileSync(indexPath, JSON.stringify(index));
}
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
  for (const k of ACP_KINDS) if (k === "claude" || k === "codex" || hosts[k].ready || warmTargets.has(k)) out[k] = hosts[k].ready;
  return out;
}

/** Every harness in the registry: installed or not, and its models, modes and commands once known. */
function harnesses(): HarnessInfo[] {
  return ACP_KINDS.map((k) => acpHosts[k].info());
}

// Warm counts and harness info change in bursts (a refill reports its options, then its
// commands); one message per tick carries the latest.
let warmQueued = false;
function sendWarm() {
  if (warmQueued) return;
  warmQueued = true;
  queueMicrotask(() => {
    warmQueued = false;
    send({ op: "warm", warm: warmCounts(), harnesses: harnesses() });
  });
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
  endSession,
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
        harnesses: harnesses(),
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

function sessionEvent(sessionId: string, ev: ChatEvent) {
  send({ op: "session.event", sessionId, ev });
}

function sessionError(sessionId: string, message: string) {
  sessionEvent(sessionId, { t: "error", message });
  sessionEvent(sessionId, { t: "status", status: "error", detail: message });
}

/** Tells the control plane a session is usable, with the harness's session id and the pickers. */
function announce(sessionId: string, warmHit: boolean, ms: number, resumed: boolean) {
  const session = sessions.get(sessionId);
  if (!session) return;
  send({ op: "session.ready", sessionId, warmHit, ms, acpSessionId: session.resumeInfo?.()?.acpSessionId, options: session.options?.(), resumed });
  remember(sessionId);
}

type Start = { host: AgentHost; opts: StartOpts };
const opening = new Map<string, { key: string; p: Promise<AgentSession | null> }>();

/**
 * Starts (or loads, with `opts.load` / `opts.resume`) a session. `key` names the request: the
 * same request arriving again while it is still starting (a control plane retry) joins that
 * start, so it never starts two agents. A different one is a restart of the session (it moved
 * to another folder, or its chat came back): it runs after the start under way, and the
 * harness the session had is closed before the new one starts.
 */
function openSession(sessionId: string, key: string, prepare: () => Start | Promise<Start>): Promise<AgentSession | null> {
  const prev = opening.get(sessionId);
  if (prev?.key === key) return prev.p;
  const t = performance.now();
  const p = (async () => {
    await prev?.p;
    const { host, opts } = await prepare();
    sessions.get(sessionId)?.close();
    sessions.delete(sessionId);
    let started: AgentSession | undefined; // set once the start returned; events before that are the start's own
    const { session, warmHit } = await host.start(opts, (ev) => {
      sessionEvent(sessionId, ev);
      if (!started || sessions.get(sessionId) !== started) return;
      // A session that brought its agent back by itself (the process had died) may have a new
      // harness session id and has its settings applied again: record both, here and upstream.
      if (ev.t === "resumed") queueMicrotask(() => announce(sessionId, false, 0, true));
      else if (ev.t === "config") queueMicrotask(() => remember(sessionId));
    });
    started = session;
    sessions.set(sessionId, session);
    announce(sessionId, warmHit, Math.round(performance.now() - t), !!opts.resume);
    sendWarm();
    return session;
  })()
    .catch((e: Error) => {
      sessionError(sessionId, e.message);
      return null;
    })
    .finally(() => {
      if (opening.get(sessionId)?.p === p) opening.delete(sessionId);
    });
  opening.set(sessionId, { key, p });
  return p;
}

/**
 * The live session, or the one this machine lost (it restarted): loaded again from the
 * index on disk, or from what the control plane knows (`hint`). A session that was ended
 * here stays ended until it is started again.
 */
function sessionFor(sessionId: string, hint?: SessionResume): Promise<AgentSession | null> {
  const live = sessions.get(sessionId);
  if (live) return Promise.resolve(live);
  const pending = opening.get(sessionId);
  if (pending) return pending.p;
  const resume = sessionId in index ? index[sessionId] : hint;
  const host = resume && hosts[resume.agent as AgentKind];
  if (!resume || !host) {
    sessionError(sessionId, "this machine no longer has the session, and nothing to load it from");
    return Promise.resolve(null);
  }
  const opts: StartOpts = { sessionId, model: resume.model, effort: resume.effort, mode: resume.mode, config: resume.config, cwd: resume.cwd, resume };
  return openSession(sessionId, `resume ${JSON.stringify(resume)}`, () => ({ host, opts }));
}

async function handle(m: ToMachine) {
  switch (m.op) {
    case "ping":
      return send({ op: "pong", at: m.at });
    case "session.start": {
      const host = hosts[m.agent];
      if (!host) return sessionError(m.sessionId, `no harness ${m.agent} on this machine`);
      const starting = openSession(m.sessionId, JSON.stringify(m), async () => {
        let opts: StartOpts = { sessionId: m.sessionId, model: m.model, effort: m.effort, mode: m.mode, cwd: m.cwd, env: m.env, config: m.config, resume: m.resume };
        // Machine extensions may change the start (a moved chat loads its session instead of creating one).
        for (const e of MACHINE_EXTS) opts = { ...opts, ...((await e.beforeSessionStart?.(opts, api)) ?? {}) };
        return { host, opts };
      });
      const session = await starting;
      // Pipelined first prompt: no extra round trip between "ready" and "send".
      if (session && (m.prompt || m.content?.length)) void session.prompt(m.prompt ?? "", { content: m.content, promptId: m.promptId });
      return;
    }
    case "session.prompt": {
      const session = await sessionFor(m.sessionId, m.resume);
      if (!session) return;
      await session.prompt(m.text, { content: m.content, promptId: m.promptId, steer: m.steer });
      return remember(m.sessionId);
    }
    case "session.cancel":
      return sessions.get(m.sessionId)?.cancel();
    case "session.permission":
      return sessions.get(m.sessionId)?.answerPermission(m.requestId, m.optionId);
    case "session.config": {
      const session = await sessionFor(m.sessionId, m.resume);
      if (!session) return;
      if (!session.configure) return sessionEvent(m.sessionId, { t: "error", message: "this harness has no settings to change" });
      await session.configure({ model: m.model, effort: m.effort, mode: m.mode, config: m.config });
      return remember(m.sessionId);
    }
    case "session.answer":
      return sessions.get(m.sessionId)?.answerQuestion?.(m.requestId, m.action, m.content);
    case "session.unqueue":
      return sessions.get(m.sessionId)?.unqueue?.(m.promptId);
    case "harness.probe":
      hosts[m.agent]?.probe?.();
      return sendWarm();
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
