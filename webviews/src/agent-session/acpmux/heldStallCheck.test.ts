// A chat drawn from the row store is attached with the hold, which streams no transcript record
// (rows/holdKinds.ts): its rows come from the host's `chat.rows.*` sub. The stall check (direct.ts
// `checkStall`) compares acpmux's next transcript record with the pane's `lastSeq`, which a hold
// never moves, so while a turn wrote anything every quiet check, page show and slow send read as a
// stalled stream and reconnected, rebuilding the whole chat (Leo, 2026-11-30: "this fucking thing keeps
// bouncing fucking reloading the entire fucking stack ovf messages above keeps reloading keep
// re-rendering"). A v1 chat, which streams its records, still reconnects on a real stall.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import { importWithDom } from "../../../test/support/importWithDom";

// Loaded with a document in place, since this file installs its DOM in beforeAll (import-order-lint).
const { resetChatRowsReceiver } = await importWithDom(() => import("./rows/receiver"));

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const had = { window: "window" in scope, document: "document" in scope };
const before = { window: scope.window, document: scope.document };
beforeAll(() => {
  scope.window = dom.window;
  scope.document = dom.window.document;
  scope.cmuxAcpmuxMockCapabilities = ["attach-hold-v1"];
});
afterAll(async () => {
  delete scope.cmuxAcpmuxMockCapabilities;
  (await import("./native")).setNativeHost(undefined);
  await settleReact();
  for (const key of ["window", "document"] as const)
    if (had[key]) scope[key] = before[key];
    else delete scope[key];
});

const settle = async (done: () => boolean) => {
  // timeout: a mock daemon and host answer in microtasks; past 2 s a wait names what it waited on, not a hang.
  const deadline = performance.now() + 2_000;
  while (!done()) {
    if (performance.now() > deadline) throw new Error(`timed out waiting for ${done.toString()}`);
    await new Promise((resolve) => setTimeout(resolve, 0));
  }
};
const turns = async (count = 20) => {
  for (let n = 0; n < count; n++) await new Promise((resolve) => setTimeout(resolve, 0));
};

type Hooks = { answer: (method: string, params: any) => Promise<unknown> };

/// The pane on chat `a`, on the store (`held`) or on v1, against a daemon whose journal holds a
/// transcript record past anything the pane read, written a minute ago, as a working turn's are.
async function paneWithNewerRecord(held: boolean) {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const { mockSessions } = await import("./mockFixture");
  const { setNativeHost } = await import("./native");
  (await import("./rows/chatSource")).resetChatRowsState(held ? "on" : undefined);
  const a = mockSessions[0]!.sessionId;
  const asked: { method: string; params: any }[] = [];
  setNativeHost(async (method, params) => {
    if (method !== "chat.rows.open") return null;
    // On v1 the host has no store: the switch is refused and the chat attaches as v1.
    if (!held) throw Object.assign(new Error("no store"), { code: "chat.rows.unavailable" });
    return { sid: params.sid };
  });
  let sockets = 0;
  class Daemon extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      sockets += 1;
      const hooks = this as unknown as Hooks;
      const answer = hooks.answer.bind(this);
      hooks.answer = async (method, params) => {
        asked.push({ method, params });
        // The stall check's one-record read: acpmux has a newer transcript record, a minute old.
        if (method === "_acpmux/events" && params?.limit === 1 && params?.inOrder === true)
          return {
            events: [
              { seq: Number(params.afterSeq) + 7, sessionId: a, kind: "agent_message_chunk", at: Date.now() - 60_000 },
            ],
          };
        if (method !== "_acpmux/attach" || params.hold !== true) return answer(method, params);
        const page = (await answer(method, { sessionId: params.sessionId })) as any;
        return { session: page.session, lastSeq: page.lastSeq, presence: {}, readThrough: null, hold: true };
      };
    }
  }
  const client = (await AcpmuxDirectClient.connect(
    { ...mockHost, sessionId: a },
    () => {},
    undefined,
    () => new Daemon() as unknown as WebSocket,
  )) as any;
  await settle(() => asked.some((ask) => ask.method === "_acpmux/attach" && ask.params.sessionId === a));
  await settle(() => client.attachedGeneration === client.selectionGeneration && client.hasConnected);
  await turns();
  const stallReads = () => asked.filter((ask) => ask.method === "_acpmux/events" && ask.params?.limit === 1).length;
  return { a, client, sockets: () => sockets, stallReads };
}

/// The chat works and has sent the pane nothing for longer than the quiet watch waits.
function quietWorkingChat(client: any): void {
  client.turnOpen = true;
  client.chatEventAt = Date.now() - 10 * 60_000;
  client.quietChecks = 0;
}

test("a working chat on the row store keeps its connection through quiet checks and page shows", async () => {
  const run = await paneWithNewerRecord(true);
  try {
    expect(run.client.chatRows.holds(run.a)).toBe(true);
    const socket = run.client.socket;
    for (let check = 0; check < 3; check++) {
      quietWorkingChat(run.client);
      run.client.quietCheck();
      await turns();
      run.client.checkStall(run.a, "wake");
      await turns();
    }
    // No reconnect, so no rebuild of the chat: the same socket, and no second one opened.
    expect(run.client.socket).toBe(socket);
    expect(run.sockets()).toBe(1);
    expect(run.stallReads()).toBe(0);
  } finally {
    run.client.close?.();
    resetChatRowsReceiver();
  }
});

test("a working v1 chat whose acpmux holds a record it never streamed still reconnects", async () => {
  const run = await paneWithNewerRecord(false);
  try {
    expect(run.client.chatRows.holds(run.a)).toBe(false);
    const socket = run.client.socket;
    quietWorkingChat(run.client);
    run.client.quietCheck();
    await settle(() => run.client.socket !== socket || run.client.endedSocket === socket);
    expect(run.stallReads()).toBe(1);
  } finally {
    run.client.close?.();
    resetChatRowsReceiver();
  }
});
