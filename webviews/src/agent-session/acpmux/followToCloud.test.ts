// `cmux move` in a terminal: the tab that shows the chat goes on in its Cloud chat (followToCloud.ts).
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import { cloudChatOf, mayFollow, stillTheLastMove } from "./followToCloud";
import type { AcpmuxSnapshot } from "./model";

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const saved = (["window", "document"] as const).map((key) => [key, key in scope, scope[key]] as const);
beforeAll(() => {
  Object.assign(scope, { window: dom.window, document: dom.window.document });
});
afterAll(async () => {
  await settleReact();
  for (const [key, had, value] of saved)
    if (had) scope[key] = value;
    else delete scope[key];
  dom.window.close();
});

type Feed = {
  emit: (target: string, step: unknown, at?: number) => void;
  record: (target: string, step: unknown, at?: number) => void;
};
const moved = (shownIn: string) => ({
  mux: "in_cloud",
  msg: { chatId: "mv_1", threadId: "th_1", here: false, shownIn },
});

test("only a move that names the chat's Cloud chat is followed", () => {
  const of = (msg: Record<string, unknown>, kind = "in_cloud") => cloudChatOf({ dir: "mux", kind, msg });
  expect(of({ threadId: "th_1", here: false, shownIn: "c-1" })).toBe("c-1");
  expect(of({ threadId: "th_1", here: false })).toBeUndefined();
  expect(of({ here: true, shownIn: "c-1" })).toBeUndefined();
  expect(of({ shownIn: "c-1" }, "user_message")).toBeUndefined();
});

test("text or a file in the composer, or a place further up, keeps the tab where it is", () => {
  const empty = { text: " \n", attachments: [] };
  expect(mayFollow(undefined, undefined)).toBe(true);
  expect(mayFollow(empty, null)).toBe(true);
  expect(mayFollow({ text: "and then", attachments: [] }, null)).toBe(false);
  expect(mayFollow({ text: "", attachments: [{}] }, null)).toBe(false);
  expect(mayFollow(empty, { rowId: "user-9", offset: 0 })).toBe(false);
});

test("a log that cannot be read moves no tab", async () => {
  const at = { sessionId: "s-1", seq: 7 };
  expect(await stillTheLastMove(at, async () => ({ events: [] }))).toBe(true);
  expect(await stillTheLastMove(at, async () => ({ events: [{ seq: 8 }] }))).toBe(false);
  expect(await stillTheLastMove(at, async () => ({}))).toBe(false);
  expect(await stillTheLastMove(at, () => Promise.reject(new Error("closed")))).toBe(false);
});

test("a move is told once, live, and not for a chat opened after it", async () => {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const { forgetTail } = await import("./tailCache");
  const target = mockHost.sessionId!;
  forgetTail(target);
  const socket = new MockAcpmuxSocket(() => Promise.resolve());
  const feed = socket as unknown as Feed;
  feed.record(target, moved("earlier"));
  let shown: AcpmuxSnapshot | undefined;
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (snapshot) => {
      shown = snapshot;
    },
    undefined,
    () => socket as unknown as WebSocket,
  );
  const told: string[] = [];
  client.onMovedToCloud = (sessionId) => told.push(sessionId);
  const settle = async (check: () => boolean) => {
    for (let tries = 0; tries < 2_000 && !check(); tries += 1) await new Promise((next) => setTimeout(next, 0));
  };
  try {
    await settle(() => shown?.summary?.sessionId === target);
    feed.emit(target, moved("c-1"));
    await settle(() => told.length > 0);
    expect(told).toEqual(["c-1"]);
    // Taken late, with the way home already behind it: the chat is here, and so is its tab.
    feed.emit(target, moved("c-2"));
    feed.emit(target, { mux: "in_cloud", msg: { here: true } });
    // The next move is followed again, and only it.
    feed.emit(target, moved("c-3"));
    await settle(() => told.length > 1);
    expect(told).toEqual(["c-1", "c-3"]);
  } finally {
    client.close?.();
  }
});
