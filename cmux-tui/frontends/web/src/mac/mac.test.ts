import { describe, expect, it } from "vitest";
import { foldChat, mergeRecords, type ChatRecord } from "./chatLog";
import { cloudTheme } from "./cloudTheme";
import { countClicks, type Clicks } from "./clicks";
import { controlByte, FIELD_PAD, fieldEdit, macKeyBytes } from "./keys";
import type { MacRow, MacWorkspace } from "./session";
import { goTo, locate, pickPane, pickScreen, pickTab, visibleRows, type Picks } from "./view";

const key = (name: string, extra = {}) => ({
  key: name,
  ctrlKey: false,
  altKey: false,
  shiftKey: false,
  metaKey: false,
  ...extra,
});

describe("keys", () => {
  it("keeps the keys that cmux itself encodes", () => {
    expect(macKeyBytes(key("Enter", { shiftKey: true }))).toBe("\x1b\r");
    expect(macKeyBytes(key("Backspace", { metaKey: true }))).toBe("\x15");
    for (const other of [key("Enter"), key("a"), key("v", { metaKey: true }), key("c", { ctrlKey: true })])
      expect(macKeyBytes(other)).toBeNull();
    expect(controlByte("c")).toBe("\x03");
    expect(controlByte("hello")).toBeNull();
  });

  it("takes a delete of the phone's keyboard, which can come without a key press", () => {
    expect(fieldEdit(FIELD_PAD.slice(1), "deleteContentBackward")).toEqual({ key: "Backspace" });
    expect(fieldEdit("", "deleteWordBackward")).toEqual({ text: "\x17" });
    expect(fieldEdit("", "deleteSoftLineBackward")).toEqual({ text: "\x15" });
    // An input method replaces its own text; that deletes nothing in the terminal.
    expect(fieldEdit(FIELD_PAD, "deleteCompositionText")).toEqual({ text: "" });
  });
  it("does not send the characters that the field keeps", () => {
    expect(FIELD_PAD.length).toBeGreaterThan(0);
    expect(fieldEdit(`${FIELD_PAD}ls\n`, "insertText")).toEqual({ text: "ls\r" });
    expect(fieldEdit(FIELD_PAD, "insertFromComposition")).toEqual({ text: "" });
  });
});

const tab = (surface: number) => ({ surface, kind: "terminal" as const, title: "" });
const workspace: MacWorkspace = {
  id: 1,
  key: "w",
  name: "Alpha",
  color: null,
  pinned: false,
  mark: null,
  screens: [
    {
      id: 10,
      name: "",
      activePane: 21,
      layout: { type: "leaf", pane: 20 },
      panes: [
        { id: 20, active: 1, tabs: [tab(1), tab(2)] },
        { id: 21, active: 0, tabs: [tab(3)] },
      ],
    },
  ],
};
const known = new Map([["w", workspace]]);
const none: Picks = { workspace: null, screens: {}, panes: {}, tabs: {} };

describe("view", () => {
  it("follows the Mac until the person chooses, and forgets a closed choice", () => {
    const screen = pickScreen(workspace, none)!;
    expect(pickPane(screen, none)?.id).toBe(21);
    expect(pickTab(screen.panes[0], none)?.surface).toBe(2);
    const picks = goTo(none, locate(known, 1)!);
    expect(pickPane(screen, picks)?.id).toBe(20);
    expect(pickTab(screen.panes[0], picks)?.surface).toBe(1);
    expect(pickTab(screen.panes[0], { ...none, tabs: { 20: 99 } })?.surface).toBe(2);
    expect(locate(known, 99)).toBeNull();
  });
  it("hides folded members but finds them in a search", () => {
    const rows: MacRow[] = [
      { type: "group", id: "g", name: "G", color: null, collapsed: true, pinned: false, depth: 0, mark: null },
      { type: "workspace", id: "i", key: "w", depth: 1, pinned: false, archived: false, group: "g" },
    ];
    expect(visibleRows(rows, known, {}, "")).toHaveLength(1);
    expect(visibleRows(rows, known, { g: false }, "")).toHaveLength(2);
    expect(visibleRows(rows, known, {}, "alp")).toMatchObject([{ key: "w" }]);
  });
});

describe("chat log", () => {
  const update = (seq: number, kind: string, fields: object): ChatRecord => ({
    seq,
    kind,
    msg: { params: { update: fields } },
  });
  const log: ChatRecord[] = [
    { seq: 1, kind: "user_message", msg: { text: "Hi" } },
    update(2, "agent_message_chunk", { content: { type: "text", text: "Hel" } }),
    update(3, "agent_message_chunk", { content: { type: "text", text: "lo" } }),
    update(4, "tool_call", { toolCallId: "t", title: "ls", status: "in_progress" }),
    update(5, "tool_call_update", { toolCallId: "t", status: "completed" }),
  ];
  it("joins chunks, updates tools and tells when a turn runs", () => {
    expect(foldChat(log)).toEqual({
      items: [
        { type: "user", id: 1, text: "Hi" },
        { type: "agent", id: 2, text: "Hello" },
        { type: "tool", id: 4, call: "t", title: "ls", status: "completed" },
      ],
      working: true,
    });
    for (const kind of ["turn_end", "turn_result", "stopped"])
      expect(foldChat([...log, { seq: 6, kind }]).working).toBe(false);
  });
  it("merges an earlier page once and in order", () => {
    expect(mergeRecords(log.slice(2), log.slice(0, 3)).map(({ seq }) => seq)).toEqual([1, 2, 3, 4, 5]);
  });
});

it("puts the Mac's chat page on the terminal's own colors", () => {
  const theme = cloudTheme({ background: "#272822", foreground: "#fdfff1", red: "#f92672", brightBlue: "#0000ff" });
  expect(theme).toMatchObject({ colorScheme: "dark", terminal: { palette: { 1: "#f92672", 12: "#0000ff" } } });
  expect(theme.variables).toMatchObject({ "--cmux-surface-background": "#272822", "--cmux-accent": "#fdfff1" });
  expect(cloudTheme({ background: "#ffffff", foreground: "#000000" }).colorScheme).toBe("light");
});

describe("clicks", () => {
  it("counts quick presses on one place, and starts again after three", () => {
    let last: Clicks | null = null;
    const press = (at: number, column = 4) => (last = countClicks(last, { at, column, row: 2 })).count;
    expect([press(0), press(200), press(400), press(600)]).toEqual([1, 2, 3, 1]);
    expect([press(2000), press(2700), press(2800, 9)]).toEqual([1, 1, 1]);
  });
});
