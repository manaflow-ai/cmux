// A queue paused after a failed turn runs nothing (Leo's live chat, 2026-10-21: "so many things
// wrong"): acpmux may still list the session as running from before the failure; only a turn that
// starts says it works. The paused note's error is queuePause.ts's.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import { turnView } from "./conversation/turns";
import type { MockAcpmuxSocket } from "./mock";
import type { AcpmuxSnapshot } from "./model";

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const saved = {
  window: "window" in scope,
  document: "document" in scope,
  values: { window: scope.window, document: scope.document },
};

beforeAll(() => {
  scope.window = dom.window;
  scope.document = dom.window.document;
});
afterAll(async () => {
  await settleReact();
  for (const key of ["window", "document"] as const)
    if (saved[key]) scope[key] = saved.values[key];
    else delete scope[key];
});

type Daemon = {
  emit: (target: string, step: unknown, at?: number) => void;
  touch: (target: string, fields: Record<string, unknown>, moved?: boolean) => void;
};

type Shown = Pick<AcpmuxSnapshot, "isWorking" | "rows" | "queue" | "summary">;

async function pane(setup?: (socket: MockAcpmuxSocket) => void) {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const socket = new MockAcpmuxSocket(() => Promise.resolve());
  setup?.(socket);
  const daemon = socket as unknown as Daemon;
  const view: { shown: Shown } = { shown: { isWorking: false, rows: [], queue: [] } };
  const snapshots: Array<() => void> = [];
  const until = async (check: () => boolean) => {
    while (!check()) await new Promise<void>((resolve) => snapshots.push(resolve));
  };
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (snapshot) => {
      view.shown = snapshot;
      for (const wake of snapshots.splice(0)) wake();
    },
    undefined,
    () => socket as unknown as WebSocket,
  );
  await until(() => view.shown.summary !== undefined);
  return { client, daemon, view, until, id: mockHost.sessionId!, close: () => client.close?.() };
}

test("a paused queue shows nothing running while acpmux still lists it running", async () => {
  const { daemon, view, until, id, close } = await pane();
  try {
    daemon.touch(id, { status: "running" });
    daemon.emit(id, { mux: "turn_started" });
    await until(() => view.shown.isWorking);
    daemon.emit(id, { mux: "turn_error", msg: { error: "stream disconnected", turnId: "t-1" } });
    daemon.emit(id, { mux: "queue_paused", msg: { turnId: "t-1", held: ["p-2"] } });
    daemon.emit(id, { mux: "turn_result", msg: { status: "failed", errorText: "stream disconnected", turnId: "t-1" } });
    // acpmux still lists the session as running, with its failed turn, when the pause reaches the pane.
    daemon.touch(id, { status: "running", queuePaused: true, turn: { turnId: "t-1" } });
    await until(() => view.shown.summary?.queuePaused === true);
    expect(view.shown.isWorking).toBe(false);
    // A turn that starts while the queue stays paused does work.
    daemon.emit(id, { mux: "turn_started" });
    await until(() => view.shown.isWorking);
    daemon.emit(id, { mux: "turn_result", msg: { status: "failed", errorText: "usage limit reached", turnId: "t-2" } });
    daemon.touch(id, { status: "ready", queuePaused: true });
    await until(() => !view.shown.isWorking);
  } finally {
    close();
  }
});

test("a turn sent now while the queue stays paused shows running", async () => {
  const { daemon, view, until, id, close } = await pane();
  try {
    daemon.emit(id, { mux: "queue_paused", msg: { turnId: "t-1", held: ["p-2"] } });
    daemon.emit(id, { mux: "turn_result", msg: { status: "failed", errorText: "stream disconnected", turnId: "t-1" } });
    daemon.touch(id, { status: "ready", queuePaused: true });
    await until(() => view.shown.summary?.queuePaused === true);
    expect(view.shown.isWorking).toBe(false);
    // Its turn's start is not in this page: acpmux's summary names the turn that runs.
    daemon.touch(id, { status: "running", queuePaused: true, turn: { turnId: "t-3" } });
    await until(() => view.shown.isWorking);
    // A summary naming no running turn is from before the failure.
    daemon.touch(id, { status: "running", queuePaused: true, turn: null });
    await until(() => !view.shown.isWorking);
  } finally {
    close();
  }
});

test("a follow-up waits in the queue while the failed turn remains visible through a rate hold", async () => {
  const promptId = "rate-held-follow-up";
  let resume: (() => void) | undefined;
  const { client, daemon, view, until, id, close } = await pane((socket) => {
    const send = socket.send.bind(socket);
    socket.send = (raw) => {
      if (JSON.parse(raw).method === "session/prompt") resume = () => send(raw);
      else send(raw);
    };
  });
  try {
    const turnId = "rate-limited-turn";
    const error = "Rate limit reached";
    const partial = "I have confirmed the first part of the result.";
    daemon.emit(id, { mux: "user_message", msg: { text: "Check the result", promptId: "before-rate-hold" } });
    daemon.emit(id, { mux: "turn_started", msg: { turnId } });
    daemon.emit(id, { update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: partial } } });
    daemon.emit(id, { mux: "turn_result", msg: { status: "failed", errorText: error, turnId } });
    // An idle summary has settled the old turn before an in-flight "running" summary arrives.
    const deadline = Date.now() + 60_000;
    daemon.touch(id, { status: "idle", turn: null, rateLimitedUntil: deadline });
    await until(() => view.shown.summary?.status === "idle");
    daemon.touch(id, { status: "running", turn: null, rateLimitedUntil: deadline });
    await until(() => view.shown.summary?.status === "running");
    expect(view.shown.summary?.rateLimitedUntil).toBe(deadline);
    expect(view.shown.isWorking).toBe(false);

    const expectFailedTurn = () => {
      expect(view.shown.isWorking).toBe(false);
      const visible = turnView(view.shown.rows, new Set(), { working: view.shown.isWorking });
      expect(visible.some((row) => row.kind === "assistant" && row.text === partial)).toBe(true);
      expect(visible.some((row) => row.kind === "turnSummary" && row.status === "failed" && row.error === error)).toBe(
        true,
      );
      expect(visible.some((row) => row.kind === "user" && row.text === "continue")).toBe(false);
    };

    const sending = client.send("continue", [], promptId);
    await until(() => view.shown.queue.some((entry) => entry.id === promptId && entry.sending === true));
    expectFailedTurn();
    daemon.emit(id, { mux: "queued", msg: { promptId, text: "continue" } });
    await until(() => view.shown.queue.some((entry) => entry.id === promptId && entry.sending !== true));
    expectFailedTurn();

    daemon.touch(id, { status: "idle", turn: null, rateLimitedUntil: null });
    daemon.emit(id, { mux: "dequeued", msg: { promptId } });
    expect(resume).toBeDefined();
    resume?.();
    await sending;
    await until(() => !view.shown.queue.some((entry) => entry.id === promptId));
    expect(view.shown.summary?.rateLimitedUntil).toBeUndefined();
    expect(view.shown.rows.some((row) => row.kind === "user" && row.text === "continue")).toBe(true);
  } finally {
    close();
  }
});
