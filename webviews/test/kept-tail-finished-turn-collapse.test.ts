// l10n-allow-file: test fixture prompts and tool calls, not shipped UI.
//
// Clicking into another agent chat that just finished must draw its cached turn collapsed from the
// very first frame while `_acpmux/attach` (or the row store's first window) is in flight, rather
// than flashing expanded tool calls for ~1s and collapsing once `turn_result` arrives (c-a636674cdf).
import { afterEach, expect, test } from "bun:test";
import { AcpmuxDirectClient, type EventRecord, withKeptStoreTurnEnd } from "../src/agent-session/acpmux/direct";
import type { AcpmuxRow, AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import { rememberTail, forgetTail } from "../src/agent-session/acpmux/tailCache";
import { turnView, WORKED } from "../src/agent-session/acpmux/conversation/turns";
import { ChatSource, HOLD_ATTACH_CAPABILITY, resetChatRowsState } from "../src/agent-session/acpmux/rows/chatSource";
import { receiveChatRows, resetChatRowsReceiver } from "../src/agent-session/acpmux/rows/receiver";
import { syncLanes } from "./support/chatRowsFeed";

const START = Date.UTC(2026, 11, 11, 23, 0, 0);
const createdChatIds: string[] = [];
const madeSources: ChatSource[] = [];

afterEach(() => {
  for (const id of createdChatIds.splice(0)) forgetTail(id);
  for (const src of madeSources.splice(0)) src.dispose();
  resetChatRowsReceiver();
  resetChatRowsState();
});

const rec = (sessionId: string, seq: number, dir: string, kind: string, msg: Record<string, unknown>): EventRecord => ({
  sessionId,
  seq,
  at: START + seq * 1000,
  dir,
  kind,
  msg,
});

const toolUpdate = (sessionId: string, update: Record<string, unknown>) => ({
  method: "session/update",
  params: { sessionId, update },
});

function buildFinishedTurnEvents(sessionId: string, includeTurnStartedInTail: boolean) {
  const prompt = rec(sessionId, 1, "mux", "user_message", {
    text: "Fix the collapse flicker",
    promptId: "p-1",
  });
  const turnStarted = rec(sessionId, 2, "mux", "turn_started", {
    turnId: "t-1",
    promptId: "p-1",
  });
  const tool1Call = rec(
    sessionId,
    10,
    "in",
    "tool_call",
    toolUpdate(sessionId, {
      sessionUpdate: "tool_call",
      toolCallId: "call-1",
      title: "Read direct.ts",
      kind: "read",
      status: "in_progress",
      rawInput: { file_path: "direct.ts" },
    }),
  );
  const tool1Done = rec(
    sessionId,
    11,
    "in",
    "tool_call_update",
    toolUpdate(sessionId, {
      sessionUpdate: "tool_call_update",
      toolCallId: "call-1",
      status: "completed",
      content: [{ type: "content", content: { type: "text", text: "ok" } }],
    }),
  );
  const tool2Call = rec(
    sessionId,
    12,
    "in",
    "tool_call",
    toolUpdate(sessionId, {
      sessionUpdate: "tool_call",
      toolCallId: "call-2",
      title: "Run tests",
      kind: "execute",
      status: "in_progress",
      rawInput: { command: "bun test" },
    }),
  );
  const tool2Done = rec(
    sessionId,
    13,
    "in",
    "tool_call_update",
    toolUpdate(sessionId, {
      sessionUpdate: "tool_call_update",
      toolCallId: "call-2",
      status: "completed",
      content: [{ type: "content", content: { type: "text", text: "15 passed" } }],
    }),
  );
  const answer = rec(
    sessionId,
    14,
    "in",
    "agent_message_chunk",
    toolUpdate(sessionId, {
      sessionUpdate: "agent_message_chunk",
      messageId: "m-1",
      content: { type: "text", text: "Fixed and verified." },
    }),
  );
  const turnResult = rec(sessionId, 15, "mux", "turn_result", {
    turnId: "t-1",
    stopReason: "end_turn",
    status: "completed",
  });

  // Tail captured while the turn was still running (no `answer` / `turnResult` yet).
  // When `includeTurnStartedInTail` is false, simulates a >400-event turn whose `turn_started`
  // scrolled off `kept.events`, leaving `turnOpener` (the `user_message`) + recent tool calls.
  const keptEvents = includeTurnStartedInTail
    ? [prompt, turnStarted, tool1Call, tool1Done, tool2Call, tool2Done]
    : [tool1Call, tool1Done, tool2Call, tool2Done];
  const turnOpener = includeTurnStartedInTail ? undefined : prompt;
  const fullEvents = [prompt, turnStarted, tool1Call, tool1Done, tool2Call, tool2Done, answer, turnResult];
  return { prompt, keptEvents, turnOpener, fullEvents, answer, turnResult };
}

function drawnRows(snapshot: AcpmuxSnapshot): AcpmuxRow[] {
  return turnView(snapshot.rows, new Set(), {
    working: snapshot.isWorking || snapshot.tailMidTurn === true,
    agentFamily: snapshot.summary?.family,
  });
}

function visibleActivityRows(rows: readonly AcpmuxRow[]): AcpmuxRow[] {
  return rows.filter((row) => row.kind === "activity");
}

type DeferredAttach = {
  release: () => void;
  pushNotification: (method: string, params: Record<string, unknown>) => void;
  pushSessionsList?: () => void;
};

const OTHER_CHAT = "0190a000-0000-7000-8000-00000000aaaa";
const OTHER_SESSION = {
  sessionId: OTHER_CHAT,
  cwd: "/tmp/repo",
  title: "Active chat",
  harness: "claude",
  family: "claude",
  status: "idle",
  turnCount: 0,
  updatedAt: START,
  createdAt: START,
  lastSeq: 0,
};

function createControlledDaemon(opts: {
  sessionId: string;
  initialSessions: Record<string, unknown>[];
  attachResult: Record<string, unknown>;
  holdAttach: boolean;
  onAttachSent?: () => void;
}) {
  let socket: any;
  let pendingAttach: (() => void) | undefined;
  const factory = () => {
    socket = {
      readyState: 1,
      send(raw: string) {
        const message = JSON.parse(raw) as { id?: number; method: string; params?: Record<string, any> };
        if (message.id === undefined) return;
        const respond = (result: unknown) => {
          queueMicrotask(() =>
            socket.onmessage?.({
              data: JSON.stringify({ jsonrpc: "2.0", id: message.id, result }),
            }),
          );
        };
        if (message.method === "initialize") {
          respond({ protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } });
        } else if (message.method === "_acpmux/watch") {
          respond({ sessions: [OTHER_SESSION, ...opts.initialSessions] });
        } else if (message.method === "_acpmux/attach") {
          if (message.params?.sessionId === opts.sessionId) {
            opts.onAttachSent?.();
            if (opts.holdAttach) {
              pendingAttach = () => respond(opts.attachResult);
            } else {
              respond(opts.attachResult);
            }
          } else {
            respond({ session: OTHER_SESSION, lastSeq: 0, events: [], hasMore: false });
          }
        } else if (message.method === "_acpmux/events") {
          respond({ events: [], hasMore: false, lastSeq: opts.attachResult.lastSeq });
        } else {
          respond(null);
        }
      },
      close() {},
    };
    queueMicrotask(() => socket.onopen?.());
    return socket as WebSocket;
  };
  const control: DeferredAttach = {
    release() {
      const fn = pendingAttach;
      pendingAttach = undefined;
      fn?.();
    },
    pushNotification(method, params) {
      socket?.onmessage?.({ data: JSON.stringify({ jsonrpc: "2.0", method, params }) });
    },
  };
  return { factory, control };
}

const waitFor = async (ready: () => boolean, label: string, timeoutMs = 2_000) => {
  const deadline = Date.now() + timeoutMs;
  while (!ready()) {
    if (Date.now() > deadline) throw new Error(`timed out waiting for ${label}`);
    // Yield to macrotasks/microtasks so queued snapshots and RPC responses settle.
    await new Promise<void>((resolve) => setImmediate(resolve));
  }
};

test("kept tail missing runningTurnId (>400-event turn) stays folded from the first frame when chat just finished", async () => {
  const sessionId = "0190a000-0000-7000-8000-00000000c001";
  createdChatIds.push(sessionId);
  const { keptEvents, turnOpener, fullEvents } = buildFinishedTurnEvents(sessionId, false);
  const idleSession = {
    sessionId,
    cwd: "/tmp/repo",
    title: "Worker",
    harness: "claude",
    family: "claude",
    status: "idle",
    turnCount: 1,
    updatedAt: START + 15_000,
    createdAt: START,
    lastSeq: 15,
  };
  rememberTail(sessionId, {
    events: keptEvents,
    // Tail kept with no status (as restored/host tails do) so `tailMidTurn` carries the open turn.
    summary: { ...idleSession, status: undefined },
    turnOpener,
    historyExhausted: false,
    queue: [],
    configSeq: 0,
    usageFromSeq: 0,
  });

  const frames: { snapshot: AcpmuxSnapshot; drawn: AcpmuxRow[] }[] = [];
  const { factory, control } = createControlledDaemon({
    sessionId,
    initialSessions: [idleSession],
    attachResult: { session: idleSession, lastSeq: 15, events: fullEvents, hasMore: false },
    holdAttach: true,
  });

  const client = await AcpmuxDirectClient.connect(
    {
      protocolVersion: 1,
      transport: "acpmux-websocket",
      endpoint: "ws://127.0.0.1:1/",
      token: "t",
      sessionId: OTHER_CHAT,
    },
    (snap) => {
      if (snap.sessionId === sessionId && snap.rows.length > 0) {
        frames.push({ snapshot: snap, drawn: drawnRows(snap) });
      }
    },
    undefined,
    factory,
  );
  try {
    const selectPromise = client.select(sessionId);
    await waitFor(() => frames.length > 0, "pre-attach kept tail frame");

    // Pre-attach kept tail has painted before `_acpmux/attach` answers.
    expect(frames.length).toBeGreaterThan(0);
    const preAttach = frames.at(-1)!;
    expect(preAttach.snapshot.isWorking).toBe(false);
    expect(preAttach.snapshot.tailMidTurn).toBeUndefined();
    expect(preAttach.drawn.some((row) => row.kind === WORKED && row.foldOpen === false)).toBe(true);
    expect(visibleActivityRows(preAttach.drawn)).toEqual([]);

    // Release `_acpmux/attach` with the real final answer + `turn_result`.
    control.release();
    await selectPromise;
    await waitFor(
      () =>
        frames.at(-1)?.drawn.some((row) => row.kind === "assistant" && row.text?.includes("Fixed and verified.")) ===
        true,
      "post-attach final answer frame",
    );

    // No frame at any point expanded tool calls.
    for (const frame of frames) {
      expect(visibleActivityRows(frame.drawn)).toEqual([]);
    }
    const finalFrame = frames.at(-1)!;
    expect(finalFrame.drawn.some((row) => row.kind === WORKED && row.foldOpen === false)).toBe(true);
    expect(finalFrame.drawn.some((row) => row.kind === "assistant" && row.text?.includes("Fixed and verified."))).toBe(
      true,
    );
  } finally {
    client.close();
  }
});

test("unlisted kept tail whose session list arrives idle before attach stays folded without expanding tool calls", async () => {
  const sessionId = "0190a000-0000-7000-8000-00000000c002";
  createdChatIds.push(sessionId);
  const { keptEvents, turnOpener, fullEvents } = buildFinishedTurnEvents(sessionId, false);
  const idleSession = {
    sessionId,
    cwd: "/tmp/repo",
    title: "Worker 2",
    harness: "claude",
    family: "claude",
    status: "idle",
    turnCount: 1,
    updatedAt: START + 15_000,
    createdAt: START,
    lastSeq: 15,
  };
  rememberTail(sessionId, {
    events: keptEvents,
    // Tail kept with no status (as restored/host tails do) so `tailMidTurn` carries the open turn.
    summary: { ...idleSession, status: undefined },
    turnOpener,
    historyExhausted: false,
    queue: [],
    configSeq: 0,
    usageFromSeq: 0,
  });

  const frames: { snapshot: AcpmuxSnapshot; drawn: AcpmuxRow[] }[] = [];
  const { factory, control } = createControlledDaemon({
    sessionId,
    // Session is NOT in the initial watch list yet (`listed === undefined` at `drawKeptTail`).
    initialSessions: [],
    attachResult: { session: idleSession, lastSeq: 15, events: fullEvents, hasMore: false },
    holdAttach: true,
  });

  const client = await AcpmuxDirectClient.connect(
    {
      protocolVersion: 1,
      transport: "acpmux-websocket",
      endpoint: "ws://127.0.0.1:1/",
      token: "t",
      sessionId: OTHER_CHAT,
    },
    (snap) => {
      if (snap.sessionId === sessionId && snap.rows.length > 0) {
        frames.push({ snapshot: snap, drawn: drawnRows(snap) });
      }
    },
    undefined,
    factory,
  );
  try {
    const selectPromise = client.select(sessionId);
    await waitFor(() => frames.length > 0, "unlisted kept tail frame");

    // Pre-list frame draws under `tailMidTurn` (closed "Working for").
    expect(frames.length).toBeGreaterThan(0);
    expect(frames[0]!.snapshot.tailMidTurn).toBe(true);
    expect(visibleActivityRows(frames[0]!.drawn)).toEqual([]);

    // Now session list notification announces the chat is idle, while attach is STILL in flight.
    control.pushNotification("_acpmux/session_changed", { session: idleSession });
    await waitFor(() => frames.at(-1)?.snapshot.tailMidTurn === undefined, "pre-attach idle settlement frame");

    const settledPreAttach = frames.at(-1)!;
    expect(settledPreAttach.snapshot.tailMidTurn).toBeUndefined();
    expect(settledPreAttach.snapshot.isWorking).toBe(false);
    expect(settledPreAttach.drawn.some((row) => row.kind === WORKED && row.foldOpen === false)).toBe(true);
    expect(visibleActivityRows(settledPreAttach.drawn)).toEqual([]);

    // Now attach lands.
    control.release();
    await selectPromise;
    await waitFor(
      () =>
        frames.at(-1)?.drawn.some((row) => row.kind === "assistant" && row.text?.includes("Fixed and verified.")) ===
        true,
      "post-attach final answer frame",
    );

    for (const frame of frames) {
      expect(visibleActivityRows(frame.drawn)).toEqual([]);
    }
    expect(
      frames.at(-1)!.drawn.some((row) => row.kind === "assistant" && row.text?.includes("Fixed and verified.")),
    ).toBe(true);
  } finally {
    client.close();
  }
});

test("kept tail drawn while list still says running stays folded when session_changed reports idle before attach lands", async () => {
  const sessionId = "0190a000-0000-7000-8000-00000000c003";
  createdChatIds.push(sessionId);
  const { keptEvents, turnOpener, fullEvents } = buildFinishedTurnEvents(sessionId, false);
  const runningSession = {
    sessionId,
    cwd: "/tmp/repo",
    title: "Worker 3",
    harness: "claude",
    family: "claude",
    status: "running",
    turn: { turnId: "t-1", startedAt: START + 2000 },
    turnCount: 1,
    updatedAt: START + 13_000,
    createdAt: START,
    lastSeq: 13,
  };
  const idleSession = {
    ...runningSession,
    status: "idle",
    turn: null,
    updatedAt: START + 15_000,
    lastSeq: 15,
  };
  rememberTail(sessionId, {
    events: keptEvents,
    summary: runningSession,
    turnOpener,
    historyExhausted: false,
    queue: [],
    configSeq: 0,
    usageFromSeq: 0,
  });

  const frames: { snapshot: AcpmuxSnapshot; drawn: AcpmuxRow[] }[] = [];
  const { factory, control } = createControlledDaemon({
    sessionId,
    initialSessions: [runningSession],
    attachResult: { session: idleSession, lastSeq: 15, events: fullEvents, hasMore: false },
    holdAttach: true,
  });

  const client = await AcpmuxDirectClient.connect(
    {
      protocolVersion: 1,
      transport: "acpmux-websocket",
      endpoint: "ws://127.0.0.1:1/",
      token: "t",
      sessionId: OTHER_CHAT,
    },
    (snap) => {
      if (snap.sessionId === sessionId && snap.rows.length > 0) {
        frames.push({ snapshot: snap, drawn: drawnRows(snap) });
      }
    },
    undefined,
    factory,
  );
  try {
    const selectPromise = client.select(sessionId);
    await waitFor(() => frames.length > 0, "running kept tail frame");

    // Initially running (closed "Working for").
    expect(frames.length).toBeGreaterThan(0);
    expect(frames[0]!.snapshot.isWorking).toBe(true);
    expect(visibleActivityRows(frames[0]!.drawn)).toEqual([]);

    // `session_changed` reports idle while `_acpmux/attach` is still in flight.
    control.pushNotification("_acpmux/session_changed", { session: idleSession });
    await waitFor(() => frames.at(-1)?.snapshot.isWorking === false, "pre-attach host-ended frame");

    const afterIdleNotice = frames.at(-1)!;
    expect(afterIdleNotice.snapshot.isWorking).toBe(false);
    expect(afterIdleNotice.drawn.some((row) => row.kind === WORKED && row.foldOpen === false)).toBe(true);
    expect(visibleActivityRows(afterIdleNotice.drawn)).toEqual([]);

    control.release();
    await selectPromise;
    await waitFor(
      () =>
        frames.at(-1)?.drawn.some((row) => row.kind === "assistant" && row.text?.includes("Fixed and verified.")) ===
        true,
      "post-attach final answer frame",
    );

    for (const frame of frames) {
      expect(visibleActivityRows(frame.drawn)).toEqual([]);
    }
    expect(
      frames.at(-1)!.drawn.some((row) => row.kind === "assistant" && row.text?.includes("Fixed and verified.")),
    ).toBe(true);
  } finally {
    client.close();
  }
});

test("ChatSource.drawingKept and withKeptStoreTurnEnd keep a cached running window folded when opened idle", async () => {
  const lanes = syncLanes();
  const src = new ChatSource(
    async (method, params) => (method === "chat.rows.open" ? { sid: params.sid } : {}),
    {
      context: (sessionId) => ({ sessionId }),
      rows: () => {},
      fell: () => {},
    },
    () => "rows.1",
  );
  madeSources.push(src);

  const chat = "0190a000-0000-7000-8000-00000000c004";
  const caps = new Set([HOLD_ATTACH_CAPABILITY]);
  expect(await src.choose(chat, caps)).toBe(true);

  // Feed a running turn's window (prompt + completed tool call, no `turn_result` yet).
  receiveChatRows(
    {
      batch: 1,
      changes: [
        JSON.stringify({
          kind: "chatWindow",
          replaces: true,
          window: {
            sid: "rows.1",
            edition: 1,
            rows: [
              {
                id: 1,
                rev: 1,
                kind: "user",
                turn: 1,
                at: 1000,
                open: false,
                phase: "settled",
                body: { text: "Check logs", promptId: "p-store" },
                est: 1,
              },
              {
                id: 2,
                rev: 1,
                kind: "tool",
                turn: 1,
                group: 1,
                at: 1005,
                open: false,
                phase: "settled",
                body: { callId: "c-1", title: "Read logs", kind: "read", status: "completed" },
                est: 1,
              },
            ],
            apart: [],
            hasBefore: false,
            hasAfter: false,
            queue: { entries: [], count: 0 },
            folds: [],
          },
        }),
      ],
    },
    lanes,
  );
  expect(src.drawingKept(chat)).toBe(false);

  // Leave the chat (keeps the settled rows of the running turn), then come back after it finished.
  src.close();
  expect(src.drawKept(chat, caps)).toBe(true);
  expect(src.drawingKept(chat)).toBe(true);

  const keptRows = src.view(chat)!.rows;
  expect(keptRows.some((row) => row.kind === "turnSummary")).toBe(false);

  const endedRows = withKeptStoreTurnEnd(keptRows);
  expect(withKeptStoreTurnEnd(endedRows)).toBe(endedRows); // idempotent & cached
  expect(withKeptStoreTurnEnd(keptRows)).toBe(endedRows); // cached by reference
  const drawn = turnView(endedRows, new Set(), { working: false, agentFamily: "claude" });
  expect(drawn.some((row) => row.kind === WORKED && row.foldOpen === false)).toBe(true);
  expect(visibleActivityRows(drawn)).toEqual([]);
});
