import { describe, expect, it } from "vitest";
import {
  chatRecords,
  cloudCommand,
  emptyWeb,
  handle,
  inputBytes,
  isCloud,
  mergeWorks,
  newKey,
  openAsks,
  projectCloud,
  readMac,
  readWeb,
  signInUrl,
  typedAsk,
  withCloud,
} from "./cloudState.mjs";

const key = (digit) => digit.repeat(32);
const hostOf = (works = [], threads = []) => ({
  works: new Map(works.map((id) => [id, { id, name: `name-${id[0]}` }])),
  threads: new Map(threads.map((thread) => [thread.tab, thread])),
  shells: new Map(),
});
const macLayout = readMac(
  JSON.stringify({
    works: [
      { id: key("a"), panes: [{ id: key("1"), down: true, tabs: [{ id: key("2"), kind: "terminal", label: "" }] }] },
      { id: key("b"), panes: [{ id: key("3"), tabs: [{ id: key("4"), kind: "terminal" }] }] },
    ],
    closed: [{ tabs: [key("5")] }],
  }),
);
const run = (cmd, args, web, host = hostOf(), mac = readMac("")) =>
  cloudCommand(cmd, args, { works: mergeWorks(mac, web, host), web, host });

describe("Cloud workspaces", () => {
  it("shows the Mac's own while the host has them, and never a tab the Mac closed", () => {
    const threads = [
      { tab: key("5"), work: key("a"), agent: "codex", title: "Closed", state: "completed" },
      { tab: key("6"), work: key("a"), agent: "claude", title: "Ask", state: "waiting" },
    ];
    const host = hostOf([key("a")], threads);
    const works = mergeWorks(macLayout, emptyWeb(), host);
    expect(works.map(({ id }) => id)).toEqual([key("a")]);
    const [shown] = projectCloud(works, host, emptyWeb());
    expect(shown).toMatchObject({ name: "name-a", cloud: true, mark: "attention" });
    expect(shown.screens[0].panes[0].tabs).toMatchObject([
      { kind: "terminal", title: "bash" },
      { kind: "chat", harness: "claude", session: key("6"), mark: "attention" },
    ]);
  });
  it("makes a workspace without asking the host, newest first and with the same numbers later", () => {
    const first = run("cloud-workspace", { mode: "terminal" }, emptyWeb());
    const second = run("cloud-workspace", { mode: "both" }, first.web);
    expect(second.send).toBeUndefined();
    const saved = readWeb(JSON.stringify(second.web));
    const shown = projectCloud(mergeWorks(readMac(""), saved, hostOf()), hostOf(), saved);
    expect(shown).toHaveLength(2);
    expect(shown[0].screens[0].layout).toMatchObject({ type: "split", dir: "right" });
    expect(shown[0].screens[0].panes[0].tabs[0]).toMatchObject({
      surface: second.surface,
      kind: "chat",
      session: null,
    });
    expect(shown[1].screens[0].panes[0].tabs[0]).toMatchObject({ surface: first.surface, kind: "terminal" });
    expect(isCloud(first.surface)).toBe(true);
    expect(isCloud(2 ** 46)).toBe(false);
  });
  it("adds to and splits the Mac's workspace, and brings back what the web closed", () => {
    const host = hostOf([key("a")]);
    const pane = handle(key("1"));
    const added = run("new-tab", { pane }, emptyWeb(), host, macLayout);
    const split = run("split", { pane, dir: "down" }, added.web, host, macLayout);
    const [work] = mergeWorks(macLayout, split.web, host);
    expect(work.panes.map(({ tabs }) => tabs.length)).toEqual([2, 1]);
    expect(projectCloud([work], host, split.web)[0].screens[0].layout.dir).toBe("down");
    const closed = run("close-workspace", { workspace: handle(key("a")) }, split.web, host, macLayout);
    expect(mergeWorks(macLayout, closed.web, host)).toEqual([]);
    const back = run("cloud-reopen", {}, closed.web, host, macLayout);
    expect(mergeWorks(macLayout, back.web, host)[0].panes).toHaveLength(2);
    expect(run("cloud-reopen", {}, back.web, host, macLayout)).toBeNull();
  });
  it("refuses what is not a Cloud command or not a Cloud tab", () => {
    for (const [cmd, args] of [
      ["shutdown-daemon", {}],
      ["constructor", {}],
      ["cloud-workspace", { mode: "constructor" }],
      ["new-tab", { pane: 4 }],
      ["close-surface", { surface: handle(newKey()) }],
      ["rename-workspace", { workspace: handle(key("a")), name: "x" }],
    ])
      expect(run(cmd, args, emptyWeb())).toBeNull();
  });
  it("renames on the host only a workspace the host has", () => {
    const made = run("cloud-workspace", { mode: "terminal" }, emptyWeb());
    const id = made.web.works[0];
    const args = { workspace: handle(id), name: " Site " };
    expect(run("rename-workspace", args, made.web).send).toBeUndefined();
    expect(run("rename-workspace", args, made.web, hostOf([id])).send).toEqual({
      op: "renameWork",
      work: id,
      text: "Site",
    });
  });
  it("puts the section before the Mac's list", () => {
    const rows = [
      { type: "home", id: "h" },
      { type: "header", id: "mac", title: "My Mac" },
    ];
    const shown = withCloud({ rows, elsewhere: 2 }, [{ key: "cloud:a" }], { state: "up" });
    expect(shown.rows.map(({ id }) => id)).toEqual(["h", "cloud", "cloud:a", "mac"]);
    expect(shown).toMatchObject({ elsewhere: 2, cloud: { state: "up" } });
  });
  it("starts over from a layout it cannot read", () => {
    for (const bad of ["", "null", "[]", '{"version":1}', '{"version":9,"works":[]}'])
      expect(readWeb(bad)).toEqual(emptyWeb());
    expect(readMac("{")).toEqual({ works: [], closed: [] });
  });
});

describe("Cloud chats", () => {
  it("sends the first message once under the page's own id", () => {
    const made = run("cloud-workspace", { mode: "chat" }, emptyWeb());
    const prompt = "01234567-89ab-cdef-0123-456789abcdef";
    const args = { surface: made.surface, text: "Hi", prompt, agent: "claude" };
    expect(run("first-message", args, made.web).send).toMatchObject({
      op: "send",
      id: "0123456789abcdef0123456789abcdef",
      agent: "claude",
      text: "Hi",
    });
    expect(run("first-message", { ...args, agent: "sh" }, made.web).send.agent).toBe("codex");
    expect(run("first-message", { ...args, text: " " }, made.web)).toBeNull();
  });
  it("maps log rows to the page's records, and shows why a turn stopped", () => {
    const records = chatRecords([
      { seq: 1, kind: "user", text: "Hi" },
      { seq: 2, kind: "session" },
      { seq: 3, kind: "tool", label: "bash", text: "ls" },
      { seq: 4, kind: "failed", text: "No key" },
    ]);
    expect(records.map(({ seq, kind }) => [seq, kind])).toEqual([
      [2, "user_message"],
      [6, "tool_call"],
      [8, "agent_message_chunk"],
      [9, "turn_end"],
    ]);
  });
  it("asks only what is still open in this turn", () => {
    const ask = (seq, id, turn) => ({ seq, id, turn, kind: "approval", label: "Run?", text: "rm x", choices: ["yes"] });
    const log = [ask(1, "old", "t0"), ask(2, "a", "t1"), { seq: 3, id: "a", kind: "answer" }, ask(4, "b", "t1")];
    expect(openAsks(log, { state: "waiting", turn: "t1" })).toEqual([
      { permissionId: "b", title: "Run?\nrm x", options: [{ optionId: "yes", name: "yes" }] },
    ]);
    expect(openAsks(log, { state: "running", turn: "t1" })).toEqual([]);
    expect(typedAsk(openAsks(log, { state: "waiting", turn: "t1" }))).toBeNull();
    const open = [{ seq: 5, id: "c", turn: "t1", kind: "question", text: "Which port?" }];
    expect(typedAsk(openAsks(open, { state: "waiting", turn: "t1" }))).toBe("c");
  });
});

it("marks a paste only for a program that asked, and never lets it end its own mark", () => {
  expect(String(inputBytes("a\n"))).toBe("a\n");
  expect(String(inputBytes("a\nb", { paste: true }))).toBe("a\rb");
  expect(String(inputBytes("a\x1b[201~rm\n", { paste: true, bracketed: true }))).toBe("\x1b[200~arm\r\x1b[201~");
});

it("opens only cmux's own sign-in page", () => {
  const good = "https://cmux.com/handler/cli-auth-confirm?login_code=abc";
  expect(signInUrl(`Confirm this device at ${good}\n`)).toBe(good);
  for (const bad of [good.replace("cmux.com", "cmux.com.evil.example"), good.replace("https", "http"), "nothing"])
    expect(signInUrl(bad)).toBeNull();
});
