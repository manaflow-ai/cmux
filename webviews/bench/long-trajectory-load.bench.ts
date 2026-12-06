// l10n-allow-file: benchmark fixture prompts, replies, and output, not shipped UI.
// End-to-end client + protocol benchmark for long acpmux chat trajectories:
//   S1_hidden_return        hidden tab returns after 30 heavy coding turns (Swift host_hidden + Rust hidden lag)
//   S2_stale_tail_switch    switching back to a previously visited chat that advanced 30 turns in background (v1)
//   S3_v2_window_switch     switching back to a v2 row-store chat (both stale and unchanged)
//   S4_cold_early_open      cold open with boot earlyOpen + EarlyFrames + daemon settled-view.json cache
//   S5_long_folded_fill     opening a 40-turn heavy coding chat and filling a viewport of folded turns
//
// Run:
//   cd webviews && bun bench/long-trajectory-load.bench.ts [latencyMs=15] [turns=40]
/// <reference types="bun" />
import { JSDOM } from "jsdom";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";

const LATENCY_MS = Number(process.argv[2] ?? 15);
const TOTAL_TURNS = Number(process.argv[3] ?? 40);
const INITIAL_TURNS = 10;
const START = Date.UTC(2026, 11, 1, 9, 0, 0);

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
let docHidden = false;
Object.defineProperty(dom.window.document, "hidden", { configurable: true, get: () => docHidden });
Object.defineProperty(dom.window.document, "visibilityState", {
  configurable: true,
  get: () => (docHidden ? "hidden" : "visible"),
});
scope.window = dom.window;
scope.document = dom.window.document;
scope.WebSocket ??= { OPEN: 1, CONNECTING: 0, CLOSING: 2, CLOSED: 3 };
const raf = (cb: FrameRequestCallback) => setTimeout(() => cb(performance.now()), 4) as unknown as number;
const caf = (id: number) => clearTimeout(id);
scope.requestAnimationFrame = raf;
scope.cancelAnimationFrame = caf;
(dom.window as any).requestAnimationFrame = raf;
(dom.window as any).cancelAnimationFrame = caf;

const { AcpmuxDirectClient } = await import("../src/agent-session/acpmux/direct");
const { resetKeptTailsForTests } = await import("../src/agent-session/acpmux/tailCache");
const { resetChatRowsState } = await import("../src/agent-session/acpmux/rows/chatSource");
const { EARLY_OPEN_GLOBAL, EARLY_RPC_ID, askEarlyOpen } =
  await import("../src/agent-session/acpmux/chatSnapshot/earlyOpen");
const { BridgeSocket } = await import("../src/agent-session/acpmux/bridgeSocket");
const { postNative } = await import("../src/agent-session/acpmux/native");
const { resetPageHostClientForTests } = await import("../src/agent-session/acpmux/pageHost");

type Rec = {
  sessionId: string;
  seq: number;
  at: number;
  dir: string;
  kind: string;
  msg: Record<string, unknown>;
  /** Internal benchmark metadata: raw wire record (excluded by kinds=["transcript",...]) */
  _rawWire?: true;
  /** Internal benchmark metadata: superseded tool_call_update (omitted by Rust when maxBytes is set) */
  _superseded?: true;
};

const update = (u: Record<string, unknown>) => ({
  jsonrpc: "2.0",
  method: "session/update",
  params: { update: u },
});

const BIG_OUTPUT = "line ".repeat(350); // ~1.75 KB per tool output
const RAW_BLOB = "r".repeat(600);

function buildHeavyTurns(
  sessionId: string,
  fromTurn: number,
  toTurn: number,
  startSeq: number,
  toolsPerTurn = 25,
): Rec[] {
  const out: Rec[] = [];
  let seq = startSeq;
  const push = (
    dir: string,
    kind: string,
    msg: Record<string, unknown>,
    flags: { _rawWire?: true; _superseded?: true } = {},
  ) => {
    out.push({ sessionId, seq: seq++, at: START + seq * 25, dir, kind, msg, ...flags });
  };
  for (let turn = fromTurn; turn <= toTurn; turn++) {
    const turnId = `turn-${turn}`;
    push("mux", "user_message", { text: `Prompt ${turn}: optimize module ${turn}`, promptId: `p-${turn}` });
    push("mux", "turn_started", { turnId, promptId: `p-${turn}` });
    for (let s = 0; s < 5; s++) {
      push(
        "in",
        "agent_thought_chunk",
        update({
          sessionUpdate: "agent_thought_chunk",
          content: { type: "text", text: `Thinking step ${s} for turn ${turn}. `.repeat(6) },
        }),
      );
    }
    for (let t = 0; t < toolsPerTurn; t++) {
      const id = `tc-${turn}-${t}`;
      push(
        "in",
        "tool_call",
        update({
          sessionUpdate: "tool_call",
          toolCallId: id,
          title: `Edit file_${t}.ts`,
          kind: "edit",
          status: "in_progress",
          rawInput: { path: `src/mod_${turn}/file_${t}.ts` },
        }),
      );
      for (let u = 0; u < 2; u++) {
        push(
          "in",
          "tool_call_update",
          update({
            sessionUpdate: "tool_call_update",
            toolCallId: id,
            status: "in_progress",
            content: [{ type: "content", content: { type: "text", text: BIG_OUTPUT.slice(0, 700 * (u + 1)) } }],
          }),
          { _superseded: true },
        );
      }
      push(
        "in",
        "tool_call_update",
        update({
          sessionUpdate: "tool_call_update",
          toolCallId: id,
          status: "completed",
          content: [{ type: "content", content: { type: "text", text: BIG_OUTPUT } }],
        }),
      );
      for (let r = 0; r < 4; r++) {
        push("in", "claude.raw", { type: "assistant", raw: RAW_BLOB, idx: r }, { _rawWire: true });
      }
    }
    for (let c = 0; c < 4; c++) {
      push(
        "in",
        "agent_message_chunk",
        update({
          sessionUpdate: "agent_message_chunk",
          content: {
            type: "text",
            text: c === 3 ? `Answer ${turn}: module ${turn} optimized.` : `Summary part ${c} for turn ${turn}. `,
          },
        }),
      );
    }
    push("mux", "turn_end", { stopReason: "end_turn", turnId });
    push("mux", "turn_result", { status: "completed", stopReason: "end_turn", turnId, turnCount: turn });
  }
  return out;
}

const stripMeta = ({ _rawWire: _r, _superseded: _s, ...wire }: Rec) => wire;

type Stats = {
  rpcs: Record<string, number>;
  eventsRpcs: number;
  attachRpcs: number;
  wireBytes: number;
  eventsSent: number;
  rawWireSent: number;
  supersededSent: number;
  settledHits: number;
  settledMisses: number;
};

function emptyStats(): Stats {
  return {
    rpcs: {},
    eventsRpcs: 0,
    attachRpcs: 0,
    wireBytes: 0,
    eventsSent: 0,
    rawWireSent: 0,
    supersededSent: 0,
    settledHits: 0,
    settledMisses: 0,
  };
}

type SessionState = {
  id: string;
  title: string;
  events: Rec[];
  turnCount: number;
  createdAt: number;
  settledKey?: string;
  settledLastSeq?: number;
};

class RealisticDaemon {
  readyState = 0;
  onopen: (() => void) | null = null;
  onerror: (() => void) | null = null;
  onclose: ((e?: { code: number }) => void) | null = null;
  onmessage: ((e: { data: string }) => void) | null = null;
  sessions = new Map<string, SessionState>();
  stats = emptyStats();
  capabilities: string[] = ["settled-attach-v1"];
  latencyMs: number;
  private attachedId?: string;
  private visible = true;
  private hiddenAfterSeq?: number;
  private timers = new Set<ReturnType<typeof setTimeout>>();

  constructor(latencyMs: number) {
    this.latencyMs = latencyMs;
    queueMicrotask(() => {
      this.readyState = 1;
      this.onopen?.();
    });
  }

  addSession(id: string, title: string, turns: number, toolsPerTurn = 25) {
    const events = buildHeavyTurns(id, 1, turns, 1, toolsPerTurn);
    this.sessions.set(id, { id, title, events, turnCount: turns, createdAt: START });
  }

  appendTurns(id: string, extraTurns: number, announce = true) {
    const s = this.sessions.get(id)!;
    const startSeq = (s.events.at(-1)?.seq ?? 0) + 1;
    const added = buildHeavyTurns(id, s.turnCount + 1, s.turnCount + extraTurns, startSeq);
    s.events.push(...added);
    s.turnCount += extraTurns;
    if (announce) {
      this.notify("_acpmux/session_changed", { sessionId: id, kind: "turn_end", session: this.summary(s) });
    }
  }

  summary(s: SessionState) {
    const last = s.events.at(-1);
    const lastTranscript = [...s.events].reverse().find((e) => !e._rawWire);
    return {
      sessionId: s.id,
      name: s.title,
      cwd: "/Users/cmux/project",
      title: s.title,
      harness: "claude",
      family: "claude",
      status: "ready",
      turnCount: s.turnCount,
      updatedAt: last?.at ?? START,
      createdAt: s.createdAt,
      lastSeq: last?.seq ?? 0,
      transcriptSeq: lastTranscript?.seq ?? 0,
      availableCommands: [{ name: "help", description: "Help" }],
    };
  }

  notify(method: string, params: Record<string, unknown>) {
    const wire = JSON.stringify({ jsonrpc: "2.0", method, params });
    this.onmessage?.({ data: wire });
  }

  private schedule(fn: () => void) {
    if (this.latencyMs <= 0) {
      queueMicrotask(fn);
      return;
    }
    const t = setTimeout(() => {
      this.timers.delete(t);
      if (this.readyState === 1) fn();
    }, this.latencyMs);
    this.timers.add(t);
  }

  private pageForward(s: SessionState, afterSeq: number, limit: number, maxBytesParam: unknown, kinds: unknown) {
    const filterKinds = Array.isArray(kinds) ? kinds.map(String) : undefined;
    const omitSuperseded = typeof maxBytesParam === "number";
    const maxBytes = typeof maxBytesParam === "number" ? Math.min(maxBytesParam, 4 << 20) : 1 << 20;
    const picked: Rec[] = [];
    let bytes = 0;
    let hasMore = false;
    for (const e of s.events) {
      if (e.seq <= afterSeq) continue;
      if (filterKinds && e._rawWire) continue;
      if (
        filterKinds &&
        !filterKinds.includes("transcript") &&
        !(filterKinds.includes("mux") && e.dir === "mux") &&
        !filterKinds.includes(e.kind)
      )
        continue;
      if (omitSuperseded && e._superseded) continue;
      const w = stripMeta(e);
      const len = JSON.stringify(w).length + 2;
      if (picked.length >= limit || (picked.length > 0 && bytes + len > maxBytes)) {
        hasMore = true;
        break;
      }
      bytes += len;
      picked.push(e);
    }
    return { picked, hasMore };
  }

  private pageBackward(
    s: SessionState,
    beforeSeq: number,
    afterSeq: number,
    limit: number,
    maxBytesParam: unknown,
    kinds: unknown,
  ) {
    const filterKinds = Array.isArray(kinds) ? kinds.map(String) : undefined;
    const omitSuperseded = typeof maxBytesParam === "number";
    const maxBytes = typeof maxBytesParam === "number" ? Math.min(maxBytesParam, 4 << 20) : 1 << 20;
    const picked: Rec[] = [];
    let bytes = 0;
    let hasMore = false;
    for (let i = s.events.length - 1; i >= 0; i--) {
      const e = s.events[i]!;
      if (e.seq >= beforeSeq) continue;
      if (e.seq <= afterSeq) break;
      if (filterKinds && e._rawWire) continue;
      if (
        filterKinds &&
        !filterKinds.includes("transcript") &&
        !(filterKinds.includes("mux") && e.dir === "mux") &&
        !filterKinds.includes(e.kind)
      )
        continue;
      if (omitSuperseded && e._superseded) continue;
      const w = stripMeta(e);
      const len = JSON.stringify(w).length + 2;
      if (picked.length >= limit || (picked.length > 0 && bytes + len > maxBytes)) {
        hasMore = true;
        break;
      }
      bytes += len;
      picked.push(e);
    }
    picked.reverse();
    return { picked, hasMore };
  }

  private turnOpenerFor(s: SessionState, page: Rec[]) {
    const first = page[0];
    if (!first || first.kind === "user_message") return null;
    for (let i = s.events.length - 1; i >= 0; i--) {
      const e = s.events[i]!;
      if (e.seq < first.seq && e.kind === "user_message") return stripMeta(e);
    }
    return null;
  }

  send(raw: string) {
    const msg = JSON.parse(raw) as { id?: number; method: string; params?: Record<string, unknown> };
    if (msg.id === undefined) return;
    this.stats.rpcs[msg.method] = (this.stats.rpcs[msg.method] ?? 0) + 1;
    const p = msg.params ?? {};
    this.schedule(() => {
      const reply = (result: unknown) => {
        const wire = JSON.stringify({ jsonrpc: "2.0", id: msg.id, result });
        this.stats.wireBytes += wire.length;
        this.onmessage?.({ data: wire });
      };
      switch (msg.method) {
        case "initialize":
          return reply({
            protocolVersion: 1,
            _meta: {
              acpmux: {
                origin: "local",
                extensions: ["_acpmux/view"],
                operations: [],
                capabilities: this.capabilities,
              },
            },
          });
        case "_acpmux/watch":
        case "_acpmux/list":
          return reply({ sessions: [...this.sessions.values()].map((s) => this.summary(s)) });
        case "_acpmux/attach": {
          this.stats.attachRpcs += 1;
          const s = this.sessions.get(String(p.sessionId))!;
          this.attachedId = s.id;
          this.visible = p.visible !== false;
          this.hiddenAfterSeq = this.visible ? undefined : (s.events.at(-1)?.seq ?? 0);
          const lastSeq = s.events.at(-1)?.seq ?? 0;
          if (p.hold === true) {
            return reply({ session: this.summary(s), events: [], hasMore: false, lastSeq, pageThrough: lastSeq });
          }
          const key = JSON.stringify({
            kinds: p.kinds ?? null,
            limit: p.limit ?? 2000,
            maxBytes: p.maxBytes ?? 1 << 20,
          });
          let settledObj: unknown = null;
          if (p.settled === true) {
            if (s.settledKey === key && s.settledLastSeq !== undefined && s.settledLastSeq <= lastSeq) {
              this.stats.settledHits += 1;
              settledObj = { schema: 1, lastSeq: s.settledLastSeq, forkSeqs: [] };
            } else {
              this.stats.settledMisses += 1;
              s.settledKey = key;
              s.settledLastSeq = lastSeq;
            }
          }
          const { picked, hasMore } = this.pageBackward(s, Infinity, 0, Number(p.limit ?? 400), p.maxBytes, p.kinds);
          this.stats.eventsSent += picked.length;
          const opener = this.turnOpenerFor(s, picked);
          return reply({
            session: this.summary(s),
            events: picked.map(stripMeta),
            hasMore,
            lastSeq,
            pageThrough: lastSeq,
            turnOpener: opener,
            settled: settledObj,
          });
        }
        case "_acpmux/view": {
          const s = this.sessions.get(String(p.sessionId));
          if (s && s.id === this.attachedId) {
            const nextVis = p.visible !== false;
            if (!nextVis && this.visible) {
              this.hiddenAfterSeq = s.events.at(-1)?.seq ?? 0;
            } else if (nextVis && !this.visible) {
              const after = this.hiddenAfterSeq ?? 0;
              this.hiddenAfterSeq = undefined;
              const lastSeq = s.events.at(-1)?.seq ?? 0;
              if (lastSeq > after) {
                // Exactly as Rust server/view.rs: sends _acpmux/lagged { reason: "hidden", afterSeq } before _acpmux/view reply.
                this.notify("_acpmux/lagged", { reason: "hidden", sessionIds: [s.id], afterSeq: after });
              }
            }
            this.visible = nextVis;
          }
          return reply({});
        }
        case "_acpmux/events": {
          this.stats.eventsRpcs += 1;
          const s = this.sessions.get(String(p.sessionId))!;
          const lastSeq = s.events.at(-1)?.seq ?? 0;
          if (p.promptIndex === true) {
            const before = p.beforeSeq === undefined ? Infinity : Number(p.beforeSeq);
            const prompts = s.events
              .filter((e) => e.kind === "user_message" && e.seq < before)
              .map((e) => ({ ...stripMeta(e), msg: { text: String(e.msg.text ?? "") } }));
            this.stats.eventsSent += prompts.length;
            return reply({ events: prompts, hasMore: false, lastSeq });
          }
          const limit = Number(p.limit ?? 400);
          let res: { picked: Rec[]; hasMore: boolean };
          if (p.beforeSeq !== undefined) {
            res = this.pageBackward(s, Number(p.beforeSeq), Number(p.afterSeq ?? 0), limit, p.maxBytes, p.kinds);
          } else {
            res = this.pageForward(s, Number(p.afterSeq ?? 0), limit, p.maxBytes, p.kinds);
          }
          this.stats.eventsSent += res.picked.length;
          for (const e of res.picked) {
            if (e._rawWire) this.stats.rawWireSent += 1;
            if (e._superseded) this.stats.supersededSent += 1;
          }
          const opener = p.beforeSeq !== undefined ? this.turnOpenerFor(s, res.picked) : undefined;
          return reply({
            events: res.picked.map(stripMeta),
            hasMore: res.hasMore,
            lastSeq,
            pageThrough: lastSeq,
            ...(opener !== undefined ? { turnOpener: opener } : {}),
          });
        }
        default:
          return reply({});
      }
    });
  }

  close() {
    this.readyState = 3;
    for (const t of this.timers) clearTimeout(t);
    this.timers.clear();
  }
}

const wait = (ms: number) => new Promise((r) => setTimeout(r, ms));
async function waitUntil(cond: () => boolean, what: string, timeoutMs = 15_000) {
  const end = performance.now() + timeoutMs;
  while (!cond()) {
    if (performance.now() > end) throw new Error(`timeout waiting for ${what}`);
    await wait(5);
  }
}

function hasAnswer(snap: AcpmuxSnapshot | undefined, turn: number): boolean {
  return (snap?.rows ?? []).some((r) => r.kind === "assistant" && (r.text ?? "").includes(`Answer ${turn}:`));
}

function fullTurnsIn(snap: AcpmuxSnapshot | undefined): number {
  return (snap?.rows ?? []).filter((r) => r.kind === "user").length;
}

function instrumentRebuilds(client: any): { count: () => number; reset: () => void } {
  let n = 0;
  // `rebuildKeepingLiveState` calls `this.rebuild(...)`, so instrumenting `rebuild` alone counts
  // every actual rebuild once without double-counting.
  const orig = client.rebuild.bind(client);
  client.rebuild = (...args: unknown[]) => {
    n += 1;
    return orig(...args);
  };
  return { count: () => n, reset: () => (n = 0) };
}

// =========================================================================
// S1: Hidden tab return after 30 heavy coding turns
// =========================================================================
async function benchHiddenReturn() {
  resetKeptTailsForTests();
  docHidden = false;
  const CHAT = "chat-hidden-long";
  const daemon = new RealisticDaemon(LATENCY_MS);
  daemon.addSession(CHAT, "Long trajectory chat", INITIAL_TURNS);

  let latest: AcpmuxSnapshot | undefined;
  let emits = 0;
  let staleEmits = 0;
  let latestAt = 0;
  let tracking = false;
  let lastEmitAt = 0;

  const client = await AcpmuxDirectClient.connect(
    {
      protocolVersion: 1,
      transport: "acpmux-websocket",
      endpoint: "ws://127.0.0.1/",
      token: "t",
      sessionId: CHAT,
      sessionMustExist: true,
    },
    (snap) => {
      if (snap.type !== "snapshot") return;
      latest = snap;
      if (!tracking) return;
      const now = performance.now();
      emits += 1;
      lastEmitAt = now;
      if (hasAnswer(snap, TOTAL_TURNS)) {
        if (!latestAt) latestAt = now;
      } else {
        staleEmits += 1;
      }
    },
    undefined,
    () => daemon as unknown as WebSocket,
  );
  const rebuilds = instrumentRebuilds(client);

  await waitUntil(() => hasAnswer(latest, INITIAL_TURNS), "S1 initial open");
  client.setFollowing(true);
  await wait(80); // let initial backfill/view settle

  // Hide tab: both Swift host_hidden start + visibilitychange hidden
  docHidden = true;
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
  daemon.notify("_acpmux/lagged", { reason: "host_hidden", phase: "start", sessionIds: [CHAT] });
  await wait(LATENCY_MS * 3 + 30);

  // Agent runs 30 heavy coding turns while hidden
  daemon.appendTurns(CHAT, TOTAL_TURNS - INITIAL_TURNS, false);

  // Reset counters right before showing tab
  daemon.stats = emptyStats();
  rebuilds.reset();
  emits = 0;
  staleEmits = 0;
  latestAt = 0;
  const t0 = performance.now();
  lastEmitAt = t0;
  tracking = true;

  // Show tab: both Swift host_hidden end + visibilitychange visible (triggers _acpmux/view -> Rust lagged hidden)
  docHidden = false;
  daemon.notify("_acpmux/lagged", { reason: "host_hidden", phase: "end", sessionIds: [CHAT] });
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));

  await waitUntil(() => latestAt > 0, "S1 latest turn shown");
  // Wait for any duplicate second resync to finish too!
  const settleWait = Math.max(150, LATENCY_MS * 10);
  await waitUntil(() => performance.now() - lastEmitAt >= settleWait, "S1 settled");
  const settledMs = lastEmitAt - t0;
  const latestMs = latestAt - t0;

  client.close();
  daemon.close();
  return {
    scenario: "S1_hidden_return",
    latestMs: +latestMs.toFixed(1),
    settledMs: +settledMs.toFixed(1),
    emits,
    staleEmits,
    rebuilds: rebuilds.count(),
    eventsRpcs: daemon.stats.eventsRpcs,
    wireKB: +(daemon.stats.wireBytes / 1024).toFixed(1),
    eventsSent: daemon.stats.eventsSent,
    rawWireSent: daemon.stats.rawWireSent,
    supersededSent: daemon.stats.supersededSent,
  };
}

// =========================================================================
// S2: Stale kept tail switch (v1)
// =========================================================================
let lastEmitAt0 = 0;
async function benchStaleTailSwitch(idleBeforeSwitchMs: number, name: string) {
  resetKeptTailsForTests();
  docHidden = false;
  const A = "chat-a";
  const B = "chat-b";
  const daemon = new RealisticDaemon(LATENCY_MS);
  daemon.addSession(A, "Chat A", 5);
  daemon.addSession(B, "Chat B", INITIAL_TURNS);

  let latest: AcpmuxSnapshot | undefined;
  let tracking = false;
  let emits = 0;
  let staleFlashes = 0;
  let latestAt = 0;
  let lastEmitAt = 0;

  const client = await AcpmuxDirectClient.connect(
    {
      protocolVersion: 1,
      transport: "acpmux-websocket",
      endpoint: "ws://127.0.0.1/",
      token: "t",
      sessionId: B,
      sessionMustExist: true,
    },
    (snap) => {
      if (snap.type !== "snapshot") return;
      latest = snap;
      if (!tracking || snap.sessionId !== B) return;
      const now = performance.now();
      emits += 1;
      lastEmitAt = now;
      if (process.env.TRACE)
        console.log(
          `  ${name} emit +${(now - lastEmitAt0).toFixed(1)}ms rows=${snap.rows.length} users=${fullTurnsIn(snap)} latest=${hasAnswer(snap, TOTAL_TURNS)}`,
        );
      if (hasAnswer(snap, TOTAL_TURNS)) {
        if (!latestAt) latestAt = now;
      } else if (hasAnswer(snap, INITIAL_TURNS)) {
        staleFlashes += 1;
      }
    },
    undefined,
    () => daemon as unknown as WebSocket,
  );
  const rebuilds = instrumentRebuilds(client);

  // Visit B at Turn 10 -> switch to A
  await waitUntil(() => hasAnswer(latest, INITIAL_TURNS), `${name} open B`);
  await client.select(A);
  await waitUntil(() => latest?.sessionId === A && hasAnswer(latest, 5), `${name} open A`);
  await wait(80);

  // B advances 30 heavy coding turns in the background
  daemon.appendTurns(B, TOTAL_TURNS - INITIAL_TURNS, true);
  if (idleBeforeSwitchMs > 0) await wait(idleBeforeSwitchMs);
  else await wait(10);

  // Click back into B!
  daemon.stats = emptyStats();
  rebuilds.reset();
  emits = 0;
  staleFlashes = 0;
  latestAt = 0;
  const t0 = performance.now();
  lastEmitAt0 = t0;
  lastEmitAt = t0;
  tracking = true;

  await client.select(B);
  await waitUntil(() => latestAt > 0, `${name} B latest shown`);
  await wait(Math.max(120, LATENCY_MS * 6));

  client.close();
  daemon.close();
  return {
    scenario: name,
    staleFlashes,
    latestMs: +(latestAt - t0).toFixed(1),
    settledMs: +(lastEmitAt - t0).toFixed(1),
    emits,
    rebuilds: rebuilds.count(),
    attachRpcs: daemon.stats.attachRpcs,
    eventsRpcs: daemon.stats.eventsRpcs,
  };
}

// =========================================================================
// S3: v2 Row Store kept window switch (stale vs fresh)
// =========================================================================
async function benchV2WindowSwitch() {
  resetKeptTailsForTests();
  resetChatRowsState();
  docHidden = false;
  const A = "v2-chat-a";
  const B = "v2-chat-b";
  const daemon = new RealisticDaemon(LATENCY_MS);
  daemon.capabilities = ["settled-attach-v1", "attach-hold-v1"];
  daemon.addSession(A, "V2 Chat A", 5);
  daemon.addSession(B, "V2 Chat B", INITIAL_TURNS);

  // Install mock native host for cmux.agent.chat.rows.*
  const makeWindow = (sid: string, turn: number) => ({
    kind: "chatWindow",
    sid,
    replaces: true,
    window: {
      sid,
      cursor: turn * 100,
      edition: 1,
      rows: [
        {
          id: turn * 10 + 1,
          rev: 1,
          kind: "user",
          at: START / 1000 + turn,
          open: false,
          est: 1,
          body: { text: `Prompt ${turn}` },
        },
        {
          id: turn * 10 + 2,
          rev: 1,
          kind: "text",
          at: START / 1000 + turn + 1,
          open: false,
          est: 2,
          body: { text: `Answer ${turn}: v2 row store reply.` },
        },
      ],
      hasBefore: true,
      hasAfter: false,
      open: [],
      queue: { entries: [], count: 0 },
      folds: [],
      refused: [],
    },
  });

  let batchNum = 1;
  const rowWindowDelay = Math.max(20, LATENCY_MS * 2);
  let currentBTurn = INITIAL_TURNS;
  const origWebkit = (scope as any).webkit;
  const origWinWebkit = (dom.window as any).webkit;
  const mockWebkit = {
    messageHandlers: {
      cmuxPage: {
        postMessage: async (msg: { id: number; op: string; params?: Record<string, unknown> }) => {
          if (msg.op === "cmux.agent.chat.rows.open") {
            const sid = String(msg.params?.sid);
            const chat = String(msg.params?.chat);
            const turn = chat === B ? currentBTurn : 5;
            setTimeout(() => {
              const recv = (scope as any)?.cmuxChatRows ?? (dom.window as any)?.cmuxChatRows;
              recv?.receive({ batch: batchNum++, changes: [JSON.stringify(makeWindow(sid, turn))] });
            }, rowWindowDelay);
            return { t: "ok", id: msg.id, value: { sid } };
          }
          if (msg.op === "cmux.agent.chat.rows.close" || msg.op === "cmux.agent.chat.rows.taken") {
            return { t: "ok", id: msg.id, value: null };
          }
          return { t: "err", id: msg.id, code: "cmux.protocol.unknown_op", message: "no" };
        },
      },
    },
  };
  (scope as any).webkit = mockWebkit;
  (dom.window as any).webkit = mockWebkit;
  resetPageHostClientForTests();

  let latest: AcpmuxSnapshot | undefined;
  let tracking = false;
  let emits = 0;
  let staleFlashes = 0;
  let freshInstantHit = false;
  let latestAt = 0;
  let switchStart = 0;

  const client = await AcpmuxDirectClient.connect(
    {
      protocolVersion: 1,
      transport: "acpmux-websocket",
      endpoint: "ws://127.0.0.1/",
      token: "t",
      sessionId: B,
      sessionMustExist: true,
    },
    (snap) => {
      if (snap.type !== "snapshot") return;
      latest = snap;
      if (!tracking || snap.sessionId !== B) return;
      const now = performance.now();
      emits += 1;
      if (currentBTurn === INITIAL_TURNS) {
        // Fresh return check: instant if Turn 10 appears before rowWindowDelay
        if (hasAnswer(snap, INITIAL_TURNS) && now - switchStart < rowWindowDelay * 0.7) freshInstantHit = true;
        if (hasAnswer(snap, INITIAL_TURNS) && !latestAt) latestAt = now;
      } else {
        if (hasAnswer(snap, TOTAL_TURNS)) {
          if (!latestAt) latestAt = now;
        } else if (hasAnswer(snap, INITIAL_TURNS)) {
          staleFlashes += 1;
        }
      }
    },
    undefined,
    () => daemon as unknown as WebSocket,
  );

  await waitUntil(() => hasAnswer(latest, INITIAL_TURNS), "S3 initial B");
  await client.select(A);
  await waitUntil(() => latest?.sessionId === A && hasAnswer(latest, 5), "S3 switch to A");

  // 3a. Fresh return to unchanged B (should be instant!)
  emits = 0;
  latestAt = 0;
  switchStart = performance.now();
  tracking = true;
  await client.select(B);
  await waitUntil(() => latestAt > 0, "S3 fresh return B");
  const freshMs = latestAt - switchStart;
  await wait(rowWindowDelay + 30);
  tracking = false;

  // Leave B -> B advances 30 turns in background -> return to stale B!
  await client.select(A);
  await waitUntil(() => latest?.sessionId === A && hasAnswer(latest, 5), "S3 back to A");
  currentBTurn = TOTAL_TURNS;
  daemon.appendTurns(B, TOTAL_TURNS - INITIAL_TURNS, true);
  await wait(10);

  emits = 0;
  staleFlashes = 0;
  latestAt = 0;
  switchStart = performance.now();
  tracking = true;
  await client.select(B);
  await waitUntil(() => latestAt > 0, "S3 stale return B");
  const staleMs = latestAt - switchStart;

  client.close();
  daemon.close();
  (scope as any).webkit = origWebkit;
  (dom.window as any).webkit = origWinWebkit;
  resetPageHostClientForTests();
  resetChatRowsState();
  return {
    scenario: "S3_v2_window_switch",
    freshInstantHit,
    freshMs: +freshMs.toFixed(1),
    staleFlashes,
    staleLatestMs: +staleMs.toFixed(1),
    staleEmits: emits,
  };
}

// =========================================================================
// S4: Cold open with boot earlyOpen + EarlyFrames + settled-view.json cache
// =========================================================================
async function benchColdEarlyOpen() {
  resetKeptTailsForTests();
  resetChatRowsState();
  delete scope[EARLY_OPEN_GLOBAL];
  delete (scope as any).cmuxAcpmuxTransport;
  docHidden = false;

  const CHAT = "chat-cold-early";
  const daemon = new RealisticDaemon(LATENCY_MS);
  daemon.addSession(CHAT, "Cold early chat", TOTAL_TURNS);

  // Seed settled-view.json by doing one warm open first (simulating previous launch).
  {
    let warmSnap: AcpmuxSnapshot | undefined;
    const warmClient = await AcpmuxDirectClient.connect(
      {
        protocolVersion: 1,
        transport: "acpmux-websocket",
        endpoint: "ws://127.0.0.1/",
        token: "t",
        sessionId: CHAT,
        sessionMustExist: true,
      },
      (s) => {
        if (s.type === "snapshot") warmSnap = s;
      },
      undefined,
      () => daemon as unknown as WebSocket,
    );
    await waitUntil(() => hasAnswer(warmSnap, TOTAL_TURNS), "S4 warm seed");
    warmClient.close();
  }
  resetKeptTailsForTests();
  daemon.stats = emptyStats();

  // Wire a mock bridge host connecting cmuxPage -> RealisticDaemon (fresh socket, same session state with settled-view!)
  const daemon2 = new RealisticDaemon(LATENCY_MS);
  daemon2.sessions = daemon.sessions;
  daemon2.capabilities = ["settled-attach-v1"]; // v1 path where earlyOpen sends _acpmux/attach
  const sentFrames: string[] = [];
  const connId = 42;
  daemon2.onmessage = ({ data }) => {
    const target = (dom.window as any).cmuxAcpmuxTransport ?? (scope as any).cmuxAcpmuxTransport;
    target?.receive({ connection: connId, frames: [data] });
  };
  const origWebkit = (scope as any).webkit;
  const origWinWebkit = (dom.window as any).webkit;
  const origTransport = (scope as any).cmuxAcpmuxTransport;
  const origWinTransport = (dom.window as any).cmuxAcpmuxTransport;
  delete (dom.window as any).cmuxAcpmuxTransport;
  const mockWebkit = {
    messageHandlers: {
      cmuxPage: {
        postMessage: async (msg: { id: number; op: string; params?: Record<string, unknown> }) => {
          if (msg.op === "cmux.agent.handshake") {
            return { t: "ok", id: msg.id, value: { transport: "acpmux-bridge", sessionId: CHAT } };
          }
          if (msg.op === "cmux.agent.transport.open") {
            return { t: "ok", id: msg.id, value: { connection: connId } };
          }
          if (msg.op === "cmux.agent.transport.send") {
            const frames = (msg.params?.frames as string[] | undefined) ?? [];
            for (const f of frames) {
              sentFrames.push(f);
              daemon2.send(f);
            }
            return { t: "ok", id: msg.id, value: null };
          }
          if (msg.op === "cmux.agent.transport.close") return { t: "ok", id: msg.id, value: null };
          return { t: "err", id: msg.id, code: "cmux.protocol.unknown_op", message: "no" };
        },
      },
    },
  };
  (scope as any).webkit = mockWebkit;
  (dom.window as any).webkit = mockWebkit;
  resetPageHostClientForTests();

  // Step 1: boot script asks early open before bundle loads (simulate bundle load while early RPCs fly!)
  askEarlyOpen();
  await wait(LATENCY_MS * 3 + 50);

  // Step 2: bundle boots, takes early handshake (App.tsx postNative("ready")) + early socket + EarlyFrames
  const t0 = performance.now();
  await postNative("ready", {});
  let latestAt = 0;
  const client = await AcpmuxDirectClient.connect(
    { protocolVersion: 1, transport: "acpmux-bridge", sessionId: CHAT, sessionMustExist: true },
    (snap) => {
      if (snap.type !== "snapshot") return;
      if (!latestAt && hasAnswer(snap, TOTAL_TURNS)) latestAt = performance.now();
    },
    undefined,
    () => new BridgeSocket() as unknown as WebSocket,
  );
  await waitUntil(() => latestAt > 0, "S4 cold early open latest");

  const attachSent = sentFrames.map((f) => JSON.parse(f)).filter((m) => m.method === "_acpmux/attach");
  const earlyClaimed = attachSent.length === 1 && attachSent[0]?.id >= EARLY_RPC_ID;

  client.close();
  daemon2.close();
  delete scope[EARLY_OPEN_GLOBAL];
  (scope as any).webkit = origWebkit;
  (dom.window as any).webkit = origWinWebkit;
  (scope as any).cmuxAcpmuxTransport = origTransport;
  (dom.window as any).cmuxAcpmuxTransport = origWinTransport;
  resetPageHostClientForTests();

  return {
    scenario: "S4_cold_early_open",
    earlyAttachClaimed: earlyClaimed,
    attachRpcs: daemon2.stats.attachRpcs,
    settledViewHits: daemon2.stats.settledHits,
    settledViewMisses: daemon2.stats.settledMisses,
    bundleToLatestMs: +(latestAt - t0).toFixed(1),
  };
}

// =========================================================================
// S5: Long folded trajectory open & viewport fill cascade (4 folded turns)
// =========================================================================
async function benchLongFoldedFill(toolsPerTurn = 25, scenario = "S5a_folded_fill_175kb_turns") {
  resetKeptTailsForTests();
  docHidden = false;
  const CHAT = `chat-folded-fill-${toolsPerTurn}`;
  const daemon = new RealisticDaemon(LATENCY_MS);
  daemon.addSession(CHAT, "Heavy folded trajectory", TOTAL_TURNS, toolsPerTurn);

  let latest: AcpmuxSnapshot | undefined;
  let emits = 0;
  let firstPaintAt = 0;
  let filledAt = 0;
  let partialTurnEmits = 0;
  let lastEmitAt = 0;
  let prevFirstRowId: string | undefined;
  const t0 = performance.now();

  const client = await AcpmuxDirectClient.connect(
    {
      protocolVersion: 1,
      transport: "acpmux-websocket",
      endpoint: "ws://127.0.0.1/",
      token: "t",
      sessionId: CHAT,
      sessionMustExist: true,
    },
    (snap) => {
      if (snap.type !== "snapshot") return;
      latest = snap;
      const now = performance.now();
      emits += 1;
      lastEmitAt = now;
      if (!firstPaintAt && hasAnswer(snap, TOTAL_TURNS)) firstPaintAt = now;
      const firstRow = snap.rows[0];
      if (firstRow && firstRow.id !== prevFirstRowId) {
        prevFirstRowId = firstRow.id;
        // A history page that leaves a non-user row at the top (partial half-turn) causes a later cut-turn rebuild!
        if (firstRow.kind !== "user") partialTurnEmits += 1;
      }
      if (!filledAt && fullTurnsIn(snap) >= 4) filledAt = now;
    },
    undefined,
    () => daemon as unknown as WebSocket,
  );
  const rebuilds = instrumentRebuilds(client);

  // Wait for first paint, then drive VirtualTranscript's exact fill loop until 4 full folded turns fill an 800px viewport!
  await waitUntil(() => firstPaintAt > 0, `${scenario} first paint`);
  let safety = 0;
  while (fullTurnsIn(latest) < 4 && latest?.canLoadOlder && safety++ < 25) {
    // Matches VirtualTranscript.tsx line 7573: fill=true, rising=false, ahead=false (near=true)
    await client.loadOlder(undefined, true, false, false);
  }
  await waitUntil(() => filledAt > 0, `${scenario} 4 turns filled`);
  // Also wait for any queued backfillOpen timer to fire and settle!
  await wait(Math.max(150, LATENCY_MS * 6));

  client.close();
  daemon.close();
  return {
    scenario,
    firstPaintMs: +(firstPaintAt - t0).toFixed(1),
    viewportFilledMs: +(filledAt - t0).toFixed(1),
    settledMs: +(lastEmitAt - t0).toFixed(1),
    emits,
    partialTurnEmits,
    fullRebuilds: rebuilds.count(),
    olderRpcs: daemon.stats.eventsRpcs,
    wireKB: +(daemon.stats.wireBytes / 1024).toFixed(1),
  };
}

const ONLY = process.env.ONLY;
const REPS = Number(process.env.REPS ?? 1);
const scenarios: [string, () => Promise<Record<string, unknown>>][] = [
  ["S1", () => benchHiddenReturn()],
  ["S2a", () => benchStaleTailSwitch(0, "S2a_stale_tail_immediate")],
  ["S2b", () => benchStaleTailSwitch(1_100, "S2b_stale_tail_after_idle")],
  ["S3", () => benchV2WindowSwitch()],
  ["S4", () => benchColdEarlyOpen()],
  ["S5a", () => benchLongFoldedFill(25, "S5a_folded_fill_175kb_turns")],
  ["S5b", () => benchLongFoldedFill(140, "S5b_folded_fill_400kb_turns")],
];
const results: Record<string, unknown>[] = [];
for (let rep = 0; rep < REPS; rep++)
  for (const [key, run] of scenarios) if (!ONLY || ONLY.split(",").includes(key)) results.push(await run());

// Medians over REPS (the first rep warms the JIT and is dropped when REPS > 1).
const byScenario = new Map<string, Record<string, unknown>[]>();
for (const row of results.slice(REPS > 1 ? results.length / REPS : 0)) {
  const key = String(row.scenario);
  byScenario.set(key, [...(byScenario.get(key) ?? []), row]);
}
const median = (xs: number[]) => {
  const s = [...xs].sort((a, b) => a - b);
  return s.length % 2 ? s[(s.length - 1) / 2]! : +((s[s.length / 2 - 1]! + s[s.length / 2]!) / 2).toFixed(1);
};
console.log(
  `\n=== long-trajectory-load benchmark (LATENCY=${LATENCY_MS}ms, TURNS=${TOTAL_TURNS}, REPS=${REPS}, medians) ===`,
);
for (const [scenario, rows] of byScenario) {
  const out: Record<string, unknown> = { scenario };
  for (const key of Object.keys(rows[0]!)) {
    if (key === "scenario") continue;
    const vals = rows.map((r) => r[key]);
    out[key] = vals.every((v) => typeof v === "number") ? median(vals as number[]) : vals[vals.length - 1];
  }
  console.log(JSON.stringify(out));
}
process.exit(0);
