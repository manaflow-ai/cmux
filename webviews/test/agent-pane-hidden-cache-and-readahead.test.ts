// l10n-allow-file: test fixtures and assertions, not shipped UI.
import { afterAll, beforeAll, expect, setSystemTime, test } from "bun:test";
import { JSDOM } from "jsdom";
import { AcpmuxDirectClient } from "../src/agent-session/acpmux/direct";
import {
  resetKeptTailsForTests,
  HIDDEN_KEPT_TAILS_MAX_BYTES,
  KEPT_EVENTS,
  KEPT_TAILS_MAX_BYTES,
  keptTail,
  READ_AHEAD_TAILS_MAX_BYTES,
  readAheadTail,
  rememberReadAhead,
  rememberTail,
  tailCacheStats,
  trimTailCacheForHidden,
} from "../src/agent-session/acpmux/tailCache";
import { onlyOtherChatsTicked } from "../src/agent-session/acpmux/otherChatsLive";
import type { EventRecord } from "../src/agent-session/acpmux/eventRecord";

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const saved = ["window", "document"].map((key) => [key, key in scope, scope[key]] as const);
const nativeSet = globalThis.setTimeout;
const nativeClear = globalThis.clearTimeout;
const pendingTimers = new Set<() => void>();

function installTimers() {
  globalThis.setTimeout = ((fn: TimerHandler, ms?: number, ...args: unknown[]) => {
    if (typeof fn === "function" && Number(ms) >= 500) {
      const cb = () => fn(...args);
      pendingTimers.add(cb);
      return cb as unknown as ReturnType<typeof setTimeout>;
    }
    return nativeSet(fn, ms, ...args);
  }) as typeof setTimeout;
  globalThis.clearTimeout = ((id: ReturnType<typeof setTimeout> | undefined) => {
    if (typeof id === "function") pendingTimers.delete(id as unknown as () => void);
    else nativeClear(id);
  }) as typeof clearTimeout;
}

const flushMicro = () => new Promise<void>((resolve) => queueMicrotask(resolve));
async function settle() {
  for (let i = 0; i < 6; i += 1) {
    for (const cb of Array.from(pendingTimers)) {
      pendingTimers.delete(cb);
      cb();
    }
    for (let j = 0; j < 8; j += 1) await flushMicro();
  }
}

beforeAll(() => {
  Object.assign(scope, { window: dom.window, document: dom.window.document });
  installTimers();
});

afterAll(async () => {
  globalThis.setTimeout = nativeSet;
  globalThis.clearTimeout = nativeClear;
  setSystemTime();
  resetKeptTailsForTests();
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
  dom.window.close();
});

function makeTail(sessionId: string, textBytes: number, seq = 10) {
  const event: EventRecord = {
    sessionId,
    seq,
    at: 1_700_000_000_000,
    dir: "in",
    kind: "agent_message_chunk",
    msg: {
      method: "session/update",
      params: {
        sessionId,
        update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "x".repeat(textBytes) } },
      },
    },
  };
  return {
    events: [event],
    summary: { sessionId, createdAt: 1_700_000_000_000 },
    turnOpener: undefined,
    historyExhausted: false,
    queue: [],
    configSeq: 0,
    usageFromSeq: 0,
  };
}

test("tailCache enforces KEPT_TAILS_MAX_BYTES and READ_AHEAD_TAILS_MAX_BYTES and trims on hide", () => {
  resetKeptTailsForTests();
  for (let i = 0; i < 12; i += 1) {
    rememberTail(`kept-${i}`, makeTail(`kept-${i}`, 1_500_000), true, false);
  }
  const kept = tailCacheStats();
  expect(kept.keptBytes).toBeLessThanOrEqual(KEPT_TAILS_MAX_BYTES);
  expect(kept.keptCount).toBeGreaterThanOrEqual(1);
  expect(keptTail("kept-11")).toBeDefined();

  for (let i = 0; i < 10; i += 1) {
    rememberReadAhead(`ra-${i}`, makeTail(`ra-${i}`, 1_000_000));
  }
  const ra = tailCacheStats();
  expect(ra.readAheadBytes).toBeLessThanOrEqual(READ_AHEAD_TAILS_MAX_BYTES);
  expect(ra.readAheadCount).toBeGreaterThanOrEqual(1);
  expect(readAheadTail("ra-9")).toBeDefined();

  trimTailCacheForHidden("kept-11");
  const afterHide = tailCacheStats();
  expect(afterHide.readAheadCount).toBe(0);
  expect(afterHide.readAheadBytes).toBe(0);
  expect(keptTail("kept-11")).toBeDefined();
  expect(afterHide.keptCount).toBe(1);

  resetKeptTailsForTests();
  rememberTail("active", makeTail("active", 100_000), true, false);
  rememberTail("small-other", makeTail("small-other", 200_000), true, false);
  rememberTail("big-other", makeTail("big-other", 1_200_000), true, false);
  trimTailCacheForHidden("active");
  expect(keptTail("active")).toBeDefined();
  expect(tailCacheStats().keptBytes).toBeLessThanOrEqual(HIDDEN_KEPT_TAILS_MAX_BYTES);
});

test("background read-ahead skips remote peers and subagents, skips wasted delta past KEPT_EVENTS, and hover still prefetches remote peers", async () => {
  resetKeptTailsForTests();
  pendingTimers.clear();
  const START = Date.UTC(2026, 11, 1, 9, 0, 0);
  let now = START;
  setSystemTime(new Date(now));

  const rows: Record<string, any>[] = [
    {
      sessionId: "active-chat",
      cwd: "/proj",
      harness: "claude",
      family: "claude",
      status: "idle",
      createdAt: START - 10_000,
      updatedAt: START,
      lastSeq: 3,
      transcriptSeq: 3,
    },
    {
      sessionId: "local-peer",
      cwd: "/proj",
      harness: "claude",
      family: "claude",
      status: "idle",
      createdAt: START - 10_000,
      updatedAt: START - 100,
      lastSeq: 3,
      transcriptSeq: 3,
    },
    {
      sessionId: "remote-1",
      peer: "peer-west",
      cwd: "/proj",
      harness: "claude",
      family: "claude",
      status: "idle",
      createdAt: START - 10_000,
      updatedAt: START - 50,
      lastSeq: 3,
      transcriptSeq: 3,
    },
    {
      sessionId: "subagent-1",
      spawnedBy: "active-chat",
      cwd: "/proj",
      harness: "claude",
      family: "claude",
      status: "idle",
      createdAt: START - 10_000,
      updatedAt: START - 40,
      lastSeq: 3,
      transcriptSeq: 3,
    },
  ];

  const eventCalls: { sessionId: string; afterSeq?: number; beforeSeq?: number }[] = [];
  class FakeDaemon {
    readyState = 0;
    onopen: (() => void) | null = null;
    onerror: (() => void) | null = null;
    onclose: (() => void) | null = null;
    onmessage: ((message: { data: string }) => void) | null = null;
    constructor() {
      queueMicrotask(() => {
        this.readyState = 1;
        this.onopen?.();
      });
    }
    send(raw: string) {
      const msg = JSON.parse(raw) as { id?: number; method: string; params?: Record<string, any> };
      if (msg.id === undefined) return;
      const params = msg.params ?? {};
      let result: unknown = {};
      if (msg.method === "initialize") {
        result = { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
      } else if (msg.method === "_acpmux/watch") {
        result = { sessions: rows };
      } else if (msg.method === "_acpmux/attach") {
        const row = rows.find((r) => r.sessionId === params.sessionId);
        result = { session: row, lastSeq: row?.lastSeq ?? 0, events: [], hasMore: false };
      } else if (msg.method === "_acpmux/events") {
        const row = rows.find((r) => r.sessionId === params.sessionId)!;
        if (Array.isArray(params.kinds) && params.kinds.includes("transcript")) {
          eventCalls.push({ sessionId: params.sessionId, afterSeq: params.afterSeq, beforeSeq: params.beforeSeq });
        }
        const events = [
          {
            sessionId: row.sessionId,
            seq: row.lastSeq - 1,
            at: now,
            dir: "mux",
            kind: "user_message",
            msg: { text: "hi" },
          },
          {
            sessionId: row.sessionId,
            seq: row.lastSeq,
            at: now + 1,
            dir: "mux",
            kind: "turn_result",
            msg: { status: "completed" },
          },
        ];
        result = { events, hasMore: false, lastSeq: row.lastSeq, pageThrough: row.lastSeq };
      }
      queueMicrotask(() => this.onmessage?.({ data: JSON.stringify({ jsonrpc: "2.0", id: msg.id, result }) }));
    }
    changed(reason: string, session: Record<string, any>) {
      this.onmessage?.({
        data: JSON.stringify({ jsonrpc: "2.0", method: "_acpmux/session_changed", params: { reason, session } }),
      });
    }
    close() {
      this.readyState = 3;
    }
  }

  const daemon = new FakeDaemon();
  const client = await AcpmuxDirectClient.connect(
    {
      protocolVersion: 1,
      transport: "acpmux-websocket",
      endpoint: "ws://opt.invalid/",
      token: "t",
      sessionId: "active-chat",
    },
    () => {},
    undefined,
    () => daemon as unknown as WebSocket,
  );
  try {
    await settle();
    expect(eventCalls.map((c) => c.sessionId)).toEqual(["local-peer"]);

    now += 15_000;
    setSystemTime(new Date(now));
    rows[2]!.lastSeq += 10;
    rows[2]!.transcriptSeq = rows[2]!.lastSeq;
    rows[2]!.updatedAt = now;
    daemon.changed("turn_result", { ...rows[2]! });
    rows[3]!.lastSeq += 10;
    rows[3]!.transcriptSeq = rows[3]!.lastSeq;
    rows[3]!.updatedAt = now;
    daemon.changed("turn_result", { ...rows[3]! });
    await settle();
    expect(eventCalls.length).toBe(1);

    // Explicit prefetch/hover still prefetches remote peers immediately.
    client.prefetch("remote-1");
    await settle();
    expect(eventCalls.map((c) => c.sessionId)).toEqual(["local-peer", "remote-1"]);

    // Local chat jumps by > KEPT_EVENTS: skips doomed afterSeq forward read and does one newest-page read.
    const beforeJump = eventCalls.length;
    now += 15_000;
    setSystemTime(new Date(now));
    rows[1]!.lastSeq += KEPT_EVENTS + 50;
    rows[1]!.transcriptSeq = rows[1]!.lastSeq;
    rows[1]!.updatedAt = now;
    daemon.changed("turn_result", { ...rows[1]! });
    await settle();
    const jumpCalls = eventCalls.slice(beforeJump);
    expect(jumpCalls.length).toBe(1);
    expect(jumpCalls[0]!.sessionId).toBe("local-peer");
    expect(jumpCalls[0]!.afterSeq).toBeUndefined();
    expect(jumpCalls[0]!.beforeSeq).toBe(Number.MAX_SAFE_INTEGER);
  } finally {
    client.close();
  }
});

test("onlyOtherChatsTicked compares keys without allocations and detects added keys in now", () => {
  const base = [
    { sessionId: "shown", status: "idle", updatedAt: 1 },
    { sessionId: "other", status: "running", updatedAt: 1, preview: "a" },
  ] as any[];
  const ticked = [
    base[0]!,
    { sessionId: "other", status: "running", updatedAt: 2, preview: "b", lastMessage: "hi" },
  ] as any[];
  const statusChanged = [base[0]!, { sessionId: "other", status: "idle", updatedAt: 2, preview: "b" }] as any[];
  const addedNonTickKey = [base[0]!, { sessionId: "other", status: "running", updatedAt: 2, unread: true }] as any[];
  expect(onlyOtherChatsTicked(base, ticked, "shown")).toBe(true);
  expect(onlyOtherChatsTicked(base, statusChanged, "shown")).toBe(false);
  expect(onlyOtherChatsTicked(base, addedNonTickKey, "shown")).toBe(false);
});

test("background read-ahead pauses while window is blurred (away) and requests turnOpener inline on local daemon", async () => {
  resetKeptTailsForTests();
  pendingTimers.clear();
  const START = Date.UTC(2026, 11, 1, 9, 0, 0);
  setSystemTime(new Date(START));

  const openerEvent = {
    seq: 1,
    dir: "mux",
    kind: "user_message",
    at: START - 5_000,
    msg: { text: "start turn", promptId: "p-open" },
  };
  const replyEvent = {
    seq: 5,
    dir: "in",
    kind: "agent_message_chunk",
    at: START - 1_000,
    msg: { content: { type: "text", text: "mid turn chunk" } },
  };
  const rows: Record<string, any>[] = [
    {
      sessionId: "active-chat",
      cwd: "/proj",
      harness: "claude",
      family: "claude",
      status: "idle",
      createdAt: START - 10_000,
      updatedAt: START,
      lastSeq: 2,
      transcriptSeq: 2,
    },
    {
      sessionId: "other-chat",
      cwd: "/proj",
      harness: "claude",
      family: "claude",
      status: "idle",
      createdAt: START - 10_000,
      updatedAt: START - 100,
      lastSeq: 5,
      transcriptSeq: 5,
    },
  ];
  const eventsRequests: Array<Record<string, unknown>> = [];

  class LocalOpenerDaemon {
    readyState = 0;
    onopen: (() => void) | null = null;
    onerror: (() => void) | null = null;
    onclose: (() => void) | null = null;
    onmessage: ((message: { data: string }) => void) | null = null;
    constructor() {
      queueMicrotask(() => {
        this.readyState = 1;
        this.onopen?.();
      });
    }
    send(raw: string) {
      const msg = JSON.parse(raw) as { id?: number; method: string; params?: Record<string, any> };
      if (msg.id === undefined) return;
      const params = msg.params ?? {};
      let result: unknown = {};
      if (msg.method === "initialize") {
        result = { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
      } else if (msg.method === "_acpmux/watch") {
        result = { sessions: rows };
      } else if (msg.method === "_acpmux/attach") {
        const row = rows.find((r) => r.sessionId === params.sessionId);
        result = { session: row, lastSeq: row?.lastSeq ?? 0, events: [], hasMore: false };
      } else if (msg.method === "_acpmux/events") {
        eventsRequests.push(params);
        result = {
          events: [replyEvent],
          hasMore: true,
          lastSeq: 5,
          pageThrough: 5,
          turnOpener: openerEvent,
        };
      }
      queueMicrotask(() => {
        if (this.readyState === 1) this.onmessage?.({ data: JSON.stringify({ jsonrpc: "2.0", id: msg.id, result }) });
      });
    }
    close() {
      this.readyState = 3;
      this.onclose?.();
    }
  }

  const origWindow = globalThis.window;
  const winListeners = new Map<string, Set<(ev?: any) => void>>();
  (globalThis as any).window = {
    ...(origWindow as any),
    addEventListener(type: string, fn: (ev?: any) => void) {
      let set = winListeners.get(type);
      if (!set) {
        set = new Set();
        winListeners.set(type, set);
      }
      set.add(fn);
    },
    removeEventListener(type: string, fn: (ev?: any) => void) {
      winListeners.get(type)?.delete(fn);
    },
    setTimeout: globalThis.setTimeout,
    clearTimeout: globalThis.clearTimeout,
  };
  const fireWin = (type: string) => {
    for (const fn of winListeners.get(type) ?? []) fn({});
  };

  let client: AcpmuxDirectClient | undefined;
  try {
    client = await AcpmuxDirectClient.connect(
      {
        protocolVersion: 1,
        transport: "acpmux-websocket",
        endpoint: "ws://127.0.0.1:47811/ws",
        token: "t",
        sessionId: "active-chat",
      },
      () => {},
      undefined,
      () => new LocalOpenerDaemon() as unknown as WebSocket,
    );
    // Blur before the 600 ms read-ahead timer fires: background read-ahead defers while away.
    fireWin("blur");
    for (const fn of Array.from(pendingTimers)) {
      pendingTimers.delete(fn);
      fn();
    }
    await new Promise((r) => queueMicrotask(() => r(undefined)));
    await new Promise((r) => queueMicrotask(() => r(undefined)));
    expect(eventsRequests.filter((p) => p.sessionId === "other-chat").length).toBe(0);

    // Focus returns: owed read-ahead fires ONCE with inline turnOpener: true (no second fetchTurnOpener RPC).
    fireWin("focus");
    for (let i = 0; i < 4; i += 1) {
      for (const fn of Array.from(pendingTimers)) {
        pendingTimers.delete(fn);
        fn();
      }
      await new Promise((r) => queueMicrotask(() => r(undefined)));
    }
    const readsAfterFocus = eventsRequests.filter((p) => p.sessionId === "other-chat");
    expect(readsAfterFocus.length).toBe(1);
    expect(readsAfterFocus[0]!.turnOpener).toBe(true);
    expect(readAheadTail("other-chat")?.turnOpener?.seq).toBe(1);
  } finally {
    client?.close();
    (globalThis as any).window = origWindow;
    setSystemTime();
    pendingTimers.clear();
    resetKeptTailsForTests();
  }
});
