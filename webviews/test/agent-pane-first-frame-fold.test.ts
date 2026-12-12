// l10n-allow-file: test fixture, not shipped UI.
// The first frame of a chat whose last turn ended is already folded (cmux#68961, the owner, 2026-11-29:
// "sometimes I am loading up my chat and for some reason, one split second, it shows me all the thinking
// and then it collapses it all under the 'worked for'").
//
// An open attaches a screenful (direct.ts FIRST_PAGE_BYTES). Records that come after a turn's end (a
// background task's updates, a subagent's progress, a prompt suggestion) can fill that page alone. The
// daemon names the turn's prompt with it (`turnOpener`), so the page drew under that prompt as a turn
// still running: its live line, every thought and call in sight. The backfill a moment later brought the
// turn's end, and the turn folded under "Worked for". The open now reads that end before its first frame
// (direct.ts `wholeEndedTurn`).
//
// This replays a recorded (sanitized) chat that ends this way through the pane's real client, served as
// acpmux pages it, and checks the first snapshot with rows, for each harness family the fold is styled by.
import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { kindsMatch, newestPage } from "../bench/daemonPage";
import { AcpmuxDirectClient, pageAfterEndedTurn, type EventRecord } from "../src/agent-session/acpmux/direct";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { parseRecords } from "../src/agent-session/acpmux/sim/sanitize";
import { turnView } from "../src/agent-session/acpmux/conversation/turns";

const FIXTURE = join(import.meta.dir, "fixtures", "chat-sim", "replay-lane-session.ndjson");
const history = parseRecords(readFileSync(FIXTURE, "utf8")) as EventRecord[];
const CHAT = history[0]!.sessionId!;
const lastSeq = history.at(-1)!.seq;

/// acpmux's prompt that opens a turn (server/requests/turn_opener.rs `starts_turn`).
const startsTurn = (event: EventRecord) =>
  event.dir === "mux" && event.kind === "user_message" && (event.msg as { steer?: unknown })?.steer !== true;

/// acpmux's `turn_opener`: the newest turn-opening prompt before a page that starts mid-log.
function turnOpener(page: EventRecord[], hasMore: boolean): EventRecord | null {
  const first = page[0];
  if (!hasMore || !first || first.seq <= 1 || startsTurn(first)) return null;
  for (let at = history.length - 1; at >= 0; at -= 1)
    if (history[at]!.seq < first.seq && startsTurn(history[at]!)) return history[at]!;
  return null;
}

/// A daemon serving `history` as acpmux pages it (bench/daemonPage.ts), the chat at rest.
function fakeDaemon(family: string) {
  const session = {
    sessionId: CHAT,
    cwd: "/home/dev/x",
    title: "lane",
    harness: family,
    family,
    status: "ready",
    turnCount: 40,
    updatedAt: history.at(-1)!.at,
    lastSeq,
  };
  const events = (params: Record<string, any>) => {
    const after = Number(params.afterSeq ?? 0);
    const kinds = params.kinds;
    const pool = history.filter((event) => event.seq > after && (!Array.isArray(kinds) || kindsMatch(kinds, event)));
    if (params.beforeSeq === undefined && params.afterSeq !== undefined) {
      const limit = Number(params.limit ?? 5000);
      return { events: pool.slice(0, limit), hasMore: pool.length > limit, lastSeq };
    }
    const { page, hasMore } = newestPage(pool, {
      limit: Number(params.limit ?? 5000),
      beforeSeq: params.beforeSeq === undefined ? Infinity : Number(params.beforeSeq),
      maxBytes: params.maxBytes,
    });
    return { events: page, hasMore: hasMore || (after > 0 && history.some((event) => event.seq <= after)), lastSeq };
  };
  const answer = (method: string, params: Record<string, any> = {}): unknown => {
    switch (method) {
      case "initialize":
        return { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
      case "_acpmux/watch":
        return { sessions: [session] };
      case "_acpmux/attach": {
        const { page, hasMore } = newestPage(history, {
          limit: Number(params.limit ?? 400),
          maxBytes: params.maxBytes,
        });
        return { session, lastSeq, events: page, hasMore, turnOpener: turnOpener(page, hasMore) };
      }
      case "_acpmux/events":
        if (params.promptIndex === true) return { events: [], hasMore: false, lastSeq };
        return events(params);
      default:
        return null;
    }
  };
  let socket: any;
  return () => {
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
}

type Snapshot = { rows: AcpmuxRow[]; isWorking: boolean; summary?: { family?: string } };
const settle = async () => {
  // fixed-wait: the open, its reads and its backfill (a frame, then idle) land on immediate answers.
  for (let i = 0; i < 30; i++) await new Promise((resolve) => setTimeout(resolve, 5));
};

/// The rows the transcript draws for a snapshot, as App.tsx shapes them (no fold opened by the reader).
const drawn = (snapshot: Snapshot) =>
  turnView(snapshot.rows, new Set(), { working: snapshot.isWorking, agentFamily: snapshot.summary?.family });

/// Opens the recorded chat; every snapshot it emitted, and the drawn rows of each that had any.
async function open(family: string) {
  const frames: { snapshot: Snapshot; rows: AcpmuxRow[] }[] = [];
  const client = await AcpmuxDirectClient.connect(
    { protocolVersion: 1, transport: "acpmux-websocket", endpoint: "ws://127.0.0.1:1/", token: "t", sessionId: CHAT },
    (next: any) => {
      if (next.sessionId === CHAT && next.rows.length > 0) frames.push({ snapshot: next, rows: drawn(next) });
    },
    undefined,
    fakeDaemon(family),
  );
  await settle();
  return { client, frames };
}

const LAST_PROMPT = [...history].reverse().find(startsTurn)!;
const LIVE = (row: AcpmuxRow) => row.id === "thinking-live" || row.id.startsWith("working-");

for (const family of ["claude", "codex", "gemini", "muse", "opencode"]) {
  test(`${family}: a chat whose last turn ended opens on that turn folded, from its first frame`, async () => {
    const { client, frames } = await open(family);
    try {
      expect(frames.length).toBeGreaterThan(0);
      const first = frames[0]!;
      const last = frames.at(-1)!;
      // The recorded chat ends in background updates after its last turn's end: the case the first page
      // alone drew as running.
      expect(first.snapshot.isWorking).toBe(false);
      expect(first.rows.filter(LIVE).map((row) => row.id)).toEqual([]);
      // The last turn is drawn ended and folded: its prompt under a closed "Worked for", and nothing
      // the first frame drew goes away once the backfill lands.
      const worked = `worked-user-${LAST_PROMPT.seq}`;
      expect(first.rows.some((row) => row.id === worked)).toBe(true);
      const finalIds = new Set(last.rows.map((row) => row.id));
      const lastTurn = first.rows.slice(first.rows.findIndex((row) => row.id === `user-${LAST_PROMPT.seq}`));
      expect(lastTurn.filter((row) => !finalIds.has(row.id)).map((row) => row.id)).toEqual([]);
    } finally {
      client.close();
    }
  }, 60_000);
}

test("a first page after an ended turn is told apart from one inside a turn", () => {
  const rec = (seq: number, kind: string, dir = "in", msg: Record<string, unknown> = {}) =>
    ({ seq, kind, dir, sessionId: "s", at: seq, msg }) as EventRecord;
  // Background noise after an end, with older records left: the end is read before the first frame.
  expect(pageAfterEndedTurn([rec(10, "background_task_update"), rec(11, "subagent_progress")], true, false)).toBe(true);
  // A running chat, a page from the log's start, or a page that holds an end or a turn start: as before.
  expect(pageAfterEndedTurn([rec(10, "background_task_update")], true, true)).toBe(false);
  expect(pageAfterEndedTurn([rec(10, "background_task_update")], false, false)).toBe(false);
  expect(pageAfterEndedTurn([rec(10, "tool_call"), rec(11, "turn_result", "mux")], true, false)).toBe(false);
  expect(pageAfterEndedTurn([rec(10, "user_message", "mux"), rec(11, "tool_call")], true, false)).toBe(false);
  // A steer is no turn start.
  expect(pageAfterEndedTurn([rec(10, "user_message", "mux", { steer: true })], true, false)).toBe(true);
});
