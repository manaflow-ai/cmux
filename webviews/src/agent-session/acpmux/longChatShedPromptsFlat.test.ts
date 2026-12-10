// A chat left open and grown live by finished turns (bench/grownChat.ts's shape: a prompt, a turn start, a reply,
// a result) sheds its oldest records every few turns (direct.ts `shedOlderHeld`), and the prompts that leave stay on
// the thread rail as earlier ones (`shownEarlierPrompts`). That list was merged again from every prompt shed so far at
// each shed, O(every prompt the chat ever had) per record: the bench chat grown live to 400k rows stopped at turn
// ~125k with its main thread busy and never drew its newest turn, and at 1M rows it never did in an hour
// (bench/chat-felt-scroll.bench.ts, fleet job 86b540baf9ad0529462fb652). Now each shed appends its own prompts, so a
// record costs the same at 20k records as at 200k, the newest turn is drawn, and the list keeps only a bounded tail
// while its logical count still describes every shed prompt.
// Leo, 2026-11-29: "honestly how about we either go further on the goal or find more goals and better goals? without
// trying to reward hack, of course"; "ya ok i'd like us to aim for smooth 120hz tbh".
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import type { EventRecord } from "./eventRecord";

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const had = { window: "window" in scope, document: "document" in scope };
const before = { window: scope.window, document: scope.document };
beforeAll(() => {
  scope.window = dom.window;
  scope.document = dom.window.document;
});
afterAll(() => {
  // Put back what the file found, so the next file sees the same globals.
  if (had.window) scope.window = before.window;
  else delete scope.window;
  if (had.document) scope.document = before.document;
  else delete scope.document;
});
const tick = () => new Promise((resolve) => setTimeout(resolve, 0));
const settle = async (done: () => boolean, ms: number) => {
  const deadline = performance.now() + ms;
  while (!done() && performance.now() < deadline) await tick();
  return done();
};
function recordAt(sessionId: string, seq: number): EventRecord {
  const at = 1_700_000_000_000 + seq * 10;
  const turn = Math.floor((seq - 1) / 4) + 1;
  switch ((seq - 1) % 4) {
    case 0:
      return {
        sessionId,
        seq,
        at,
        dir: "mux",
        kind: "user_message",
        msg: { text: `Grown question ${turn}` },
      } as EventRecord;
    case 1:
      return { sessionId, seq, at, dir: "mux", kind: "turn_started", msg: {} } as EventRecord;
    case 2:
      return {
        sessionId,
        seq,
        at,
        dir: "in",
        kind: "agent_message_chunk",
        msg: {
          method: "session/update",
          params: {
            sessionId: "agent-1",
            update: {
              sessionUpdate: "agent_message_chunk",
              content: { type: "text", text: `Grown answer ${turn}: green.` },
            },
          },
        },
      } as EventRecord;
    default:
      return { sessionId, seq, at, dir: "mux", kind: "turn_result", msg: { status: "completed" } } as EventRecord;
  }
}
/// Streams `count` records of finished turns into a chat opened empty and following its latest row. `window` is how
/// many records each timed span covers: the time spent building the earlier prompts list in each span.
async function grownLive(count: number, window: number) {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  let target = "";
  let total = 0;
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
        if (method === "_acpmux/events" && params.sessionId === target) {
          // The index does not answer: the rail's earlier prompts are the shed ones alone.
          if (params.promptIndex === true) return { events: [], hasMore: false, lastSeq: total };
          if (params.beforeSeq !== undefined) {
            const limit = Number(params.limit ?? 400);
            const events: EventRecord[] = [];
            for (let seq = params.beforeSeq - 1; seq >= 1 && events.length < limit; seq -= 1)
              events.unshift(recordAt(target, seq));
            return { events, hasMore: (events[0]?.seq ?? 1) > 1, lastSeq: total };
          }
          return { events: [], hasMore: false, lastSeq: total };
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
  let snapshot: { rows: { kind: string; text?: string }[]; earlierPrompts?: import("./promptHeads").PromptHeads } = {
    rows: [],
  };
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (next) => (snapshot = next as unknown as typeof snapshot),
    undefined,
    () => new Chat() as unknown as WebSocket,
  );
  const inner = client as unknown as {
    shownEarlierPrompts: () => unknown;
    shedPrompts: import("./promptHeads").PromptHeads;
  };
  // The time the earlier prompts list takes, per span of `window` records.
  let spent = 0;
  const shown = inner.shownEarlierPrompts.bind(client);
  inner.shownEarlierPrompts = () => {
    const began = performance.now();
    try {
      return shown();
    } finally {
      spent += performance.now() - began;
    }
  };
  client.setFollowing(true);
  expect(await settle(() => target !== "", 10_000)).toBe(true);
  for (let index = 0; index < 20; index += 1) await tick();
  const spans: number[] = [];
  for (let index = 0; index < count; index += 1) {
    total += 1;
    socket!.deliver({ jsonrpc: "2.0", method: "_acpmux/event", params: recordAt(target, total) });
    if (index % 400 === 399) {
      await tick();
      flush();
    }
    if (index % window === window - 1) {
      spans.push(spent);
      spent = 0;
    }
  }
  for (let index = 0; index < 20; index += 1) await tick();
  flush();
  return {
    spans,
    snapshot: () => snapshot,
    shed: () => inner.shedPrompts,
    cleanup: () => {
      client.close?.();
      AcpmuxDirectClient.scheduleFrame = undefined;
    },
  };
}

test("a chat grown live sheds its prompts to the rail at the same cost per record at any length", async () => {
  const COUNT = 200_000;
  const chat = await grownLive(COUNT, 20_000);
  try {
    const text = chat
      .snapshot()
      .rows.map((row) => row.text ?? "")
      .join(" ");
    // The newest turn is drawn.
    expect(text).toContain(`Grown answer ${COUNT / 4}:`);
    // The earlier prompts keep a bounded newest tail; the logical total still counts every prompt shed.
    const { PromptHeads } = await import("./promptHeads");
    const earlier = chat.snapshot().earlierPrompts!;
    const shed = chat.shed();
    const currentPromptCount = chat.snapshot().rows.filter((row) => row.kind === "user").length;
    expect(earlier.length).toBe(shed.length);
    expect(earlier.length).toBeLessThanOrEqual(4_000);
    expect(PromptHeads.total(earlier) + currentPromptCount).toBe(Math.floor(COUNT / 4));
    expect(PromptHeads.total(shed)).toBe(PromptHeads.total(earlier));
    expect(PromptHeads.seq(shed, 0)).toBe(
      PromptHeads.seq(shed, shed.length - 1) - (shed.length - 1) * 4,
    );
    for (const index of [0, 1, earlier.length >> 1, earlier.length - 1]) {
      expect(PromptHeads.seq(earlier, index)).toBe(PromptHeads.seq(shed, index));
      expect(PromptHeads.text(earlier, index)).toBe(`Grown question ${(PromptHeads.seq(earlier, index) - 1) / 4 + 1}`);
    }
    for (let index = 1; index < earlier.length; index += 1)
      if (PromptHeads.seq(earlier, index) <= PromptHeads.seq(earlier, index - 1))
        throw new Error(`earlier prompts out of order at ${index}`);
    // Flat: the last span (10x the prompts shed before it) costs about what the second does. Merged again each shed,
    // the spans grew with it: 29, 59, 115 ... 417 ms in this harness, against 5, 2, 1 ... 1 ms now.
    const [, second, ...rest] = chat.spans;
    const last = rest.at(-1)!;
    console.log(`shed-prompts-flat spans_ms=${chat.spans.map((ms) => ms.toFixed(0)).join(",")}`);
    expect(last).toBeLessThan(Math.max(3 * second!, 30));
  } finally {
    chat.cleanup();
  }
}, 600_000);
