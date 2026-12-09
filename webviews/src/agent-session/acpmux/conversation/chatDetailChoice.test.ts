// Each chat's place on the detail ladder (chatDetail.ts), kept per chat with a default setting. The
// two old per-chat maps (Presentation and Transcript View) still read, so no one loses a choice;
// writes go to the new map and the new setting `agentPane.display.detail`.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { chatDisplayValues, resetChatDisplayForTests, setChatDisplay } from "../chatDisplay";
import {
  chatDetailOf,
  hasOwnChatDetail,
  makeChatDetailDefault,
  resetChatDetails,
  setChatDetail,
  toggleVerbose,
} from "./chatDetailChoice";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let savedStorage: unknown;

beforeAll(() => {
  dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
  savedStorage = scope.localStorage;
  scope.localStorage = dom.window.localStorage;
});

afterAll(() => {
  dom.window.close();
  if (savedStorage === undefined) delete scope.localStorage;
  else scope.localStorage = savedStorage;
});

afterEach(() => {
  resetChatDetails();
  localStorage.clear();
  resetChatDisplayForTests();
});

test("a chat's old Presentation and Transcript View choices read as its level", () => {
  localStorage.setItem("cmux.acpmux.presentation", JSON.stringify({ a: "messages", c: "transcript" }));
  localStorage.setItem("cmux.acpmux.transcriptView", JSON.stringify({ a: "verbose", b: "thinking" }));
  expect(chatDetailOf("a")).toBe("messages");
  expect(chatDetailOf("b")).toBe("thinking");
  expect(chatDetailOf("c")).toBe("normal");
  expect(hasOwnChatDetail("b")).toBe(true);
  expect(chatDetailOf("d")).toBe("normal");
  expect(hasOwnChatDetail("d")).toBe(false);
});

test("a pick writes the new map, and wins over the old ones", () => {
  localStorage.setItem("cmux.acpmux.presentation", JSON.stringify({ a: "messages" }));
  setChatDetail("a", "verbose");
  expect(chatDetailOf("a")).toBe("verbose");
  expect(JSON.parse(localStorage.getItem("cmux.acpmux.detail")!)).toEqual({ a: "verbose" });
});

test("Make default writes the new setting, and the chat follows it", () => {
  setChatDetail("a", "thinking");
  makeChatDetailDefault("a", "messages");
  expect(chatDisplayValues()["agentPane.display.detail"]).toBe("messages");
  expect(hasOwnChatDetail("a")).toBe(false);
  expect(chatDetailOf("a")).toBe("messages");
  expect(chatDetailOf("b")).toBe("messages");
});

test("a chat without a level follows the default, read from either old setting", () => {
  setChatDisplay({ "agentPane.display.presentation": "messages" });
  expect(chatDetailOf("a")).toBe("messages");
  setChatDisplay({ "agentPane.display.transcriptView": "thinking" });
  expect(chatDetailOf("a")).toBe("thinking");
  setChatDisplay({ "agentPane.display.detail": "verbose", "agentPane.display.presentation": "messages" });
  expect(chatDetailOf("a")).toBe("verbose");
});

// Show Verbose Transcript (palette). Leo, 2026-12-03: "why dont we have verbose mode for claude code/the transcript".
test("Show Verbose Transcript puts the chat at Verbose and back at the level it had", () => {
  setChatDetail("a", "thinking");
  expect(toggleVerbose("a")).toBe("verbose");
  expect(chatDetailOf("a")).toBe("verbose");
  expect(chatDetailOf("b")).toBe("normal");
  expect(toggleVerbose("a")).toBe("thinking");
  expect(chatDetailOf("a")).toBe("thinking");
});

test("Show Verbose Transcript on a chat that followed the default returns it to the default", () => {
  setChatDisplay({ "agentPane.display.detail": "messages" });
  expect(toggleVerbose("a")).toBe("verbose");
  expect(hasOwnChatDetail("a")).toBe(true);
  expect(toggleVerbose("a")).toBe("messages");
  expect(hasOwnChatDetail("a")).toBe(false);
});

test("Show Verbose Transcript on a chat already at Verbose goes to the default, Normal when the default is Verbose", () => {
  setChatDetail("a", "verbose");
  expect(toggleVerbose("a")).toBe("normal");
  expect(hasOwnChatDetail("a")).toBe(false);
  setChatDisplay({ "agentPane.display.detail": "verbose" });
  expect(toggleVerbose("b")).toBe("normal");
  expect(chatDetailOf("b")).toBe("normal");
});

// Settings > Chat Detail seemed to do nothing in a chat once its own menu (or the old Presentation and
// Transcript View menus) had set it: the pick held forever. A pick now holds only while the default it
// was picked under stands, so a change of the setting reaches every chat.
test("a chat picked in its own menu follows a later change of the setting", () => {
  setChatDetail("a", "thinking");
  expect(chatDetailOf("a")).toBe("thinking");
  for (const level of ["messages", "normal", "thinking", "verbose"] as const) {
    setChatDisplay({ "agentPane.display.detail": level });
    expect(chatDetailOf("a")).toBe(level);
    expect(chatDetailOf("b")).toBe(level);
  }
});

test("a bare stored pick and the old maps' choices give way to a changed setting", () => {
  localStorage.setItem("cmux.acpmux.detail", JSON.stringify({ a: "messages" }));
  localStorage.setItem("cmux.acpmux.transcriptView", JSON.stringify({ b: "thinking" }));
  localStorage.setItem("cmux.acpmux.presentation", JSON.stringify({ c: "messages" }));
  // Under Normal, the default they were picked under, they hold.
  expect([chatDetailOf("a"), chatDetailOf("b"), chatDetailOf("c")]).toEqual(["messages", "thinking", "messages"]);
  setChatDisplay({ "agentPane.display.detail": "verbose" });
  expect([chatDetailOf("a"), chatDetailOf("b"), chatDetailOf("c")]).toEqual(["verbose", "verbose", "verbose"]);
  expect(hasOwnChatDetail("a")).toBe(false);
});

test("a pick made under the new default holds until the default changes again", () => {
  setChatDisplay({ "agentPane.display.detail": "verbose" });
  setChatDetail("a", "messages");
  expect(chatDetailOf("a")).toBe("messages");
  expect(hasOwnChatDetail("a")).toBe(true);
  expect(JSON.parse(localStorage.getItem("cmux.acpmux.detail")!)).toEqual({
    a: { level: "messages", under: "verbose" },
  });
  setChatDisplay({ "agentPane.display.detail": "thinking" });
  expect(chatDetailOf("a")).toBe("thinking");
});

test("picking the level the default gives stores nothing, so the chat keeps following the setting", () => {
  setChatDetail("a", "normal");
  expect(hasOwnChatDetail("a")).toBe(false);
  expect(JSON.parse(localStorage.getItem("cmux.acpmux.detail") ?? "{}")).toEqual({});
  // A chat with a pick of its own that picks the default's level drops its pick.
  setChatDetail("b", "verbose");
  setChatDetail("b", "normal");
  expect(hasOwnChatDetail("b")).toBe(false);
  setChatDisplay({ "agentPane.display.detail": "messages" });
  expect([chatDetailOf("a"), chatDetailOf("b")]).toEqual(["messages", "messages"]);
});
