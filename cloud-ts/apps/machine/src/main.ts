// The machine agent: one process on each Cloud machine. It dials OUT to the control plane
// over a single WebSocket (no inbound port, no tunnel to set up before the first byte), hosts
// agent harnesses with a warm pool, PTYs and exec, and streams everything back on that socket.

import { installGithubWiring, syncGithubEnv } from "./ext/github.ts";
import { createHash } from "node:crypto";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { mkdirSync, readFileSync, writeFileSync, readdirSync, rmdirSync } from "node:fs";
import type { AgentKind, FromMachine, ToMachine, ChatEvent, HarnessInfo, SessionResume, TermSeq } from "@cloud-ts/protocol";
import { PROTOCOL_VERSION, parse } from "@cloud-ts/protocol";
import { binFrame, binParse } from "@cloud-ts/protocol/ext/bin";
import { AcpHost } from "./agents/acp.ts";
import { EchoHost } from "./agents/echo.ts";
import { ACP_KINDS, type AcpKind, HARNESSES, incompatibleHarness } from "./agents/registry.ts";
import type { AgentHost, AgentSession, StartOpts } from "./agents/types.ts";
import { MACHINE_EXTS } from "./ext/index.ts";
import type { MachineApi } from "./ext/types.ts";
import { type Identity, ownsIdentity, watchBootFile, watchPausingMark, watchResume, writePidFile } from "./boot.ts";
import { setControlIdentity } from "./identity.ts";
import { modelDirect } from "./model-direct.ts";
import { startModelProxy } from "./model-proxy.ts";
import { commandsLeft, markProcesses } from "./procs.ts";
import { judge, nextWaits, offerRoom, overdue, refusedBuild, watchRoom } from "./room.ts";
import { Ring } from "./ext/term.ts";
import { resolveTermCwd } from "./term-cwd.ts";
import { TypedOnce } from "./typed.ts";

/** This agent's own file, named by its bytes, read once at the start: an install may put another in its place. */
const BUILD = (() => {
  try {
    return createHash("sha256").update(readFileSync(Bun.main)).digest("hex");
  } catch {
    return undefined;
  }
})();
/** It makes room for a next agent by itself (room.ts), where the launcher says that it would start that one. */
const roomDir = process.env.CLOUD_TS_ROOM === "1" && process.env.CLOUD_TS_BOOT_FILE ? dirname(process.env.CLOUD_TS_BOOT_FILE) : undefined;
const makesRoom = roomDir !== undefined && offerRoom(roomDir);
if (makesRoom) markProcesses(); // before the first harness starts
let bootT0 = Number(process.env.CLOUD_TS_BOOT_T0 ?? 0) || performance.timeOrigin;
// Who this machine is: from the environment when the host starts one agent per machine, or
// from a boot file that arrives later when the agent starts from an image (see boot.ts).
const bootFile = process.env.CLOUD_TS_BOOT_FILE;
let id: Identity | null = bootFile
  ? null
  : { machineId: must("CLOUD_TS_MACHINE_ID"), token: must("CLOUD_TS_MACHINE_TOKEN"), controlUrl: must("CLOUD_TS_CONTROL") };
setControlIdentity(id);
const home = process.env.CLOUD_TS_HOME ?? homedir();
const chatsDir = join(home, "chats");
mkdirSync(chatsDir, { recursive: true });

// Before any harness starts: on an image, harnesses reach the model route through a loopback
// relay, so their environment never changes when the route's token does (model-proxy.ts).
const modelProxy = startModelProxy();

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

// git and gh's wiring goes into this process's environment before any harness starts: a warm harness keeps the
// environment it was started with, and one started first (every harness of a baked image) ran git with no
// credential helper and gh with no wrapper.
try {
  installGithubWiring(home);
} catch (e) {
  process.stderr.write(`[machine] github wiring failed: ${(e as Error).message}\n`);
}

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
// A warm session's folder a start never took (made before a snapshot of this disk, or before a restart) is no
// chat's: beside the one chat's folder it reads as a second chat on this machine. An empty `chat_...` folder no
// session here names goes; rmdir leaves anything with a file in it.
{
  const kept = new Set(Object.values(index).map((r) => r?.cwd).filter(Boolean));
  for (const name of readdirSync(chatsDir)) {
    const path = join(chatsDir, name);
    if (!name.startsWith("chat_") || kept.has(path)) continue;
    try {
      rmdirSync(path);
    } catch {}
  }
}
function remember(sessionId: string) {
  const info = sessions.get(sessionId)?.resumeInfo?.();
  if (!info || JSON.stringify(index[sessionId]) === JSON.stringify(info)) return;
  index[sessionId] = info;
  writeFileSync(indexPath, JSON.stringify(index));
}
function closeLiveSession(sessionId: string) {
  const session = sessions.get(sessionId);
  sessions.delete(sessionId);
  startedBy.delete(sessionId);
  working.delete(sessionId);
  session?.close();
}
/** Stops a session's harness and forgets it, so nothing loads it again by itself. */
function endSession(sessionId: string) {
  opening.get(sessionId)?.release.abort();
  opening.delete(sessionId);
  closeLiveSession(sessionId);
  if (index[sessionId] === null) return;
  index[sessionId] = null;
  writeFileSync(indexPath, JSON.stringify(index));
}
type TermOpen = Extract<ToMachine, { op: "term.open" }>;
// `closing`: hung up, not gone yet. `again`: asked for once more meanwhile, so a new shell follows the old one.
type TermEntry = {
  proc?: ReturnType<typeof Bun.spawn>;
  /** The name of the last ask for it (`term.open`). */
  as?: string;
  closing?: boolean;
  again?: TermOpen;
  pendingInput?: Uint8Array[];
  pendingResize?: { cols: number; rows: number };
  typed: TypedOnce;
  /** What the shell printed, the last of it, and its name in `TermSeq`. */
  out: Ring;
  shell: string;
  /** Where the output begins that waits in `outbox`. */
  waits?: number;
  /** How far the control plane had it when it last said so. */
  heard?: number;
  /** Its exit, once it has ended: `sent` on a link that may have died with it. */
  ended?: { code: number | null; sent: boolean };
};
/** Output kept to be sent again. */
const TERM_KEEP = 2 << 20;
/** Shells that ended lately: the last of their output, or the exit, may have been lost with a link. */
const endedTerms = new Map<string, TermEntry>();
const ENDED_MAX = 4;
const terms = new Map<string, TermEntry>();
/** How long after a link comes up the terminals still running are named to the control plane (term.have). */
const TERM_HAVE_MS = Number(process.env.CLOUD_TS_TERM_HAVE_MS ?? 30_000);
/** A shell that outlives its hangup by this long is killed. */
const TERM_KILL_MS = 3000;
/** A viewer that numbers what it types hears how far this terminal has typed it. */
function meetTyper(t: TermEntry, m: TermOpen) {
  if (m.typed) send({ op: "term.typed", termId: m.termId, w: m.typed.w, at: t.typed.open(m.typed) });
}
function openTerm(m: TermOpen) {
  const t: TermEntry = { as: m.as, pendingInput: [], typed: new TypedOnce(), out: new Ring(TERM_KEEP), shell: crypto.randomUUID().slice(0, 8) };
  endedTerms.delete(m.termId);
  terms.set(m.termId, t);
  meetTyper(t, m);
  const candidates = [m.sessionId ? sessions.get(m.sessionId)?.cwd : undefined, m.sessionId ? index[m.sessionId]?.cwd : undefined, m.cwd];
  void resolveTermCwd(home, candidates).then((cwd) => {
    if (terms.get(m.termId) !== t) return;
    if (t.closing) {
      terms.delete(m.termId);
      if (t.again) return openTerm(t.again);
      return send({ op: "term.exit", termId: m.termId, code: 0, as: t.as });
    }
    const shell = process.env.SHELL ?? "/bin/sh";
    const size = t.pendingResize ?? { cols: m.cols, rows: m.rows };
    const proc = Bun.spawn(m.cmd ?? [shell, "-l"], {
      cwd,
      env: { ...process.env, TERM: "xterm-256color" },
      terminal: {
        cols: size.cols,
        rows: size.rows,
        data(_t, d) {
          const at = t.out.head;
          t.out.write(d);
          if (!send({ op: "term.data", termId: m.termId, data: Buffer.from(d).toString("base64"), seq: [t.shell, at] })) t.waits ??= at;
        },
      },
    });
    t.proc = proc;
    const queued = t.pendingInput ?? [];
    t.pendingInput = undefined;
    t.pendingResize = undefined;
    for (const d of queued) proc.terminal?.write(d);
    void proc.exited.then((code) => {
      terms.delete(m.termId);
      // Closed and opened again under the same id (its client's socket died and came back): the new shell, no exit.
      if (t.again) return openTerm(t.again);
      t.ended = { code, sent: send({ op: "term.exit", termId: m.termId, code, as: t.as }) };
      endedTerms.set(m.termId, t);
      if (endedTerms.size > ENDED_MAX) endedTerms.delete(endedTerms.keys().next().value!);
    });
  });
}

/** The control plane says how far it has a terminal's output, and passes over what it has. */
let termsNamed = false;
/**
 * What the control plane lacks of a terminal's output: lost with a link. What was printed since that link waits in
 * `outbox` and follows by itself.
 */
function sendTermAgain(termId: string, [shell, has]: TermSeq, again?: true) {
  const t = terms.get(termId) ?? endedTerms.get(termId);
  // Another shell than the one it heard: nothing of this one is known to be lost.
  if (!t || (shell && t.shell !== shell) || !ws) return;
  // This machine is back at an earlier state (a power cut): what it prints from now on is new.
  if (has > t.out.head) {
    t.out = new Ring(TERM_KEEP);
    t.out.head = has;
  }
  t.heard = has;
  const end = t.waits ?? t.out.head;
  for (let at = Math.max(has, t.out.start); at < end; ) {
    const to = Math.min(end, at + 64 * 1024);
    const d = new Uint8Array(to - at);
    t.out.read(at, to, d);
    ws.send(JSON.stringify({ op: "term.data", termId, data: Buffer.from(d).toString("base64"), seq: [t.shell, at], ...(again ? { again } : {}) } satisfies FromMachine));
    at = to;
  }
  if (t.ended?.sent) ws.send(JSON.stringify({ op: "term.exit", termId, code: t.ended.code, as: t.as } satisfies FromMachine));
}

let ws: WebSocket | null = null;
let helloAt: number | null = null; // when the current link said hello, until anything arrives on it
const outbox: string[] = [];
// Session messages are numbered and the last ones kept. A link that dies loses what was in
// flight (the socket still reads as open), and a chat whose turn end was lost reads as working
// for ever. After a hello the control plane says the last one it has (link.seq), and the later
// ones go again.
const EPOCH = crypto.randomUUID();
const RECENT_MAX = 4000;
const recent: { n: number; s: string; sent: boolean }[] = [];
let seqN = 0;
/** False: it waits in `outbox` for a link. */
function send(m: FromMachine): boolean {
  // A link that has not answered its hello may be dead: what is said meanwhile waits for one that has (flushLink).
  const open = !!ws && ws.readyState === WebSocket.OPEN && helloAt === null;
  if (m.op === "session.event" || m.op === "session.ready") {
    const n = ++seqN;
    const s = JSON.stringify({ ...m, seq: [EPOCH, n] });
    recent.push({ n, s, sent: open });
    if (recent.length > RECENT_MAX) recent.shift();
    if (open) ws!.send(s);
    return open;
  }
  const s = JSON.stringify(m);
  if (open) ws!.send(s);
  else outbox.push(s);
  return open;
}

/** What waited for an answered link goes on it, once: the unnumbered messages, then the session messages no link took. */
function flushLink() {
  if (!ws || ws.readyState !== WebSocket.OPEN) return;
  for (const s of outbox.splice(0)) ws.send(s);
  for (const t of [...terms.values(), ...endedTerms.values()]) {
    t.waits = undefined;
    if (t.ended) t.ended.sent = true;
  }
  for (const r of recent) {
    if (r.sent) continue;
    r.sent = true;
    ws.send(r.s);
  }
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
  get machineId() {
    return id?.machineId ?? "";
  },
  home,
  chatsDir,
  send,
  sendNow: (m) => {
    if (parked || !ws || ws.readyState !== WebSocket.OPEN || helloAt !== null) return false;
    ws.send(JSON.stringify(m));
    return true;
  },
  sendBin: (ns, payload) => {
    if (!ws || ws.readyState !== WebSocket.OPEN) return false;
    ws.send(binFrame(ns, payload));
    return true;
  },
  reply: (req, body) => send({ op: "ext", ns: req.ns, type: `${req.type}.result`, id: req.id, body }),
  sessions,
  acpHosts: new Map(Object.entries(acpHosts)) as ReadonlyMap<AcpKind, AcpHost>,
  endSession,
};
const exts = new Map(MACHINE_EXTS.map((e) => [e.ns, e]));
for (const e of MACHINE_EXTS) void e.init?.(api);

let backoff = 50;
/** When the current link last carried a message, and whether its control plane pings (then silence means a dead link). */
let lastRx = 0;
let pinged = false;
// The control plane answers every hello at once (link.seq). A connection a new machine opens in its first moments can
// also open and then carry nothing, with no close: the hello is lost and nobody says so. So a hello with no answer in
// HELLO_WAIT_MS is a dead link, dialed again; the wait doubles per try. At most HELLO_TRIES times in a row: a plane that
// takes hellos and answers none keeps its link after that, and is never cut every few seconds.
// The wait is counted in turns of the 1 s check below, not on a clock: a machine paused between its hello and the
// answer (a spare) wakes with the answer waiting to be read, and its link, which may carry a start already, is good.
const HELLO_WAIT_MS = Number(process.env.CLOUD_TS_HELLO_WAIT_MS ?? 5_000);
const HELLO_TRIES = 3;
let helloTries = 0; // links dropped in a row for an unanswered hello
let helloTurns = 0; // checks this process has run since the current link's hello
const LINK_SILENT_MS = Number(process.env.CLOUD_TS_LINK_SILENT_MS ?? 50_000);
let gen = 0; // bumped on every rebind, park and forced redial, so an older socket stops retrying
let parked = false; // link closed on purpose before a pause; a resume or a boot-file write reopens it
let parkedTicks = 0;
// Parked means a pause is next, so the resume is the next thing to see: look every 40 ms, not every 250 ms (up to a
// quarter second of every wake was this tick). A frozen VM runs no timers, so the shorter tick costs nothing asleep.
const PARKED_TICK_MS = 40;
let retry: Timer | null = null;
let boundRaw = "";
let connecting = false; // a dial is in flight (attempts open, no hello yet)
// When this agent last dialed or said hello, on both clocks: a frozen VM's monotonic clock stops and its wall clock
// may not jump, so a link is new only when both say so.
let linkWall = 0;
let linkMono = -Infinity;
const linkTouched = () => {
  linkWall = Date.now();
  linkMono = performance.now();
};
// A boot-file rewrite of the same identity comes only after a resume (the host's bind). A link or dial newer than
// this is the resume's own (the clock check dialed already) and is kept; an older one is from before the pause.
const REWRITE_FRESH_MS = Number(process.env.CLOUD_TS_REWRITE_FRESH_MS ?? 5_000);
// When the link closed for a pause (`park`) was last dialed again. A machine woken from disk has its clock set forward
// by the host a moment after it runs again, often after this dial. That step looks like a second pause, and the link
// was dropped for another within 50 ms: what the control plane had just sent on it reached nobody.
let wokeMono = -Infinity;
const justWoke = () => performance.now() - wokeMono < REWRITE_FRESH_MS;
const linkFresh = () => (justWoke() || Date.now() - linkWall < REWRITE_FRESH_MS) && performance.now() - linkMono < REWRITE_FRESH_MS;
let judged = false;
/** The current link takes messages from here on: it answered, or HELLO_TRIES links did not. */
const answered = () => {
  // Not a link kept with no answer: that shows nothing of this agent.
  if (roomDir && !judged && helloTries === 0) {
    judged = true;
    judge(roomDir, performance.now());
  }
  helloAt = null;
  // Kept with no answer: the control plane may have taken the hello, and its answer be late. What waits here must not go
  // before what it lacks, or it passes over that when it is sent. So all it has not confirmed goes first; it drops what it has.
  if (helloTries > HELLO_TRIES && termsNamed)
    for (const [termId, t] of [...endedTerms, ...terms]) sendTermAgain(termId, [t.shell, t.heard ?? 0], true);
  flushLink();
};
/**
 * Every dial of this machine, one line a step in the unit's journal, so a start that waited for its link says which
 * step it waited at: `link dial=2 try=3 opened: 412 ms`. Counts and times only: no address, no token, no id.
 */
let dials = 0;
const linkLog = (step: string, detail = "", at = "") => process.stderr.write(`link dial=${dials}${at} ${step}${detail ? `: ${detail}` : ""}\n`);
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
  const wasParked = parked;
  // Awake after a pause, with no link yet, so nobody has sent anything: the time for a next agent that waited too long.
  // A turn the pause interrupted goes on first.
  if (wasParked && makesRoom && overdue(roomDir!) && requests === 0 && opening.size === 0 && working.size === 0) {
    // What it did not wait for any longer: names of programs, nothing they were given.
    const left = [...(terms.size ? [`${terms.size} terminal(s)`] : []), ...new Set(commandsLeft())];
    return end(left.length ? `, after a day with these still running: ${left.slice(0, 12).join(", ")}` : "");
  }
  parked = false;
  if (wasParked) wokeMono = performance.now();
  if (wasParked) for (const e of MACHINE_EXTS) e.unpark?.();
  connecting = true;
  linkTouched();
  connect(g, verify, HEDGE_MS);
}

// A machine that just woke may not reach the network for its first moments, and a lost first
// packet costs a full second before the kernel sends it again. So a dial that follows a wake
// starts a few attempts a little apart and keeps the first that opens.
const HEDGE_MS = process.env.CLOUD_TS_LOCAL ? [0] : [0, 25, 50, 100, 150, 200, 300, 400, 600, 800];
// Connections a new machine opens in its first moments can hang: neither opened nor refused. A round ended only when
// every attempt had closed, so such a machine linked after 124.5 and 126.6 s (production, 2026-12-23 and 12-24). So
// while none has opened, one more attempt starts after LATE_MS, then at twice the gap, up to LATE_MAX_MS, with at most
// TRIES_MAX at a time.
const LATE_MS = Number(process.env.CLOUD_TS_DIAL_LATE_MS ?? 2_000);
const LATE_MAX_MS = 16_000;
const TRIES_MAX = 16;
// The control plane closes a machine's older socket when a newer one arrives (edge acceptMachine, "replaced"), so a
// late attempt also ends an earlier one that was only slow. The gap is therefore kept from round to round and goes back
// to LATE_MS only once a link has answered: a path that needs up to LATE_MAX_MS to open is given it.
let lateGap = LATE_MS;

function connect(g: number, verify: Promise<boolean> = Promise.resolve(true), stagger: number[] = [0]) {
  const me = id;
  if (g !== gen || !me || parked) return;
  dials++;
  let started = 0;
  const url = `${me.controlUrl}?machine=${encodeURIComponent(me.machineId)}&token=${encodeURIComponent(me.token)}`;
  let winner: WebSocket | null = null;
  const tries = new Set<WebSocket>();
  let waiting = stagger.length;
  const timers: Timer[] = [];
  let late: Timer | undefined;
  const again = () => {
    clearTimeout(late); // every attempt failed: the backoff below decides, not the hanging attempts' timer
    // A local-driver machine whose control plane died is an orphan: exit instead of redialing.
    if (process.env.CLOUD_TS_LOCAL && process.ppid === 1) process.exit(0);
    connecting = false; // waiting between tries: a "dial now" may cut the wait short
    retry = setTimeout(() => connect(g, verify), backoff);
    backoff = Math.min(backoff * 2, 5000);
  };
  const attempt = () => {
    waiting--;
    open();
  };
  const open = () => {
    if (winner || g !== gen) return;
    const n = ++started;
    const at = performance.now();
    // The first of a round, and those that follow because nothing opened; the quick ones of a wake are not worth a line.
    if (n === 1 || waiting === 0) linkLog("start", "", ` try=${n}`);
    const sock = new WebSocket(url);
    sock.binaryType = "arraybuffer";
    tries.add(sock);
    sock.onopen = async () => {
      if (winner || g !== gen) return sock.close();
      winner = sock;
      for (const t of timers) clearTimeout(t);
      clearTimeout(late);
      waiting = 0;
      for (const s of tries) if (s !== sock) s.close();
      linkLog("opened", `${Math.round(performance.now() - at)} ms`, ` try=${n}`);
      if (!(await verify)) {
        // A clone that woke holding its source's identity: say nothing, wait for a boot file.
        if (g === gen) {
          gen++;
          id = null;
          setControlIdentity(null);
          boundRaw = "";
          connecting = false;
        }
        return sock.close();
      }
      if (g !== gen) return sock.close();
      ws = sock;
      lastRx = Date.now();
      pinged = false;
      backoff = 50;
      sock.send(
        JSON.stringify({
          op: "hello",
          epoch: EPOCH,
          machineId: me.machineId,
          version: PROTOCOL_VERSION,
          warm: warmCounts(),
          harnesses: harnesses(),
          bootMs: Math.round(Date.now() - bootT0),
          takesOnce: true,
          typesOnce: true,
          build: BUILD,
          makesRoom,
          ...(roomDir ? { nextWaitsMs: nextWaits(roomDir), refused: refusedBuild(roomDir) } : {}),
        } satisfies FromMachine),
      );
      helloAt = performance.now();
      helloTurns = 0;
      connecting = false;
      linkTouched();
      linkLog("hello", `${Math.round(performance.now())} ms after the agent began`, ` try=${n}`);
      // Shells from before this link may have lost their holder with the old one (a control plane that started
      // again knows none of them). Named once clients have had time to open theirs again; the rest are closed.
      const before = [...terms.keys()];
      if (before.length)
        setTimeout(() => {
          const termIds = before.filter((t) => terms.has(t));
          if (ws === sock && termIds.length) send({ op: "term.have", termIds });
        }, TERM_HAVE_MS).unref?.();
      // What waited goes at the first answer (flushLink); what an earlier link took and the control plane lacks, on
      // its link.seq. A plane that has never answered (none does) gets it now, as before.
      if (helloTries > HELLO_TRIES) answered();
    };
    sock.onmessage = (e) => {
      const first = sock === ws && helloAt !== null;
      if (sock === ws) {
        lastRx = Date.now();
        helloTries = 0;
        lateGap = LATE_MS;
      }
      if (first) linkLog("answered", `${Math.round(performance.now() - helloAt!)} ms after hello`);
      if (typeof e.data === "string") {
        // The answer first (link.seq names what the plane lacks), then what waited for it.
        void handle(parse<ToMachine>(e.data));
        if (first) answered();
        return;
      }
      if (first) answered();
      lastUse = performance.now();
      const f = binParse(new Uint8Array(e.data as ArrayBuffer));
      if (f) exts.get(f.ns)?.handleBin?.(f.payload, api);
    };
    sock.onclose = (e) => {
      tries.delete(sock);
      if (ws === sock) ws = null;
      if (e.wasClean) linkEnded?.();
      if (g !== gen) return;
      if (winner === sock || (!winner && tries.size === 0 && waiting === 0))
        linkLog("closed", `code ${e.code}, ${Math.round(performance.now() - at)} ms after its start`, ` try=${n}`);
      // Redial when the link is lost, or when every attempt of this round has failed.
      if (winner === sock || (!winner && tries.size === 0 && waiting === 0)) again();
    };
    sock.onerror = () => {};
  };
  for (const ms of stagger) {
    if (ms === 0) attempt();
    else timers.push(setTimeout(attempt, ms));
  }
  const openLate = () => {
    late = setTimeout(() => {
      if (winner || g !== gen) return;
      if (tries.size >= TRIES_MAX) tries.values().next().value?.close();
      lateGap = Math.min(lateGap * 2, LATE_MAX_MS);
      open();
      openLate();
    }, lateGap);
  };
  openLate();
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
  for (const e of MACHINE_EXTS) e.park?.();
}

/**
 * Ends this process for the next agent. The link closes first, and only its other end's answer to that shows that all
 * said here has arrived. With no such answer, or with something to do after all, it stays and dials again: what was
 * lost goes again on the new link.
 */
async function leave() {
  const sock = ws;
  if (!sock) return;
  const [g, used] = [++gen, lastUse];
  const ended = await Promise.race([new Promise<boolean>((r) => ((linkEnded = () => r(true)), sock.close(1000, "next agent"))), Bun.sleep(2_000).then(() => false)]);
  linkEnded = undefined;
  if (g !== gen) return; // a wake dialed meanwhile
  if (!ended || lastUse !== used) return dial();
  end();
}
function end(more = "") {
  linkLog("over", `a next agent takes its place${more}`);
  process.kill(process.pid, "SIGTERM");
}

/** The host check, started after the caller has opened its sockets (the probe forks). */
const soon = (i: Identity) => new Promise<boolean>((res) => setTimeout(() => void ownsIdentity(i).then(res), 0));

/** An identity without the fields that change on every write. */
const stable = (i: Identity) => JSON.stringify({ ...i, t0: 0 });

/** What a link is made of: everything but the values the machine works with. A link made for one is good for the other. */
const linkOf = ({ env: _env, warm: _warm, ...i }: Identity) => stable(i);

/** Take a boot file's identity. A rewrite of the current one only means "dial now". */
function bind(next: Identity) {
  dbg("boot file");
  const key = stable(next);
  if (key === boundRaw) {
    // The host rewrites the file after a resume too short for the clock check to see.
    if (parked) modelProxy?.woke();
    // A link (or a dial) from before the pause is dead without a close: the control plane dropped it while this VM
    // was frozen, and nothing here learns that until LINK_SILENT_MS or a clock jump the guest may never see. Kept, the
    // resume waited for that timeout before it linked. Dial now unless the link is the resume's own.
    if (parked || (!ws && !connecting) || !linkFresh()) dial();
    return;
  }
  // Dial at once; whether the file is this host's is checked while the socket connects (a
  // clone starts with its source's file on disk, and must not say hello with it).
  const owns = soon(next);
  // Another machine's identity (a clone of a snapshot): its source's messages are not this one's to send.
  if (id && id.machineId !== next.machineId) recent.length = 0;
  // Every wake writes the file with a new key for the model route. Machine and address are the same, so the link the
  // wake just made stays and only the values are taken (below). It was dropped for a second one at every wake.
  const keep = !!id && !parked && (!!ws || connecting) && linkFresh() && linkOf(id) === linkOf(next);
  boundRaw = key;
  if (next.t0) bootT0 = next.t0;
  id = next;
  setControlIdentity(next);
  if (!keep) dial(owns);
  void owns.then((ok) => {
    if (!ok || id !== next) return;
    dbg("identity is this host's");
    let envChanged = false;
    for (const [k, v] of Object.entries(next.env ?? {})) {
      if (modelProxy?.take(k, v)) continue; // the route's values go to the relay, not into harness env
      if (process.env[k] === v) continue;
      process.env[k] = v;
      envChanged = true;
    }
    // Re-sync GitHub PlatformEdge loopback proxy wiring once late boot.json env arrives.
    if (envChanged) syncGithubEnv();
    // Harnesses warmed before the identity arrived lack its env: replace them, off the dial path.
    if (envChanged) for (const k of ACP_KINDS) acpHosts[k].shutdown();
    for (const [k, n] of next.warm === undefined ? warmTargets : parseWarm(next.warm)) hosts[k]?.fill(n);
  });
}

/** The sessions with a turn under way, the requests being answered, and when anything last happened (room.ts). */
const working = new Set<string>();
let requests = 0;
let lastUse = performance.now();
/** The link is closed and its other end has said so: it has all that was said here. */
let linkEnded: (() => void) | undefined;

function sessionEvent(sessionId: string, ev: ChatEvent) {
  lastUse = performance.now();
  if (ev.t === "status") {
    if (ev.status === "working") working.add(sessionId);
    else working.delete(sessionId);
  }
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
  send({ op: "session.ready", sessionId, warmHit, ms, acpSessionId: session.resumeInfo?.()?.acpSessionId, cwd: session.cwd || undefined, options: session.options?.(), resumed });
  remember(sessionId);
}

type Start = { host: AgentHost; opts: StartOpts };
type SessionIdentity = { agent: string; acpSessionId?: string };
const opening = new Map<string, { key: string; identity: SessionIdentity; release: AbortController; p: Promise<AgentSession | null> }>();
// The start request each live session was made by. The control plane sends a start again when this machine links
// again before it heard the session was ready (the answer may have been lost with the link): the same request for
// a session that is running is answered, not run a second time.
const startedBy = new Map<string, string>();

/**
 * Starts (or loads, with `opts.load` / `opts.resume`) a session. `key` names the request: the
 * same request arriving again while it is still starting (a control plane retry) joins that
 * start, so it never starts two agents. A different one is a restart of the session (it moved
 * to another folder, or its chat came back): it runs after the start under way, and the
 * harness the session had is closed before the new one starts.
 */
function openSession(sessionId: string, key: string, identity: SessionIdentity, prepare: () => Start | Promise<Start>): Promise<AgentSession | null> {
  const prev = opening.get(sessionId);
  if (prev?.key === key) return prev.p;
  // Starts queued behind each other all belong to the same local session until release.
  const release = prev?.release ?? new AbortController();
  const { signal } = release;
  const t = performance.now();
  const p = (async () => {
    await prev?.p;
    if (signal.aborted) return null;
    const { host, opts } = await prepare();
    if (signal.aborted) return null;
    closeLiveSession(sessionId);
    let started: AgentSession | undefined; // set once the start returned; events before that are the start's own
    const { session, warmHit } = await host.start({ ...opts, signal }, (ev) => {
      // A released adapter can still have output in flight after a replacement takes the same local ID.
      if (signal.aborted || (started && sessions.get(sessionId) !== started)) return;
      sessionEvent(sessionId, ev);
      if (!started) return;
      // A session that brought its agent back by itself (the process had died) may have a new
      // harness session id and has its settings applied again: record both, here and upstream.
      if (ev.t === "resumed") queueMicrotask(() => announce(sessionId, false, 0, true));
      else if (ev.t === "config") queueMicrotask(() => remember(sessionId));
    });
    if (signal.aborted) {
      session.close();
      return null;
    }
    started = session;
    sessions.set(sessionId, session);
    announce(sessionId, warmHit, Math.round(performance.now() - t), !!opts.resume);
    sendWarm();
    return session;
  })()
    .catch((e: Error) => {
      if (!signal.aborted) sessionError(sessionId, e.message);
      return null;
    })
    .finally(() => {
      if (opening.get(sessionId)?.p === p) opening.delete(sessionId);
    });
  opening.set(sessionId, { key, identity, release, p });
  return p;
}

// A prompt can carry both an old saved ID and its environment. A fresh opening has no
// saved ID yet, so it cannot be the destination of a prompt for an existing Gemini chat.
function resumeConflict(sessionId: string, hint: SessionResume): string | undefined {
  const local = opening.get(sessionId)?.identity ?? sessions.get(sessionId)?.resumeInfo?.() ?? index[sessionId];
  if (!local) return;
  if (incompatibleHarness(local.agent, hint.agent)) return "Reopen this chat with its original harness.";
  if (HARNESSES[local.agent as AcpKind]?.requireSavedSession && local.acpSessionId !== hint.acpSessionId)
    return "Reopen this chat with its original saved session.";
}

/**
 * The live session, or the one this machine lost (it restarted): loaded again from the
 * index on disk, or from what the control plane knows (`hint`). A session that was ended
 * here stays ended until it is started again.
 */
function sessionFor(sessionId: string, hint?: SessionResume): Promise<AgentSession | null> {
  const conflict = hint && resumeConflict(sessionId, hint);
  if (conflict) {
    sessionError(sessionId, conflict);
    return Promise.resolve(null);
  }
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
  // The environment comes from the control plane's hint only (it is never in the index on disk).
  const { env, ...kept } = resume;
  const opts: StartOpts = { sessionId, model: resume.model, effort: resume.effort, mode: resume.mode, config: resume.config, cwd: resume.cwd, env: modelDirect.env(hint?.env ?? env), resume: kept };
  return openSession(sessionId, `resume ${JSON.stringify(kept)}`, kept, async () => {
    for (const e of MACHINE_EXTS) await e.ready?.(opts);
    return { host, opts };
  });
}

/** The last named messages this process took (`Named`), oldest first. */
const taken = new Set<string>();
const TAKEN_MAX = 500;
/** False when it was taken before. */
function take(mid: string): boolean {
  if (taken.has(mid)) return false;
  taken.add(mid);
  if (taken.size > TAKEN_MAX) taken.delete(taken.values().next().value!);
  return true;
}

async function handle(m: ToMachine) {
  if (m.op === "ping" || m.op === "link.seq") return act(m);
  lastUse = performance.now();
  requests++;
  try {
    await act(m);
  } finally {
    requests--;
    lastUse = performance.now();
  }
}

async function act(m: ToMachine) {
  if ("mid" in m && m.mid) {
    // Said at once, before the session is even up. One that comes again was taken: only the word for it was lost.
    send({ op: "session.got", mid: m.mid });
    // Once the bounded history fills, absence no longer proves a keyed
    // retry is new. Do not repeat a possible tool effect on that evidence.
    if (m.op === "session.prompt" && m.retryEpoch && (m.retryEpoch !== EPOCH || taken.size >= TAKEN_MAX)) return;
    if (!take(m.mid)) return;
  }
  switch (m.op) {
    case "ping":
      pinged = true;
      return send({ op: "pong", at: m.at });
    case "link.seq": {
      termsNamed ||= m.terms !== undefined;
      for (const [termId, has] of Object.entries(m.terms ?? {})) sendTermAgain(termId, has);
      // It knows this process's messages up to a count: the later ones were lost with a link.
      // It knows none of them (it started again): nothing to compare with, nothing is sent twice.
      if (!m.seq || m.seq[0] !== EPOCH || !ws || ws.readyState !== WebSocket.OPEN) return;
      for (const r of recent)
        if (r.n > m.seq[1]) {
          r.sent = true;
          ws.send(r.s);
        }
      return;
    }
    case "session.start": {
      const host = hosts[m.agent];
      if (!host) return sessionError(m.sessionId, `no harness ${m.agent} on this machine`);
      if (m.resume) {
        if (incompatibleHarness(m.agent, m.resume.agent)) return sessionError(m.sessionId, "Reopen this chat with its original harness.");
        const conflict = resumeConflict(m.sessionId, m.resume);
        if (conflict) return sessionError(m.sessionId, conflict);
      }
      const key = JSON.stringify(m);
      // Sent again (see `startedBy`): a session this request already made says it is ready once more; one whose
      // start is still under way is joined, and its first prompt is the first request's to send.
      if (sessions.has(m.sessionId) && startedBy.get(m.sessionId) === key && !opening.has(m.sessionId)) return announce(m.sessionId, false, 0, false);
      const joined = opening.get(m.sessionId)?.key === key;
      const starting = openSession(m.sessionId, key, { agent: m.agent, acpSessionId: m.resume?.acpSessionId }, async () => {
        let opts: StartOpts = { sessionId: m.sessionId, model: m.model, effort: m.effort, mode: m.mode, cwd: m.cwd, env: m.env, config: m.config, resume: m.resume };
        // Machine extensions may change the start (a moved chat loads its session instead of creating one).
        for (const e of MACHINE_EXTS) await e.ready?.(opts);
        for (const e of MACHINE_EXTS) opts = { ...opts, ...((await e.beforeSessionStart?.(opts, api)) ?? {}) };
        return { host, opts };
      });
      const session = await starting;
      if (joined) return;
      if (session) startedBy.set(m.sessionId, key);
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
    case "session.cancel": {
      for (const mid of m.drop ?? []) take(mid);
      // A cancel that arrives while the session is still starting is for its pipelined first
      // prompt: wait for the start (its handler sends that prompt first), then cancel.
      const live = sessions.get(m.sessionId) ?? (await opening.get(m.sessionId)?.p);
      return live?.cancel();
    }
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
      take(m.promptId); // one that still arrives is not queued
      return sessions.get(m.sessionId)?.unqueue?.(m.promptId);
    case "harness.probe":
      hosts[m.agent]?.probe?.();
      return sendWarm();
    case "term.open": {
      // Asked twice (the control plane asks again when the link dropped before the first bytes, and a client
      // whose socket closed asks for its terminal again): one shell.
      const had = terms.get(m.termId);
      if (had?.closing) had.again = m;
      else if (had) {
        had.as = m.as ?? had.as;
        meetTyper(had, m);
      }
      if (!had) openTerm(m);
      return;
    }
    case "term.input": {
      const t = terms.get(m.termId);
      let d: Uint8Array = Buffer.from(m.data, "base64");
      if (m.typed) {
        const { type, at } = t && !t.closing ? t.typed.take(m.typed.w, m.typed.at, d) : { at: null };
        send({ op: "term.typed", termId: m.termId, w: m.typed.w, at });
        if (!type) return;
        d = type;
      }
      if (!t) return;
      if (t.proc) t.proc.terminal?.write(d);
      else t.pendingInput?.push(d);
      return;
    }
    case "term.resize": {
      const t = terms.get(m.termId);
      if (!t) return;
      if (t.proc) t.proc.terminal?.resize(m.cols, m.rows);
      else t.pendingResize = { cols: m.cols, rows: m.rows };
      return;
    }
    case "term.close":
    {
      // The hangup a closed terminal sends: an interactive shell ignores SIGTERM, and stayed on the machine for good.
      const t = terms.get(m.termId);
      if (!t || t.closing) return;
      t.closing = true;
      if (!t.proc) return;
      const proc = t.proc;
      proc.kill("SIGHUP");
      setTimeout(() => terms.get(m.termId) === t && proc.kill("SIGKILL"), TERM_KILL_MS).unref?.();
      return;
    }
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

let stopping = false;
for (const sig of ["SIGTERM", "SIGINT"] as const)
  process.on(sig, () => {
    if (stopping) return;
    stopping = true;
    for (const h of Object.values(hosts)) h.shutdown();
    for (const s of sessions.values()) s.close();
    // Wait briefly so extensions can finish async cleanup (e.g. unmounting both overlay and lower NFSv4 mounts)
    // before exiting, while bounding shutdown time so a wedged command cannot keep the service alive.
    const cap = setTimeout(() => process.exit(0), 3000);
    (cap as { unref?: () => void }).unref?.();
    void Promise.allSettled(MACHINE_EXTS.map((e) => e.shutdown?.())).finally(() => process.exit(0));
  });

writePidFile();
process.on("SIGUSR1", park);
// The platform's own pauses (an idle machine, a person's pause) signal nothing: they write a mark. The link closes
// for it as it does for the signal, so nothing the control plane sends reaches a frozen machine and wakes it.
watchPausingMark(() => {
  dbg("pausing mark");
  park();
});
if (bootFile) {
  watchBootFile(bootFile, (next) => bind(next));
  if (makesRoom)
    watchRoom(roomDir!, {
      busy: () => parked || !ws || helloAt !== null || outbox.length > 0 || requests > 0 || opening.size > 0 || working.size > 0 || terms.size > 0,
      lastUse: () => lastUse,
      leave,
    });
  // A gap in this process's time is a resume from pause, or a clone waking from a memory
  // snapshot. Parked, any gap counts and the link reopens at once; linked, only a long one
  // does. The identity is checked against the host while the socket connects.
  watchResume(
    () => (parked ? 400 : 5000),
    (gap, monoGap) => {
      // Only the clock that can be set moved, and this wake's link is there or on its way: the clock was set.
      if (!parked && monoGap <= 5000 && justWoke() && (ws || connecting)) return dbg(`clock set ${Math.round(gap)} ms ahead`);
      dbg(`resume gap ${Math.round(gap)} ms`);
      modelProxy?.woke();
      if (id) dial(soon(id));
    },
    () => (parked ? PARKED_TICK_MS : 250),
  );
} else {
  dial();
  // No boot file (a process of this computer): only a parked link needs its resume seen, to dial again at once.
  watchResume(
    () => 400,
    (gap) => {
      if (!parked) return;
      dbg(`resume gap ${Math.round(gap)} ms`);
      dial();
    },
    () => (parked ? PARKED_TICK_MS : 250),
  );
}
// A parked machine that is never paused redials after 30 s. A link to a control plane that
// pings (every 15 s) and has been silent for longer than LINK_SILENT_MS is dead without a close
// (a relay or network path between the two dropped it): drop it and dial again.
setInterval(() => {
  if (parked && ++parkedTicks >= 30) dial();
  if (!parked && ws && pinged && Date.now() - lastRx > LINK_SILENT_MS) {
    dbg("link silent: redial");
    dial();
  }
  // More turns than seconds: the first comes anywhere in the second after the hello.
  if (!parked && ws && helloAt !== null && ++helloTurns * 1000 >= HELLO_WAIT_MS * 2 ** Math.min(helloTries, HELLO_TRIES) + 1000) {
    helloTries++;
    linkLog("unanswered", helloTries > HELLO_TRIES ? "link kept" : "dialing again");
    if (helloTries > HELLO_TRIES) answered();
    else {
      helloAt = null;
      // A clone frozen between a hello and its answer wakes here holding its source's identity, and its clock may show
      // no gap: asked of the host first, as on a wake.
      dial(bootFile && id ? soon(id) : undefined);
    }
  }
}, 1000);
