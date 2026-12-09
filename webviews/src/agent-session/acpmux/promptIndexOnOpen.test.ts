// A long chat's open fetches the full prompt index via the dedicated `_acpmux/prompt_index`
// endpoint (one cached/parallel call) — falling back to paged `_acpmux/events { promptIndex: true,
// includeReplies: false }` on older daemons — while keeping `promptIndexPending: true` until the
// complete user-message index arrives so the timeline rail mounts once and never grows mid-scroll.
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

/// The chat's whole log.
const TOTAL = 40_000;
/// The records an attach answers with.
const ATTACH = 400;
/// Records per turn: a prompt, its start, a tool call, reply chunks, its result.
const TURN = 20;
/// Prompts one prompt-index page names.
const INDEX_PAGE = 100;

const tick = () => new Promise((resolve) => setTimeout(resolve, 0));
const settle = async (done: () => boolean, ms: number) => {
  const deadline = performance.now() + ms;
  while (!done() && performance.now() < deadline) await tick();
  return done();
};

/// Record `seq` of a chat whose turns are `TURN` records long, each with one tool call.
function recordAt(sessionId: string, seq: number): EventRecord {
  const at = 1_700_000_000_000 + seq * 1000;
  const phase = seq % TURN;
  if (phase === 1) return { sessionId, seq, at, dir: "mux", kind: "user_message", msg: { text: `turn ${seq}` } };
  if (phase === 2) return { sessionId, seq, at, dir: "mux", kind: "turn_started", msg: {} };
  if (phase === 0) return { sessionId, seq, at, dir: "mux", kind: "turn_result", msg: { status: "completed" } };
  const update =
    phase === 3
      ? { sessionUpdate: "tool_call", toolCallId: `t${seq}`, kind: "execute", title: `run ${seq}`, status: "completed" }
      : {
          sessionUpdate: "agent_message_chunk",
          messageId: `m${Math.floor(seq / TURN)}`,
          content: { type: "text", text: `w${seq} ` },
        };
  return {
    sessionId,
    seq,
    at,
    dir: "in",
    kind: update.sessionUpdate,
    msg: { method: "session/update", params: { sessionId, update } },
  } as EventRecord;
}

test("a chat's open falls back to full paged promptIndex on older daemons and clears promptIndexPending once complete", async () => {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  let target = "";
  let indexReads = 0;
  let endpointCalls = 0;
  let releaseIndex: (() => void) | undefined;
  const indexGate = new Promise<void>((resolve) => {
    releaseIndex = resolve;
  });
  class LongChat extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const self = this as unknown as { answer: (method: string, params: any) => Promise<unknown> };
      const answer = self.answer.bind(this);
      self.answer = async (method, params) => {
        if (method === "_acpmux/attach") {
          target = params.sessionId;
          const result = (await answer(method, params)) as Record<string, unknown>;
          const events: EventRecord[] = [];
          for (let seq = TOTAL - ATTACH + 1; seq <= TOTAL; seq += 1) events.push(recordAt(target, seq));
          return { ...result, events, hasMore: true, lastSeq: TOTAL, pageThrough: TOTAL, turnOpener: null };
        }
        if (method === "_acpmux/prompt_index") {
          endpointCalls += 1;
          await indexGate;
          const err = new Error("method not found") as Error & { code?: number };
          err.code = -32601;
          throw err;
        }
        if (method === "_acpmux/events" && params.sessionId === target && params.promptIndex === true) {
          indexReads += 1;
          // The newest INDEX_PAGE prompts before `beforeSeq`, oldest first, as `prompt_index` pages them.
          const events: EventRecord[] = [];
          let seq = Math.floor((params.beforeSeq - 2) / TURN) * TURN + 1;
          for (; seq >= 1 && events.length < INDEX_PAGE; seq -= TURN) events.unshift(recordAt(target, seq));
          return { events, hasMore: (events[0]?.seq ?? 1) > 1, lastSeq: TOTAL };
        }
        if (method === "_acpmux/events" && params.sessionId === target && typeof params.beforeSeq === "number") {
          const end = params.beforeSeq - 1;
          const start = Math.max(1, end - Number(params.limit ?? 400) + 1);
          const events: EventRecord[] = [];
          for (let seq = start; seq <= end; seq += 1) events.push(recordAt(target, seq));
          return { events, hasMore: start > 1, lastSeq: TOTAL };
        }
        return answer(method, params);
      };
    }
  }
  const frames: (() => void)[] = [];
  AcpmuxDirectClient.scheduleFrame = (run) => void frames.push(run);
  const flush = () => {
    for (const run of frames.splice(0)) run();
  };
  type Snapshot = { earlierPrompts?: { length: number }; promptCount?: number; promptIndexPending?: boolean };
  let snapshot: Snapshot = {};
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (next) => (snapshot = next as unknown as Snapshot),
    undefined,
    () => new LongChat() as unknown as WebSocket,
  );
  const pane = client as unknown as { events: EventRecord[]; summary?: Record<string, unknown> };
  try {
    expect(await settle(() => target !== "" && pane.events.length >= ATTACH, 60_000)).toBe(true);
    // Before the full prompt index resolves, the rail stays gated behind `promptIndexPending`.
    expect(snapshot.promptIndexPending).toBe(true);
    releaseIndex?.();
    // Paint, then the open's eager full index read finishes all pages.
    for (let round = 0; round < 40; round += 1) {
      flush();
      await tick();
    }
    const named = () => snapshot.earlierPrompts?.length ?? 0;
    expect(await settle(() => !snapshot.promptIndexPending && named() > 10 * INDEX_PAGE, 10_000)).toBe(true);
    expect(endpointCalls).toBe(1);
    expect(indexReads).toBe(TOTAL / TURN / INDEX_PAGE);
    // Already read whole: asked again, nothing more is read.
    expect(await client.loadPromptIndex()).toBe(true);
    expect(indexReads).toBe(TOTAL / TURN / INDEX_PAGE);
  } finally {
    client.close?.();
    AcpmuxDirectClient.scheduleFrame = undefined;
  }
}, 120_000);

test("a chat's open uses the dedicated _acpmux/prompt_index endpoint in one call", async () => {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  let target = "";
  let endpointCalls = 0;
  let legacyIndexReads = 0;
  let releaseEndpoint: (() => void) | undefined;
  const endpointGate = new Promise<void>((resolve) => {
    releaseEndpoint = resolve;
  });
  class EndpointChat extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const self = this as unknown as { answer: (method: string, params: any) => Promise<unknown> };
      const answer = self.answer.bind(this);
      self.answer = async (method, params) => {
        if (method === "_acpmux/attach") {
          target = params.sessionId;
          const result = (await answer(method, params)) as Record<string, unknown>;
          const events: EventRecord[] = [];
          for (let seq = TOTAL - ATTACH + 1; seq <= TOTAL; seq += 1) events.push(recordAt(target, seq));
          return { ...result, events, hasMore: true, lastSeq: TOTAL, pageThrough: TOTAL, turnOpener: null };
        }
        if (method === "_acpmux/prompt_index" && params.sessionId === target) {
          endpointCalls += 1;
          await endpointGate;
          const prompts: Array<Record<string, unknown>> = [
            { source: "native", seq: -200, at: 1_699_999_000_000, text: "native pre-compaction prompt 1" },
            { source: "native", seq: -100, at: 1_699_999_500_000, text: "native pre-compaction prompt 2" },
          ];
          for (let seq = 1; seq <= TOTAL; seq += TURN) {
            prompts.push({ source: "event", seq, at: 1_700_000_000_000 + seq * 1000, text: `turn ${seq}` });
          }
          return { sessionId: target, complete: true, prompts };
        }
        if (method === "_acpmux/events" && params.sessionId === target && params.promptIndex === true) {
          legacyIndexReads += 1;
          return { events: [], hasMore: false, lastSeq: TOTAL };
        }
        if (method === "_acpmux/events" && params.sessionId === target && typeof params.beforeSeq === "number") {
          const end = params.beforeSeq - 1;
          const start = Math.max(1, end - Number(params.limit ?? 400) + 1);
          const events: EventRecord[] = [];
          for (let seq = start; seq <= end; seq += 1) events.push(recordAt(target, seq));
          return { events, hasMore: start > 1, lastSeq: TOTAL };
        }
        return answer(method, params);
      };
    }
  }
  const frames: (() => void)[] = [];
  AcpmuxDirectClient.scheduleFrame = (run) => void frames.push(run);
  const flush = () => {
    for (const run of frames.splice(0)) run();
  };
  type Snapshot = { earlierPrompts?: { length: number }; promptIndexPending?: boolean };
  let snapshot: Snapshot = {};
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (next) => (snapshot = next as unknown as Snapshot),
    undefined,
    () => new EndpointChat() as unknown as WebSocket,
  );
  const pane = client as unknown as { events: EventRecord[] };
  try {
    expect(await settle(() => target !== "" && pane.events.length >= ATTACH, 60_000)).toBe(true);
    expect(snapshot.promptIndexPending).toBe(true);
    releaseEndpoint?.();
    for (let round = 0; round < 20; round += 1) {
      flush();
      await tick();
    }
    expect(await settle(() => !snapshot.promptIndexPending && (snapshot.earlierPrompts?.length ?? 0) > 1000, 10_000)).toBe(
      true,
    );
    expect(endpointCalls).toBe(1);
    expect(legacyIndexReads).toBe(0);
  } finally {
    client.close?.();
    AcpmuxDirectClient.scheduleFrame = undefined;
  }
}, 120_000);

test("session_not_in_pane before attach settles retries immediately on attach landing without poisoning prompt_index", async () => {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  let target = "";
  let attached = false;
  let endpointCalls = 0;
  let refusedBeforeAttach = 0;
  class GatedPaneSocket extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const self = this as unknown as { answer: (method: string, params: any) => Promise<unknown> };
      const answer = self.answer.bind(this);
      self.answer = async (method, params) => {
        if (method === "_acpmux/attach") {
          target = params.sessionId;
          // Simulate host finishing attach slightly after the pipelined prompt_index arrives.
          await new Promise((resolve) => setTimeout(resolve, 25));
          const result = (await answer(method, params)) as Record<string, unknown>;
          attached = true;
          const events: EventRecord[] = [];
          for (let seq = TOTAL - ATTACH + 1; seq <= TOTAL; seq += 1) events.push(recordAt(target, seq));
          return { ...result, events, hasMore: true, lastSeq: TOTAL, pageThrough: TOTAL, turnOpener: null };
        }
        if (method === "_acpmux/prompt_index") {
          endpointCalls += 1;
          if (!attached) {
            refusedBeforeAttach += 1;
            const err = new Error("session not in pane") as Error & { code?: string };
            err.code = "transport.session_not_in_pane";
            throw err;
          }
          const prompts: Array<Record<string, unknown>> = [];
          for (let seq = 1; seq <= TOTAL; seq += TURN) {
            prompts.push({ source: "event", seq, at: 1_700_000_000_000 + seq * 1000, text: `turn ${seq}` });
          }
          return { sessionId: params.sessionId, complete: true, lastSeq: TOTAL, prompts };
        }
        return answer(method, params);
      };
    }
  }
  type Snapshot = { promptBackbone?: { length: number }; promptIndexPending?: boolean };
  let snapshot: Snapshot = {};
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (next) => (snapshot = next as unknown as Snapshot),
    undefined,
    () => new GatedPaneSocket() as unknown as WebSocket,
  );
  try {
    expect(
      await settle(() => !snapshot.promptIndexPending && (snapshot.promptBackbone?.length ?? 0) >= 1000, 5_000),
    ).toBe(true);
    expect(refusedBeforeAttach).toBeGreaterThanOrEqual(1);
    expect(endpointCalls).toBe(refusedBeforeAttach + 1);
  } finally {
    client.close?.();
  }
}, 30_000);

test("remote or unsupported prompt_index error (-32602 / -32000) before attach falls back cleanly once attach lands", async () => {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  for (const refusal of [
    {
      code: -32602,
      message: "transcriptRead.remote: a chat's transcript is read only for the app or over the local unix socket",
      data: { reason: "transcriptRead.remote" },
    },
    {
      code: -32000,
      message:
        "approve this on the Mac app: _acpmux/prompt_index, a harness method acpmux does not handle, is accepted only from the cmux app",
    },
  ]) {
    let target = "";
    let endpointCalls = 0;
    let fallbackReads = 0;
    class RemoteOrOldSocket extends MockAcpmuxSocket {
      constructor() {
        super(() => Promise.resolve());
        const self = this as unknown as { answer: (method: string, params: any) => Promise<unknown> };
        const answer = self.answer.bind(this);
        self.answer = async (method, params) => {
          if (method === "_acpmux/attach") {
            target = params.sessionId;
            await new Promise((resolve) => setTimeout(resolve, 25));
            const result = (await answer(method, params)) as Record<string, unknown>;
            const events: EventRecord[] = [];
            for (let seq = TOTAL - ATTACH + 1; seq <= TOTAL; seq += 1) events.push(recordAt(target, seq));
            return { ...result, events, hasMore: true, lastSeq: TOTAL, pageThrough: TOTAL, turnOpener: null };
          }
          if (method === "_acpmux/prompt_index") {
            endpointCalls += 1;
            const err = new Error(refusal.message) as Error & { code?: number; data?: unknown };
            err.code = refusal.code;
            if (refusal.data) err.data = refusal.data;
            throw err;
          }
          if (method === "_acpmux/events" && params.sessionId === target && params.promptIndex === true) {
            fallbackReads += 1;
            const events: EventRecord[] = [];
            let seq = Math.floor((params.beforeSeq - 2) / TURN) * TURN + 1;
            for (; seq >= 1 && events.length < INDEX_PAGE; seq -= TURN) events.unshift(recordAt(target, seq));
            return { events, hasMore: (events[0]?.seq ?? 1) > 1, lastSeq: TOTAL };
          }
          return answer(method, params);
        };
      }
    }
    type Snapshot = { earlierPrompts?: { length: number }; promptIndexPending?: boolean };
    let snapshot: Snapshot = {};
    const client = await AcpmuxDirectClient.connect(
      mockHost,
      (next) => (snapshot = next as unknown as Snapshot),
      undefined,
      () => new RemoteOrOldSocket() as unknown as WebSocket,
    );
    try {
      expect(
        await settle(() => !snapshot.promptIndexPending && (snapshot.earlierPrompts?.length ?? 0) > 1000, 10_000),
      ).toBe(true);
      expect(endpointCalls).toBe(1);
      expect(fallbackReads).toBeGreaterThan(10);
    } finally {
      client.close?.();
    }
  }
}, 60_000);
