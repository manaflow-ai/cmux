import { expect, test } from "bun:test";
import { newTabPageShown, type NewTabPageInputs } from "./pageShown";

const chat: NewTabPageInputs = {
  hasNewTab: true,
  hasSandboxView: false,
  sandboxDraftMoved: false,
  leftCloudPage: false,
  startedFromPage: false,
  selectionPending: false,
  sessionId: "chat-1",
  rowCount: 2,
  chatViewShown: true,
  shownSwitch: false,
  handshaken: true,
  hostError: false,
};

test("an empty New Tab pane draws the page", () => {
  expect(newTabPageShown({ ...chat, sessionId: undefined, rowCount: 0, chatViewShown: false })).toBe(true);
});

test("a chat with rows draws the chat view", () => {
  expect(newTabPageShown(chat)).toBe(false);
});

test("a chat moving to another model family stays the chat view while the switch blanks its session", () => {
  // applySwitch: a shown intent not yet attached publishes no session and no rows.
  const switching = { ...chat, sessionId: undefined, rowCount: 0, shownSwitch: true };
  expect(newTabPageShown(switching)).toBe(false);
  // And so does an empty chat (no rows before the pick).
  expect(newTabPageShown({ ...switching, rowCount: 0 })).toBe(false);
});

test("a switch picked on the New Tab page itself keeps the page", () => {
  expect(newTabPageShown({ ...chat, sessionId: undefined, rowCount: 0, chatViewShown: false, shownSwitch: true })).toBe(
    true,
  );
});

test("a start from the page keeps the page until accepted", () => {
  expect(newTabPageShown({ ...chat, startedFromPage: true })).toBe(true);
});

test("a host error before the handshake draws the chat view's error card", () => {
  expect(
    newTabPageShown({
      ...chat,
      sessionId: undefined,
      rowCount: 0,
      chatViewShown: false,
      handshaken: false,
      hostError: true,
    }),
  ).toBe(false);
});
