// Regression tests for trajectory rail completeness and chat-switch loading reliability in direct.ts:
// 1. A kept tail drawn before WebSocket OPEN does not poison promptIndex with failed=true.
// 2. A medium chat whose cached tail holds only 2 of 4 prompts (settledAppend skips older records)
//    still backfills and exposes all 4 prompts.
// 3. Rapid A -> B -> A chat switch with speculative earlyAttach never detaches active chat A.
// 4. A cold chat switch whose attach fails emits connection="failed" instead of hanging in loading.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import type { EventRecord } from "./eventRecord";
import { settleReact } from "../../../test/support/domTeardown";

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const had = { window: "window" in scope, document: "document" in scope };
const before = { window: scope.window, document: scope.document };
beforeAll(() => {
  scope.window = dom.window;
  scope.document = dom.window.document;
});
afterAll(async () => {
  await settleReact();
  for (const key of ["window", "document"] as const)
    if (had[key]) scope[key] = before[key];
    else delete scope[key];
});

const tick = () => new Promise((resolve) => setTimeout(resolve, 0));
const settle = async (done: () => boolean, ms = 4_000) => {
  const deadline = performance.now() + ms;
  while (!done() && performance.now() < deadline) await tick();
  return done();
};

function turnRecords(sessionId: string, promptNumber: number, firstSeq: number): EventRecord[] {
  const at = 1_700_000_000_000 + firstSeq * 1000;
  return [
    { sessionId, seq: firstSeq, at, dir: "mux", kind: "user_message", msg: { text: `Prompt ${promptNumber}` } },
    { sessionId, seq: firstSeq + 1, at: at + 100, dir: "mux", kind: "turn_started", msg: {} },
    {
      sessionId,
      seq: firstSeq + 2,
      at: at + 200,
      dir: "in",
      kind: "agent_message_chunk",
      msg: {
        method: "session/update",
        params: {
          sessionId,
          update: {
            sessionUpdate: "agent_message_chunk",
            messageId: `m-${promptNumber}`,
            content: { type: "text", text: `Reply ${promptNumber}` },
          },
        },
      },
    } as EventRecord,
    { sessionId, seq: firstSeq + 3, at: at + 300, dir: "mux", kind: "turn_result", msg: { status: "completed" } },
  ];
}

test("chat with 4 prompts where settled tail holds only 2 backfills and shows all 4 prompts", async () => {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const { rememberReadAhead } = await import("./tailCache");
  const sessionId = "four-prompt-chat";
  const allEvents = [
    ...turnRecords(sessionId, 1, 1),
    ...turnRecords(sessionId, 2, 5),
    ...turnRecords(sessionId, 3, 9),
    ...turnRecords(sessionId, 4, 13),
  ];
  const summary = {
    sessionId,
    harness: "claude",
    title: "Four prompts",
    cwd: "/tmp",
    createdAt: 1_700_000_000_000,
    updatedAt: 1_700_000_016_000,
    lastSeq: 16,
    promptCount: 4,
  };
  // Seed a kept tail holding ONLY prompts 3..4 (seq 9..16) so settledAppend skips older records
  // (seq 1..8) when attach returns all 16 events with hasMore=false, triggering backfillOpen.
  rememberReadAhead(sessionId, {
    events: allEvents.filter((e) => e.seq >= 9),
    summary,
    turnOpener: undefined,
    historyExhausted: false,
    queue: [],
    configSeq: 0,
    usageFromSeq: 0,
  });
  let olderReads = 0;

  class FourPromptSocket extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const self = this as unknown as { answer: (method: string, params: any) => Promise<unknown> };
      const answer = self.answer.bind(this);
      self.answer = async (method, params) => {
        if (method === "_acpmux/list") {
          return { sessions: [summary] };
        }
        if (method === "_acpmux/attach" && params.sessionId === sessionId) {
          const result = (await answer(method, params)) as Record<string, unknown>;
          return {
            ...result,
            session: summary,
            events: allEvents,
            hasMore: false,
            lastSeq: 16,
            pageThrough: 16,
            turnOpener: null,
          };
        }
        if (method === "_acpmux/events" && params.sessionId === sessionId && params.promptIndex === true) {
          const beforeSeq = Number(params.beforeSeq ?? 17);
          const events = allEvents.filter((e) => e.kind === "user_message" && e.seq < beforeSeq);
          return { events, hasMore: false, lastSeq: 16 };
        }
        if (method === "_acpmux/events" && params.sessionId === sessionId && typeof params.beforeSeq === "number") {
          olderReads += 1;
          const beforeSeq = Number(params.beforeSeq);
          const events = allEvents.filter((e) => e.seq < beforeSeq);
          return { events, hasMore: false, lastSeq: 16 };
        }
        return answer(method, params);
      };
    }
  }

  type Snapshot = {
    sessionId?: string;
    rows?: { kind: string }[];
    earlierPrompts?: { length: number };
  };
  let snapshot: Snapshot = {};
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (next) => (snapshot = next as unknown as Snapshot),
    undefined,
    () => new FourPromptSocket() as unknown as WebSocket,
  );
  try {
    await client.select(sessionId);
    const loadedUserPrompts = () => snapshot.rows?.filter((r) => r.kind === "user").length ?? 0;
    expect(await settle(() => snapshot.sessionId === sessionId && loadedUserPrompts() === 4, 8_000)).toBe(true);
    expect(loadedUserPrompts()).toBe(4);
    expect(olderReads).toBeGreaterThan(0);
  } finally {
    client.close?.();
  }
}, 15_000);

test("rapid A -> B -> A switch never detaches active chat A, and cold attach failure emits failed", async () => {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const eventsA = turnRecords("chat-a", 1, 1);
  const eventsB = turnRecords("chat-b", 1, 1);
  const detached: string[] = [];
  let releaseB: (() => void) | undefined;

  const summaryA = {
    sessionId: "chat-a",
    harness: "claude",
    title: "A",
    cwd: "/tmp",
    createdAt: 1,
    updatedAt: 10,
    lastSeq: 4,
  };
  const summaryB = {
    sessionId: "chat-b",
    harness: "claude",
    title: "B",
    cwd: "/tmp",
    createdAt: 1,
    updatedAt: 10,
    lastSeq: 4,
  };
  const summaryBroken = {
    sessionId: "chat-broken",
    harness: "claude",
    title: "Broken",
    cwd: "/tmp",
    createdAt: 1,
    updatedAt: 10,
    lastSeq: 4,
  };

  class SwitchSocket extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const self = this as unknown as { answer: (method: string, params: any) => Promise<unknown> };
      const answer = self.answer.bind(this);
      self.answer = async (method, params) => {
        if (method === "_acpmux/list") {
          return { sessions: [summaryA, summaryB, summaryBroken] };
        }
        if (method === "_acpmux/detach") {
          detached.push(String(params.sessionId));
          return { ok: true };
        }
        if (method === "_acpmux/attach") {
          const base = (await answer(method, params)) as Record<string, unknown>;
          if (params.sessionId === "chat-b") {
            await new Promise<void>((resolve) => {
              releaseB = resolve;
            });
            return {
              ...base,
              session: summaryB,
              events: eventsB,
              hasMore: false,
              lastSeq: 4,
              pageThrough: 4,
              turnOpener: null,
            };
          }
          if (params.sessionId === "chat-broken") {
            throw new Error("attach failed on daemon");
          }
          return {
            ...base,
            session: summaryA,
            events: eventsA,
            hasMore: false,
            lastSeq: 4,
            pageThrough: 4,
            turnOpener: null,
          };
        }
        return answer(method, params);
      };
    }
  }

  type Snapshot = {
    sessionId?: string;
    connection?: string;
    chatAttached?: boolean;
    rows?: { id: string }[];
  };
  let snapshot: Snapshot = {};
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (next) => (snapshot = next as unknown as Snapshot),
    undefined,
    () => new SwitchSocket() as unknown as WebSocket,
  );
  try {
    await client.select("chat-a");
    expect(await settle(() => snapshot.sessionId === "chat-a" && snapshot.chatAttached === true, 4_000)).toBe(true);
    detached.length = 0;

    // Switch A -> B (slow) -> A rapidly.
    const toB = client.select("chat-b").catch(() => undefined);
    await tick();
    await client.select("chat-a");
    releaseB?.();
    await toB;
    await tick();
    await tick();

    // Active chat A remains attached and was not detached by B's late settlement.
    expect(snapshot.sessionId).toBe("chat-a");
    expect(snapshot.chatAttached).toBe(true);
    expect(detached.at(-1)).not.toBe("chat-a");

    // Cold switch to a session whose attach throws emits connection="failed" instead of hanging.
    await client.select("chat-broken").catch(() => undefined);
    expect(await settle(() => snapshot.sessionId === "chat-broken" && snapshot.connection === "failed", 4_000)).toBe(
      true,
    );
  } finally {
    client.close?.();
  }
}, 15_000);

test("loadThrough falls back to a focused window when a byte-capped indexedPage misses target seq", async () => {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");

  const sessionId = "mesh-capped-jump";
  const allEvents: EventRecord[] = [];
  for (let turn = 0; turn < 12; turn += 1) {
    const base = turn * 100 + 5;
    allEvents.push(
      {
        sessionId,
        seq: base,
        at: 1_700_000_000_000 + base * 1000,
        dir: "mux",
        kind: "user_message",
        msg: { text: `Prompt ${turn + 1}`, promptId: `p-${turn + 1}` },
      },
      {
        sessionId,
        seq: base + 1,
        at: 1_700_000_000_000 + (base + 1) * 1000,
        dir: "in",
        kind: "agent_message_chunk",
        msg: {
          method: "session/update",
          params: {
            sessionId,
            update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: `Reply ${turn + 1}` } },
          },
        },
      } as EventRecord,
      {
        sessionId,
        seq: base + 2,
        at: 1_700_000_000_000 + (base + 2) * 1000,
        dir: "mux",
        kind: "turn_result",
        msg: { status: "completed" },
      },
    );
  }
  const eventReads: Array<{ afterSeq?: number; beforeSeq?: number }> = [];

  const summary = {
    sessionId,
    harness: "claude",
    title: "Capped",
    cwd: "/tmp",
    createdAt: 1,
    updatedAt: 10,
    lastSeq: 1107,
  };

  class MeshCapSocket extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const self = this as unknown as { answer: (method: string, params: any) => Promise<unknown> };
      const answer = self.answer.bind(this);
      self.answer = async (method, params) => {
        if (method === "_acpmux/list") {
          return { sessions: [summary] };
        }
        if (method === "_acpmux/attach" && params.sessionId === sessionId) {
          const base = (await answer(method, params)) as Record<string, unknown>;
          const tail = allEvents.filter((e) => e.seq >= 1105);
          return {
            ...base,
            session: summary,
            events: tail,
            hasMore: true,
            lastSeq: 1107,
            pageThrough: 1107,
            turnOpener: null,
          };
        }
        if (method === "_acpmux/events" && params.sessionId === sessionId && params.promptIndex === true) {
          const prompts = allEvents.filter((e) => e.kind === "user_message" && e.seq < Number(params.beforeSeq));
          return { events: prompts, hasMore: false, lastSeq: 1107 };
        }
        if (method === "_acpmux/events" && params.sessionId === sessionId) {
          eventReads.push({ afterSeq: params.afterSeq, beforeSeq: params.beforeSeq });
          const after = typeof params.afterSeq === "number" ? params.afterSeq : 0;
          const before = typeof params.beforeSeq === "number" ? params.beforeSeq : Infinity;
          const matching = allEvents.filter((e) => e.seq > after && e.seq < before);
          const capped = matching.slice(-6);
          return { events: capped, hasMore: capped.length < matching.length, lastSeq: 1107 };
        }
        return answer(method, params);
      };
    }
  }

  type Snapshot = { sessionId?: string; earlierPrompts?: { length: number } };
  let snapshot: Snapshot = {};
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (next) => (snapshot = next as unknown as Snapshot),
    undefined,
    () => new MeshCapSocket() as unknown as WebSocket,
  );
  try {
    await client.select(sessionId);
    expect(await settle(() => (snapshot.earlierPrompts?.length ?? 0) === 11, 5_000)).toBe(true);
    eventReads.length = 0;

    expect(await client.loadThrough(5)).toBe(true);
    // 1 wide indexedPage + 1 tight focused seek (+ optional neighbor prefetch); never falls back to walking from tail.
    expect(
      eventReads.some((r) => typeof r.beforeSeq === "number" && r.beforeSeq <= 105 && (r.afterSeq ?? 0) <= 4),
    ).toBe(true);
    expect(eventReads.some((r) => r.beforeSeq === 1105)).toBe(false);
  } finally {
    client.close?.();
  }
}, 15_000);

test("hidden cold open with kept tail still emits attached or failed when live attach settles", async () => {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const { rememberReadAhead } = await import("./tailCache");
  const doc = dom.window.document;
  const visDesc = Object.getOwnPropertyDescriptor(doc, "visibilityState");
  Object.defineProperty(doc, "visibilityState", { configurable: true, get: () => "hidden" });

  const sessionOk = "hidden-tail-then-attach";
  const sessionFail = "hidden-tail-then-fail";
  const tailEvents = turnRecords(sessionOk, 1, 1);
  const fullEvents = [...tailEvents, ...turnRecords(sessionOk, 2, 5)];
  const summaryOk = {
    sessionId: sessionOk,
    harness: "claude",
    title: "Hidden tail ok",
    cwd: "/tmp",
    createdAt: 1,
    updatedAt: 20,
    lastSeq: 8,
  };
  const summaryFail = {
    sessionId: sessionFail,
    harness: "claude",
    title: "Hidden tail fail",
    cwd: "/tmp",
    createdAt: 1,
    updatedAt: 20,
    lastSeq: 4,
  };
  rememberReadAhead(sessionOk, {
    events: tailEvents,
    summary: summaryOk,
    turnOpener: undefined,
    historyExhausted: false,
    queue: [],
    configSeq: 0,
    usageFromSeq: 0,
  });
  rememberReadAhead(sessionFail, {
    events: turnRecords(sessionFail, 1, 1),
    summary: summaryFail,
    turnOpener: undefined,
    historyExhausted: false,
    queue: [],
    configSeq: 0,
    usageFromSeq: 0,
  });

  let releaseAttach: (() => void) | undefined;
  class HiddenTailSocket extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const self = this as unknown as { answer: (method: string, params: any) => Promise<unknown> };
      const answer = self.answer.bind(this);
      self.answer = async (method, params) => {
        if (method === "_acpmux/sessions" || method === "_acpmux/watch") {
          const base = (await answer(method, params)) as Record<string, unknown>;
          return { ...base, sessions: [summaryOk, summaryFail] };
        }
        if (method === "_acpmux/attach" && params.sessionId === sessionOk) {
          const base = (await answer(method, params)) as Record<string, unknown>;
          await new Promise<void>((resolve) => {
            releaseAttach = resolve;
          });
          return { ...base, session: summaryOk, events: fullEvents, hasMore: false, lastSeq: 8, pageThrough: 8 };
        }
        if (method === "_acpmux/attach" && params.sessionId === sessionFail) {
          throw new Error("attach failed while hidden");
        }
        return answer(method, params);
      };
    }
  }

  type Snapshot = { sessionId?: string; chatAttached?: boolean; connection?: string; rows?: { kind: string }[] };
  let snapshot: Snapshot = {};
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (next) => (snapshot = next as unknown as Snapshot),
    undefined,
    () => new HiddenTailSocket() as unknown as WebSocket,
  );
  try {
    const selectingOk = client.select(sessionOk, true);
    // Kept tail draws immediately while hidden.
    expect(
      await settle(
        () => snapshot.sessionId === sessionOk && (snapshot.rows?.filter((r) => r.kind === "user").length ?? 0) === 1,
        4_000,
      ),
    ).toBe(true);
    // Live attach completing while still hidden is NOT swallowed by the kept-tail draw.
    releaseAttach?.();
    await selectingOk;
    expect(
      await settle(
        () =>
          snapshot.sessionId === sessionOk &&
          snapshot.chatAttached === true &&
          (snapshot.rows?.filter((r) => r.kind === "user").length ?? 0) === 2,
        4_000,
      ),
    ).toBe(true);

    // A kept tail whose live attach then fails while hidden still delivers connection="failed".
    await client.select(sessionFail, false).catch(() => undefined);
    expect(await settle(() => snapshot.sessionId === sessionFail && snapshot.connection === "failed", 4_000)).toBe(
      true,
    );
  } finally {
    client.close?.();
    if (visDesc) Object.defineProperty(doc, "visibilityState", visDesc);
    else delete (doc as unknown as Record<string, unknown>).visibilityState;
  }
}, 15_000);

test("promptIndex next-page read respects retry backoff on RPC error", async () => {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const sessionId = "prompt-index-backoff";
  const allEvents = [
    ...turnRecords(sessionId, 1, 1),
    ...turnRecords(sessionId, 2, 5),
    ...turnRecords(sessionId, 3, 9),
    ...turnRecords(sessionId, 4, 13),
  ];
  const summary = {
    sessionId,
    harness: "claude",
    title: "Backoff",
    cwd: "/tmp",
    createdAt: 1,
    updatedAt: 20,
    lastSeq: 16,
    promptCount: 4,
  };
  let nextPageAttempts = 0;

  class BackoffSocket extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const self = this as unknown as { answer: (method: string, params: any) => Promise<unknown> };
      const answer = self.answer.bind(this);
      self.answer = async (method, params) => {
        if (method === "_acpmux/list") return { sessions: [summary] };
        if (method === "_acpmux/attach" && params.sessionId === sessionId) {
          const base = (await answer(method, params)) as Record<string, unknown>;
          return {
            ...base,
            session: summary,
            events: allEvents.filter((e) => e.seq >= 13),
            hasMore: true,
            lastSeq: 16,
            pageThrough: 16,
            turnOpener: null,
          };
        }
        if (method === "_acpmux/events" && params.sessionId === sessionId && params.promptIndex === true) {
          const beforeSeq = Number(params.beforeSeq);
          if (beforeSeq >= 13) {
            // Initial page returns prompt 3 (seq 9) with hasMore=true so olderCursor=9.
            return { events: allEvents.filter((e) => e.seq === 9), hasMore: true, lastSeq: 16 };
          }
          nextPageAttempts += 1;
          throw new Error("transient index failure");
        }
        if (method === "_acpmux/events" && params.sessionId === sessionId && typeof params.beforeSeq === "number") {
          // Load older page bringing seq 9..12 so oldestSeq <= olderCursor (9), triggering readPromptIndexNext.
          return { events: allEvents.filter((e) => e.seq >= 9 && e.seq < 13), hasMore: true, lastSeq: 16 };
        }
        return answer(method, params);
      };
    }
  }

  let emits = 0;
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    () => (emits += 1),
    undefined,
    () => new BackoffSocket() as unknown as WebSocket,
  );
  try {
    await client.select(sessionId);
    expect(await settle(() => emits >= 1, 4_000)).toBe(true);
    await client.loadOlder();
    expect(await settle(() => nextPageAttempts === 1, 4_000)).toBe(true);
    // Repeated snapshot reads within the backoff window must not storm _acpmux/events.
    for (let i = 0; i < 6; i += 1) {
      (client as unknown as { emit: () => void }).emit();
      await tick();
    }
    expect(nextPageAttempts).toBe(1);
  } finally {
    client.close?.();
  }
}, 15_000);
