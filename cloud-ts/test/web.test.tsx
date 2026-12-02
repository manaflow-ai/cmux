import { expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import type { CreateThreadRequest, FromControl, HarnessInfo, StoredEvent, ThreadInfo, ToControl } from "@cloud-ts/protocol";
import { EFFORTS, effortChoices, harnessChoices, HARNESSES, modeChoices, modelChoices, modelsOf, MODES, parseRepo, valid } from "../apps/web/src/catalog.ts";
import { diffStat, lineDiff, looksLikeDiff, parseUnifiedDiff } from "../apps/web/src/diff.ts";
import { Markdown, parseBlocks, safeHref } from "../apps/web/src/markdown.tsx";
import { match } from "../apps/web/src/router.tsx";
import { searchThreads } from "../apps/web/src/search.ts";
import { Store } from "../apps/web/src/store.ts";
import { apply, emptyTranscript, splitAttachments, startSteps, withAttachments } from "../apps/web/src/transcript.ts";

// The web app's data layer and renderers, without a browser.

let seq = 0;
const ev = (e: unknown): StoredEvent => ({ seq: ++seq, ts: 0, ev: e as StoredEvent["ev"] });

function thread(patch: Partial<ThreadInfo> = {}): ThreadInfo {
  return { id: "th_1", title: "t", machineId: "m_1", sessionId: "s", agent: "echo", model: null, createdAt: 1, lastSeq: 0, status: "idle", marks: {}, ...patch };
}

class Kv {
  m = new Map<string, string>();
  getItem = (k: string) => this.m.get(k) ?? null;
  setItem = (k: string, v: string) => void this.m.set(k, v);
  removeItem = (k: string) => void this.m.delete(k);
}

function harness(kv = new Kv()) {
  const sent: ToControl[] = [];
  let resolveCreate!: (t: ThreadInfo) => void;
  const created: CreateThreadRequest[] = [];
  const store = new Store(
    {
      send: (m) => void sent.push(m),
      createThread: (req) => {
        created.push(req);
        return new Promise((r) => (resolveCreate = r));
      },
      lists: async () => ({ threads: [], machines: [] }),
    },
    kv,
    (f) => f(), // publish at once
  );
  return { store, sent, kv, created, resolveCreate: (t: ThreadInfo) => resolveCreate(t), receive: (m: FromControl) => store.receive(m) };
}

test("transcript: deltas merge, tools update in place, a turn end closes what was open", () => {
  seq = 0;
  const t = emptyTranscript();
  apply(t, ev({ t: "user", text: "do it" }));
  apply(t, ev({ t: "thinking", text: "hm" }));
  apply(t, ev({ t: "thinking", text: "m" }));
  apply(t, ev({ t: "tool", id: "a", title: "Edit x.ts", status: "pending" }));
  apply(t, ev({ t: "text", text: "Hel" }));
  apply(t, ev({ t: "text", text: "lo" }));
  apply(t, ev({ t: "tool", id: "a", title: "", status: "done", diffs: [{ path: "x.ts", oldText: "a\nb", newText: "a\nc" }], output: "ok" }));
  apply(t, ev({ t: "permission", id: "p1", title: "Run rm?", options: [{ id: "y", label: "Allow" }] }));
  apply(t, ev({ t: "plan", entries: [{ content: "one", status: "in_progress" }] }));
  apply(t, ev({ t: "plan", entries: [{ content: "one", status: "completed" }] }));
  expect(t.items.map((i) => i.k)).toEqual(["user", "thinking", "tool", "text", "permission", "plan"]);
  expect(t.items[1]).toMatchObject({ text: "hmm" });
  expect(t.items[2]).toMatchObject({ title: "Edit x.ts", status: "done", output: "ok" });
  expect(t.items[3]).toMatchObject({ text: "Hello" });
  expect(t.items[5]).toMatchObject({ entries: [{ status: "completed" }] });
  apply(t, ev({ t: "turn_end", stop: "cancelled" }));
  expect(t.items[4]).toMatchObject({ stale: true });
  expect(t.items.at(-1)).toMatchObject({ k: "stop", stop: "cancelled" });
  // A replayed event (resume overlap) changes nothing.
  expect(apply(t, { seq: 3, ts: 0, ev: { t: "text", text: "again" } })).toBe(false);
});

test("transcript: a unified diff in a tool's detail becomes a diff, other detail is output", () => {
  seq = 0;
  const t = emptyTranscript();
  apply(t, ev({ t: "tool", id: "a", title: "Edit", status: "done", detail: "--- a/f.ts\n+++ b/f.ts\n@@ -1,2 +1,2 @@\n a\n-b\n+c\n" }));
  apply(t, ev({ t: "tool", id: "b", title: "Bash", status: "done", detail: "hello\n" }));
  expect(t.items[0]).toMatchObject({ diffs: [{ path: "f.ts" }] });
  expect(t.items[1]).toMatchObject({ output: "hello\n", diffs: [] });
});

test("attachments ride in the prompt and come back out", () => {
  const raw = withAttachments("look at this", [{ name: "a.txt", text: "line 1\nline 2" }]);
  expect(splitAttachments(raw)).toEqual({ text: "look at this", attachments: [{ name: "a.txt", text: "line 1\nline 2" }] });
  expect(withAttachments("plain", [])).toBe("plain");
});

test("start steps follow the marks", () => {
  const steps = startSteps({ status: "starting", machineId: "m", marks: { received: 0, path: "pool", machine_claimed: 0.4, machine_ready: 0.6 } }, true);
  expect(steps.map((s) => s.state)).toEqual(["done", "done", "done", "active", "todo"]);
  expect(steps[1]!.label).toContain("warm spare");
  expect(startSteps({ status: "starting", machineId: null, marks: {} }, false)[0]!.state).toBe("active");
});

test("diff: line diff and unified parse", () => {
  const rows = lineDiff("a\nb\nc", "a\nx\nc");
  expect(rows.map((r) => r.t)).toEqual(["ctx", "del", "add", "ctx"]);
  expect(diffStat(rows)).toEqual({ add: 1, del: 1 });
  const text = "diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1 +1,2 @@\n one\n+two\ndiff --git a/y b/y\n--- a/y\n+++ b/y\n@@ -3 +3 @@\n-old\n+new\n";
  expect(looksLikeDiff(text)).toBe(true);
  expect(looksLikeDiff("just -- some text")).toBe(false);
  const files = parseUnifiedDiff(text);
  expect(files.map((f) => f.path)).toEqual(["x", "y"]);
  expect(files[1]!.rows!.map((r) => [r.t, r.a ?? r.b])).toEqual([["hunk", undefined], ["del", 3], ["add", 3]]);
});

test("markdown: blocks, an unclosed fence while streaming, no unsafe links", () => {
  const blocks = parseBlocks("# Title\n\ntext `a_b_c` and **bold**\n\n- one\n  - nested\n- two\n\n1. first\n\n| a | b |\n|---|--:|\n| 1 | 2 |\n\n```ts\nconst x = 1;");
  expect(blocks.map((b) => b.t)).toEqual(["h", "p", "list", "list", "table", "code"]);
  expect(blocks[5]).toMatchObject({ lang: "ts", text: "const x = 1;" });
  const html = renderToStaticMarkup(<Markdown text={"snake_case_name **b** [x](javascript:alert(1)) [ok](https://example.com) <img onerror=x>\n\n- [x] done\n- a\n  - b"} />);
  expect(html).toContain("snake_case_name");
  expect(html).toContain("<strong>b</strong>");
  expect(html).not.toContain("javascript:");
  expect(html).toContain('href="https://example.com"');
  expect(html).toContain("&lt;img");
  expect(html).toContain("<ul><li>b</li></ul>");
  expect(safeHref("//evil.example")).toBeNull();
});

test("router match, repo parsing, thread search", () => {
  expect(match("/app/machines/:id", "/app/machines/m_1")).toEqual({ id: "m_1" });
  expect(match("/app/machines/:id", "/app/machines")).toBeNull();
  expect(parseRepo("https://github.com/acme/site.git")).toEqual({ owner: "acme", name: "site" });
  expect(parseRepo("acme/site#dev")).toEqual({ owner: "acme", name: "site", ref: "dev" });
  expect(parseRepo("nope")).toBeNull();
  const list = [thread({ id: "1", title: "Fix login" }), thread({ id: "2", title: "Docs", repo: { owner: "acme", name: "site" }, status: "working" })];
  expect(searchThreads(list, "acme working").map((t) => t.id)).toEqual(["2"]);
  expect(searchThreads(list, "").length).toBe(2);
});

test("store: a new thread is on screen before the server answers, then takes the server id", async () => {
  const h = harness();
  const local = h.store.createThread({ prompt: "hello", agent: "echo" });
  expect(h.store.lists.threads[local]).toMatchObject({ status: "starting", title: "hello" });
  expect(h.store.view(local).items).toMatchObject([{ k: "user", text: "hello", pending: true }]);
  // Typed before the thread's agent exists: held here, not lost.
  expect(h.store.prompt(local, "and then this")).toBe("held");
  h.resolveCreate(thread({ id: "th_9", status: "starting", title: "hello" }));
  await Bun.sleep(0);
  expect(h.store.resolve(local)).toBe("th_9");
  expect(h.store.lists.threads[local]).toBeUndefined();
  h.store.open("th_9");
  expect(h.sent.at(-1)).toEqual({ op: "sub", threadId: "th_9", since: 0 });
  // The server has the thread, but no agent session yet: still held.
  expect(h.store.view("th_9").queue).toMatchObject([{ text: "and then this", held: true }]);
  seq = 0;
  h.receive({ op: "snapshot", threadId: "th_9", thread: thread({ id: "th_9", status: "working" }), events: [ev({ t: "user", text: "hello", id: "p_1" }), ev({ t: "text", text: "echo: hello" })] });
  // The stored message replaced the pending one, and the held one went out by itself: the
  // turn is running, so the server queues it.
  expect(h.sent.at(-1)).toEqual({ op: "prompt", threadId: "th_9", text: "and then this" });
  expect(h.store.view("th_9").queue).toEqual([]);
  expect(h.store.view("th_9").items).toMatchObject([{ k: "user", text: "hello" }, { k: "text" }, { k: "user", text: "and then this", pending: true }]);
  expect(h.store.view("th_9").items[0]).not.toHaveProperty("pending");
  // The server stored it and the machine queued it: it is in the queue, not in the timeline.
  h.receive({ op: "event", threadId: "th_9", e: ev({ t: "user", text: "and then this", id: "p_2" }) });
  h.receive({ op: "event", threadId: "th_9", e: ev({ t: "queue", items: [{ id: "p_2", text: "and then this" }] }) });
  expect(h.store.view("th_9").queue).toEqual([{ id: "p_2", text: "and then this" }]);
  expect(h.store.view("th_9").items.map((i) => i.k)).toEqual(["user", "text"]);
  h.receive({ op: "event", threadId: "th_9", e: ev({ t: "text", text: " more" }) });
  // The turn ends and the queued prompt's turn begins: it shows where its turn starts.
  h.receive({ op: "event", threadId: "th_9", e: ev({ t: "turn_end", stop: "end_turn" }) });
  h.receive({ op: "event", threadId: "th_9", e: ev({ t: "queue", items: [] }) });
  h.receive({ op: "event", threadId: "th_9", e: ev({ t: "turn_start", id: "p_2" }) });
  expect(h.store.view("th_9").queue).toEqual([]);
  expect(h.store.view("th_9").items).toMatchObject([{ k: "user", text: "hello" }, { k: "text", text: "echo: hello more" }, { k: "user", text: "and then this" }]);
  // A repeated thread update must not send anything twice.
  const n = h.sent.length;
  h.receive({ op: "thread", thread: thread({ id: "th_9", status: "idle" }) });
  expect(h.sent.length).toBe(n);
});

test("store: prompts go straight to the server's queue, steer and unqueue are its ops; a reload paints from this browser and resumes with since", () => {
  const kv = new Kv();
  const h = harness(kv);
  seq = 0;
  h.receive({ op: "thread", thread: thread({ status: "working" }) });
  h.store.open("th_1");
  h.receive({ op: "snapshot", threadId: "th_1", thread: thread({ status: "working" }), events: [ev({ t: "user", text: "q" }), ev({ t: "status", status: "working" }), ev({ t: "text", text: "par" })] });
  expect(h.store.prompt("th_1", "later")).toBe("sent");
  expect(h.sent.at(-1)).toEqual({ op: "prompt", threadId: "th_1", text: "later" });
  h.store.steer("th_1", "no, do this");
  expect(h.sent.at(-1)).toEqual({ op: "prompt", threadId: "th_1", text: "no, do this", steer: true });
  expect(h.sent.some((m) => m.op === "cancel")).toBe(false);
  h.receive({ op: "event", threadId: "th_1", e: ev({ t: "user", text: "later", id: "a" }) });
  h.receive({ op: "event", threadId: "th_1", e: ev({ t: "queue", items: [{ id: "a", text: "later" }] }) });
  h.receive({ op: "event", threadId: "th_1", e: ev({ t: "user", text: "no, do this", id: "b", steer: true }) });
  expect(h.store.view("th_1").queue).toEqual([{ id: "a", text: "later" }]);
  // The steered prompt is part of the running turn; the queued one is not in the timeline.
  expect(h.store.view("th_1").items).toMatchObject([{ k: "user", text: "q" }, { k: "text" }, { k: "user", text: "no, do this" }]);
  h.store.unqueue("th_1", "a");
  expect(h.sent.at(-1)).toEqual({ op: "unqueue", threadId: "th_1", promptId: "a" });
  // The queue changes when the server says so.
  expect(h.store.view("th_1").queue).toEqual([{ id: "a", text: "later" }]);
  h.receive({ op: "event", threadId: "th_1", e: ev({ t: "queue", items: [] }) });
  expect(h.store.view("th_1").queue).toEqual([]);
  h.receive({ op: "event", threadId: "th_1", e: ev({ t: "turn_end", stop: "cancelled" }) });
  h.receive({ op: "thread", thread: thread({ status: "idle" }) });
  // The dropped prompt never shows.
  expect(h.store.view("th_1").items.map((i) => i.k)).toEqual(["user", "text", "user", "stop"]);

  // A second page load with the same browser storage.
  const again = harness(kv);
  again.store.open("th_1");
  const v = again.store.view("th_1");
  expect(v.fromCache).toBe(true);
  expect(v.items.map((i) => i.k)).toEqual(["user", "text", "user", "stop"]);
  expect(v.queue).toEqual([]);
  expect(again.sent.at(-1)).toEqual({ op: "sub", threadId: "th_1", since: 8 });
  again.receive({ op: "snapshot", threadId: "th_1", thread: thread(), events: [{ seq: 9, ts: 0, ev: { t: "text", text: "tail" } }] });
  expect(again.store.view("th_1")).toMatchObject({ loaded: true });
  expect(again.store.view("th_1").items.at(-1)).toMatchObject({ k: "text", text: "tail" });
});

test("store: a question is a form of fields, answered with the answer op and closed by resolved", () => {
  const h = harness();
  seq = 0;
  h.receive({ op: "thread", thread: thread({ status: "working" }) });
  h.store.open("th_1");
  const fields = [
    { key: "db", title: "Database", kind: "select", options: [{ value: "pg", label: "Postgres" }], required: true },
    { key: "seed", kind: "boolean" },
  ];
  h.receive({
    op: "snapshot",
    threadId: "th_1",
    thread: thread({ status: "working" }),
    events: [ev({ t: "question", id: "ask_1", message: "Which database?", fields }), ev({ t: "question", id: "ask_2", message: "Other?", fields: [] }), ev({ t: "permission", id: "p", title: "Run?", options: [{ id: "allow", label: "Allow" }] })],
  });
  expect(h.store.view("th_1").items[0]).toMatchObject({ k: "question", id: "ask_1", message: "Which database?", fields: [{ key: "db", kind: "select", options: [{ value: "pg", label: "Postgres" }] }, { key: "seed", kind: "boolean" }], stale: false });
  h.store.answerQuestion("th_1", "ask_1", "accept", { db: "pg", seed: true });
  expect(h.sent.at(-1)).toEqual({ op: "answer", threadId: "th_1", requestId: "ask_1", action: "accept", content: { db: "pg", seed: true } });
  expect(h.store.view("th_1").items[0]).toMatchObject({ outcome: "accept", values: { db: "pg", seed: true } });
  h.store.answerQuestion("th_1", "ask_2", "decline");
  expect(h.sent.at(-1)).toEqual({ op: "answer", threadId: "th_1", requestId: "ask_2", action: "decline" });
  // Answered from another client, or cancelled by the machine: `resolved` closes the card.
  h.receive({ op: "event", threadId: "th_1", e: ev({ t: "resolved", id: "ask_1", kind: "question", outcome: "accept", content: { db: "pg", seed: false } }) });
  expect(h.store.view("th_1").items[0]).toMatchObject({ outcome: "accept", values: { db: "pg", seed: false }, stale: true });
  h.receive({ op: "event", threadId: "th_1", e: ev({ t: "resolved", id: "p", kind: "permission", outcome: "allow" }) });
  expect(h.store.view("th_1").items[2]).toMatchObject({ k: "permission", answered: "allow", stale: true });
  h.store.configure("th_1", { model: "opus" });
  expect(h.sent.at(-1)).toEqual({ op: "config", threadId: "th_1", model: "opus" });
});

test("catalog: pickers follow what the harness reported, and the built-in lists stand in until then", () => {
  expect(harnessChoices(undefined)).toEqual(HARNESSES);
  const list: HarnessInfo[] = [
    { id: "claude", name: "Claude Code", available: true, options: { model: "sonnet", models: [{ id: "sonnet", name: "Sonnet" }], efforts: [{ id: "high", name: "High" }], modes: [{ id: "dontAsk", name: "Don't ask" }, { id: "bypass", name: "Bypass" }], modeAliases: { bypassPermissions: "bypass" } } },
    { id: "gemini", name: "Gemini", available: true },
    { id: "codex", name: "Codex", available: false },
  ];
  expect(harnessChoices(list).map((c) => c.value)).toEqual(["claude", "gemini"]);
  expect(harnessChoices(list, "codex").at(-1)).toMatchObject({ value: "codex", label: "Codex (not installed)" });
  expect(harnessChoices([{ id: "codex", name: "Codex", available: false }]).map((c) => c.value)).toEqual(HARNESSES.map((c) => c.value));
  const o = list[0]!.options;
  expect(modelChoices("claude", o)).toEqual([{ value: "", label: "Default (Sonnet)" }, { value: "sonnet", label: "Sonnet", hint: undefined }]);
  expect(effortChoices(o).map((c) => c.value)).toEqual(["", "high"]);
  expect(modeChoices(o).map((c) => c.value)).toEqual(["default", "bypassPermissions", "dontAsk"]);
  // No report yet: the static lists.
  expect(modelChoices("claude", undefined)).toBe(modelsOf("claude"));
  expect(effortChoices(undefined)).toBe(EFFORTS);
  expect(modeChoices(undefined)).toBe(MODES);
  expect(valid(effortChoices(o), "max")).toBe("");
  expect(valid(modeChoices(o), "plan")).toBe("default");
});

test("store: answering a permission marks it and tells the server", () => {
  const h = harness();
  seq = 0;
  h.receive({ op: "thread", thread: thread({ status: "working" }) });
  h.store.open("th_1");
  h.receive({ op: "snapshot", threadId: "th_1", thread: thread({ status: "working" }), events: [ev({ t: "permission", id: "p", title: "Run?", options: [{ id: "allow", label: "Allow" }] })] });
  h.store.answer("th_1", "p", "allow");
  expect(h.sent.at(-1)).toEqual({ op: "permission", threadId: "th_1", requestId: "p", optionId: "allow" });
  expect(h.store.view("th_1").items[0]).toMatchObject({ answered: "allow" });
});
