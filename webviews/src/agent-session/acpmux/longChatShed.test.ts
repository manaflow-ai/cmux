// A chat left open lets go of its oldest held records (direct.ts `shedOlderHeld`) without folding again the ones it
// keeps: the records and the rows only they drew leave from the old end in place (`dropHeldRun`), O(what leaves), so
// a key typed while the chat streams never waits behind a 20-40 ms refold of the held window. These stream a turn
// that never ends and a chat of ended turns past `HELD_RECORDS`, count the rebuilds, and compare the rows the sheds
// left with a full rebuild of the same records.
// Leo, 2026-11-16: "but typing under load is not good enough". Leo, 2026-11-14: "the dream is infinite chats of
// infinite length with flat or no growth in cpu/memory/even disk".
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

/// Records per message in the turn that never ends: its streamed chunks, then a tool call with a streamed output.
const MESSAGE = 25;
/// Records per turn in the chat of ended turns.
const TURN = 120;
const OUTPUT = "x".repeat(200);

const tick = () => new Promise((resolve) => setTimeout(resolve, 0));
const settle = async (done: () => boolean, ms: number) => {
  const deadline = performance.now() + ms;
  while (!done() && performance.now() < deadline) await tick();
  return done();
};

function inbound(sessionId: string, seq: number, update: Record<string, unknown>, meta?: Record<string, unknown>) {
  return {
    sessionId,
    seq,
    at: 1_700_000_000_000 + seq * 10,
    dir: "in",
    kind: update.sessionUpdate,
    msg: { method: "session/update", params: { sessionId, update, ...(meta ? { _meta: { acpmux: meta } } : {}) } },
  } as EventRecord;
}
const mux = (sessionId: string, seq: number, kind: string, msg: Record<string, unknown> = {}) =>
  ({ sessionId, seq, at: 1_700_000_000_000 + seq * 10, dir: "mux", kind, msg }) as EventRecord;
const say = (sessionId: string, seq: number, messageId: string) =>
  inbound(sessionId, seq, {
    sessionUpdate: "agent_message_chunk",
    messageId,
    content: { type: "text", text: `w${seq} ` },
  });
const call = (sessionId: string, seq: number, id: string, status?: string, output?: string) =>
  inbound(sessionId, seq, {
    sessionUpdate: status === "start" ? "tool_call" : "tool_call_update",
    toolCallId: id,
    ...(status === "start" ? { kind: "execute", title: `run ${id}`, status: "in_progress" } : {}),
    ...(status && status !== "start" ? { status } : {}),
    ...(output ? { content: [{ type: "content", content: { type: "text", text: output } }] } : {}),
  });

/// One turn that never ends: its prompt, its start, a subagent that says it runs and never says more, a subagent
/// that runs and ends, messages and tool calls forever, a steer into the running turn now and then, and now and
/// then a call that runs long, its output streamed while the turn goes on around it.
function neverEnding(sessionId: string, seq: number): EventRecord {
  if (seq === 1) return mux(sessionId, seq, "user_message", { text: "coordinate" });
  if (seq === 2) return mux(sessionId, seq, "turn_started");
  if (seq === 3)
    return inbound(
      sessionId,
      seq,
      { sessionUpdate: "subagent_progress" },
      { subagents: [{ id: "stale", parent: null, name: "Stale helper", state: "running" }] },
    );
  if (seq % 1_500 === 7)
    return inbound(
      sessionId,
      seq,
      { sessionUpdate: "subagent_progress" },
      { subagents: [{ id: `helper-${seq}`, parent: null, name: `Helper ${seq}`, state: "running" }] },
    );
  if (seq % 1_500 === 57)
    return inbound(
      sessionId,
      seq,
      { sessionUpdate: "subagent_progress" },
      { subagents: [{ id: `helper-${seq - 50}`, parent: null, name: `Helper ${seq - 50}`, state: "completed" }] },
    );
  // A call that runs long: started, streamed into every 100 records while messages go on, ended 600 later.
  const long = Math.floor(seq / 2_000);
  if (seq % 2_000 === 11) return call(sessionId, seq, `long${long}`, "start");
  if (seq % 2_000 > 11 && seq % 2_000 < 611 && seq % 100 === 11)
    return call(sessionId, seq, `long${long}`, undefined, `${OUTPUT} long ${seq}`);
  if (seq % 2_000 === 611) return call(sessionId, seq, `long${long}`, "completed", `${OUTPUT} long done`);
  const phase = seq % MESSAGE;
  const message = Math.floor(seq / MESSAGE);
  if (phase === 0 && message % 40 === 0)
    return mux(sessionId, seq, "user_message", { text: `steer ${seq}`, steer: true });
  if (phase === MESSAGE - 3) return call(sessionId, seq, `t${message}`, "start");
  if (phase === MESSAGE - 2) return call(sessionId, seq, `t${message}`, undefined, `${OUTPUT} ${message}`);
  if (phase === MESSAGE - 1) return call(sessionId, seq, `t${message}`, "completed", `${OUTPUT} ${message}`);
  return say(sessionId, seq, `m${message}`);
}

/// A chat of ended turns: each a prompt, its start, messages and tool calls, its result.
function endedTurns(sessionId: string, seq: number): EventRecord {
  const phase = seq % TURN;
  if (phase === 1) return mux(sessionId, seq, "user_message", { text: `turn ${seq}` });
  if (phase === 2) return mux(sessionId, seq, "turn_started");
  if (phase === 0) return mux(sessionId, seq, "turn_result", { status: "completed" });
  if (phase % 20 === 5) return call(sessionId, seq, `c${seq}`, "start");
  if (phase % 20 === 6) return call(sessionId, seq, `c${seq - 1}`, undefined, `${OUTPUT} ${seq}`);
  if (phase % 20 === 7) return call(sessionId, seq, `c${seq - 2}`, "completed", `${OUTPUT} ${seq}`);
  return say(sessionId, seq, `m${Math.floor(seq / 20)}`);
}

type Snapshot = { rows: Record<string, unknown>[]; subagentViews?: Record<string, unknown[]> };
type Pane = {
  events: EventRecord[];
  rebuild: (changedFrom?: number) => void;
  emit: () => void;
};

/// A chat opened empty, then `count` records of `recordAt` streamed into it live while it follows its latest row;
/// every rebuild of its rows in that time is counted.
async function streamed(
  recordAt: (sessionId: string, seq: number) => EventRecord,
  count: number,
  /// Called every 50 records, with what the client holds and draws; true stops the stream there.
  onBatch?: (keepFrom: (rowId: string | null, at?: number) => void, pane: Pane, snapshot: Snapshot) => boolean,
) {
  const { AcpmuxDirectClient, HELD_RECORDS } = await import("./direct");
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
        if (method === "_acpmux/events" && params.sessionId === target && params.beforeSeq !== undefined) {
          const limit = Number(params.limit ?? 400);
          const kinds: string[] | undefined = params.kinds?.includes("transcript") ? undefined : params.kinds;
          const events: EventRecord[] = [];
          for (let seq = params.beforeSeq - 1; seq >= 1 && events.length < limit; seq -= 1) {
            const event = recordAt(target, seq);
            if (!kinds || kinds.includes(event.kind)) events.unshift(event);
          }
          return { events, hasMore: (events[0]?.seq ?? 1) > 1, lastSeq: total };
        }
        if (method === "_acpmux/events" && params.sessionId === target) {
          const events: EventRecord[] = [];
          for (let seq = Number(params.afterSeq ?? 0) + 1; seq <= total && events.length < 5_000; seq += 1)
            events.push(recordAt(target, seq));
          return { events, hasMore: false, lastSeq: total };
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
  let snapshot: Snapshot = { rows: [] };
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (next) => (snapshot = next as unknown as Snapshot),
    undefined,
    () => new Chat() as unknown as WebSocket,
  );
  const pane = client as unknown as Pane;
  let rebuilds = 0;
  const rebuild = pane.rebuild.bind(client);
  pane.rebuild = (changedFrom) => {
    rebuilds += 1;
    rebuild(changedFrom);
  };
  client.setFollowing(true);
  expect(await settle(() => target !== "", 10_000)).toBe(true);
  for (let index = 0; index < 20; index += 1) await tick();
  const rebuildsBefore = rebuilds;
  let sheds = 0;
  let oldest = 1;
  for (let index = 0; index < count; index += 1) {
    total += 1;
    socket!.deliver({ jsonrpc: "2.0", method: "_acpmux/event", params: recordAt(target, total) });
    if (index % 50 === 49) {
      await tick();
      flush();
      const first = pane.events[0]?.seq ?? 1;
      if (first > oldest) sheds += 1;
      oldest = first;
      if (onBatch?.((rowId, at) => client.setKeepFrom(rowId, at), pane, snapshot)) break;
    }
  }
  for (let index = 0; index < 20; index += 1) await tick();
  flush();
  if ((pane.events[0]?.seq ?? 1) > oldest) sheds += 1;
  return {
    pane,
    snapshot: () => snapshot,
    flush,
    total,
    sheds,
    rebuilds: () => rebuilds - rebuildsBefore,
    HELD_RECORDS,
    cleanup: () => {
      client.close?.();
      AcpmuxDirectClient.scheduleFrame = undefined;
    },
  };
}

/// What a row draws: every field but its version, which counts the writes a live fold and a refold make
/// differently (a refold reads a streamed call's thinned records), the frame a rebuild hands on, and the start of
/// the turn a reply ran in (`turnStartedAtMs`): a refold that starts inside a turn never reads its `turn_started`
/// record and dates none of its replies, where the rows a shed keeps go on saying when their turn began, as they
/// did on screen before it.
const drawn = (snapshot: Snapshot) =>
  snapshot.rows.map((row) => {
    const {
      version: _version,
      frame: _frame,
      turnStartedAtMs: _turnStartedAtMs,
      ...rest
    } = row as Record<string, unknown>;
    return JSON.stringify(rest);
  });

test("a turn that never ends, streamed past HELD_RECORDS, sheds its oldest records with no rebuild", async () => {
  const chat = await streamed(neverEnding, 16_000);
  try {
    // It shed, more than once, and holds no more than the budget.
    expect(chat.sheds).toBeGreaterThan(1);
    expect(chat.pane.events.length).toBeLessThanOrEqual(chat.HELD_RECORDS);
    expect(chat.pane.events.at(-1)!.seq).toBe(chat.total);
    console.log(`never-ending-turn streamed=${chat.total} sheds=${chat.sheds} rebuilds=${chat.rebuilds()}`);
    expect(chat.rebuilds()).toBe(0);
  } finally {
    chat.cleanup();
  }
}, 300_000);

test("the rows a turn that never ends keeps after its sheds are what a full rebuild of its records draws", async () => {
  const chat = await streamed(neverEnding, 16_000);
  try {
    expect(chat.sheds).toBeGreaterThan(1);
    const shed = chat.snapshot();
    const text = shed.rows.map((row) => String(row.text ?? "")).join(" ");
    expect(text).toContain("coordinate");
    chat.pane.rebuild();
    chat.pane.emit();
    chat.flush();
    const whole = chat.snapshot();
    expect(drawn(shed)).toEqual(drawn(whole));
    expect(Object.keys(shed.subagentViews ?? {}).sort()).toEqual(Object.keys(whole.subagentViews ?? {}).sort());
  } finally {
    chat.cleanup();
  }
}, 300_000);

test("the rows a chat of ended turns keeps after its sheds are what a full rebuild of its records draws", async () => {
  const chat = await streamed(endedTurns, 12_000);
  try {
    expect(chat.sheds).toBeGreaterThan(1);
    expect(chat.pane.events.length).toBeLessThanOrEqual(chat.HELD_RECORDS);
    const shed = chat.snapshot();
    chat.pane.rebuild();
    chat.pane.emit();
    chat.flush();
    expect(drawn(shed)).toEqual(drawn(chat.snapshot()));
  } finally {
    chat.cleanup();
  }
}, 300_000);

test("a shed while the view's oldest drawn row is a fold the client holds under no id keeps that row's records", async () => {
  const { HELD_KEPT, HELD_RECORDS } = await import("./direct");
  // The view's top row is a closed turn's fold (turns.ts `WORKED`), named by an id the client never made, over a
  // real row older than where the count alone cuts. A shed must keep from it, not cut by the count as with none named.
  let kept: { id: string; at: number } | undefined;
  const shed = (pane: Pane) => (pane.events[0]?.seq ?? 1) > 1;
  const chat = await streamed(endedTurns, 12_000, (keepFrom, pane, snapshot) => {
    // With a row named, a turn's end sheds once the view draws its fold, or `FOLD_SHED_MS` after it when the
    // view's top row does not change (direct.ts `shedAfterFold`): stop at a shed that is due, then wait it out.
    // Streaming on raced that timer: a fast runner streamed every record before it fired.
    if (kept)
      return (
        shed(pane) ||
        (pane.events.length > HELD_RECORDS && (pane as unknown as { foldShed?: unknown }).foldShed !== undefined)
      );
    if (pane.events.length < HELD_RECORDS - 100) return false;
    const below = pane.events[pane.events.length - HELD_KEPT - HELD_KEPT / 5]!.at;
    const row = snapshot.rows.find((candidate) => Number(candidate.at) >= below && candidate.kind === "user");
    if (!row) return false;
    kept = { id: String(row.id), at: Number(row.at) };
    keepFrom(`worked-${kept.id}`, kept.at);
    return false;
  });
  const shedWhileKept = await settle(() => shed(chat.pane), 5_000);
  chat.flush();
  try {
    expect(kept, "a row to keep from").toBeDefined();
    expect(shedWhileKept, "the chat shed while the fold was named").toBe(true);
    expect(chat.pane.events[0]!.at, "the oldest record held").toBeLessThanOrEqual(kept!.at);
    expect(
      chat.snapshot().rows.some((row) => row.id === kept!.id),
      "the fold's prompt row is still drawn",
    ).toBe(true);
  } finally {
    chat.cleanup();
  }
}, 300_000);

/// Records per turn in the short turns before the long one (`longTurnAfterShort`).
const SHORT_TURN = 40;
/// The short turns' records; the long turn opens after them.
const SHORT_RECORDS = 20 * SHORT_TURN;
/// The long turn's last record: its result.
const LONG_END = SHORT_RECORDS + 1_800;

/// Twenty short ended turns, then one long turn of commands that each stream their output (a 20-minute turn's
/// records: far past `HELD_RECORDS`), then its end. A short turn's prompt is `turn <seq>`.
function longTurnAfterShort(sessionId: string, seq: number): EventRecord {
  if (seq <= SHORT_RECORDS) {
    const phase = seq % SHORT_TURN;
    if (phase === 1) return mux(sessionId, seq, "user_message", { text: `turn ${seq}` });
    if (phase === 2) return mux(sessionId, seq, "turn_started");
    if (phase === 0) return mux(sessionId, seq, "turn_result", { status: "completed" });
    return say(sessionId, seq, `m${Math.floor(seq / SHORT_TURN)}`);
  }
  const at = seq - SHORT_RECORDS;
  if (at === 1) return mux(sessionId, seq, "user_message", { text: "the long one" });
  if (at === 2) return mux(sessionId, seq, "turn_started");
  if (seq === LONG_END) return mux(sessionId, seq, "turn_result", { status: "completed" });
  // Each step: a line the agent says, a command, its two streamed lines, its end.
  const step = Math.floor((at - 3) / 5);
  const phase = (at - 3) % 5;
  if (phase === 0) return say(sessionId, seq, `long-say${step}`);
  if (phase === 1) return call(sessionId, seq, `long-step${step}`, "start");
  if (phase === 4) return call(sessionId, seq, `long-step${step}`, "completed", `${OUTPUT} ${step}`);
  return inbound(sessionId, seq, {
    sessionUpdate: "tool_call_update",
    toolCallId: `long-step${step}`,
    _meta: { terminal_output: { data: `line ${seq}\n` } },
  });
}

test("a long turn's end keeps the turns above it held for the view over its fold (#73317)", async () => {
  // While the turn runs the view follows its newest commands (the client sheds the turns above it). Its end folds
  // those commands under "Worked for": the view then shows the turns above it, which must be held again without
  // waiting for the view to find its top bare (https://github.com/manaflow-ai/cmux/issues/73317).
  const chat = await streamed(longTurnAfterShort, LONG_END, (keepFrom, _pane, snapshot) => {
    const rows = snapshot.rows;
    const top = rows[Math.max(0, rows.length - 6)];
    if (top) keepFrom(String(top.id), Number(top.at));
    return false;
  });
  try {
    // It shed the short turns while the long one ran.
    expect(chat.sheds).toBeGreaterThan(0);
    const lastShort = `turn ${SHORT_RECORDS - SHORT_TURN + 1}`;
    expect(
      await settle(() => {
        chat.flush();
        return chat.snapshot().rows.some((row) => row.text === lastShort);
      }, 5_000),
      "the turn above the long one is held again over its fold",
    ).toBe(true);
    const texts = chat.snapshot().rows.map((row) => row.text);
    expect(texts).toContain("the long one");
  } finally {
    chat.cleanup();
  }
}, 300_000);

test("a shed keeps every record of the view's oldest row, however far back past HELD_KEPT it is (#73317)", async () => {
  const { HELD_KEPT, HELD_RECORDS } = await import("./direct");
  // The view's top row is far older than a count cut's reach plus HELD_KEPT, as the row over a fold of thousands
  // of records is: the shed keeps from it, so no row in view goes.
  let kept: { id: string; at: number } | undefined;
  let shedWhileKept = false;
  const chat = await streamed(endedTurns, 12_000, (keepFrom, pane, snapshot) => {
    if (kept) {
      shedWhileKept = shedWhileKept || pane.events.length < HELD_RECORDS + HELD_KEPT;
      return pane.events.length > HELD_RECORDS + 2 * HELD_KEPT;
    }
    if (pane.events.length < HELD_RECORDS - 100) return false;
    // A prompt 1.6 x HELD_KEPT records back from the newest: past where a count cut plus HELD_KEPT reaches.
    const below = pane.events[pane.events.length - Math.round(HELD_KEPT * 1.6)]!.at;
    const row = snapshot.rows.find((candidate) => Number(candidate.at) >= below && candidate.kind === "user");
    if (!row) return false;
    kept = { id: String(row.id), at: Number(row.at) };
    keepFrom(kept.id, kept.at);
    return false;
  });
  try {
    expect(kept, "a row to keep from").toBeDefined();
    expect(chat.pane.events[0]!.at, "the oldest record held").toBeLessThanOrEqual(kept!.at);
    expect(
      chat.snapshot().rows.some((row) => row.id === kept!.id),
      "the view's top row is still drawn",
    ).toBe(true);
    expect(shedWhileKept || chat.sheds > 0).toBe(true);
  } finally {
    chat.cleanup();
  }
}, 300_000);

test("a turn that never ends, its prompt at the view's top, still sheds: the kept row's span stays capped (#73317)", async () => {
  // The running turn's prompt is the view's oldest row (its steps fold under it): a row of a running turn keeps
  // at most `HELD_IN_VIEW` past the count cut (the rows on screen stay held, #70346), so the turn's records never
  // pile up past that.
  const chat = await streamed(neverEnding, 16_000, (keepFrom, _pane, snapshot) => {
    const prompt = snapshot.rows.find((row) => row.text === "coordinate");
    if (prompt) keepFrom(String(prompt.id), Number(prompt.at));
    return false;
  });
  try {
    const { HELD_IN_VIEW } = await import("./direct/heldRecords");
    expect(chat.sheds).toBeGreaterThan(1);
    // A shed that keeps the view's row retries `HELD_RETRY` records later: flat, within the in-view allowance.
    expect(chat.pane.events.length).toBeLessThanOrEqual(chat.HELD_RECORDS + HELD_IN_VIEW);
  } finally {
    chat.cleanup();
  }
}, 300_000);

test("a shed while following never cuts the rows on screen, however many records they span", async () => {
  const { HELD_KEPT, HELD_RECORDS } = await import("./direct");
  // Leo, 2026-11-30: the stack of messages above "keeps reloading, keeps re-rendering". In a coordinator's turn that
  // never ends, records keep coming while the screen's oldest row stays put (calls stream into rows already drawn).
  // Once the held records passed that row by more than `HELD_KEPT` past the count's cut, the shed cut through the
  // rows on screen; the view read them back as an older page and the next records shed them again.
  let kept: { id: string; at: number; from: number } | undefined;
  let cutThrough = false;
  let sheds = 0;
  let oldest = 1;
  const chat = await streamed(neverEnding, 12_000, (keepFrom, pane, snapshot) => {
    const first = pane.events[0]?.seq ?? 1;
    if (first > oldest) sheds += 1;
    oldest = first;
    if (kept) {
      if (!snapshot.rows.some((row) => row.id === kept!.id)) cutThrough = true;
      return cutThrough || pane.events.at(-1)!.seq > kept.from + 2 * HELD_RECORDS;
    }
    if (pane.events.length < HELD_RECORDS - 50) return false;
    const at = pane.events[10]!.at;
    const row = snapshot.rows.find((candidate) => Number(candidate.at) >= at && typeof candidate.id === "string");
    if (!row) return false;
    kept = { id: String(row.id), at: Number(row.at), from: pane.events.at(-1)!.seq };
    keepFrom(kept.id, kept.at);
    return false;
  });
  try {
    expect(kept, "a row to keep from").toBeDefined();
    expect(sheds, "the chat shed while the row was on screen").toBeGreaterThan(0);
    expect(cutThrough, "a shed cut the row on screen").toBe(false);
    expect(chat.pane.events.length, "held stays bounded").toBeLessThan(HELD_RECORDS + 4 * HELD_KEPT * 2 + 500);
  } finally {
    chat.cleanup();
  }
}, 300_000);
