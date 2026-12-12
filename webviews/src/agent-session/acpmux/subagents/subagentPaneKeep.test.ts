import { expect, test } from "bun:test";
import { keptPaneSubagent, ownLogRetryDelay } from "./subagentPaneKeep";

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

test("a failed own-records read is read again, waiting longer each time up to 15 s", () => {
  expect([1, 2, 3, 4, 5, 6, 9].map(ownLogRetryDelay)).toEqual([1000, 2000, 4000, 8000, 15000, 15000, 15000]);
});
