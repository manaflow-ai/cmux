import { expect, test } from "bun:test";
import { keptPaneSubagent, ownLogRetryDelay, paneSubagentShowsUnder } from "./subagentPaneKeep";

const CHAT = "chat-1";

test("the link goes away: the pane keeps waiting on its subagent", () => {
  expect(keptPaneSubagent("a1", CHAT, undefined)).toBe("a1");
});

test("its chat comes back: the pane shows its subagent again, not the chat", () => {
  expect(keptPaneSubagent("a1", CHAT, CHAT)).toBe("a1");
});

test("the first chat a pane's subagent shows under keeps it", () => {
  expect(keptPaneSubagent("a1", undefined, CHAT)).toBe("a1");
});

test("another chat: the reader moved, the pane shows that chat", () => {
  expect(keptPaneSubagent("a1", CHAT, "chat-2")).toBeUndefined();
});

test("a pane showing its chat keeps showing it", () => {
  expect(keptPaneSubagent(undefined, CHAT, CHAT)).toBeUndefined();
  expect(keptPaneSubagent(undefined, CHAT, undefined)).toBeUndefined();
});

// Leo, 2026-12-13: "and subagent buttons still arent opening to actual subagents' transcripts". A
// spare page adopted for a subagent's pane takes the reveal before it switches, while it may still
// show another chat (direct.ts falls back to the first listed one): the subagent must neither show
// under that chat nor be dropped when the page reaches its own.
test("a pane opened for a chat's subagent never shows it under another chat the page showed first", () => {
  expect(paneSubagentShowsUnder(CHAT, "spare-fallback")).toBe(false);
  expect(paneSubagentShowsUnder(CHAT, CHAT)).toBe(true);
  // A reveal that named no chat: the first chat it shows under stands in, as before.
  expect(paneSubagentShowsUnder(undefined, "chat-2")).toBe(true);
});

test("a subagent not shown yet waits through the chats the page passes on the way to its own", () => {
  // The page walks spare-fallback -> none -> another listed chat -> its own: the request survives each step.
  let requested: string | undefined = "a1";
  for (const next of [undefined, "chat-2", CHAT]) requested = keptPaneSubagent(requested, CHAT, next, true);
  expect(requested).toBe("a1");
  expect(paneSubagentShowsUnder(CHAT, CHAT)).toBe(true);
});

test("a subagent already shown under its chat still yields when the reader moves to another chat", () => {
  expect(keptPaneSubagent("a1", CHAT, "chat-2", false)).toBeUndefined();
});

test("a failed own-records read is read again, waiting longer each time up to 15 s", () => {
  expect([1, 2, 3, 4, 5, 6, 9].map(ownLogRetryDelay)).toEqual([1000, 2000, 4000, 8000, 15000, 15000, 15000]);
});
