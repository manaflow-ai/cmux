import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import type { EventRecord } from "./eventRecord";

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
beforeAll(() => {
  scope.window = dom.window;
  scope.document = dom.window.document;
});
afterAll(() => {
  delete scope.window;
  delete scope.document;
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
      return { sessionId, seq, at, dir: "mux", kind: "user_message", msg: { text: `Grown question ${turn}` } } as EventRecord;
    case 1:
      return { sessionId, seq, at, dir: "mux", kind: "turn_started", msg: {} } as EventRecord;
    case 2:
      return {
        sessionId, seq, at, dir: "in", kind: "agent_message_chunk",
        msg: { method: "session/update", params: { sessionId: "agent-1", update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: `Grown answer ${turn}: green.` } } } },
      } as EventRecord;
    default:
      return { sessionId, seq, at, dir: "mux", kind: "turn_result", msg: { status: "completed" } } as EventRecord;
  }
}
test("probe", async () => {
  const COUNT = Number(process.env.PROBE_N ?? 40000);
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const { PromptHeads } = await import("./promptHeads");
  const timing: Record<string, number> = {};
  const wrap = (obj: any, name: string, label = name) => {
    const orig = obj[name];
    obj[name] = function (this: unknown, ...args: unknown[]) {
      const t = performance.now();
      try { return orig.apply(this, args); } finally { timing[label] = (timing[label] ?? 0) + performance.now() - t; }
    };
  };
  wrap(PromptHeads, "merged");
  const proto = AcpmuxDirectClient.prototype as any;
  for (const name of (process.env.PROBE_WRAP ?? "shedOlderHeld,shownEarlierPrompts,emitNow,snapshot,reduce,holdLive").split(",")) if (proto[name]) wrap(proto, name);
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
          if (params.promptIndex === true) return { events: [], hasMore: false, lastSeq: total };
          if (params.beforeSeq !== undefined) {
            const limit = Number(params.limit ?? 400);
            const events: EventRecord[] = [];
            for (let seq = params.beforeSeq - 1; seq >= 1 && events.length < limit; seq -= 1) events.unshift(recordAt(target, seq));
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
  const flush = () => { for (const run of frames.splice(0)) run(); };
  let snapshot: any = { rows: [] };
  const client = await AcpmuxDirectClient.connect(mockHost, (next) => (snapshot = next), undefined, () => new Chat() as unknown as WebSocket);
  const c = client as any;
  client.setFollowing(true);
  expect(await settle(() => target !== "", 10_000)).toBe(true);
  for (let i = 0; i < 20; i++) await tick();
  let t0 = performance.now();
  for (let index = 0; index < COUNT; index += 1) {
    total += 1;
    socket!.deliver({ jsonrpc: "2.0", method: "_acpmux/event", params: recordAt(target, total) });
    if (index % 400 === 399) { await tick(); flush(); }
    if (index % 20000 === 19999) {
      const now = performance.now();
      console.log(`rec ${index + 1}: ${(now - t0).toFixed(0)} ms/20k held=${c.events.length} rows=${c.rows.size ?? "?"} snaprows=${snapshot.rows.length} lastSeq=${c.lastSeq} shedPrompts=${c.shedPrompts?.size} retryAt=${c.shedRetryAt} ${JSON.stringify(Object.fromEntries(Object.entries(timing).map(([k, v]) => [k, Math.round(v)])))}`);
      for (const k in timing) timing[k] = 0;
      t0 = now;
    }
  }
  for (let i = 0; i < 20; i++) await tick();
  flush();
  const text = snapshot.rows.map((r: any) => r.text ?? "").join(" ");
  console.log("held", c.events.length, "snaprows", snapshot.rows.length, "has last", text.includes(`Grown answer ${COUNT / 4}:`));
  expect(text).toContain(`Grown answer ${COUNT / 4}:`);
}, 1_800_000);
