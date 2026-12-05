// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// Leo 2026-10-20 (a fleet host): after acpmux and the app restarted, the coordinator's chat "can't
// scroll up anymore to see more of the history". acpmux still held the whole log and paged it back
// to seq 2, but a long chat holds prompts queued with big pastes or images (`queued`, up to 4 MB):
// acpmux ends an older page at maxBytes, so such a record comes back as a page of its own, and a
// page of records that open no turn draws no row. The transcript's near-top loader asked once per
// first row (App.tsx olderLoadKey), so with no new first row it never asked again and the reader
// stopped at that page. The loader asks again whenever the first row or the oldest held event
// (`historyFrom`) moves; these tests ask the way it does and check the whole chat comes back.
import { expect, test } from "bun:test";
import { AcpmuxDirectClient } from "../src/agent-session/acpmux/direct";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";

const CHAT = "0190a000-0000-7000-8000-0000000000d7";
const START = Date.UTC(2026, 9, 20, 9, 0, 0);
type Step = [dir: string, kind: string, msg: Record<string, unknown>];
type Rec = { sessionId: string; seq: number; at: number; dir: string; kind: string; msg: Record<string, unknown> };
const say = (text: string) => ({
  method: "session/update",
  params: { update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text } } },
});
const ask = (n: number): Step[] => [
  ["mux", "user_message", { text: `Question ${n}`, promptId: `p-${n}` }],
  ["mux", "turn_started", {}],
];
const done: Step = ["mux", "turn_result", { stopReason: "end_turn" }];
const turn = (n: number): Step[] => [...ask(n), ["in", "agent_message_chunk", say(`Answer ${n}`)], done];
const queued = (id: string, kb: number): Step => ["mux", "queued", { promptId: id, text: "x".repeat(kb * 1024) }];
const records = (steps: Step[]): Rec[] =>
  steps.map(([dir, kind, msg], index) => ({
    sessionId: CHAT,
    seq: index + 1,
    at: START + index * 1000,
    dir,
    kind,
    msg,
  }));

/// acpmux's `events_page` (hub/paging.rs): the newest records before `beforeSeq`, ending before
/// their JSON passes `maxBytes`, and always at least one record.
function newestPage(history: Rec[], beforeSeq: number, limit: number, maxBytes: number | undefined) {
  const events: Rec[] = [];
  let bytes = 0;
  let hasMore = false;
  for (const event of history.filter((e) => e.seq < beforeSeq).reverse()) {
    if (events.length === limit) {
      hasMore = true;
      break;
    }
    bytes += JSON.stringify(event.msg).length + event.kind.length + 120;
    if (maxBytes !== undefined && events.length > 0 && bytes > maxBytes) {
      hasMore = true;
      break;
    }
    events.push(event);
  }
  return { events: events.reverse(), hasMore, lastSeq: history.length };
}

function fakeDaemon(history: Rec[]) {
  let socket: any;
  let olderReads = 0;
  const lastSeq = history.length;
  const session = {
    sessionId: CHAT,
    cwd: "/home/dev/x",
    title: "coordinator",
    harness: "claude",
    family: "claude",
    status: "ready",
    turnCount: 6,
    updatedAt: START,
    lastSeq,
  };
  const answer = (method: string, params: any) => {
    switch (method) {
      case "initialize":
        return { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
      case "_acpmux/watch":
        return { sessions: [session] };
      case "_acpmux/attach":
        return { session, ...newestPage(history, lastSeq + 1, params?.limit ?? 2000, params?.maxBytes) };
      case "_acpmux/events": {
        const kinds: unknown = params?.kinds;
        if (Array.isArray(kinds) && !kinds.includes("transcript")) {
          const before = params?.beforeSeq ?? Infinity;
          const all = history.filter((e) => e.seq < before && kinds.includes(e.kind));
          const events = all.slice(-(params?.limit ?? 5000));
          return { events, hasMore: all.length > events.length, lastSeq };
        }
        olderReads++;
        return newestPage(history, params?.beforeSeq ?? lastSeq + 1, params?.limit ?? 5000, params?.maxBytes);
      }
      default:
        return null;
    }
  };
  const open = () => {
    socket = {
      readyState: 1,
      send(raw: string) {
        const message = JSON.parse(raw);
        if (message.id === undefined) return;
        queueMicrotask(() =>
          socket.onmessage?.({
            data: JSON.stringify({ jsonrpc: "2.0", id: message.id, result: answer(message.method, message.params) }),
          }),
        );
      },
      close() {},
    };
    queueMicrotask(() => socket.onopen?.());
    return socket as WebSocket;
  };
  return { open, olderReads: () => olderReads };
}

const settle = async () => {
  for (let i = 0; i < 5; i++) await new Promise((resolve) => setTimeout(resolve, 0));
};
const questions = (rows: AcpmuxRow[]) => rows.filter((row) => row.kind === "user").map((row) => row.text);
type Snapshot = { rows: AcpmuxRow[]; canLoadOlder: boolean; historyFrom?: number };

async function open(history: Rec[]) {
  const daemon = fakeDaemon(history);
  let snapshot: Snapshot = { rows: [], canLoadOlder: false };
  const client = await AcpmuxDirectClient.connect(
    { protocolVersion: 1, transport: "acpmux-websocket", endpoint: "ws://127.0.0.1:1/", token: "t", sessionId: CHAT },
    (next: any) => (snapshot = next),
    undefined,
    daemon.open,
  );
  await settle();
  return { client, daemon, snapshot: () => snapshot };
}

/// Scrolls to the top the way App.tsx's loader does: it asks once per (first row, historyFrom), so
/// an ask that moves neither is the last one the reader gets. Returns how many asks it took.
async function scrollToTop(client: AcpmuxDirectClient, snapshot: () => Snapshot): Promise<number> {
  let asks = 0;
  for (; snapshot().canLoadOlder && asks < 40; asks++) {
    const before = snapshot().historyFrom ?? Number.POSITIVE_INFINITY;
    await client.loadOlder();
    await settle();
    const after = snapshot().historyFrom ?? Number.POSITIVE_INFINITY;
    expect(after < before || !snapshot().canLoadOlder).toBe(true);
  }
  return asks;
}

test("every older page the reader asks for brings an older turn in, past a prompt queued with a big paste", async () => {
  // Turn 4 was queued behind turn 3 with a 1200 KB paste: more than one older page (1 MiB) holds.
  const history = records([
    ...turn(1),
    ...turn(2),
    ...turn(3).slice(0, 3),
    queued("p-4", 1200),
    done,
    ["mux", "dequeued", { promptId: "p-4" }],
    ...turn(4),
    ...turn(5),
    ...turn(6),
  ]);
  const { client, snapshot } = await open(history);
  // The chat opens on its tail from its first whole turn (direct.ts firstTurnOnward): the end of
  // turn 3 before it is left to the open's backfill, whose page is the big queued prompt alone, so
  // turn 3 comes in with the reader's first ask.
  expect(questions(snapshot().rows)).toEqual(["Question 4", "Question 5", "Question 6"]);
  expect(snapshot().canLoadOlder).toBe(true);

  // A page can contain a large queued record that draws no row. The cursor still advances, so the
  // next near-top check continues without requiring a visible row to change on every ask.
  await scrollToTop(client, snapshot);
  expect(questions(snapshot().rows)).toEqual([1, 2, 3, 4, 5, 6].map((n) => `Question ${n}`));
  expect(snapshot().canLoadOlder).toBe(false);
  client.close();
});

test("a chat that opens mid-turn pages past a turn before it larger than an older page", async () => {
  // Turn 2 wrote 1600 KB, so the page that ends at turn 3's prompt does not reach turn 2's; turn 3
  // outgrew the open page (128 KB), so the pane opens inside it and draws its prompt first, with
  // the start of its reply cut off.
  const history = records([
    ...turn(1),
    ...ask(2),
    ...[1, 2, 3, 4].map((n): Step => ["in", "agent_message_chunk", say(`${n}`.repeat(400 * 1024))]),
    done,
    ...ask(3),
    ...[1, 2, 3, 4, 5].map((n): Step => ["in", "agent_message_chunk", say(`${n}`.repeat(40 * 1024))]),
  ]);
  const { client, snapshot } = await open(history);
  expect(questions(snapshot().rows)).toEqual(["Question 3"]);
  expect(snapshot().canLoadOlder).toBe(true);
  const reply = () =>
    snapshot()
      .rows.filter((row) => row.kind === "assistant")
      .map((row) => row.text ?? "")
      .join("");

  // The first older ask, the open's own backfill under its first page (direct.ts backfillOpen), makes
  // the cut reply whole under its prompt before reading the long turn above (direct.ts cutOpener):
  // the first row stays turn 3's prompt, and the oldest held event moves to it, so the loader
  // (VirtualTranscript.tsx olderLoadKey) asks again.
  expect(questions(snapshot().rows)).toEqual(["Question 3"]);
  expect(reply().startsWith("1".repeat(40 * 1024) + "2")).toBe(true);
  expect(snapshot().historyFrom).toBe(history.find((record) => record.msg.promptId === "p-3")!.seq);

  await scrollToTop(client, snapshot);
  expect(questions(snapshot().rows)).toEqual(["Question 1", "Question 2", "Question 3"]);
  expect(snapshot().canLoadOlder).toBe(false);
  client.close();
});

test("one ask reads past a run of rows that draw nothing to the turn before it, in a bounded number of pages", async () => {
  // Twelve prompts queued with 1200 KB pastes in a row: twelve pages that draw no row. One ask reads
  // one bounded page and publishes it; subsequent near-top checks continue from its cursor.
  const history = records([
    ...turn(1),
    ...ask(2),
    ...Array.from({ length: 12 }, (_, i) => queued(`q-${i}`, 1200)),
    ["in", "agent_message_chunk", say("Answer 2")],
    done,
    ...turn(3),
  ]);
  const { client, daemon, snapshot } = await open(history);
  const before = daemon.olderReads();
  await client.loadOlder();
  await settle();
  // One page for the ask, then up to OLDER_AHEAD_PAGES (4) read ahead for the next asks.
  expect(daemon.olderReads() - before).toBeGreaterThanOrEqual(1);
  expect(daemon.olderReads() - before).toBeLessThanOrEqual(1 + 4);
  expect(snapshot().historyFrom).toBeDefined();

  await scrollToTop(client, snapshot);
  expect(questions(snapshot().rows)).toEqual(["Question 1", "Question 2", "Question 3"]);
  expect(snapshot().canLoadOlder).toBe(false);
  client.close();
});

test("history whose very first record is larger than an older page loads to the top and stops", async () => {
  // The chat's first prompt carried a 1800 KB paste: the oldest page is that one record alone.
  const big = `Question 1 ${"x".repeat(1800 * 1024)}`;
  const history = records([
    ["mux", "user_message", { text: big, promptId: "p-1" }],
    ["mux", "turn_started", {}],
    ["in", "agent_message_chunk", say("Answer 1")],
    done,
    ...turn(2),
    ...turn(3),
  ]);
  const { client, snapshot } = await open(history);
  await scrollToTop(client, snapshot);
  expect(questions(snapshot().rows)).toEqual([big, "Question 2", "Question 3"]);
  expect(snapshot().canLoadOlder).toBe(false);
  client.close();
});

test("an oversized record that draws no row at the very top still ends the history", async () => {
  // A 1800 KB prompt was queued and dropped before the first turn: the oldest page draws nothing.
  const history = records([queued("q-0", 1800), ["mux", "dequeued", { promptId: "q-0" }], ...turn(1), ...turn(2)]);
  const { client, snapshot } = await open(history);
  const asks = await scrollToTop(client, snapshot);
  expect(asks).toBeLessThan(40);
  expect(questions(snapshot().rows)).toEqual(["Question 1", "Question 2"]);
  expect(snapshot().canLoadOlder).toBe(false);
  client.close();
});
