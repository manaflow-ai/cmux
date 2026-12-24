import { describe, expect, it } from "vitest";
import {
  CHAT_KINDS,
  admits,
  allowedCommand,
  chatHost,
  diffState,
  parseTheme,
  projectSidebar,
  projectWorkspace,
  replayOf,
} from "./macState.mjs";

const pane = (tabs) => [
  { id: 9, active_pane: 1, layout: { type: "leaf", pane: 1 }, panes: [{ id: 1, active_tab: 0, tabs }] },
];
const workspace = (key, name, tabs = [], extra = {}) =>
  projectWorkspace({ id: key.length, resource_id: key, name, screens: pane(tabs), ...extra });
const pty = (surface, extra = {}) => ({ kind: "pty", surface, title: "zsh", ...extra });
const row = (id, section, order, key, extra = {}) => ({
  id,
  section,
  order,
  body: { type: "workspace", ref: { session_id: "me", workspace_id: key } },
  ...extra,
});

describe("sidebar", () => {
  const doc = {
    sections: [
      { id: "mac", order: "9", kind: { type: "machine", session_id: "me" }, shows_title: true, title: "My Mac" },
      { id: "vm", order: "C", kind: { type: "machine", session_id: "other" }, shows_title: true, title: "VM" },
      { id: "pins", order: "6", kind: { type: "pinned" } },
      { id: "top", order: "3", kind: { type: "builtin" } },
    ],
    items: [
      row("b", "mac", "b", "wb"),
      row("a", "mac", "V", "wa"),
      { id: "g", section: "pins", order: "I", body: { type: "group", name: "Agents", color: "blue", collapsed: true } },
      row("m", "pins", "1", "wm", { parent: "g" }),
      row("p", "pins", "G", "wp"),
      { ...row("x", "vm", "1", "wx"), body: { type: "workspace", ref: { session_id: "other", workspace_id: "wx" } } },
      { id: "h", section: "top", order: "V", body: { type: "app", id: "cmux/home" } },
    ],
  };

  it("draws sections, groups and members in the document's order", () => {
    const known = [
      workspace("wa", "A"),
      workspace("wb", "B"),
      workspace("wp", "P"),
      workspace("wm", "M", [pty(5, { attention: { reason: "x" } })]),
      workspace("wnew", "New"),
    ];
    const { rows, elsewhere } = projectSidebar(doc, known, "me");
    expect(rows.map((r) => r.key ?? r.name ?? r.title ?? r.type)).toEqual([
      "home",
      "wp",
      "Agents",
      "wm",
      "My Mac",
      "wa",
      "wb",
      "wnew",
    ]);
    expect(rows.find((r) => r.key === "wm")).toMatchObject({ depth: 1, group: "g", pinned: true });
    // A folded group must still show that a member needs the person.
    expect(rows.find((r) => r.type === "group")).toMatchObject({ collapsed: true, mark: "attention" });
    expect(elsewhere).toBe(1);
  });
});

describe("tabs", () => {
  it("names kinds and marks", () => {
    const tabs = [
      pty(1, { notification: { unread: true, level: "info" }, program_status: { state: "working" } }),
      {
        kind: "conversation",
        surface: 2,
        title: "about:blank",
        url: "about:blank",
        conversation: { agent_session: { harness: "claude", host: "install:mac" } },
      },
      {
        kind: "conversation",
        surface: 3,
        title: "about:blank",
        conversation: { agent_session: { harness: "claude", host: "chief:1" } },
      },
      { kind: "browser", surface: 4, title: "GitHub", url: "https://github.com" },
      { kind: "conversation", surface: 5, title: "about:blank", conversation: { page: "markdown", route: "/a.md" } },
    ];
    const made = projectWorkspace(
      { id: 1, resource_id: "w", name: "W", screens: pane(tabs) },
      new Map([[2, "Fix it"]]),
    );
    expect(made.mark).toBe("unread");
    expect(made.screens[0].panes[0].tabs).toMatchObject([
      { kind: "terminal", mark: "unread" },
      { kind: "chat", title: "Fix it", here: true },
      { kind: "chat", title: "", here: false },
      { kind: "browser", url: "https://github.com" },
      { kind: "page", page: "markdown" },
    ]);
  });
});

describe("diffState", () => {
  it("sends all once, then only what changed", () => {
    const sent = new Map();
    const state = (name, keys = ["a", "b"]) => ({
      workspaces: keys.map((key) => ({ key, name: key === "a" ? name : key })),
      sidebar: { rows: keys, elsewhere: 0 },
    });
    expect(diffState(sent, state("one")).changed).toHaveLength(2);
    expect(diffState(sent, state("one"))).toBeNull();
    const next = diffState(sent, state("two"));
    expect(next.changed.map((w) => w.key)).toEqual(["a"]);
    expect(next.sidebar).toBeUndefined();
    expect(diffState(sent, state("two", ["a"]))).toMatchObject({ removed: ["b"], changed: [] });
  });
});

describe("access", () => {
  const access = { logins: ["me@example.com"], origins: ["https://mac.ts.net:8450"] };
  it("admits only this person's login, and sockets only from this page", () => {
    const login = "Me@Example.com";
    expect(admits({ login, origin: null, upgrade: false }, access)).toBe(true);
    expect(admits({ login: null, origin: access.origins[0], upgrade: true }, access)).toBe(false);
    expect(admits({ login: "teammate@example.com", origin: access.origins[0], upgrade: true }, access)).toBe(false);
    expect(admits({ login, origin: "https://evil.example", upgrade: true }, access)).toBe(false);
    expect(admits({ login, origin: null, upgrade: true }, access)).toBe(false);
    expect(admits({ login, origin: access.origins[0], upgrade: true }, access)).toBe(true);
  });
  it("refuses commands outside the list and drops extra fields", () => {
    expect(allowedCommand("shutdown-daemon", { force: true })).toBeNull();
    expect(allowedCommand("constructor", {})).toBeNull();
    expect(allowedCommand("new-tab", { pane: "1" })).toBeNull();
    expect(allowedCommand("new-tab", { pane: 4, shell_args: ["-c", "x"], cmd: "kill" })).toEqual({
      cmd: "new-tab",
      pane: 4,
    });
  });
});

it("reads a Ghostty theme file", () => {
  expect(
    parseTheme("palette = 1=#f92672\npalette = 9=#ff0000\nbackground = #272822\ncursor-color = #c0c1b5\n# x"),
  ).toEqual({
    red: "#f92672",
    brightRed: "#ff0000",
    background: "#272822",
    cursor: "#c0c1b5",
  });
});

it("takes a replay from either field, and none from other events", () => {
  const size = { cols: 80, rows: 24 };
  expect(replayOf({ event: "vt-state", ...size, data: "QQ==" })).toEqual({ ...size, data: "QQ==" });
  expect(replayOf({ event: "resized", ...size, replay: "Qg==" })).toEqual({ ...size, data: "Qg==" });
  expect(replayOf({ event: "output", data: "Qw==" })).toBeNull();
});

it("asks only for chat records cmux accepts by name", () => {
  expect(CHAT_KINDS).toContain("user_message");
  for (const kind of CHAT_KINDS) expect(kind).toMatch(/^[a-z_]+$/);
});

describe("chats", () => {
  const chat = (surface, agent_session) => ({ kind: "browser", surface, title: "", conversation: { agent_session } });
  const mine = { host: "install:mac-1", host_name: "My Mac" };

  it("names a chat tab's session, and null for a chat that has not started", () => {
    const tabs = [chat(1, { ...mine, session: "s-1" }), chat(2, mine), chat(3, { host: "chief:9", session: "c" })];
    const projected = workspace("w", "W", tabs).screens[0].panes[0].tabs;
    expect(projected.map(({ session, here }) => [session, here])).toEqual([
      ["s-1", true],
      [null, true],
      ["c", false],
    ]);
  });
  it("makes a new chat on this Mac's own host only", () => {
    const tree = (tabs) => ({ workspaces: [{ screens: pane(tabs) }] });
    const host = chatHost(tree([chat(1, { host: "chief:9" }), chat(2, { host: "install:mac-1" }), chat(3, mine)]));
    expect(host).toEqual(mine);
    expect(chatHost(tree([chat(1, { host: "chief:9" })]))).toBeNull();
    expect(allowedCommand("new-chat", { pane: 4, agent_session: { host: "x" } }, host)).toEqual({
      cmd: "new-conversation-tab",
      pane: 4,
      agent_session: mine,
    });
    expect(allowedCommand("new-chat", { pane: 4 })).toBeNull();
  });
  it("starts a chat only in this Mac's own tab, and trusts only a whole path", () => {
    expect(allowedCommand("start-chat", { surface: 7, cwd: "/etc", app_host: "install:x" }, mine)).toEqual({
      cmd: "agent-session-start",
      surface: 7,
      app_host: "install:mac-1",
    });
    expect(allowedCommand("start-chat", { surface: 7 })).toBeNull();
    expect(allowedCommand("first-message", { surface: 7, text: "hi", prompt: "0123-4567", cwd: "/" })).toEqual({
      cmd: "agent-session-prompt",
      surface: 7,
      prompt_id: "0123-4567",
      text: "hi",
    });
    expect(allowedCommand("first-message", { surface: 7, text: " ", prompt: "0123-4567" })).toBeNull();
    expect(allowedCommand("trust-folder", { surface: 7, cwd: "/work" }, mine)).toMatchObject({
      cmd: "agent-session-trust",
      cwd: "/work",
      level: "trusted",
    });
    for (const cwd of ["work", "", null]) expect(allowedCommand("trust-folder", { surface: 7, cwd }, mine)).toBeNull();
  });
});
