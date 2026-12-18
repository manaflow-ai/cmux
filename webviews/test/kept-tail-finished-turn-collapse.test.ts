// l10n-allow-file: test fixture prompts and tool calls, not shipped UI.
//
// Clicking into another agent chat that just finished must draw its cached turn collapsed from the
// very first frame while `_acpmux/attach` (or the row store's first window) is in flight, rather
// than flashing expanded tool calls for ~1s and collapsing once `turn_result` arrives (c-a636674cdf).
import { afterEach, expect, test } from "bun:test";
import { AcpmuxDirectClient, type EventRecord } from "../src/agent-session/acpmux/direct";
import { setNativeHost } from "../src/agent-session/acpmux/native";
import type { AcpmuxRow, AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import { rememberTail, forgetTail } from "../src/agent-session/acpmux/tailCache";
import { turnView, WORKED } from "../src/agent-session/acpmux/conversation/turns";
import { HOLD_ATTACH_CAPABILITY, resetChatRowsState } from "../src/agent-session/acpmux/rows/chatSource";
import { receiveChatRows, resetChatRowsReceiver } from "../src/agent-session/acpmux/rows/receiver";
import { syncLanes } from "./support/chatRowsFeed";

const START = Date.UTC(2026, 11, 11, 23, 0, 0);
const createdChatIds: string[] = [];

afterEach(() => {
  for (const id of createdChatIds.splice(0)) forgetTail(id);
  setNativeHost(undefined);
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
  store?: boolean;
  onAttachSent?: () => void;
}) {
  let socket: any;
  let pendingAttach: (() => void) | undefined;
  const factory = () => {
    socket = {
      readyState: 1,
      send(raw: string) {
        const message = JSON.parse(raw) as {
          id?: number;
          method: string;
          params?: Record<string, any>;
        };
        if (message.id === undefined) return;
        const respond = (result: unknown) => {
          queueMicrotask(() =>
            socket.onmessage?.({
              data: JSON.stringify({ jsonrpc: "2.0", id: message.id, result }),
            }),
          );
        };
        if (message.method === "initialize") {
          const capabilities = opts.store ? [HOLD_ATTACH_CAPABILITY] : [];
          respond({
            protocolVersion: 1,
            _meta: { acpmux: { origin: "local", extensions: [], operations: [], capabilities } },
          });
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
            respond({
              session: OTHER_SESSION,
              lastSeq: 0,
              events: [],
              hasMore: false,
              hold: message.params?.hold,
            });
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

test("unlisted kept tail keeps current activity visible, then folds it when idle arrives", async () => {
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

    // The pre-list frame is still current even though `tailMidTurn` draws its working header.
    expect(frames.length).toBeGreaterThan(0);
    expect(frames[0]!.snapshot.tailMidTurn).toBe(true);
    expect(visibleActivityRows(frames[0]!.drawn).length).toBeGreaterThan(0);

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

    const settledIndex = frames.indexOf(settledPreAttach);
    for (const frame of frames.slice(settledIndex)) {
      expect(visibleActivityRows(frame.drawn)).toEqual([]);
    }
    expect(
      frames.at(-1)!.drawn.some((row) => row.kind === "assistant" && row.text?.includes("Fixed and verified.")),
    ).toBe(true);
  } finally {
    client.close();
  }
});

test("kept tail drawn while running keeps activity visible until session_changed reports idle", async () => {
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

    // Initially running: current activity stays visible under the working header.
    expect(frames.length).toBeGreaterThan(0);
    expect(frames[0]!.snapshot.isWorking).toBe(true);
    expect(visibleActivityRows(frames[0]!.drawn).length).toBeGreaterThan(0);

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

    const settledIndex = frames.indexOf(afterIdleNotice);
    for (const frame of frames.slice(settledIndex)) {
      expect(visibleActivityRows(frame.drawn)).toEqual([]);
    }
    expect(
      frames.at(-1)!.drawn.some((row) => row.kind === "assistant" && row.text?.includes("Fixed and verified.")),
    ).toBe(true);
  } finally {
    client.close();
  }
});

for (const state of [
  { status: "failed", turn: null },
  { status: "waiting", turn: null },
  { status: "idle", turn: null, queuePaused: true },
  { status: "idle", turn: null, watching: "claude" },
  { status: "idle", turn: { turnId: "t-1" } },
]) {
  test(`a kept tail does not invent a completed turn for ${JSON.stringify(state)}`, async () => {
    const sessionId = "0190a000-0000-7000-8000-00000000c005";
    createdChatIds.push(sessionId);
    const { keptEvents, turnOpener, fullEvents } = buildFinishedTurnEvents(sessionId, false);
    const session = { ...OTHER_SESSION, sessionId, ...state, turnCount: 1, lastSeq: 13 };
    rememberTail(sessionId, {
      events: keptEvents,
      summary: undefined,
      turnOpener,
      historyExhausted: false,
      queue: [],
      configSeq: 0,
      usageFromSeq: 0,
    });
    const { factory, control } = createControlledDaemon({
      sessionId,
      initialSessions: [session],
      attachResult: { session, lastSeq: 13, events: fullEvents.slice(0, -2), hasMore: false },
      holdAttach: true,
    });
    const frames: AcpmuxSnapshot[] = [];
    const client = await AcpmuxDirectClient.connect(
      {
        protocolVersion: 1,
        transport: "acpmux-websocket",
        endpoint: "ws://127.0.0.1:1/",
        token: "t",
        sessionId: OTHER_CHAT,
      },
      (snapshot) => {
        if (snapshot.sessionId === sessionId && snapshot.rows.length) frames.push(snapshot);
      },
      undefined,
      factory,
    );
    try {
      const selection = client.select(sessionId);
      await waitFor(() => frames.length > 0, "kept tail before attach");
      expect(frames.some((frame) => frame.rows.some((row) => row.kind === "turnSummary"))).toBe(false);
      control.release();
      await selection;
    } finally {
      client.close();
    }
  });
}

for (const truncated of [false, true]) {
  test(`kept store stays folded through a replacement before turn_result (truncated: ${truncated})`, async () => {
    const sessionId = "0190a000-0000-7000-8000-00000000c004";
    createdChatIds.push(sessionId);
    const session = { ...OTHER_SESSION, sessionId, turnCount: 1, lastSeq: 15, turn: null };
    const running = { ...session, status: "running", lastSeq: 13, turn: { turnId: "t-1" } };
    const attachResult = { session: running as Record<string, unknown>, lastSeq: 13, hold: true };
    const { factory, control } = createControlledDaemon({
      sessionId,
      initialSessions: [running],
      attachResult,
      holdAttach: false,
      store: true,
    });
    const sids = new Map<string, string>();
    setNativeHost(async (method, params) => {
      if (method !== "chat.rows.open") return null;
      sids.set(String(params.chat), String(params.sid));
      return { sid: params.sid };
    });
    const frames: AcpmuxSnapshot[] = [];
    const client = await AcpmuxDirectClient.connect(
      {
        protocolVersion: 1,
        transport: "acpmux-websocket",
        endpoint: "ws://127.0.0.1:1/",
        token: "t",
        sessionId: OTHER_CHAT,
      },
      (snapshot) => {
        if (snapshot.sessionId === sessionId && snapshot.rows.length) frames.push(snapshot);
      },
      undefined,
      factory,
    );
    const lanes = syncLanes();
    let batch = 0;
    const feed = (chat: string, rows: unknown[]) => {
      const window = {
        sid: sids.get(chat),
        edition: ++batch,
        rows,
        apart: [],
        hasBefore: truncated,
        hasAfter: false,
        queue: { entries: [], count: 0 },
        folds: [],
      };
      receiveChatRows({ batch, changes: [JSON.stringify({ kind: "chatWindow", replaces: true, window })] }, lanes);
    };
    const common = { rev: 1, turn: 1, open: false, phase: "settled", est: 1 };
    const prompt = {
      ...common,
      id: 1,
      kind: "user",
      at: 1000,
      body: { text: "Check logs", promptId: "p-store" },
    };
    const tools = Array.from({ length: 64 }, (_, index) => ({
      ...common,
      id: index + 3,
      kind: "tool",
      group: 2,
      at: 1005 + index,
      body: { callId: `call-${index}`, title: "Read logs", kind: "read", status: "completed" },
    }));
    const rows = truncated ? tools : [prompt, ...tools];
    const result = {
      ...common,
      id: 67,
      kind: "notice",
      group: 2,
      at: 1069,
      body: { notice: "turn_result", status: "completed" },
    };
    try {
      await waitFor(() => sids.has(OTHER_CHAT), "initial store open");
      feed(OTHER_CHAT, []);
      await client.select(sessionId);
      feed(sessionId, rows.slice(0, -1));
      await waitFor(() => frames.length > 0, "window to cache");
      await client.select(OTHER_CHAT);
      feed(OTHER_CHAT, []);
      attachResult.session = session;
      attachResult.lastSeq = 15;
      control.pushNotification("_acpmux/session_changed", { session });
      frames.length = 0;
      await client.select(sessionId);
      expect(frames.length).toBeGreaterThan(0);
      feed(sessionId, rows);
      await waitFor(() => frames.at(-1)?.rows.some((row) => row.id === "row-66") === true, "replacement window");
      feed(sessionId, [...rows, result]);
      await waitFor(() => frames.at(-1)?.rows.some((row) => row.id === "row-67") === true, "real result");
      for (const frame of frames) {
        const drawn = drawnRows(frame);
        expect(visibleActivityRows(drawn)).toHaveLength(0);
        expect(drawn.filter((row) => row.kind === WORKED && !row.foldOpen)).toHaveLength(1);
        expect(frame.rows.filter((row) => row.kind === "turnSummary")).toHaveLength(1);
      }
      const last = frames.at(-1)!;
      const fold = drawnRows(last).find((row) => row.kind === WORKED)!;
      const opened = turnView(last.rows, new Set([fold.id]), { agentFamily: "claude" });
      expect(visibleActivityRows(opened).length).toBeGreaterThan(0);
    } finally {
      client.close();
    }
  });
}
