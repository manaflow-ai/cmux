// Leo, 2026-11-30, on "Paused after an error: the agent showed no sign of work for 10m; acpmux end…":
// "I don't think we should do this, or at least we don't need to show this message". A turn acpmux
// ended because its agent stopped answering (`detail: "stalled"`, hub/stalled_turn.rs) draws as a stop
// acpmux forced: no error on the row, so no error card and nothing for the paused note to name.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import type { AcpmuxRow } from "./model";
import { queuePauseReason } from "./queuePause";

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

type Shown = { isWorking: boolean; rows?: AcpmuxRow[]; summary?: { title?: string } };

async function pane() {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const socket = new MockAcpmuxSocket(() => Promise.resolve());
  const daemon = socket as unknown as Daemon;
  const view = { shown: { isWorking: false } as Shown };
  const snapshots: Array<() => void> = [];
  const until = async (check: () => boolean) => {
    while (!check()) await new Promise<void>((resolve) => snapshots.push(resolve));
  };
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (snapshot) => {
      view.shown = snapshot as unknown as Shown;
      for (const wake of snapshots.splice(0)) wake();
    },
    undefined,
    () => socket as unknown as WebSocket,
  );
  await until(() => view.shown.summary !== undefined);
  const id = mockHost.sessionId!;
  let marks = 0;
  /// Waits until the pane drew everything sent so far: a title change sent last is in the snapshot.
  const settled = async () => {
    const title = `mark-${(marks += 1)}`;
    daemon.touch(id, { title });
    await until(() => view.shown.summary?.title === title);
  };
  /// A running turn with a reply streamed into it, as acpmux sends one (hub/turns.rs).
  const running = async (turnId: string) => {
    daemon.touch(id, { status: "running", turn: { turnId } });
    daemon.emit(id, { mux: "user_message", msg: { text: "Fix the retry", promptId: `p-${turnId}` } });
    daemon.emit(id, { mux: "turn_started", msg: { turnId, promptId: `p-${turnId}` } });
    daemon.emit(id, {
      update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "Done: the PR merged." } },
    });
    await until(() => view.shown.isWorking);
  };
  return { daemon, view, until, id, settled, running, close: () => client.close?.() };
}

const summaryOf = (shown: Shown, turnId: string) =>
  (shown.rows ?? []).find((row) => row.kind === "turnSummary" && row.turnId === turnId);

test("a stalled end draws as a forced stop with no error", async () => {
  const { daemon, view, id, settled, running, close } = await pane();
  try {
    await running("t-stalled");
    daemon.touch(id, { status: "running", turn: null });
    const error = "the agent showed no sign of work for 10m; acpmux ended the turn (stalledTurnEndMs)";
    daemon.emit(id, { mux: "turn_error", msg: { error, turnId: "t-stalled" } });
    daemon.emit(id, {
      mux: "turn_result",
      msg: {
        status: "failed",
        error,
        errorText: error,
        detail: "stalled",
        errorSource: "acpmux",
        stalledMs: 600_001,
        turnId: "t-stalled",
      },
    });
    await settled();
    const row = summaryOf(view.shown, "t-stalled");
    expect(row?.status).toBe("cancelled");
    expect(row?.error).toBeUndefined();
    expect(row?.stopForced).toBe(true);
    expect(queuePauseReason(view.shown.rows ?? [])).toBeUndefined();
  } finally {
    close();
  }
});

test("any other failure still shows its error", async () => {
  const { daemon, view, id, settled, running, close } = await pane();
  try {
    await running("t-failed");
    daemon.touch(id, { status: "running", turn: null });
    daemon.emit(id, {
      mux: "turn_result",
      msg: { status: "failed", error: "stream disconnected", errorText: "stream disconnected", turnId: "t-failed" },
    });
    await settled();
    const row = summaryOf(view.shown, "t-failed");
    expect(row?.status).toBe("failed");
    expect(queuePauseReason(view.shown.rows ?? [])).toBe("stream disconnected");
  } finally {
    close();
  }
});
