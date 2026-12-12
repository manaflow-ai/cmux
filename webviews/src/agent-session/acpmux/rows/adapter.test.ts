// The adapter over one chat's snapshots in turn: a row is adapted again only when it changed, or a
// turn's end when its group row did, and every other row keeps its view rows' objects.
import { expect, test } from "bun:test";
import { chatRowsFeed } from "../../../../test/support/chatRowsFeed";
import { ChatAdapter } from "./adapter";
import { continuesTurn, opensTurn } from "../turnStart";
import { ChatRowsHost, type ChatRowsPost } from "./host";
import { ChatRowStore } from "./store";
import type { ChatRow } from "./wire";

const row = (id: number, extra: Partial<ChatRow> = {}): ChatRow => ({
  id,
  rev: 1,
  kind: "text",
  at: 1794480726,
  open: false,
  body: { text: `r${id}` },
  est: 1,
  ...extra,
});

/// A chat opened on `rows`, with a way to send it an op.
async function chat(rows: ChatRow[]) {
  const store = new ChatRowStore();
  const post: ChatRowsPost = async (method, params) => (method === "chat.rows.open" ? { sid: params.sid } : {});
  const host = new ChatRowsHost(post, store, () => "c");
  await host.open("chat-1");
  const feed = chatRowsFeed(host, post);
  const send = (change: unknown) => feed([JSON.stringify(change)]);
  send({
    kind: "chatWindow",
    replaces: true,
    window: {
      sid: "c",
      cursor: 10,
      edition: 1,
      rows,
      hasBefore: false,
      hasAfter: false,
      queue: { entries: [], count: 0 },
    },
  });
  const op = (body: Record<string, unknown>) =>
    send({ kind: "chatOp", sid: "c", replay: false, op: { seq: 11, ...body } });
  return { snapshot: () => store.snapshot("c")!, op };
}

test("a new snapshot adapts only the rows that changed", async () => {
  const { snapshot, op } = await chat([row(1), row(2), row(3)]);
  const adapter = new ChatAdapter({ sessionId: "s1" });
  const first = adapter.adapt(snapshot()).rows;
  op({ op: "patch", row: row(2, { rev: 2, body: { text: "edited" } }) });
  const next = adapter.adapt(snapshot()).rows;
  expect(next[0]).toBe(first[0]!);
  expect(next[2]).toBe(first[2]!);
  expect(next[1]).not.toBe(first[1]!);
  expect(next[1]!.text).toBe("edited");
});

test("a turn's end is adapted again when its group row changes", async () => {
  const group = row(1, { kind: "group", body: { ms: 1000, calls: 1 } });
  const notice = row(2, {
    kind: "notice",
    group: 1,
    body: { notice: "turn_result", seq: 9 },
  });
  const { snapshot, op } = await chat([group, notice]);
  const adapter = new ChatAdapter({ sessionId: "s1" });
  expect(adapter.adapt(snapshot()).rows.map((summary) => summary.durationMs)).toEqual([1000]);
  op({ op: "patch", row: { ...group, rev: 2, body: { ms: 2500, calls: 2 } } });
  const [summary] = adapter.adapt(snapshot()).rows;
  expect(summary!.durationMs).toBe(2500);
  expect(summary!.toolCount).toBe(2);
});

test("a turn's end says it failed again only when the daemon's notice does", async () => {
  const end = (id: number, body: Record<string, unknown>) =>
    row(id, { kind: "notice", body: { notice: "turn_result", status: "failed", ...body } });
  const { snapshot } = await chat([end(1, { failedAgain: true }), end(2, {})]);
  const rows = new ChatAdapter({ sessionId: "s1" }).adapt(snapshot()).rows;
  expect(rows.map((summary) => summary.failedAgain)).toEqual([true, undefined]);
});

test("a decided ask adapted before the chat's harness is known names its mode once the harness is", async () => {
  const ask = row(1, {
    kind: "ask",
    body: {
      ask: "permission",
      permissionId: "perm1",
      decision: { kind: "fullAccess", mode: "acceptEdits" },
      request: {
        toolCall: { title: "Edit the plan", kind: "edit" },
        options: [],
      },
    },
  });
  const { snapshot } = await chat([ask]);
  // The page's context reads the harness from the chat list as each row is adapted.
  let harness: string | undefined;
  const adapter = new ChatAdapter({
    sessionId: "chat-1",
    get harness() {
      return harness;
    },
  });
  const mode = () => (adapter.adapt(snapshot()).rows[0] as { decision?: { mode?: string } }).decision?.mode;
  expect(mode()).toBe("Full access");
  harness = "claude";
  expect(mode()).toBe("Accept edits");
});

test("a tool call's times are the daemon's: started when its row is born, ended by a later patch", async () => {
  const call = row(1, {
    kind: "tool",
    open: true,
    body: {
      callId: "c1",
      title: "Read a.rs",
      kind: "read",
      status: "in_progress",
      startedAt: 6000,
    },
  });
  const { snapshot, op } = await chat([call]);
  const adapter = new ChatAdapter({ sessionId: "s1" });
  const tool = () =>
    (
      adapter.adapt(snapshot()).rows[0] as {
        items: { tool?: Record<string, unknown> }[];
      }
    ).items[0]!.tool!;
  expect(tool().startedAt).toBe(6000);
  expect(tool().endedAt).toBeUndefined();
  op({
    op: "patch",
    row: {
      ...call,
      rev: 2,
      open: false,
      body: { ...(call.body as Record<string, unknown>), status: "completed", endedAt: 7000 },
    },
  });
  expect(tool().startedAt).toBe(6000);
  expect(tool().endedAt).toBe(7000);
});

test("an inline queue prompt keeps one visible bubble and its own execution turn", async () => {
  const promptId = "queued-prompt";
  const anchor = row(2, {
    kind: "user",
    body: { text: "follow up", inlineQueue: "started", promptId },
  });
  const execution = row(4, {
    kind: "user",
    body: { text: "follow up", inlineQueueDelivery: true, promptId },
  });
  const { snapshot } = await chat([row(1), anchor, row(3), execution]);
  const adapter = new ChatAdapter({ sessionId: "s1" });

  const all = adapter.adapt(snapshot()).rows;
  expect(all.map((item) => item.id)).toEqual(["row-1", "row-2", "row-3", "row-4"]);
  expect(all[1]!.inlineQueue).toBe("started");
  expect(continuesTurn(all[1]!)).toBe(true);
  expect(all[3]!.incoming?.kind).toBe("hidden");
  expect(all[3]!.carries).toBe(all[1]!.id);
  expect(opensTurn(all[3]!)).toBe(true);

  const tail = await chat([row(3), execution]);
  const executionWithoutAnchor = adapter.adapt(tail.snapshot()).rows[1]!;
  expect(executionWithoutAnchor.incoming).toBeUndefined();
  expect(opensTurn(executionWithoutAnchor)).toBe(true);
});
