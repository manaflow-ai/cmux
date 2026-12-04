// A long chat's open read every page of its prompt index (`_acpmux/events` `promptIndex`): a 12,500-turn chat
// took 25-50 reads of up to 256 KiB, each scanning up to 4 MiB of log for reply heads, at every open and every
// hidden rebuild. Leo, 2026-11-30: "i am just beachballing so insanely hard right now". The open now reads the
// newest page; the rail's full height comes from the summary's count, and its ask for an older tick
// (`loadPromptIndex`) reads the rest.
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

test("a chat's open reads one prompt-index page; the rail's ask reads the rest", async () => {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  let target = "";
  let indexReads = 0;
  class LongChat extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const self = this as unknown as { answer: (method: string, params: any) => Promise<unknown> };
      const answer = self.answer.bind(this);
      self.answer = async (method, params) => {
        if (method === "_acpmux/attach") {
          const result = (await answer(method, params)) as Record<string, unknown>;
          target = params.sessionId;
          const events: EventRecord[] = [];
          for (let seq = TOTAL - ATTACH + 1; seq <= TOTAL; seq += 1) events.push(recordAt(target, seq));
          return { ...result, events, hasMore: true, lastSeq: TOTAL, pageThrough: TOTAL, turnOpener: null };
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
  type Snapshot = { earlierPrompts?: { length: number }; promptCount?: number };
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
    // Paint, then the open's index read, then whatever more it would read.
    for (let round = 0; round < 40; round += 1) {
      flush();
      await tick();
    }
    const named = () => snapshot.earlierPrompts?.length ?? 0;
    expect(await settle(() => named() > 0, 10_000)).toBe(true);
    for (let round = 0; round < 40; round += 1) {
      flush();
      await tick();
    }
    // The whole index is TOTAL / TURN prompts in TOTAL / TURN / INDEX_PAGE pages; the open read one.
    expect(indexReads).toBe(1);
    expect(named()).toBeLessThanOrEqual(INDEX_PAGE);
    // The rail's ask for an older tick reads the rest.
    expect(await client.loadPromptIndex()).toBe(true);
    flush();
    expect(indexReads).toBe(TOTAL / TURN / INDEX_PAGE);
    // Every prompt older than the held rows (an older page the open read may hold some).
    expect(named()).toBeGreaterThan(10 * INDEX_PAGE);
    // Read whole: asked again, nothing more is read.
    expect(await client.loadPromptIndex()).toBe(true);
    expect(indexReads).toBe(TOTAL / TURN / INDEX_PAGE);
  } finally {
    client.close?.();
    AcpmuxDirectClient.scheduleFrame = undefined;
  }
}, 120_000);

// Leo, 2026-12-04: "THESE NEVER LOAD IN THE SCROLL RAIL WHY THEY NEED TO BE ABLE TO LOAD" / "i mean previews past
// the first page". The rail's ask joined the open's one-page read and answered true there; the rail kept that
// answer, so ticks past the first page stayed pending under a skeleton card. An ask answers true only once the
// whole index is read.
test("the rail's ask during the open's one-page read answers only once the whole index is read", async () => {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  let target = "";
  let indexReads = 0;
  class LongChat extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const self = this as unknown as { answer: (method: string, params: any) => Promise<unknown> };
      const answer = self.answer.bind(this);
      self.answer = async (method, params) => {
        if (method === "_acpmux/attach") {
          const result = (await answer(method, params)) as Record<string, unknown>;
          target = params.sessionId;
          const events: EventRecord[] = [];
          for (let seq = TOTAL - ATTACH + 1; seq <= TOTAL; seq += 1) events.push(recordAt(target, seq));
          return { ...result, events, hasMore: true, lastSeq: TOTAL, pageThrough: TOTAL, turnOpener: null };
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
  type Snapshot = { earlierPrompts?: { length: number }; promptCount?: number };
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
    // The open's read waits for paint (frames not run yet): the rail asks now, and joins it.
    let answered: boolean | undefined;
    void client.loadPromptIndex().then((named) => (answered = named));
    expect(
      await settle(() => {
        flush();
        return answered !== undefined;
      }, 30_000),
    ).toBe(true);
    expect(answered).toBe(true);
    expect(indexReads).toBe(TOTAL / TURN / INDEX_PAGE);
    flush();
    expect(snapshot.earlierPrompts?.length ?? 0).toBeGreaterThan(10 * INDEX_PAGE);
  } finally {
    client.close?.();
    AcpmuxDirectClient.scheduleFrame = undefined;
  }
}, 120_000);
