// A chat that let go of its oldest records while the view followed its latest row still reads the page the view
// needs to fill (cmux#66773). The shed (direct.ts `shedOlderHeld`) keeps the rows in view only within `HELD_KEPT`
// records of its count, and keeps none when the view named no row (a pane drawn away for a while, a row of one long
// run of records). What is left can be shorter than the view: the transcript draws the spinner over the room held for
// older history and asks for a fill page (`checkOlder`, `fill`). https://github.com/manaflow-ai/cmux/pull/44776
// declined every read-ahead after a shed while the view followed, the fill page too, so that ask came back with
// nothing every 500 ms for as long as the turn ran: a spinner over an empty band above "Working for 16m", for good.
//
// The read-ahead that the held rows fill the view without is still declined (the #44776 cost, a page read back and
// shed again on every streamed record), and a fill page that lands holds the next shed off for `HELD_KEPT` records,
// so a view that needs its page cannot make the client read and shed it on every streamed record either.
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
const settle = async (done: () => boolean, ms: number) => {
  const deadline = performance.now() + ms;
  while (!done() && performance.now() < deadline) await tick();
  return done();
};

const AT = 1_700_000_000_000;
const mux = (sessionId: string, seq: number, kind: string, msg: Record<string, unknown> = {}) =>
  ({ sessionId, seq, at: AT + seq * 10, dir: "mux", kind, msg }) as EventRecord;
const inbound = (sessionId: string, seq: number, update: Record<string, unknown>) =>
  ({
    sessionId,
    seq,
    at: AT + seq * 10,
    dir: "in",
    kind: update.sessionUpdate,
    msg: { method: "session/update", params: { sessionId, update } },
  }) as EventRecord;

/// One turn that never ends ("Working for 16m"): its prompt, its start, then short replies and tool calls forever.
function working(sessionId: string, seq: number): EventRecord {
  if (seq === 1) return mux(sessionId, seq, "user_message", { text: "keep going" });
  if (seq === 2) return mux(sessionId, seq, "turn_started");
  const message = Math.floor(seq / 10);
  const phase = seq % 10;
  if (phase === 7)
    return inbound(sessionId, seq, {
      sessionUpdate: "tool_call",
      toolCallId: `t${message}`,
      kind: "execute",
      title: `run ${message}`,
      status: "in_progress",
    });
  if (phase === 8)
    return inbound(sessionId, seq, {
      sessionUpdate: "tool_call_update",
      toolCallId: `t${message}`,
      status: "completed",
    });
  return inbound(sessionId, seq, {
    sessionUpdate: "agent_message_chunk",
    messageId: `m${message}`,
    content: { type: "text", text: `w${seq} ` },
  });
}

type Pane = { events: EventRecord[]; following: boolean };

async function shedWhileFollowing() {
  const { AcpmuxDirectClient, HELD_KEPT, HELD_RECORDS } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  let target = "";
  let total = 0;
  let olderReads = 0;
  let socket: { deliver: (message: unknown) => void } | undefined;
  class Chat extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      socket = this as unknown as typeof socket;
      const self = this as unknown as { answer: (method: string, params: any) => Promise<unknown> };
      const answer = self.answer.bind(this);
      self.answer = async (method, params) => {
        if (method === "_acpmux/attach") {
          const result = (await answer(method, params)) as Record<string, unknown>;
          target = params.sessionId;
          return { ...result, events: [], hasMore: false, lastSeq: 0, pageThrough: 0, turnOpener: null };
        }
        if (method === "_acpmux/events" && params.sessionId === target && params.beforeSeq !== undefined) {
          olderReads += 1;
          const limit = Number(params.limit ?? 400);
          const events: EventRecord[] = [];
          for (let seq = params.beforeSeq - 1; seq >= 1 && events.length < limit; seq -= 1)
            events.unshift(working(target, seq));
          return { events, hasMore: (events[0]?.seq ?? 1) > 1, lastSeq: total };
        }
        if (method === "_acpmux/events" && params.sessionId === target)
          return { events: [], hasMore: false, lastSeq: total };
        return answer(method, params);
      };
    }
  }
  const frames: (() => void)[] = [];
  AcpmuxDirectClient.scheduleFrame = (run) => void frames.push(run);
  const flush = () => {
    for (const run of frames.splice(0)) run();
  };
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    () => {},
    undefined,
    () => new Chat() as unknown as WebSocket,
  );
  const pane = client as unknown as Pane;
  client.setFollowing(true);
  expect(await settle(() => target !== "", 10_000)).toBe(true);
  for (let index = 0; index < 20; index += 1) await tick();
  const stream = async (count: number) => {
    for (let index = 0; index < count; index += 1) {
      total += 1;
      socket!.deliver({ jsonrpc: "2.0", method: "_acpmux/event", params: working(target, total) });
      if (index % 50 === 49) {
        await tick();
        flush();
      }
    }
    for (let index = 0; index < 20; index += 1) await tick();
    flush();
  };
  // The view named no row while the records came (a pane drawn away), so the shed cut by the count alone.
  client.setKeepFrom(null);
  await stream(HELD_RECORDS + HELD_KEPT * 2);
  return {
    client,
    pane,
    stream,
    flush,
    HELD_KEPT,
    olderReads: () => olderReads,
    cleanup: () => {
      client.close?.();
      AcpmuxDirectClient.scheduleFrame = undefined;
    },
  };
}

test("a view that follows after a shed reads the page its rows need to fill, and still skips the read-ahead", async () => {
  const chat = await shedWhileFollowing();
  try {
    const shedFrom = chat.pane.events[0]!.seq;
    expect(shedFrom, "the chat shed its oldest records").toBeGreaterThan(1);
    expect(chat.pane.following).toBe(true);
    // Reads the stream made on its own (a gap's read back) are not the transcript's.
    const readsBefore = chat.olderReads();
    // Its rows fill the view: the read-ahead is declined, as https://github.com/manaflow-ai/cmux/pull/44776 made it.
    await chat.client.loadOlder(undefined, false, false, true);
    expect(chat.olderReads() - readsBefore, "read-ahead pages read at the latest row").toBe(0);
    expect(chat.pane.events[0]!.seq).toBe(shedFrom);
    // They do not: the fill page is read and lands, so no band is left empty above them under a spinner.
    await chat.client.loadOlder(undefined, true, false, true);
    expect(chat.olderReads() - readsBefore, "fill pages read").toBeGreaterThan(0);
    expect(chat.pane.events[0]!.seq, "the oldest record held").toBeLessThan(shedFrom);
  } finally {
    chat.cleanup();
  }
}, 120_000);

test("a fill page read at the latest row holds the next shed off, so the stream cannot shed and read it each record", async () => {
  const chat = await shedWhileFollowing();
  try {
    const shedFrom = chat.pane.events[0]!.seq;
    await chat.client.loadOlder(undefined, true, false, true);
    const filledFrom = chat.pane.events[0]!.seq;
    expect(filledFrom, "the fill page landed").toBeLessThan(shedFrom);
    // Fewer records than the hold: the page read stays.
    await chat.stream(chat.HELD_KEPT / 2);
    expect(chat.pane.events[0]!.seq, "the fill page is kept while the stream goes on").toBe(filledFrom);
    // Past it, the chat sheds again, so what it holds stays bounded.
    await chat.stream(chat.HELD_KEPT * 2);
    expect(chat.pane.events[0]!.seq, "a later shed").toBeGreaterThan(filledFrom);
  } finally {
    chat.cleanup();
  }
}, 120_000);

test("older reads that keep failing say so with a Retry, and a read that lands clears it", async () => {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  let target = "";
  let failing = true;
  class Chat extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const self = this as unknown as { answer: (method: string, params: any) => Promise<unknown> };
      const answer = self.answer.bind(this);
      self.answer = async (method, params) => {
        if (method === "_acpmux/attach") {
          const result = (await answer(method, params)) as Record<string, unknown>;
          target = params.sessionId;
          // The open's page holds the newest 200 of 1,000 records: older history is left.
          const events: EventRecord[] = [];
          for (let seq = 801; seq <= 1_000; seq += 1) events.push(working(target, seq));
          return { ...result, events, hasMore: true, lastSeq: 1_000, pageThrough: 1_000, turnOpener: null };
        }
        if (method === "_acpmux/events" && params.sessionId === target && params.beforeSeq !== undefined) {
          if (failing) throw new Error("older page read failed");
          const events: EventRecord[] = [];
          for (let seq = params.beforeSeq - 1; seq >= 1 && events.length < 400; seq -= 1)
            events.unshift(working(target, seq));
          return { events, hasMore: (events[0]?.seq ?? 1) > 1, lastSeq: 1_000 };
        }
        return answer(method, params);
      };
    }
  }
  const frames: (() => void)[] = [];
  AcpmuxDirectClient.scheduleFrame = (run) => void frames.push(run);
  let snapshot: { canLoadOlder?: boolean; olderFailed?: true } = {};
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (next) => (snapshot = next as typeof snapshot),
    undefined,
    () => new Chat() as unknown as WebSocket,
  );
  const latest = () => {
    for (const run of frames.splice(0)) run();
    return snapshot;
  };
  const pane = client as unknown as Pane & { olderRetryAt: number };
  try {
    expect(await settle(() => target !== "" && (pane.events[0]?.seq ?? 0) === 801, 10_000)).toBe(true);
    expect(latest().canLoadOlder).toBe(true);
    for (let attempt = 1; attempt <= 3; attempt += 1) {
      expect(latest().olderFailed, `before failure ${attempt}`).toBeUndefined();
      // Past the back-off, as the transcript's next ask after it would be.
      pane.olderRetryAt = 0;
      await client.loadOlder(undefined, true, false, true).catch(() => {});
    }
    expect(latest().olderFailed, "after three failed reads").toBe(true);
    expect(latest().canLoadOlder).toBe(true);
    // Retry reads now, past the back-off the last failure set, and the page that lands takes the error away.
    failing = false;
    await client.retryOlder();
    expect(pane.events[0]!.seq).toBeLessThan(801);
    expect(latest().olderFailed).toBeUndefined();
  } finally {
    client.close?.();
    AcpmuxDirectClient.scheduleFrame = undefined;
  }
}, 60_000);
