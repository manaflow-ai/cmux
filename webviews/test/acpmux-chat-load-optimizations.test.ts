// l10n-allow-file: test fixtures and synthetic transcripts, not shipped UI.
// Regression tests for acpmux chat load-time & stale-flash optimizations:
//   1. Stale v1 kept tails are skipped on switch (and refreshed in place by idle read-ahead).
//   2. Stale v2 ChatSource kept windows are skipped when the chat advanced while away.
//   3. Hidden-tab resync coalesces host_hidden + quietHidden, avoids stale pre-resync emits,
//      jumps straight to the newest tail on huge gaps while following (preserving newer live
//      records), merges small gaps without dropping history, and never jumps when scrolled up.
//   4. Boot-script earlyOpen attach params match AcpmuxDirectClient's cold attach byte-for-byte,
//      claiming the early attach in 1 RPC and hitting acpmux's settled-view cache key.
//   5. backfillOpen skips chaining a redundant older read once a viewport fill already ran for
//      the landing, and fill=true uses OLDER_FILL_PAGE_BYTES/RECORDS across cut turns so heavy
//      folded turns land whole without partial-turn rebuild cascades.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import { settleReact } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

type AcpmuxDirectClient = import("../src/agent-session/acpmux/direct").AcpmuxDirectClient;
const { AcpmuxDirectClient, FIRST_PAGE_BYTES, FIRST_PAGE_RECORDS, OLDER_FILL_PAGE_BYTES, OLDER_FILL_PAGE_RECORDS } =
  await importWithDom(() => import("../src/agent-session/acpmux/direct"));
const {
  keptTail,
  readAheadTail,
  rememberReadAhead,
  rememberTail,
  resetKeptTailsForTests,
  tailStaleAgainstListed,
  tailThrough,
} = await importWithDom(() => import("../src/agent-session/acpmux/tailCache"));
const { ChatSource, HOLD_ATTACH_CAPABILITY, resetChatRowsState } = await importWithDom(
  () => import("../src/agent-session/acpmux/rows/chatSource"),
);
const { receiveChatRows, resetChatRowsReceiver } = await importWithDom(
  () => import("../src/agent-session/acpmux/rows/receiver"),
);
const { syncLanes } = await importWithDom(() => import("./support/chatRowsFeed"));
const { BridgeSocket } = await importWithDom(() => import("../src/agent-session/acpmux/bridgeSocket"));
const { postNative } = await importWithDom(() => import("../src/agent-session/acpmux/native"));
const { EARLY_OPEN_GLOBAL, askEarlyOpen } = await importWithDom(
  () => import("../src/agent-session/acpmux/chatSnapshot/earlyOpen"),
);
const { resetPageHostClientForTests } = await importWithDom(() => import("../src/agent-session/acpmux/pageHost"));
const { eventKindsFilter } = await importWithDom(() => import("./support/eventKinds"));

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const saved = {
  window: "window" in scope,
  document: "document" in scope,
  rAF: "requestAnimationFrame" in scope,
  cAF: "cancelAnimationFrame" in scope,
  values: {
    window: scope.window,
    document: scope.document,
    rAF: scope.requestAnimationFrame,
    cAF: scope.cancelAnimationFrame,
  },
};

let hidden = false;
const liveClients: AcpmuxDirectClient[] = [];

beforeAll(() => {
  scope.window = dom.window;
  scope.document = dom.window.document;
  Object.defineProperty(dom.window.document, "visibilityState", {
    configurable: true,
    get: () => (hidden ? "hidden" : "visible"),
  });
  const raf = (cb: (t: number) => void) => setTimeout(() => cb(performance.now()), 0) as unknown as number;
  const caf = (id: number) => clearTimeout(id);
  scope.requestAnimationFrame = raf;
  scope.cancelAnimationFrame = caf;
  (dom.window as unknown as Record<string, unknown>).requestAnimationFrame = raf;
  (dom.window as unknown as Record<string, unknown>).cancelAnimationFrame = caf;
});

afterEach(() => {
  for (const client of liveClients.splice(0)) client.close();
  hidden = false;
  resetKeptTailsForTests();
  resetChatRowsState();
  resetChatRowsReceiver();
  delete scope[EARLY_OPEN_GLOBAL];
  delete scope.webkit;
  delete scope.cmuxAcpmuxTransport;
  delete (dom.window as unknown as Record<string, unknown>)[EARLY_OPEN_GLOBAL];
  delete (dom.window as unknown as Record<string, unknown>).webkit;
  delete (dom.window as unknown as Record<string, unknown>).cmuxAcpmuxTransport;
  resetPageHostClientForTests();
});

afterAll(async () => {
  await settleReact();
  if (saved.window) scope.window = saved.values.window;
  else delete scope.window;
  if (saved.document) scope.document = saved.values.document;
  else delete scope.document;
  if (saved.rAF) scope.requestAnimationFrame = saved.values.rAF;
  else delete scope.requestAnimationFrame;
  if (saved.cAF) scope.cancelAnimationFrame = saved.values.cAF;
  else delete scope.cancelAnimationFrame;
});

const START = Date.UTC(2026, 11, 1, 9, 0, 0);
const tick = () => new Promise<void>((resolve) => setTimeout(resolve, 0));

async function until(ready: () => boolean, what: string, maxTicks = 400): Promise<void> {
  for (let i = 0; i < maxTicks; i += 1) {
    if (ready()) return;
    await tick();
  }
  throw new Error(`timed out waiting for ${what}`);
}

type Rec = { sessionId: string; seq: number; at: number; dir: string; kind: string; msg: any };

function makeTurn(sessionId: string, startSeq: number, turnNum: number, payloadBytes = 200, answerPadBytes = 0): Rec[] {
  const out: Rec[] = [];
  let seq = startSeq;
  const push = (dir: string, kind: string, msg: any) =>
    out.push({ sessionId, seq: seq++, at: START + seq * 100, dir, kind, msg });
  push("mux", "user_message", { promptId: `p-${turnNum}`, text: `Prompt ${turnNum}` });
  push("mux", "turn_started", { turnId: `t-${turnNum}` });
  // Interleave raw wire records and superseded tool updates to verify filtering + deduplication.
  push("wire", "harness_stdout", { raw: "w".repeat(Math.min(2000, payloadBytes)) });
  const callId = `call-${turnNum}`;
  push("in", "tool_call", {
    method: "session/update",
    params: {
      sessionId,
      update: {
        sessionUpdate: "tool_call",
        toolCallId: callId,
        kind: "execute",
        title: `run ${turnNum}`,
        status: "in_progress",
      },
    },
  });
  push("in", "tool_call_update", {
    method: "session/update",
    params: {
      sessionId,
      update: {
        sessionUpdate: "tool_call_update",
        toolCallId: callId,
        status: "in_progress",
        content: [
          {
            type: "content",
            content: { type: "text", text: "old-".repeat(Math.max(1, Math.floor(payloadBytes / 4))) },
          },
        ],
      },
    },
  });
  push("in", "tool_call_update", {
    method: "session/update",
    params: {
      sessionId,
      update: {
        sessionUpdate: "tool_call_update",
        toolCallId: callId,
        status: "completed",
        content: [
          {
            type: "content",
            content: { type: "text", text: "fin-".repeat(Math.max(1, Math.floor(payloadBytes / 4))) },
          },
        ],
      },
    },
  });
  push("in", "agent_message_chunk", {
    method: "session/update",
    params: {
      sessionId,
      update: {
        sessionUpdate: "agent_message_chunk",
        messageId: `m-${turnNum}`,
        content: { type: "text", text: `Answer ${turnNum}.${answerPadBytes > 0 ? " ".repeat(answerPadBytes) : ""}` },
      },
    },
  });
  push("mux", "turn_result", { turnId: `t-${turnNum}`, status: "completed" });
  return out;
}

class FakeDaemon {
  readyState = 0;
  onopen: (() => void) | null = null;
  onerror: (() => void) | null = null;
  onclose: (() => void) | null = null;
  onmessage: ((e: { data: string }) => void) | null = null;
  readonly asked: { method: string; params: any }[] = [];
  readonly sessions = new Map<
    string,
    { id: string; events: Rec[]; turnCount: number; status: string; createdAt: number; updatedAt: number }
  >();
  private hiddenSince = new Map<string, number>();
  /// Optional hook invoked on `_acpmux/events` after computing its reply page (before delivering it),
  /// e.g. to inject live events or mutate state while the RPC is in flight.
  onEventsRequest?: (
    params: any,
    pg: { events: Rec[]; hasMore: boolean; lastSeq: number; pageThrough: number },
  ) => void;
  /// Optional custom responder for `_acpmux/events` (return an object to override default reply).
  overrideEvents?: (params: any) => unknown;
  /// When set, delays `_acpmux/view { visible: true }` reply until resolved (simulates slow daemon view ack).
  delayViewVisible?: () => Promise<void>;

  constructor() {
    queueMicrotask(() => {
      this.readyState = 1;
      this.onopen?.();
    });
  }

  addSession(id: string, turns: number, payloadBytes = 200, answerPadBytes = 0): void {
    const events: Rec[] = [];
    for (let t = 1; t <= turns; t += 1)
      events.push(...makeTurn(id, events.length + 1, t, payloadBytes, answerPadBytes));
    this.sessions.set(id, {
      id,
      events,
      turnCount: turns,
      status: "idle",
      createdAt: START,
      updatedAt: START + turns * 1000,
    });
  }

  pushRaw(id: string, dir: string, kind: string, msg: any): Rec {
    const s = this.sessions.get(id)!;
    const seq = (s.events.at(-1)?.seq ?? 0) + 1;
    const rec: Rec = { sessionId: id, seq, at: START + seq * 100, dir, kind, msg };
    s.events.push(rec);
    return rec;
  }

  appendTurns(id: string, extra: number, notifyChange = true, payloadBytes = 200): void {
    const s = this.sessions.get(id)!;
    for (let i = 0; i < extra; i += 1) {
      s.turnCount += 1;
      const next = makeTurn(id, (s.events.at(-1)?.seq ?? 0) + 1, s.turnCount, payloadBytes);
      s.events.push(...next);
    }
    s.updatedAt = START + s.turnCount * 1000;
    if (notifyChange) {
      this.notify("_acpmux/session_changed", {
        sessionId: id,
        kind: "turn_result",
        session: this.summary(id),
        seq: s.events.at(-1)?.seq,
      });
    }
  }

  summary(id: string) {
    const s = this.sessions.get(id)!;
    const last = s.events.at(-1)?.seq ?? 0;
    let transcriptSeq = 0;
    for (let i = s.events.length - 1; i >= 0; i -= 1) {
      if (s.events[i]!.dir !== "wire") {
        transcriptSeq = s.events[i]!.seq;
        break;
      }
    }
    return {
      sessionId: id,
      cwd: "/repo",
      title: id,
      harness: "claude",
      family: "claude",
      status: s.status,
      turnCount: s.turnCount,
      lastSeq: last,
      transcriptSeq,
      createdAt: s.createdAt,
      updatedAt: s.updatedAt,
    };
  }

  notify(method: string, params: unknown): void {
    if (this.readyState !== 1) return;
    this.onmessage?.({ data: JSON.stringify({ jsonrpc: "2.0", method, params }) });
  }

  private page(
    id: string,
    params: any,
  ): { events: Rec[]; hasMore: boolean; lastSeq: number; pageThrough: number; turnOpener: Rec | null } {
    const s = this.sessions.get(id)!;
    const all = s.events;
    const lastSeq = all.at(-1)?.seq ?? 0;
    const ofKinds = eventKindsFilter(params?.kinds);
    const hasAfter = typeof params?.afterSeq === "number";
    const hasBefore = typeof params?.beforeSeq === "number";
    const after = hasAfter ? params.afterSeq : 0;
    const before = hasBefore ? params.beforeSeq : Number.MAX_SAFE_INTEGER;
    const limit = typeof params?.limit === "number" ? params.limit : 400;
    const maxBytes = typeof params?.maxBytes === "number" ? params.maxBytes : undefined;

    if (hasAfter && !hasBefore) {
      const out: Rec[] = [];
      let bytes = 0;
      let more = false;
      for (const e of all) {
        if (e.seq <= after) continue;
        if (!ofKinds(e)) continue;
        const size = JSON.stringify(e).length;
        if (out.length >= limit || (maxBytes !== undefined && out.length > 0 && bytes + size > maxBytes)) {
          more = true;
          break;
        }
        out.push(e);
        bytes += size;
      }
      return { events: out, hasMore: more, lastSeq, pageThrough: lastSeq, turnOpener: null };
    }

    // Newest-first (bounded below by afterSeq if present), omitting superseded tool updates when maxBytes is set.
    const out: Rec[] = [];
    const seenCalls = new Set<string>();
    let bytes = 0;
    let more = false;
    for (let i = all.length - 1; i >= 0; i -= 1) {
      const e = all[i]!;
      if (e.seq >= before) continue;
      if (hasAfter && e.seq <= after) break;
      if (!ofKinds(e)) continue;
      if (maxBytes !== undefined && e.kind === "tool_call_update") {
        const cid = e.msg?.params?.update?.toolCallId;
        if (cid) {
          if (seenCalls.has(cid)) continue;
          seenCalls.add(cid);
        }
      }
      const size = JSON.stringify(e).length;
      if (out.length >= limit || (maxBytes !== undefined && out.length > 0 && bytes + size > maxBytes)) {
        more = true;
        break;
      }
      out.push(e);
      bytes += size;
    }
    out.reverse();
    let turnOpener: Rec | null = null;
    if (out.length > 0 && out[0]!.kind !== "user_message") {
      for (let i = all.length - 1; i >= 0; i -= 1) {
        if (all[i]!.seq < out[0]!.seq && all[i]!.kind === "user_message") {
          turnOpener = all[i]!;
          break;
        }
      }
    }
    return { events: out, hasMore: more, lastSeq, pageThrough: lastSeq, turnOpener };
  }

  send(raw: string): void {
    const req = JSON.parse(raw) as { id?: number; method: string; params?: any };
    if (req.id === undefined) return;
    this.asked.push({ method: req.method, params: req.params });
    const reply = (result: unknown) =>
      queueMicrotask(() => {
        if (this.readyState !== 1) return;
        this.onmessage?.({ data: JSON.stringify({ jsonrpc: "2.0", id: req.id, result }) });
      });

    if (req.method === "initialize") {
      return reply({
        protocolVersion: 1,
        _meta: { acpmux: { origin: "local", capabilities: ["settled-attach-v1"], extensions: [], operations: [] } },
      });
    }
    if (req.method === "_acpmux/watch") {
      return reply({ sessions: [...this.sessions.keys()].map((id) => this.summary(id)) });
    }
    if (req.method === "_acpmux/attach") {
      const id = String(req.params?.sessionId ?? "");
      const pg = this.page(id, req.params);
      return reply({
        session: this.summary(id),
        events: pg.events,
        hasMore: pg.hasMore,
        lastSeq: pg.lastSeq,
        pageThrough: pg.pageThrough,
        turnOpener: pg.turnOpener,
      });
    }
    if (req.method === "_acpmux/events") {
      const override = this.overrideEvents?.(req.params);
      if (override !== undefined) return reply(override);
      const id = String(req.params?.sessionId ?? "");
      const pg = this.page(id, req.params);
      // Invoke hook AFTER computing `pg` so events injected here truly arrive while the RPC is in flight.
      this.onEventsRequest?.(req.params, pg);
      return reply({ events: pg.events, hasMore: pg.hasMore, lastSeq: pg.lastSeq, pageThrough: pg.pageThrough });
    }
    if (req.method === "_acpmux/view") {
      const id = String(req.params?.sessionId ?? "");
      if (req.params?.visible === false) {
        this.hiddenSince.set(id, this.sessions.get(id)?.events.at(-1)?.seq ?? 0);
      } else if (req.params?.visible === true) {
        const since = this.hiddenSince.get(id);
        this.hiddenSince.delete(id);
        const finish = () => {
          const nowLast = this.sessions.get(id)?.events.at(-1)?.seq ?? 0;
          if (since !== undefined && nowLast > since) {
            queueMicrotask(() => {
              this.notify("_acpmux/lagged", {
                reason: "hidden",
                sessionIds: [id],
                afterSeq: since,
                dropped: nowLast - since,
              });
            });
          }
          reply({});
        };
        if (this.delayViewVisible) {
          void this.delayViewVisible().then(finish);
          return;
        }
        return finish();
      }
      return reply({});
    }
    if (req.method === "_acpmux/peer_snapshot") {
      return reply({
        peer: "cloud-1",
        sessionId: req.params?.sessionId,
        stale: false,
        events: this.sessions.get(String(req.params?.sessionId ?? ""))?.events.slice(0, 8) ?? [],
        lastSeq: 8,
        generation: START,
      });
    }
    return reply({});
  }

  close(): void {
    this.readyState = 3;
  }
}

const hasAnswer = (snap: AcpmuxSnapshot | undefined, turn: number) =>
  (snap?.rows ?? []).some((row) => row.kind === "assistant" && (row.text ?? "").includes(`Answer ${turn}.`));

// =========================================================================
// 1. Stale v1 kept tails & read-ahead refresh
// =========================================================================

test("tailStaleAgainstListed detects newer turns/seqs while allowing unchanged and offline peer copies", () => {
  const baseTail = {
    events: makeTurn("s1", 1, 1),
    summary: { sessionId: "s1", createdAt: 100, turnCount: 1 },
    turnOpener: undefined,
    historyExhausted: true,
    queue: [],
    configSeq: 0,
    usageFromSeq: 0,
  };
  const seq = tailThrough(baseTail);
  expect(tailStaleAgainstListed(baseTail, { createdAt: 100, turnCount: 1, lastSeq: seq }, 64)).toBe(false);
  expect(tailStaleAgainstListed(baseTail, { createdAt: 100, turnCount: 1, lastSeq: seq + 10 }, 64)).toBe(false);
  expect(tailStaleAgainstListed(baseTail, { createdAt: 100, turnCount: 2, lastSeq: seq + 8 }, 64)).toBe(true);
  expect(tailStaleAgainstListed(baseTail, { createdAt: 100, turnCount: 1, lastSeq: seq + 65 }, 64)).toBe(true);
  expect(tailStaleAgainstListed(baseTail, { createdAt: 200, turnCount: 1, lastSeq: seq }, 64)).toBe(true);
  // Offline / stale peer copies must never be dropped as stale.
  expect(tailStaleAgainstListed(baseTail, { createdAt: 100, turnCount: 5, stale: true }, 64)).toBe(false);
  expect(tailStaleAgainstListed(baseTail, { createdAt: 100, turnCount: 5, status: "unreachable" }, 64)).toBe(false);
  // transcriptSeq === 0 (legacy/unmigrated or newly forked session) falls back to lastSeq.
  expect(
    tailStaleAgainstListed(baseTail, { createdAt: 100, turnCount: 1, transcriptSeq: 0, lastSeq: seq + 65 }, 64),
  ).toBe(true);
  // If keptSeq already covers listedSeq, a locally lagging summary.turnCount must NOT false-positive.
  expect(tailStaleAgainstListed(baseTail, { createdAt: 100, turnCount: 2, lastSeq: seq }, 64)).toBe(false);
});

test("switching back to a v1 chat that advanced while away never flashes stale kept rows", async () => {
  const daemon = new FakeDaemon();
  daemon.addSession("chat-a", 2);
  daemon.addSession("chat-b", 3);

  let latest: AcpmuxSnapshot | undefined;
  let tracking = false;
  let staleFlashes = 0;
  const client = await AcpmuxDirectClient.connect(
    { protocolVersion: 1, transport: "acpmux-websocket", endpoint: "ws://127.0.0.1/", token: "t", sessionId: "chat-b" },
    (snap) => {
      if (snap.type !== "snapshot") return;
      latest = snap;
      if (tracking && snap.sessionId === "chat-b" && !hasAnswer(snap, 23) && hasAnswer(snap, 3)) staleFlashes += 1;
    },
    undefined,
    () => daemon as unknown as WebSocket,
  );
  liveClients.push(client);

  await until(() => hasAnswer(latest, 3), "initial chat-b open");
  await client.select("chat-a");
  await until(() => latest?.sessionId === "chat-a" && hasAnswer(latest, 2), "switch to chat-a");

  // chat-b completes 20 new turns while we are in chat-a.
  daemon.appendTurns("chat-b", 20, true);
  await until(() => (latest?.sessions ?? []).find((s) => s.sessionId === "chat-b")?.turnCount === 23, "list updated");

  tracking = true;
  await client.select("chat-b");
  await until(() => latest?.sessionId === "chat-b" && hasAnswer(latest, 23), "fresh chat-b shown");
  expect(staleFlashes).toBe(0);
});

test("rememberReadAhead updates a previously visited kept tail only when strictly newer records arrive", () => {
  const olderEvents = makeTurn("chat-r", 1, 1);
  const newerEvents = [...olderEvents, ...makeTurn("chat-r", olderEvents.length + 1, 2)];
  rememberTail(
    "chat-r",
    {
      events: olderEvents,
      summary: { sessionId: "chat-r", createdAt: 100, turnCount: 1 },
      turnOpener: undefined,
      historyExhausted: true,
      queue: [],
      configSeq: 0,
      usageFromSeq: 0,
    },
    true,
    false,
  );
  // Same or older tail does not overwrite.
  rememberReadAhead("chat-r", {
    events: olderEvents.slice(0, 2),
    summary: { sessionId: "chat-r", createdAt: 100, turnCount: 1 },
    turnOpener: undefined,
    historyExhausted: true,
    queue: [],
    configSeq: 0,
    usageFromSeq: 0,
  });
  expect(tailThrough(keptTail("chat-r")!)).toBe(olderEvents.at(-1)!.seq);
  // Strictly newer tail of the same session refreshes keptTails in place.
  rememberReadAhead("chat-r", {
    events: newerEvents,
    summary: { sessionId: "chat-r", createdAt: 100, turnCount: 2 },
    turnOpener: undefined,
    historyExhausted: true,
    queue: [],
    configSeq: 0,
    usageFromSeq: 0,
  });
  expect(tailThrough(keptTail("chat-r")!)).toBe(newerEvents.at(-1)!.seq);
  // readAheadTail returns the visited tail so incremental readAheadOn stays delta-only.
  expect(readAheadTail("chat-r")).toBe(keptTail("chat-r"));
  // Recreated session (createdAt changed) replaces the dead session's tail even with a lower seq.
  const recreatedEvents = makeTurn("chat-r", 1, 1);
  rememberReadAhead("chat-r", {
    events: recreatedEvents,
    summary: { sessionId: "chat-r", createdAt: 999, turnCount: 1 },
    turnOpener: undefined,
    historyExhausted: true,
    queue: [],
    configSeq: 0,
    usageFromSeq: 0,
  });
  expect(keptTail("chat-r")?.summary?.createdAt).toBe(999);
  expect(tailThrough(keptTail("chat-r")!)).toBe(recreatedEvents.at(-1)!.seq);
});

// =========================================================================
// 2. Stale v2 ChatSource kept windows
// =========================================================================

test("v2 ChatSource draws kept window when unchanged and drops it when the chat advanced while away", async () => {
  const lanes = syncLanes();
  const freshness = new Map<string, { createdAt?: number; seq?: number; turnCount?: number }>([
    ["v2-a", { createdAt: 1, seq: 10, turnCount: 1 }],
    ["v2-b", { createdAt: 1, seq: 20, turnCount: 2 }],
  ]);
  const caps = new Set([HOLD_ATTACH_CAPABILITY]);
  let nextSid = 0;
  const sids = new Map<string, string>();
  const post = async (method: string, params: Record<string, unknown>) => {
    if (method === "chat.rows.open") {
      sids.set(String(params.chat), String(params.sid));
      return { sid: params.sid };
    }
    return {};
  };
  const source = new ChatSource(
    post,
    {
      context: (sessionId) => ({ sessionId }),
      freshness: (chat) => freshness.get(chat),
      rows: () => {},
      fell: () => {},
    },
    () => `rows.${++nextSid}`,
  );
  try {
    const pushWindow = (chat: string, turn: number) => {
      receiveChatRows(
        {
          batch: nextSid * 10 + turn,
          changes: [
            JSON.stringify({
              kind: "chatWindow",
              sid: sids.get(chat)!,
              replaces: true,
              window: {
                sid: sids.get(chat)!,
                cursor: turn * 10,
                edition: 1,
                rows: [
                  { id: turn * 10 + 1, rev: 1, kind: "user", at: 1, open: false, est: 1, body: { text: `P${turn}` } },
                  { id: turn * 10 + 2, rev: 1, kind: "text", at: 2, open: false, est: 2, body: { text: `A${turn}` } },
                ],
                hasBefore: false,
                hasAfter: false,
                open: [],
                queue: { entries: [], count: 0 },
                folds: [],
                refused: [],
              },
            }),
          ],
        },
        lanes,
      );
    };

    // Open v2-b, populate window, leave for v2-a (saves kept window for v2-b).
    expect(await source.choose("v2-b", caps)).toBe(true);
    pushWindow("v2-b", 2);
    expect(source.view("v2-b")?.rows.length).toBe(2);
    expect(await source.choose("v2-a", caps)).toBe(true);

    // Unchanged v2-b: drawKept succeeds immediately.
    expect(source.drawKept("v2-b", caps)).toBe(true);
    expect(source.view("v2-b")?.rows.length).toBe(2);

    // Advance v2-b while away -> drawKept drops stale kept window AND clears active `drawing`.
    freshness.set("v2-b", { createdAt: 1, seq: 80, turnCount: 5 });
    expect(source.drawKept("v2-b", caps)).toBe(false);
    expect(source.view("v2-b")).toBeUndefined();

    // Reopen v2-b, populate, leave, then rewind journal (seq decreases) -> drawKept drops rewound window.
    expect(await source.choose("v2-b", caps)).toBe(true);
    pushWindow("v2-b", 5);
    expect(await source.choose("v2-a", caps)).toBe(true);
    freshness.set("v2-b", { createdAt: 1, seq: 40, turnCount: 3 });
    expect(source.drawKept("v2-b", caps)).toBe(false);
    expect(source.view("v2-b")).toBeUndefined();
  } finally {
    source.close();
  }
});

// =========================================================================
// 3. Hidden-tab resync: coalescing, 1-RPC tail jump, small gap & scrolled-up
// =========================================================================

test("hidden-tab return coalesces host_hidden + quietHidden into a bounded tail jump with 0 stale emits and preserves newer live records", async () => {
  const daemon = new FakeDaemon();
  daemon.addSession("chat-hid", 5, 2500);

  let latest: AcpmuxSnapshot | undefined;
  let tracking = false;
  let staleEmits = 0;
  const client = await AcpmuxDirectClient.connect(
    {
      protocolVersion: 1,
      transport: "acpmux-websocket",
      endpoint: "ws://127.0.0.1/",
      token: "t",
      sessionId: "chat-hid",
    },
    (snap) => {
      if (snap.type !== "snapshot") return;
      latest = snap;
      if (tracking && !hasAnswer(snap, 35)) staleEmits += 1;
    },
    undefined,
    () => daemon as unknown as WebSocket,
  );
  liveClients.push(client);

  await until(() => hasAnswer(latest, 5), "initial chat-hid open");
  client.setFollowing(true);

  // Hide tab (both DOM visibilitychange and Swift host_hidden start).
  hidden = true;
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
  daemon.notify("_acpmux/lagged", { reason: "host_hidden", phase: "start", sessionIds: ["chat-hid"] });
  await tick();

  // Append 30 heavy turns while hidden with session_changed + a live turn_result so both
  // `listChangedWhileHidden` and `hiddenEmit` are genuinely queued before visibility returns.
  daemon.appendTurns("chat-hid", 30, true, 2500);
  const hiddenTurnEnd = daemon.sessions.get("chat-hid")!.events.at(-1)!;
  daemon.notify("_acpmux/event", hiddenTurnEnd);
  await tick();

  const askedBefore = daemon.asked.length;
  tracking = true;
  hidden = false;
  // Realistic Swift host_hidden end payload (no `phase`, carries `dropped`).
  daemon.notify("_acpmux/lagged", { reason: "host_hidden", dropped: 240, sessionIds: ["chat-hid"] });
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));

  await until(() => hasAnswer(latest, 35), "resynced through turn 35");
  for (let i = 0; i < 15; i += 1) await tick();

  // Filter to tail-resync reads (excluding skipped-mux catchup and checkFinishedTurn).
  const resyncCalls = daemon.asked
    .slice(askedBefore)
    .filter(
      (m) =>
        m.method === "_acpmux/events" &&
        typeof m.params?.afterSeq === "number" &&
        m.params?.beforeSeq === Number.MAX_SAFE_INTEGER,
    );
  // Backward-first newest-tail read with kinds + maxBytes, coalesced (1 tail jump + at most 1 silent tailCheck).
  expect(resyncCalls.length).toBeGreaterThanOrEqual(1);
  expect(resyncCalls.length).toBeLessThanOrEqual(2);
  expect(resyncCalls.every((c) => Array.isArray(c.params?.kinds) && typeof c.params?.maxBytes === "number")).toBe(true);
  expect(staleEmits).toBe(0);

  // Second hidden episode: inject a live turn (turn 66) AFTER the tail page is built (while the
  // RPC is in flight) and verify `landNewestTail` preserves those newer live records.
  tracking = false;
  hidden = true;
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
  daemon.notify("_acpmux/lagged", { reason: "host_hidden", phase: "start", sessionIds: ["chat-hid"] });
  await tick();
  daemon.appendTurns("chat-hid", 30, false, 2500);
  let injectedLive = false;
  let turn66WasInPage = true;
  daemon.onEventsRequest = (params, pg) => {
    if (injectedLive || params?.beforeSeq !== Number.MAX_SAFE_INTEGER) return;
    injectedLive = true;
    turn66WasInPage = pg.events.some((ev) => JSON.stringify(ev).includes("Answer 66."));
    daemon.appendTurns("chat-hid", 1, false, 100);
    const liveTurn = daemon.sessions.get("chat-hid")!.events.slice(-8);
    for (const ev of liveTurn) if (ev.dir !== "wire") daemon.notify("_acpmux/event", ev);
  };
  hidden = false;
  daemon.notify("_acpmux/lagged", { reason: "host_hidden", dropped: 240, sessionIds: ["chat-hid"] });
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
  await until(() => hasAnswer(latest, 65) && hasAnswer(latest, 66), "resynced turn 65 and preserved live turn 66");
  expect(turn66WasInPage).toBe(false);
  expect(hasAnswer(latest, 65)).toBe(true);
  expect(hasAnswer(latest, 66)).toBe(true);
});

test("hidden resync never drops quietHidden stream records when a live mux event advances lastSeq before view visible", async () => {
  const daemon = new FakeDaemon();
  daemon.addSession("chat-race", 3, 200);
  let latest: AcpmuxSnapshot | undefined;
  const client = await AcpmuxDirectClient.connect(
    {
      protocolVersion: 1,
      transport: "acpmux-websocket",
      endpoint: "ws://127.0.0.1/",
      token: "t",
      sessionId: "chat-race",
    },
    (snap) => {
      if (snap.type === "snapshot") latest = snap;
    },
    undefined,
    () => daemon as unknown as WebSocket,
  );
  liveClients.push(client);
  await until(() => hasAnswer(latest, 3), "initial chat-race open");
  client.setFollowing(true);

  hidden = true;
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
  daemon.notify("_acpmux/lagged", { reason: "host_hidden", phase: "start", sessionIds: ["chat-race"] });
  await tick();

  // Turn 4 completes while hidden.
  daemon.appendTurns("chat-race", 1, false, 200);

  // Delay `_acpmux/view { visible: true }` so `host_hidden` resync reads through Turn 4 FIRST,
  // while Turn 5's stream chunks are omitted by quietHidden and Turn 5's mux turn_result arrives live!
  let releaseView!: () => void;
  daemon.delayViewVisible = () => new Promise<void>((resolve) => (releaseView = resolve));

  hidden = false;
  daemon.notify("_acpmux/lagged", { reason: "host_hidden", dropped: 8, sessionIds: ["chat-race"] });
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
  await until(() => hasAnswer(latest, 4), "host_hidden resync landed turn 4");

  // Turn 5 is written while quietHidden is still active; ONLY its mux turn_result arrives live (bumping lastSeq past Turn 5's answer).
  daemon.appendTurns("chat-race", 1, false, 200);
  const turn5End = daemon.sessions.get("chat-race")!.events.at(-1)!;
  daemon.notify("_acpmux/event", turn5End);
  await tick();

  // Now `_acpmux/view { visible: true }` completes and emits `_acpmux/lagged { reason: "hidden" }`.
  releaseView();
  await until(() => hasAnswer(latest, 5), "quietHidden resync fetched turn 5 stream records past rpcThrough");
  expect(hasAnswer(latest, 5)).toBe(true);
});

test("landNewestTail fetches the new turnOpener and reconciles skipped-range permissions, secrets, and queue", async () => {
  const daemon = new FakeDaemon();
  // Heavy turns so initial attach lands mid-turn with a pre-jump turnOpener.
  daemon.addSession("chat-live", 3, 20_000);

  let latest: AcpmuxSnapshot | undefined;
  const client = await AcpmuxDirectClient.connect(
    {
      protocolVersion: 1,
      transport: "acpmux-websocket",
      endpoint: "ws://127.0.0.1/",
      token: "t",
      sessionId: "chat-live",
    },
    (snap) => {
      if (snap.type === "snapshot") latest = snap;
    },
    undefined,
    () => daemon as unknown as WebSocket,
  );
  liveClients.push(client);
  await until(() => hasAnswer(latest, 3), "initial chat-live open");
  // Emit a live permission ask, secret ask, and queued prompt after attach so client holds pre-gap live state.
  const permAsk = daemon.pushRaw("chat-live", "mux", "permission_request", {
    permissionId: "perm-old",
    request: {
      toolCall: { toolCallId: "tc-old", title: "run" },
      options: [{ optionId: "allow", kind: "allow_once", name: "Allow" }],
    },
  });
  const secAsk = daemon.pushRaw("chat-live", "mux", "secret_request", {
    secretId: "sec-old",
    name: "API_KEY",
    reason: "test",
  });
  const qOld = daemon.pushRaw("chat-live", "mux", "queued", { promptId: "q-old", text: "old queued" });
  daemon.notify("_acpmux/event", permAsk);
  daemon.notify("_acpmux/event", secAsk);
  daemon.notify("_acpmux/event", qOld);
  await until(
    () =>
      latest?.permission?.permissionId === "perm-old" &&
      latest?.secret?.secretId === "sec-old" &&
      latest?.queue.some((q) => q.id === "q-old"),
    "pre-gap live state set",
  );
  client.setFollowing(true);

  hidden = true;
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
  daemon.notify("_acpmux/lagged", { reason: "host_hidden", phase: "start", sessionIds: ["chat-live"] });
  await tick();

  // Resolve all pre-gap asks in the skipped range, then advance 25 heavy turns so tail-jump skips them.
  daemon.pushRaw("chat-live", "mux", "permission_decision", {
    permissionId: "perm-old",
    outcome: { outcome: "selected", optionId: "allow" },
  });
  daemon.pushRaw("chat-live", "mux", "secret_decision", { secretId: "sec-old", granted: true });
  daemon.pushRaw("chat-live", "mux", "dequeued", { promptId: "q-old" });
  daemon.appendTurns("chat-live", 25, false, 20_000);
  // Queue a new prompt inside the newest tail so `held` replay applies it.
  daemon.pushRaw("chat-live", "mux", "queued", { promptId: "q-new", text: "new queued" });

  hidden = false;
  daemon.notify("_acpmux/lagged", { reason: "host_hidden", dropped: 210, sessionIds: ["chat-live"] });
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));

  await until(() => hasAnswer(latest, 28), "landNewestTail landed turn 28");
  // Pre-gap permission, secret, and old queued prompt must all be cleared; new queued prompt must show!
  expect(latest?.permission).toBeUndefined();
  expect(latest?.secret).toBeUndefined();
  expect(latest?.queue.map((q) => q.id)).toEqual(["q-new"]);
  // The newest turn's opener must belong to a recent turn (NOT stale Turn 3's prompt).
  const userRows = (latest?.rows ?? []).filter((r) => r.kind === "user");
  expect(userRows.some((r) => (r.text ?? "").includes("Prompt 3"))).toBe(false);
});

test("showChanged never strands a deferred hiddenEmit when a silentIfEmpty resync returns empty", async () => {
  const daemon = new FakeDaemon();
  daemon.addSession("chat-emit", 3, 200);
  let latest: AcpmuxSnapshot | undefined;
  const client = await AcpmuxDirectClient.connect(
    {
      protocolVersion: 1,
      transport: "acpmux-websocket",
      endpoint: "ws://127.0.0.1/",
      token: "t",
      sessionId: "chat-emit",
    },
    (snap) => {
      if (snap.type === "snapshot") latest = snap;
    },
    undefined,
    () => daemon as unknown as WebSocket,
  );
  liveClients.push(client);
  await until(() => hasAnswer(latest, 3), "initial chat-emit open");
  client.setFollowing(true);

  hidden = true;
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
  daemon.notify("_acpmux/lagged", { reason: "host_hidden", phase: "start", sessionIds: ["chat-emit"] });
  await tick();

  // Turn 4 completes while hidden; host_hidden ends BEFORE visibilitychange fires -> resync #1 queues `hiddenEmit`.
  daemon.appendTurns("chat-emit", 1, false, 200);
  daemon.notify("_acpmux/lagged", { reason: "host_hidden", dropped: 8, sessionIds: ["chat-emit"] });
  for (let i = 0; i < 6; i += 1) await tick();
  // Still hidden, so React snapshot has NOT received turn 4 yet (`hiddenEmit` is deferred).
  expect(hasAnswer(latest, 4)).toBe(false);

  // Now a trailing clamped hidden lag starts a `silentIfEmpty` read right as visibility returns.
  daemon.notify("_acpmux/lagged", { reason: "hidden", sessionIds: ["chat-emit"], afterSeq: 20, dropped: 8 });
  hidden = false;
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
  // Even though the trailing silentIfEmpty read returns 0 new events, `hiddenEmit` MUST flush!
  await until(() => hasAnswer(latest, 4), "deferred hiddenEmit flushed after empty silentIfEmpty resync");
  expect(hasAnswer(latest, 4)).toBe(true);
});

test("scrolling up while landNewestTail RPC is in flight aborts the tail jump and preserves held history", async () => {
  const daemon = new FakeDaemon();
  daemon.addSession("chat-scroll-race", 3, 2500);
  let latest: AcpmuxSnapshot | undefined;
  const client = await AcpmuxDirectClient.connect(
    {
      protocolVersion: 1,
      transport: "acpmux-websocket",
      endpoint: "ws://127.0.0.1/",
      token: "t",
      sessionId: "chat-scroll-race",
    },
    (snap) => {
      if (snap.type === "snapshot") latest = snap;
    },
    undefined,
    () => daemon as unknown as WebSocket,
  );
  liveClients.push(client);
  await until(() => hasAnswer(latest, 1) && hasAnswer(latest, 3), "initial open");
  client.setFollowing(true);

  hidden = true;
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
  daemon.notify("_acpmux/lagged", { reason: "host_hidden", phase: "start", sessionIds: ["chat-scroll-race"] });
  await tick();
  daemon.appendTurns("chat-scroll-race", 30, false, 2500);

  // User scrolls up right after the tail-jump RPC is dispatched (before its reply arrives).
  let scrolled = false;
  daemon.onEventsRequest = (params) => {
    if (!scrolled && params?.beforeSeq === Number.MAX_SAFE_INTEGER) {
      scrolled = true;
      client.setFollowing(false);
    }
  };
  hidden = false;
  daemon.notify("_acpmux/lagged", { reason: "host_hidden", dropped: 240, sessionIds: ["chat-scroll-race"] });
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));

  await until(() => hasAnswer(latest, 33), "fell back to forward catch-up after scroll-up");
  expect(scrolled).toBe(true);
  // Turn 1 must STILL be preserved because scroll-up aborted the tail jump!
  expect(hasAnswer(latest, 1)).toBe(true);
});

test("landNewestTail ignores stale skipped-range status, clears asks on turn_result without decisions, and emits no mid-rebuild permission snapshot", async () => {
  const daemon = new FakeDaemon();
  daemon.addSession("chat-cancel", 3, 20_000);
  let latest: AcpmuxSnapshot | undefined;
  let midRebuildPermEmits = 0;
  let trackMidRebuild = false;
  const client = await AcpmuxDirectClient.connect(
    {
      protocolVersion: 1,
      transport: "acpmux-websocket",
      endpoint: "ws://127.0.0.1/",
      token: "t",
      sessionId: "chat-cancel",
    },
    (snap) => {
      if (snap.type !== "snapshot") return;
      latest = snap;
      if (trackMidRebuild && snap.connection === "permission") midRebuildPermEmits += 1;
    },
    undefined,
    () => daemon as unknown as WebSocket,
  );
  liveClients.push(client);
  await until(() => hasAnswer(latest, 3), "initial chat-cancel open");
  // Open pre-gap permission, secret, and queued prompt on turn 3.
  const permAsk = daemon.pushRaw("chat-cancel", "mux", "permission_request", {
    permissionId: "perm-cancelled",
    request: {
      toolCall: { toolCallId: "tc-c", title: "run" },
      options: [{ optionId: "allow", kind: "allow_once", name: "Allow" }],
    },
  });
  const secAsk = daemon.pushRaw("chat-cancel", "mux", "secret_request", {
    secretId: "sec-cancelled",
    name: "TOKEN",
    reason: "test",
  });
  const qDispatched = daemon.pushRaw("chat-cancel", "mux", "queued", { promptId: "p-4", text: "Prompt 4" });
  daemon.notify("_acpmux/event", permAsk);
  daemon.notify("_acpmux/event", secAsk);
  daemon.notify("_acpmux/event", qDispatched);
  await until(
    () =>
      latest?.permission?.permissionId === "perm-cancelled" &&
      latest?.secret?.secretId === "sec-cancelled" &&
      latest?.queue.some((q) => q.id === "p-4"),
    "pre-gap asks set",
  );
  client.setFollowing(true);

  hidden = true;
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
  daemon.notify("_acpmux/lagged", { reason: "host_hidden", phase: "start", sessionIds: ["chat-cancel"] });
  await tick();

  // Turn 3 ends via turn_result WITHOUT permission_decision or secret_decision (daemon cancel_pending_*),
  // AND a stale `"status": "running"` record sits in the skipped range while the chat finishes idle.
  daemon.pushRaw("chat-cancel", "mux", "turn_result", { turnId: "t-3", status: "cancelled" });
  daemon.pushRaw("chat-cancel", "mux", "status", { status: "running" });
  daemon.appendTurns("chat-cancel", 24, false, 20_000);
  // Final turn inside the newest tail has an answered permission_request + permission_decision:
  // rebuild must NOT emit an intermediate `"permission"` snapshot mid-rebuild!
  daemon.pushRaw("chat-cancel", "mux", "user_message", { promptId: "p-28", text: "Prompt 28" });
  daemon.pushRaw("chat-cancel", "mux", "turn_started", { turnId: "t-28" });
  daemon.pushRaw("chat-cancel", "mux", "permission_request", {
    permissionId: "perm-in-tail",
    request: {
      toolCall: { toolCallId: "tc-28", title: "check" },
      options: [{ optionId: "allow", kind: "allow_once", name: "Allow" }],
    },
  });
  daemon.pushRaw("chat-cancel", "mux", "permission_decision", {
    permissionId: "perm-in-tail",
    outcome: { outcome: "selected", optionId: "allow" },
  });
  daemon.pushRaw("chat-cancel", "in", "agent_message_chunk", {
    method: "session/update",
    params: {
      sessionId: "chat-cancel",
      update: {
        sessionUpdate: "agent_message_chunk",
        messageId: "m-28",
        content: { type: "text", text: "Answer 28." },
      },
    },
  });
  daemon.pushRaw("chat-cancel", "mux", "turn_result", { turnId: "t-28", status: "completed" });

  trackMidRebuild = true;
  hidden = false;
  daemon.notify("_acpmux/lagged", { reason: "host_hidden", dropped: 210, sessionIds: ["chat-cancel"] });
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));

  await until(() => hasAnswer(latest, 28), "landNewestTail landed turn 28");
  expect(latest?.summary?.status).toBe("idle");
  expect(latest?.isWorking).toBe(false);
  expect(latest?.permission).toBeUndefined();
  expect(latest?.secret).toBeUndefined();
  // p-4 was dispatched by user_message (no dequeued record) -> cleared from queue.
  expect(latest?.queue).toEqual([]);
  // Zero intermediate `"permission"` snapshots emitted mid-rebuild!
  expect(midRebuildPermEmits).toBe(0);
});

test("fetchMissedEvents does not retry jumpToNewestTail on subsequent forward pages after fetchSkippedMux falls back", async () => {
  const daemon = new FakeDaemon();
  daemon.addSession("chat-fb", 3, 2500);
  let latest: AcpmuxSnapshot | undefined;
  const client = await AcpmuxDirectClient.connect(
    {
      protocolVersion: 1,
      transport: "acpmux-websocket",
      endpoint: "ws://127.0.0.1/",
      token: "t",
      sessionId: "chat-fb",
    },
    (snap) => {
      if (snap.type === "snapshot") latest = snap;
    },
    undefined,
    () => daemon as unknown as WebSocket,
  );
  liveClients.push(client);
  await until(() => hasAnswer(latest, 3), "initial open");
  client.setFollowing(true);

  hidden = true;
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
  daemon.notify("_acpmux/lagged", { reason: "host_hidden", phase: "start", sessionIds: ["chat-fb"] });
  await tick();
  // Enough turns (> HELD_RECORDS = 1000 records, > 2 MiB) that forward catch-up takes multiple
  // 1 MiB pages with `observedEnd - next > HELD_RECORDS` after page 1.
  daemon.appendTurns("chat-fb", 220, false, 4000);

  // Force `fetchSkippedMux` (`kinds: ["mux"]`) to stall/exceed cap so `landNewestTail` falls back once.
  daemon.overrideEvents = (params) => {
    if (Array.isArray(params?.kinds) && params.kinds.length === 1 && params.kinds[0] === "mux") {
      return { events: [], hasMore: true, lastSeq: daemon.sessions.get("chat-fb")!.events.at(-1)!.seq };
    }
    return undefined;
  };
  const before = daemon.asked.length;
  hidden = false;
  daemon.notify("_acpmux/lagged", { reason: "host_hidden", dropped: 1760, sessionIds: ["chat-fb"] });
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));

  await until(() => hasAnswer(latest, 223), "forward fallback completed through turn 223");
  const asks = daemon.asked.slice(before).filter((m) => m.method === "_acpmux/events");
  const forwardPages = asks.filter((m) => typeof m.params?.afterSeq === "number" && m.params?.beforeSeq === undefined);
  const jumpToNewestTailCalls = asks.filter(
    (m) => m.params?.beforeSeq === Number.MAX_SAFE_INTEGER && m.params?.afterSeq === undefined,
  );
  const muxCalls = asks.filter((m) => Array.isArray(m.params?.kinds) && m.params.kinds[0] === "mux");
  // Genuinely ran multiple forward pages past HELD_RECORDS, with ZERO repeated jumpToNewestTail / fetchSkippedMux calls!
  expect(forwardPages.length).toBeGreaterThanOrEqual(2);
  expect(jumpToNewestTailCalls.length).toBe(0);
  expect(muxCalls.length).toBe(1);
});

test("cold-tab selectOnce skips drawPeerCopy flash when readHostTail returns a stale tail for an online peer", async () => {
  const daemon = new FakeDaemon();
  daemon.addSession("peer-online", 3);
  daemon.addSession("peer-other", 2);
  const oldPeerEvents = [...daemon.sessions.get("peer-online")!.events];
  const oldPeerSummary = daemon.summary("peer-online");
  // Mark peer-online as an online remote peer and advance it 20 turns ahead of the host-cached tail.
  daemon.appendTurns("peer-online", 20, false);
  const origSummary = daemon.summary.bind(daemon);
  daemon.summary = (id: string) => ({
    ...origSummary(id),
    ...(id === "peer-online" ? { peer: "cloud-1", stale: false } : {}),
  });

  // Expose host cache returning the stale 3-turn tail from another tab.
  (dom.window as unknown as Record<string, unknown>).cmuxAcpmuxActions = {
    "chat.tail.get": async (params: Record<string, unknown>) =>
      params.sessionId === "peer-online"
        ? {
            events: oldPeerEvents,
            summary: { ...oldPeerSummary, peer: "cloud-1" },
            historyExhausted: true,
            queue: [],
            configSeq: 0,
            usageFromSeq: 0,
          }
        : null,
  };
  try {
    let latest: AcpmuxSnapshot | undefined;
    const client = await AcpmuxDirectClient.connect(
      {
        protocolVersion: 1,
        transport: "acpmux-websocket",
        endpoint: "ws://127.0.0.1/",
        token: "t",
        sessionId: "peer-other",
      },
      (snap) => {
        if (snap.type === "snapshot") latest = snap;
      },
      undefined,
      () => daemon as unknown as WebSocket,
    );
    liveClients.push(client);
    await until(() => hasAnswer(latest, 2), "initial peer-other open");

    const before = daemon.asked.length;
    await client.select("peer-online");
    await until(() => latest?.sessionId === "peer-online" && hasAnswer(latest, 23), "fresh peer-online attached");
    const peerSnapshots = daemon.asked.slice(before).filter((m) => m.method === "_acpmux/peer_snapshot");
    expect(peerSnapshots.length).toBe(0);
  } finally {
    delete (dom.window as unknown as Record<string, unknown>).cmuxAcpmuxActions;
  }
});

test("hidden-tab return merges small gaps seamlessly without dropping held history, and never tail-jumps while scrolled up", async () => {
  const daemon = new FakeDaemon();
  daemon.addSession("chat-small", 4, 150);

  let latest: AcpmuxSnapshot | undefined;
  const client = await AcpmuxDirectClient.connect(
    {
      protocolVersion: 1,
      transport: "acpmux-websocket",
      endpoint: "ws://127.0.0.1/",
      token: "t",
      sessionId: "chat-small",
    },
    (snap) => {
      if (snap.type === "snapshot") latest = snap;
    },
    undefined,
    () => daemon as unknown as WebSocket,
  );
  liveClients.push(client);

  await until(() => hasAnswer(latest, 1) && hasAnswer(latest, 4), "initial small chat open");
  client.setFollowing(true);

  // Small hidden gap (2 turns): merges cleanly while preserving turn 1.
  hidden = true;
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
  daemon.notify("_acpmux/lagged", { reason: "host_hidden", phase: "start", sessionIds: ["chat-small"] });
  await tick();
  daemon.appendTurns("chat-small", 2, false, 150);
  hidden = false;
  daemon.notify("_acpmux/lagged", { reason: "host_hidden", phase: "end", sessionIds: ["chat-small"] });
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
  await until(() => hasAnswer(latest, 6), "small hidden gap merged");
  expect(hasAnswer(latest, 1)).toBe(true);

  // Now scroll up (`following = false`) and create a huge hidden gap: must NOT tail-jump/drop turn 1!
  client.setFollowing(false);
  hidden = true;
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
  daemon.notify("_acpmux/lagged", { reason: "host_hidden", phase: "start", sessionIds: ["chat-small"] });
  await tick();
  daemon.appendTurns("chat-small", 25, false, 150);
  const beforeAsk = daemon.asked.length;
  hidden = false;
  daemon.notify("_acpmux/lagged", { reason: "host_hidden", phase: "end", sessionIds: ["chat-small"] });
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
  await until(() => hasAnswer(latest, 31), "scrolled-up forward gap resynced");
  // Turn 1 is still preserved because scrolled-up did not tail-jump!
  expect(hasAnswer(latest, 1)).toBe(true);
  const calls = daemon.asked.slice(beforeAsk).filter((m) => m.method === "_acpmux/events");
  expect(calls.every((c) => c.params?.beforeSeq === undefined)).toBe(true);
});

// =========================================================================
// 4. earlyOpen attach param alignment & settled-attach cache key match
// =========================================================================

test("earlyOpen sends FIRST_PAGE_BYTES/FIRST_PAGE_RECORDS so AcpmuxDirectClient claims it in 1 attach RPC", async () => {
  const daemon = new FakeDaemon();
  daemon.addSession("chat-early", 5, 200);
  const attachCalls: any[] = [];
  const connId = 42;

  const postMessage = async (msg: { t: string; id: number; op: string; params?: any }) => {
    if (msg.t !== "call") return { t: "ok", id: msg.id, value: null };
    if (msg.op === "cmux.agent.handshake") {
      return {
        t: "ok",
        id: msg.id,
        value: { protocolVersion: 1, transport: "acpmux-bridge", sessionId: "chat-early" },
      };
    }
    if (msg.op === "cmux.agent.transport.open") {
      return { t: "ok", id: msg.id, value: { connection: connId } };
    }
    if (msg.op === "cmux.agent.transport.send") {
      const frames = (msg.params?.frames as string[] | undefined) ?? [];
      for (const frame of frames) {
        const parsed = JSON.parse(frame);
        if (parsed.method === "_acpmux/attach") attachCalls.push(parsed.params);
        daemon.send(frame);
      }
      return { t: "ok", id: msg.id, value: null };
    }
    return { t: "ok", id: msg.id, value: null };
  };

  daemon.onmessage = ({ data }) => {
    const rx = (scope.cmuxAcpmuxTransport ?? (dom.window as unknown as Record<string, unknown>).cmuxAcpmuxTransport) as
      | { receive(ev: unknown): void }
      | undefined;
    rx?.receive({ connection: connId, frames: [data] });
  };

  const webkit = { messageHandlers: { cmuxPage: { postMessage } } };
  scope.webkit = webkit;
  (dom.window as unknown as Record<string, unknown>).webkit = webkit;

  // Boot script starts early handshake + initialize + attach before bundle client mounts.
  askEarlyOpen();
  await until(() => attachCalls.length === 1, "boot script sent early attach");
  expect(attachCalls[0].maxBytes).toBe(FIRST_PAGE_BYTES);
  expect(attachCalls[0].limit).toBe(FIRST_PAGE_RECORDS);
  expect(attachCalls[0].settled).toBe(true);

  let latest: AcpmuxSnapshot | undefined;
  const host = await postNative<Record<string, unknown>>("ready", {});
  const client = await AcpmuxDirectClient.connect(
    {
      protocolVersion: 1,
      transport: "acpmux-bridge",
      sessionId: String(host.sessionId ?? "chat-early"),
      sessionMustExist: true,
    },
    (snap) => {
      if (snap.type === "snapshot") latest = snap;
    },
    undefined,
    () => new BridgeSocket() as unknown as WebSocket,
  );
  liveClients.push(client);

  await until(() => hasAnswer(latest, 5), "bundle claimed early attach");
  // Early attach was claimed directly — daemon only saw 1 attach RPC, never a second!
  expect(attachCalls.length).toBe(1);
});

// =========================================================================
// 5. backfillOpen dedup & fill=true whole-turn fetch across cut turns
// =========================================================================

test("backfillOpen skips duplicate older load after viewport fill ran, and fill=true crosses cutAt with OLDER_FILL_PAGE bounds", async () => {
  // Control check: verify `backfillOpen` genuinely triggers on this fixture when no fill ran first.
  const controlDaemon = new FakeDaemon();
  // Heavy turns (~120 KB tool + 5 KB answer) so first 16 KiB attach cuts mid-turn 10 AND satisfies `firstPageCut`.
  controlDaemon.addSession("chat-fill-ctrl", 10, 60_000, 5_000);
  let controlLatest: AcpmuxSnapshot | undefined;
  const controlClient = await AcpmuxDirectClient.connect(
    {
      protocolVersion: 1,
      transport: "acpmux-websocket",
      endpoint: "ws://127.0.0.1/",
      token: "t",
      sessionId: "chat-fill-ctrl",
    },
    (snap) => {
      if (snap.type === "snapshot") controlLatest = snap;
    },
    undefined,
    () => controlDaemon as unknown as WebSocket,
  );
  liveClients.push(controlClient);
  await until(() => controlLatest?.chatAttached === true && hasAnswer(controlLatest, 10), "control attached");
  for (let i = 0; i < 12; i += 1) await tick();
  const controlOlderReads = controlDaemon.asked.filter(
    (m) => m.method === "_acpmux/events" && m.params?.promptIndex !== true && typeof m.params?.beforeSeq === "number",
  );
  expect(controlOlderReads.length).toBeGreaterThanOrEqual(1);

  const daemon = new FakeDaemon();
  daemon.addSession("chat-fill", 10, 60_000, 5_000);

  let latest: AcpmuxSnapshot | undefined;
  const client = await AcpmuxDirectClient.connect(
    {
      protocolVersion: 1,
      transport: "acpmux-websocket",
      endpoint: "ws://127.0.0.1/",
      token: "t",
      sessionId: "chat-fill",
    },
    (snap) => {
      if (snap.type === "snapshot") latest = snap;
    },
    undefined,
    () => daemon as unknown as WebSocket,
  );
  liveClients.push(client);

  await until(() => latest?.chatAttached === true && hasAnswer(latest, 10), "initial heavy chat attached");
  // Trigger viewport underfill immediately (as VirtualTranscript.checkOlder does on first mount).
  const beforeOlder = daemon.asked.length;
  await client.loadOlder(undefined, true, false);
  // Let backfillOpen's 2-rAF timer fire and verify it does NOT issue a second older read!
  for (let i = 0; i < 12; i += 1) await tick();

  const olderReads = daemon.asked
    .slice(beforeOlder)
    .filter(
      (m) => m.method === "_acpmux/events" && m.params?.promptIndex !== true && typeof m.params?.beforeSeq === "number",
    );
  expect(olderReads.length).toBe(1);
  // fill=true must not artificially bound cut-turn reads with afterSeq, and uses OLDER_FILL_PAGE bounds.
  expect(olderReads[0]!.params.afterSeq).toBeUndefined();
  expect(olderReads[0]!.params.maxBytes).toBe(OLDER_FILL_PAGE_BYTES);
  expect(olderReads[0]!.params.limit).toBe(OLDER_FILL_PAGE_RECORDS);
  // Should have loaded older whole turns beyond turn 10 in that single fill RPC!
  expect(hasAnswer(latest, 9)).toBe(true);
});
