// l10n-allow-file: test fixtures.
// A chat's sub-sessions as the summary card lists them and the transcript's cards read them
// (subsessions.ts), from acpmux's session summaries as the pane cuts them (sessionList.ts).
import { expect, test } from "bun:test";
import { sessionEntry } from "../sessionList";
import { noteReplaced } from "../sessionIndex";
import {
  SubsessionStore,
  subagentDisplayName,
  subagentTaskLabel,
  subsessionDisplayName,
  subsessionInfo,
  subsessionRows,
  waitingLine,
} from "./subsessions";
import { translate } from "../i18n";

/// A session summary as acpmux sends it, with the fields the sub-session rows read.
function summary(sessionId: string, fields: Record<string, unknown> = {}) {
  return sessionEntry({
    sessionId,
    name: `claude-sr2/${sessionId}`,
    status: "idle",
    pendingPermissions: 0,
    queued: 0,
    lane: { state: "idle", step: null, title: null, since: null, error: null },
    ...fields,
  });
}

test("a summary's sub-session fields: its parent, short name, lane, queue and what its turn does", () => {
  const entry = summary("tests", {
    startedBy: "chat",
    shortName: "tests",
    effort: "high",
    lastMessage: { role: "agent", text: "Done." },
    queued: 2,
    lane: { state: "working", step: "Run the tests", title: null, since: 1, error: null },
    turn: { activity: "bun test src/net", prompt: "Run the tests" },
  });
  expect(entry).toMatchObject({
    startedBy: "chat",
    shortName: "tests",
    lane: "working",
    queued: 2,
    doing: "bun test src/net",
    effort: "high",
    lastMessage: "Done.",
  });
  expect(subsessionInfo(entry)).toMatchObject({ effort: "high", parent: "chat", lastMessage: "Done." });
  // Without a plan step or a tool, what the turn was asked; not working, nothing.
  expect(summary("a", { lane: { state: "working", step: "Fix the grid" }, turn: {} }).doing).toBe("Fix the grid");
  expect(summary("b", { turn: { activity: "Read" } }).doing).toBeUndefined();
  expect(summary("c", { queued: 0 }).queued).toBeUndefined();
  expect(summary("d", { waitingOn: "question", waitingPrompt: "Which branch?" }).waitingOn).toEqual({
    on: "question",
    prompt: "Which branch?",
  });
  expect(summary("e", { waitingOn: "permission" }).waitingOn).toEqual({ on: "permission" });
  expect(summary("f", { waitingOn: "nothing" }).waitingOn).toBeUndefined();
});

test("an unnamed sub-session gets a localized display name instead of its opaque id", () => {
  const t = translate;
  const session = { name: "optchat-123456789", sessionId: "optchat-123456789" };
  expect(subsessionDisplayName(t, session)).toBe("Subagent");
  expect(subsessionDisplayName(t, { name: "claude/optchat-a1b2c3d4", sessionId: "session-123" })).toBe("Subagent");
  expect(subsessionDisplayName(t, { name: "Review /optchat-logs", sessionId: "session-456" })).toBe(
    "Review /optchat-logs",
  );
  expect(subsessionDisplayName(t, { ...session, name: "Reviewer" })).toBe("Reviewer");
});

test("a sub-session's state: working, needs input, failed (or lost) or done, with its unread mark when done", () => {
  const lane = (state: string) => ({ lane: { state } });
  expect(subsessionInfo(summary("a", { ...lane("working"), shortName: "a", queued: 1 }))).toEqual({
    sessionId: "a",
    name: "a",
    state: "working",
    queued: 1,
  });
  expect(subsessionInfo(summary("b", { ...lane("input"), waitingOn: "permission" }))).toMatchObject({
    state: "input",
    waiting: { on: "permission" },
  });
  expect(subsessionInfo(summary("c", lane("lost"))).state).toBe("failed");
  expect(subsessionInfo(summary("d", { ...lane("failed"), unread: true })).unread).toBeUndefined();
  expect(subsessionInfo(summary("e", { ...lane("idle"), unread: true })).unread).toBe(true);
  // An older acpmux without a lane: its status dot.
  expect(subsessionInfo(summary("f", { lane: null, indicator: "input" })).state).toBe("input");
  // Without a short name, its title (the name acpmux made for it says nothing).
  const titled = summary("g", { name: "claude-2", harness: "claude", title: "Audit the fetch helper" });
  expect(subsessionInfo(titled).name).toBe("Audit the fetch helper");
});

test("a sub-session's title is its own title, not the name the pane shows in its place (cmux#32934)", () => {
  // sessionEntry's display title is the session's name when acpmux gave it one, so the real title
  // must win over it; the finished task line (conversation/TaskLine.tsx) is named by this.
  const named = summary("review", {
    name: "lead/october-review",
    shortName: "october-review",
    title: "Review October engineering work",
  });
  expect(named.displayTitle).toBe("lead/october-review");
  expect(subsessionInfo(named)).toMatchObject({ name: "october-review", title: "Review October engineering work" });
  // A title that only repeats the name or the id is none.
  expect(subsessionInfo(summary("plain", { name: "lead/plain", shortName: "plain" })).title).toBeUndefined();
  expect(subsessionInfo(summary("same", { shortName: "same", title: "same" })).title).toBeUndefined();
});

test("the chat's sub-sessions, theirs indented under each, waiting first, then working, then ended", () => {
  const sessions = [
    summary("chat"),
    summary("done-old", { startedBy: "chat", shortName: "old", createdAt: 1 }),
    summary("working", { startedBy: "chat", shortName: "tests", createdAt: 2, lane: { state: "working" } }),
    summary("grandchild", { startedBy: "working", shortName: "fixture", createdAt: 3, lane: { state: "input" } }),
    summary("asking", { startedBy: "chat", shortName: "docs", createdAt: 4, lane: { state: "input" } }),
    summary("done-new", { startedBy: "chat", shortName: "new", createdAt: 5 }),
    summary("archived", { startedBy: "chat", shortName: "gone", tags: { archived: "1" } }),
    summary("other", { startedBy: "another-chat", shortName: "theirs" }),
    // A spawned chat (acpmux new) is a started chat, not a sub-session.
    summary("spawned", { spawnedBy: "chat" }),
  ];
  expect(subsessionRows(sessions, "chat").map((row) => [row.name, row.depth, row.state])).toEqual([
    ["docs", 0, "input"],
    ["tests", 0, "working"],
    ["fixture", 1, "input"],
    ["new", 0, "done"],
    ["old", 0, "done"],
  ]);
  expect(subsessionRows(sessions, undefined)).toEqual([]);
  // A loop in the links draws each once.
  const loop = [summary("x", { startedBy: "y" }), summary("y", { startedBy: "x" })];
  expect(subsessionRows(loop, "x").map((row) => row.sessionId)).toEqual(["y"]);
});

test("what a sub-session waits on the person for, in one line", () => {
  const t = translate;
  expect(waitingLine(t, { on: "permission" })).toBe("Waiting for permission");
  expect(waitingLine(t, { on: "question" })).toBe("Waiting on a question · answer in the app");
  expect(waitingLine(t, { on: "secret" })).toBe("Waiting for a secret");
  expect(waitingLine(t, { on: "elevation" })).toBe("Waiting to run a command as root");
  expect(waitingLine(t, { on: "mcpConnect" })).toBe("Waiting to connect an MCP server");
  expect(waitingLine(t, { on: "question", prompt: "Which branch?" })).toBe(
    "Waiting on a question · answer in the app · Which branch?",
  );
});

test("the store follows sub-sessions only, and tells its readers only when one's view changes", () => {
  const store = new SubsessionStore();
  let calls = 0;
  store.subscribe(() => (calls += 1));
  const a = summary("a", { shortName: "a", startedBy: "chat" });
  store.set([summary("chat"), a]);
  expect(calls).toBe(1);
  expect(store.get("chat")).toBeUndefined();
  const first = store.get("a");
  // The same entry, or a new one that reads the same, keeps its view and tells no one.
  store.set([a]);
  store.set([summary("a", { shortName: "a", startedBy: "chat", updatedAt: 9 })]);
  expect(calls).toBe(1);
  expect(store.get("a")).toBe(first!);
  store.set([summary("a", { shortName: "a", startedBy: "chat", lane: { state: "working" } })]);
  expect(calls).toBe(2);
  expect(store.get("a")?.state).toBe("working");
  store.set([]);
  expect(calls).toBe(3);
  expect(store.get("a")).toBeUndefined();
});

test("a sender name shared by live chats never chooses the first one arbitrarily", () => {
  const store = new SubsessionStore();
  let changes = 0;
  store.subscribeNames(() => changes++);
  const local = summary("local", { name: "reviewer", shortName: "reviewer" });
  const remote = summary("remote", { name: "gpu/reviewer", shortName: "reviewer", peer: "gpu" });
  store.set([local, remote]);
  expect(store.find("reviewer")).toBeUndefined();
  expect(store.find("gpu/reviewer")).toBe("remote");
  expect(store.has("local")).toBe(true);
  expect(store.has("remote")).toBe(true);
  const before = changes;
  // Merely changing list order cannot make a colliding sender name actionable or
  // notify subscribers: the set of identities and hosts has not changed.
  store.set([remote, local]);
  expect(store.find("reviewer")).toBeUndefined();
  expect(changes).toBe(before);
  // The ambiguous alias becomes actionable when its other live owner leaves.
  store.set([remote]);
  expect(store.find("reviewer")).toBe("remote");
  expect(changes).toBeGreaterThan(before);
});

test("two peer chats with the same bare sender retain distinct qualified names", () => {
  const store = new SubsessionStore();
  store.set([
    summary("gcp-session", { name: "gcp/audit", peer: "gcp" }),
    summary("aws-session", { name: "aws/audit", peer: "aws" }),
  ]);
  expect(store.find("audit")).toBeUndefined();
  expect(store.find("gcp/audit")).toBe("gcp-session");
  expect(store.find("aws/audit")).toBe("aws-session");
  // An archived chat never hides a unique active sender.
  store.set([
    summary("gcp-session", { name: "gcp/audit", peer: "gcp" }),
    summary("aws-session", { name: "aws/audit", peer: "aws", tags: ["archived"] }),
  ]);
  expect(store.find("audit")).toBe("gcp-session");
  // When all matches are archived and ambiguous, a name alone stays unresolved.
  store.set([
    summary("gcp-session", { name: "gcp/audit", peer: "gcp", tags: ["archived"] }),
    summary("aws-session", { name: "aws/audit", peer: "aws", tags: ["archived"] }),
  ]);
  expect(store.find("audit")).toBeUndefined();
});

test("another agent's message finds its sender's chat by name, and that chat's harness", () => {
  const store = new SubsessionStore();
  let notified = 0;
  let renamed = 0;
  store.subscribe(() => notified++);
  store.subscribeNames(() => renamed++);
  store.set([
    summary("old", { name: "coord-deputy", tags: ["archived"], harness: "codex" }),
    summary("deputy", { name: "coord-deputy", harness: "claude" }),
    summary("child", { startedBy: "chat", shortName: "tests", harness: "codex" }),
  ]);
  // A live chat's name before an archived one's; a sub-session by its short name too.
  expect(store.find("coord-deputy")).toBe("deputy");
  expect(store.find(" tests ")).toBe("child");
  expect(store.find("nobody")).toBeUndefined();
  expect(store.harness("deputy")).toBe("claude");
  expect(renamed).toBe(1);
  // Sub-session cards hear of the one sub-session, not of every chat's name.
  expect(notified).toBe(1);
  // The same list again changes nothing.
  store.set([
    summary("old", { name: "coord-deputy", tags: ["archived"], harness: "codex" }),
    summary("deputy", { name: "coord-deputy", harness: "claude" }),
    summary("child", { startedBy: "chat", shortName: "tests", harness: "codex" }),
  ]);
  expect(renamed).toBe(1);
  expect(notified).toBe(1);
  // A chat leaving the list takes its name with it.
  store.set([summary("child", { startedBy: "chat", shortName: "tests", harness: "codex" })]);
  expect(store.find("coord-deputy")).toBeUndefined();
  expect(renamed).toBe(2);
  expect(notified).toBe(1);
});

test("a subagent named only by its raw session/tool call id shows as Subagent, never the id", () => {
  const t = translate;
  const id = "01a15779-206b-72b0-96af-bdbe4868e19c/toolu_01H9Jk66ek2xu2m2SaOS09M1";
  expect(subagentDisplayName(t, { id, name: id })).toBe("Subagent");
  expect(subagentDisplayName(t, { id: "other", name: id })).toBe("Subagent");
  expect(subagentDisplayName(t, { id, name: "Review the diff" })).toBe("Review the diff");
  expect(subagentDisplayName(t, { id, name: "toolu docs" })).toBe("toolu docs");
  expect(subagentDisplayName(t, { id: "Reviewer", name: "Reviewer" })).toBe("Reviewer");
  expect(subagentDisplayName(t, { id: "s/call_7", name: "s/call_7" })).toBe("Subagent");
  const thread = "019a3f2e-7c41-7d22-9b1e-5a6c0d4e8f13";
  expect(subagentDisplayName(t, { id: thread, name: thread })).toBe("Subagent");
});

test("the tray line names a subagent by its task, then its name, and Subagent only when nothing names it", () => {
  const t = translate;
  const id = "01a19ea8-7040-7e00-879d-1e267984f2f7/toolu_01H9Jk66ek2xu2m2SaOS09M1";
  // Leo, 2026-11-02, on a done line that read just "Subagent": its task names it.
  expect(subagentTaskLabel(t, { id, name: id, task: "Review the subagent tray row" })).toBe(
    "Review the subagent tray row",
  );
  expect(subagentTaskLabel(t, { id: "a", name: "Reviewer", task: "Review the tray motion diff" })).toBe(
    "Review the tray motion diff",
  );
  expect(subagentTaskLabel(t, { id: "a", name: "Reviewer" })).toBe("Reviewer");
  expect(subagentTaskLabel(t, { id: "a", name: "Reviewer", task: "  First line\nsecond line" })).toBe("First line");
  // A raw id never names it; what was asked, then its kind, before "Subagent".
  expect(subagentTaskLabel(t, { id, name: id, task: id })).toBe("Subagent");
  expect(subagentTaskLabel(t, { id, name: id, prompt: "\nFind the regressing PR\nthen fix it" })).toBe(
    "Find the regressing PR",
  );
  expect(subagentTaskLabel(t, { id, name: id, kind: "Explore" })).toBe("Explore");
  expect(subagentTaskLabel(t, { id, name: id })).toBe("Subagent");
  // Every other line that names it by its name still falls back to its task before "Subagent".
  expect(subagentDisplayName(t, { id, name: id, task: "Review the subagent tray row" })).toBe(
    "Review the subagent tray row",
  );
  expect(subagentDisplayName(t, { id: "a", name: "Reviewer", task: "Review the tray motion diff" })).toBe("Reviewer");
});

test("a sub-session whose last turn was stopped says when, which its Resume reads", () => {
  const lastTurn = (status: string) => ({ lastTurn: { status, endedAt: 42 }, startedBy: "chat" });
  expect(subsessionInfo(summary("a", lastTurn("cancelled"))).stoppedAt).toBe(42);
  expect(subsessionInfo(summary("b", lastTurn("completed"))).stoppedAt).toBeUndefined();
  // Only a sub-session's stop resumes: a chat no parent started does not.
  expect(subsessionInfo(summary("c", { lastTurn: { status: "cancelled", endedAt: 42 } })).stoppedAt).toBeUndefined();
});

test("a hidden page's store lets its indexes go and makes them again on a read or a show", () => {
  const store = new SubsessionStore();
  let told = 0;
  let names = 0;
  store.subscribe(() => (told += 1));
  store.subscribeNames(() => (names += 1));
  store.set([summary("chat"), summary("tests", { startedBy: "chat", shortName: "tests" })]);
  expect([told, names]).toEqual([1, 1]);
  store.release();
  expect(store.has("chat")).toBe(true);
  expect(store.get("tests")).toBeDefined();
  expect([told, names]).toEqual([1, 1]);
  store.release();
  store.set([summary("chat"), summary("docs", { startedBy: "chat", shortName: "docs" })]);
  expect([told, names]).toEqual([1, 1]);
  store.restore();
  expect([told, names]).toEqual([2, 2]);
  expect(store.get("tests")).toBeUndefined();
  expect(store.get("docs")).toBeDefined();
  expect(store.find("docs")).toBe("docs");
});

test("the name index a run of changes leaves reads as one built from the last list alone", () => {
  // Chats come, go, rename, archive, move machine and change model; some changes arrive in place (one entry
  // replaced, as the pane's list does), some as whole new lists, some name a session twice. After each step
  // the store patched step by step answers every read as a store given only that step's list.
  let seed = 7;
  const random = (n: number) => {
    seed = (seed * 1103515245 + 12345) % 2147483648;
    return seed % n;
  };
  const names = ["reviewer", "coord", "gpu/reviewer", "aws/coord", "tests", "lane-a", ""];
  const make = (id: string) =>
    summary(id, {
      name: names[random(names.length)],
      shortName: random(3) ? undefined : names[random(names.length)],
      peer: random(2) ? undefined : ["gpu", "aws"][random(2)],
      harness: ["claude", "codex"][random(2)],
      model: random(2) ? "opus" : undefined,
      cwd: random(2) ? `/work/${random(4)}` : undefined,
      tags: random(4) ? [] : ["archived"],
      startedBy: random(3) ? undefined : "parent",
      status: random(2) ? "idle" : "running",
    });
  const store = new SubsessionStore();
  let list = Array.from({ length: 12 }, (_, at) => make(`s${at}`));
  store.set(list);
  let next = 12;
  for (let step = 0; step < 400; step++) {
    const kind = random(6);
    if (kind === 0) list = [...list, make(`s${next++}`)];
    else if (kind === 1 && list.length > 2) list = list.filter((_, at) => at !== random(list.length));
    else if (kind === 2) {
      const at = random(list.length);
      const from = list;
      list = list.slice();
      list[at] = make(list[at]!.sessionId);
      noteReplaced(from, list, [at]);
      // Changed in place again before the store reads it: one id, two positions.
      if (random(3) === 0) {
        const again = list;
        const other = list.findIndex((entry, index) => index !== at && entry.sessionId === list[at]!.sessionId);
        if (other >= 0) {
          list = list.slice();
          list[other] = make(list[other]!.sessionId);
          noteReplaced(again, list, [other, at]);
        }
      }
    } else if (kind === 3) list = [...list].reverse();
    else if (kind === 4 && random(4) === 0) list = [...list, make(list[random(list.length)]!.sessionId)];
    else list = list.map((entry) => (random(5) ? entry : make(entry.sessionId)));
    // A copy listed twice stays for a while (a moved chat is listed by both machines), then leaves.
    if (kind !== 4 && random(8) === 0)
      list = list.filter((entry, at) => list.findIndex((other) => other.sessionId === entry.sessionId) === at);
    store.set(list);
    const fresh = new SubsessionStore();
    fresh.set(list);
    for (const label of [...names, "gpu", "aws", "s1", "nobody"]) expect(store.find(label)).toBe(fresh.find(label));
    for (const host of ["gpu", "aws"]) expect(store.chatsOn(host)).toEqual(fresh.chatsOn(host));
    for (let at = 0; at < next; at++) {
      const id = `s${at}`;
      expect(store.has(id)).toBe(fresh.has(id));
      expect(store.harness(id)).toBe(fresh.harness(id));
      expect(store.host(id)).toBe(fresh.host(id));
      expect(store.run(id)).toEqual(fresh.run(id));
      expect(store.place(id)).toEqual(fresh.place(id));
      expect(store.get(id)).toEqual(fresh.get(id));
      expect(store.sender(id)?.name).toBe(fresh.sender(id)?.name);
    }
  }
});

test("a new chat listed among thousands costs its own names, not the list's", () => {
  const store = new SubsessionStore();
  let renamed = 0;
  store.subscribeNames(() => renamed++);
  const list = Array.from({ length: 3000 }, (_, at) => summary(`s${at}`, { name: `lane-${at}`, harness: "claude" }));
  store.set(list);
  const runs = store.run("s1");
  const before = renamed;
  const added = [...list, summary("new", { name: "lane-new", harness: "codex" })];
  store.set(added);
  expect(store.find("lane-new")).toBe("new");
  expect(store.harness("new")).toBe("codex");
  expect(renamed).toBe(before + 1);
  // What an unchanged chat's readers hold is the same object.
  expect(store.run("s1")).toBe(runs);
  // The same chats again, as new objects with the same fields: no name reader is told.
  store.set(added.map((entry) => ({ ...entry })));
  expect(renamed).toBe(before + 1);
});

test("a chat listed twice answers to every copy's names, live or archived as each copy is, and the later copy's fields", () => {
  const store = new SubsessionStore();
  let renamed = 0;
  store.subscribeNames(() => renamed++);
  // A chat moved from one machine to another: the one it left lists its closed copy, archived.
  const left = summary("moved", {
    name: "ovh/coord",
    peer: "ovh",
    harness: "codex",
    model: "sonnet",
    tags: ["archived"],
  });
  const runs = summary("moved", { name: "gpu/coord", peer: "gpu", harness: "claude", model: "opus", cwd: "/work" });
  const other = summary("other", { name: "aws/coord", peer: "aws", tags: ["archived"] });
  store.set([left, other, runs]);
  expect(store.find("gpu/coord")).toBe("moved");
  expect(store.find("ovh/coord")).toBe("moved");
  // "coord": live only in the moved chat's running copy, so it wins over the archived chat.
  expect(store.find("coord")).toBe("moved");
  expect(store.harness("moved")).toBe("claude");
  expect(store.run("moved")).toEqual({ model: "opus" });
  expect(store.sender("moved")).toBe(runs);
  expect(store.has("moved")).toBe(true);
  const told = renamed;
  // The same copies again, and the copies reordered among other chats: nobody is told.
  store.set([left, other, runs]);
  store.set([other, left, runs]);
  expect(renamed).toBe(told);
  // The archived copy leaves: its names go, the running copy's stay.
  store.set([other, runs]);
  expect(store.find("ovh/coord")).toBeUndefined();
  expect(store.find("gpu/coord")).toBe("moved");
  expect(renamed).toBeGreaterThan(told);
  // Each answer reads as a store given only that list.
  for (const list of [
    [left, other, runs],
    [runs, left],
    [left, left, other],
  ]) {
    store.set(list);
    const fresh = new SubsessionStore();
    fresh.set(list);
    for (const label of ["coord", "gpu/coord", "ovh/coord", "aws/coord"])
      expect(store.find(label)).toBe(fresh.find(label));
    expect(store.harness("moved")).toBe(fresh.harness("moved"));
    expect(store.sender("moved")).toBe(fresh.sender("moved"));
  }
});

test("a list naming chats twice costs the changed chat, not the list (Leo, 2026-11-14: infinite chats with flat CPU)", () => {
  // Leo's NIGHTLY, 2026-12-02: 11,046 listed chats, 1,084 of them listed twice (moved chats), so every list
  // rebuilt the whole name index in every open chat page (setTwice, 2.3 s of 10 s on the renderer's main thread).
  let reads = 0;
  const counted = (entry: ReturnType<typeof summary>) =>
    new Proxy(entry, {
      get(target, key, receiver) {
        reads += 1;
        return Reflect.get(target, key, receiver);
      },
    });
  const list = Array.from({ length: 3000 }, (_, at) =>
    counted(summary(`s${at}`, { name: `lane-${at}`, harness: "claude" })),
  );
  for (let at = 0; at < 300; at++)
    list.push(counted(summary(`s${at}`, { name: `ovh/lane-${at}`, peer: "ovh", tags: ["archived"] })));
  const store = new SubsessionStore();
  store.set(list);
  expect(store.find("lane-7")).toBe("s7");
  expect(store.find("ovh/lane-7")).toBe("s7");
  // One copy of a listed-twice chat changes in place, as the pane's list does.
  const next = list.slice();
  next[3007] = counted(summary("s7", { name: "ovh/lane-7b", peer: "ovh", tags: ["archived"] }));
  noteReplaced(list, next, [3007]);
  reads = 0;
  store.set(next);
  expect(reads).toBeLessThan(200);
  expect(store.find("ovh/lane-7b")).toBe("s7");
  expect(store.find("ovh/lane-7")).toBeUndefined();
  expect(store.find("lane-7")).toBe("s7");
  // The same chats in a new list: one identity check each, no entry's fields read.
  reads = 0;
  store.set(next.slice());
  expect(reads).toBeLessThan(3300 * 2);
});
