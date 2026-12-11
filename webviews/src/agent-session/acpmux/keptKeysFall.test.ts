// l10n-allow-file: test fixture replies, not shipped UI.
// A chat drawn from the row store that falls to v1 while shown (rows/chatSource.ts `fell`: the host's sub
// ended, `chat.rows.limit`) is picked again and read by v1's attach, whose rows carry other ids than the
// store's (`row-<id>`, rows/adapter.ts). Each row the attach draws showing what a store row showed keeps that
// row's key (rows/keptKeys.ts), so the pane keeps every node: Leo's NIGHTLY logged `transcript-replace`
// cause `select` and then the rows built again, 9 of them remounted (Leo, 2026-12-01: "Why are you
// re-rendering so much stuff? Like, why are you tearing it down unnecessarily?").
import { afterAll, afterEach, beforeAll, beforeEach, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import { rowFrameKey, type AcpmuxRow } from "./model";
import { KeptRowKeys } from "./rows/keptKeys";
import { listenForChatRows, resetChatRowsReceiver } from "./rows/receiver";
import type { Lanes } from "./schedule";

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const had = { window: "window" in scope, document: "document" in scope };
const saved = { window: scope.window, document: scope.document };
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
    if (had[key]) scope[key] = saved[key];
    else delete scope[key];
});
beforeEach(() => {
  const slice = { timeLeft: () => Number.POSITIVE_INFINITY, shouldYield: () => false };
  const lanes: Lanes = {
    frame: (_key, fn) => void fn(slice),
    idle: (_key, fn) => void fn(slice),
    inputPending: () => false,
    yield: () => Promise.resolve(),
    flush: () => {},
    dispose: () => {},
  };
  listenForChatRows(lanes);
});
afterEach(async () => {
  resetChatRowsReceiver();
  (await import("./rows/chatSource")).resetChatRowsState();
});

const settle = async (done: () => boolean) => {
  // timeout: a mock daemon and host answer in microtasks; past 2 s a wait names what it waited on, not a hang.
  const deadline = performance.now() + 2_000;
  while (!done()) {
    if (performance.now() > deadline) throw new Error(`timed out waiting for ${done.toString()}`);
    await new Promise((resolve) => setTimeout(resolve, 0));
  }
};

const REPLIES = Array.from({ length: 6 }, (_, n) => `Reply ${n + 1}: the uploader retries with backoff.`);
const START = Date.UTC(2026, 11, 1, 6, 0, 0);

/// The store's first window for sid `sid`: the six replies as text rows 1 to 6.
function storeWindow(sid: string): string {
  return JSON.stringify({
    kind: "chatWindow",
    replaces: true,
    window: {
      sid,
      cursor: REPLIES.length,
      edition: 1,
      rows: REPLIES.map((text, n) => ({
        id: n + 1,
        rev: 1,
        kind: "text",
        at: START / 1000 + n,
        open: false,
        body: { text },
      })),
      hasBefore: false,
      hasAfter: false,
    },
  });
}

/// v1's log of the same chat: each reply after its prompt, as acpmux records them.
function v1Log(sessionId: string) {
  return REPLIES.flatMap((text, n) => [
    {
      sessionId,
      seq: n * 2 + 1,
      at: START + n * 2000,
      dir: "mux",
      kind: "user_message",
      msg: { method: "_acpmux/user_message", params: { sessionId, text: `question ${n + 1}` } },
    },
    {
      sessionId,
      seq: n * 2 + 2,
      at: START + n * 2000 + 1000,
      dir: "in",
      kind: "agent_message_chunk",
      msg: {
        method: "session/update",
        params: { sessionId, update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text } } },
      },
    },
  ]);
}

type Hooks = { answer: (method: string, params: any) => Promise<unknown> };

test("a chat that falls from the store to v1 while shown keeps each reply's key", async () => {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const { mockSessions } = await import("./mockFixture");
  const { setNativeHost } = await import("./native");
  (await import("./rows/chatSource")).resetChatRowsState("on");
  const a = mockSessions[0]!.sessionId;
  const sids = new Map<string, string>();
  setNativeHost(async (method, params) => {
    if (method !== "chat.rows.open") return null;
    sids.set(String(params.chat), String(params.sid));
    return { sid: params.sid };
  });
  class Held extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const hooks = this as unknown as Hooks;
      const answer = hooks.answer.bind(this);
      hooks.answer = async (method, params) => {
        if (method !== "_acpmux/attach" || params.sessionId !== a) return answer(method, params);
        const page = (await answer(method, { sessionId: params.sessionId })) as any;
        if (params.hold === true)
          return { session: page.session, lastSeq: page.lastSeq, presence: {}, readThrough: null, hold: true };
        const events = v1Log(a);
        return { session: page.session, events, hasMore: false, lastSeq: events.at(-1)!.seq };
      };
    }
  }
  let rows: readonly AcpmuxRow[] = [];
  const client = await AcpmuxDirectClient.connect(
    { ...mockHost, sessionId: a },
    (snapshot) => {
      rows = snapshot.rows;
    },
    undefined,
    () => new Held() as unknown as WebSocket,
  );
  const direct = client as any;
  try {
    await settle(() => sids.has(a));
    (globalThis as { cmuxChatRows?: { receive(event: unknown): void } }).cmuxChatRows!.receive({
      batch: 1,
      changes: [storeWindow(sids.get(a)!)],
    });
    await settle(() => rows.some((row) => row.id === "row-6"));
    const replyKeys = (shown: readonly AcpmuxRow[]) =>
      new Map(shown.filter((row) => row.kind === "assistant").map((row) => [row.text, rowFrameKey(row)]));
    const before = replyKeys(rows);
    expect([...before.values()]).toEqual(REPLIES.map((_, n) => `row-${n + 1}`));
    // The host's sub for the chat ends: it falls to v1, is picked again, and v1's attach draws it.
    direct.chatRows.onFall({ sid: sids.get(a), code: "chat.rows.limit" });
    await settle(
      () => rows.some((row) => row.kind === "user") && rows.filter((row) => row.kind === "assistant").length >= 6,
    );
    const after = replyKeys(rows);
    for (const text of REPLIES) expect(after.get(text)).toBe(before.get(text));
  } finally {
    client.close?.();
    resetChatRowsReceiver();
  }
});

test("kept keys: one a row, never one a row of the frame owns, and gone with the chat", () => {
  const row = (id: string, text: string, kind = "assistant"): AcpmuxRow => ({ id, version: 1, at: 0, kind, text });
  const keys = new KeptRowKeys();
  const store = [row("row-1", "a"), row("row-2", "b"), row("row-3", "b")];
  expect(keys.draw("chat", store)).toBe(store);
  // v1's rows: the same words under other ids, and a new one whose own key a store row had.
  const v1 = [row("assistant-1", "a"), row("assistant-2", "b"), row("assistant-3", "b"), row("row-1", "new")];
  const drawn = keys.draw("chat", v1, store);
  expect(drawn.map(rowFrameKey)).toEqual(["assistant-1", "row-2", "row-3", "row-1"]);
  // The next frame of the same rows hands back the same objects.
  const again = keys.draw("chat", v1);
  expect(again.map(rowFrameKey)).toEqual(drawn.map(rowFrameKey));
  expect(again[1]).toBe(drawn[1]);
  // Another chat draws its own keys.
  expect(keys.draw("other", v1)).toBe(v1);
});
