import { describe, expect, it } from "vitest";
import { paneAddress, phaseOf } from "./chatFrame";
import { foldChat, mergeRecords, type ChatRecord } from "./chatLog";
import { controlByte, isTerminalReply, keyBytes } from "./keys";
import { paneTheme } from "./paneTheme";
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
  it("encodes special keys and leaves text to the field", () => {
    expect(keyBytes(key("Enter"))).toBe("\r");
    expect(keyBytes(key("Backspace"))).toBe("\x7f");
    expect(keyBytes(key("c", { ctrlKey: true }))).toBe("\x03");
    expect(keyBytes(key("ArrowUp"))).toBe("\x1b[A");
    expect(keyBytes(key("ArrowUp"), true)).toBe("\x1bOA");
    expect(keyBytes(key("ArrowUp", { shiftKey: true }), true)).toBe("\x1b[1;2A");
    expect(keyBytes(key("a"))).toBeNull();
    expect(keyBytes(key("v", { metaKey: true }))).toBeNull();
    expect(controlByte("hello")).toBeNull();
  });
  it("keeps terminal replies back but not typed keys", () => {
    for (const reply of ["\x1b[?62;22c", "\x1b[12;4R", "\x1b[0n", "\x1b]11;rgb:27/28/22\x07"])
      expect(isTerminalReply(reply)).toBe(true);
    for (const typed of ["\x1b", "\x1b[A", "\x1bOA", "\x1b[Z", "a", "\x1b[1;2A", "\x1b[<64;3;4M"])
      expect(isTerminalReply(typed)).toBe(false);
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

describe("agent pane", () => {
  const page = (...classes: string[]) => ({
    querySelector: (selector: string) => (classes.includes(selector.slice(1)) ? ({} as Element) : null),
  });

  it("reads the pane's phase, and keeps a new chat's draft through a reconnect", () => {
    expect(phaseOf(null, "loading")).toBe("loading");
    expect(phaseOf(page("acpmux-browser-sign-in"), "ready")).toBe("signin");
    expect(phaseOf(page("acpmux-browser-sidebar"), "signin")).toBe("ready");
    expect(phaseOf(page(), "ready")).toBe("ready");
    expect(phaseOf(page(), "signin")).toBe("loading");
  });
  it("addresses one chat, or none", () => {
    expect(paneAddress("a:b&c")).toBe("/app/?session=a%3Ab%26c");
    expect(paneAddress(null)).toBe("/app/");
  });
  it("puts the pane on the terminal's background", () => {
    const theme = paneTheme({ background: "#272822", foreground: "#fdfff1", red: "#f92672" });
    expect(theme).toMatchObject({ isDark: true, pageBackground: "#272822", accent: "#fdfff1", danger: "#f92672" });
    expect(paneTheme({ background: "#ffffff", foreground: "#000000" })).toMatchObject({ isDark: false });
  });
});
