// Another agent's message waiting in the queue (direct.ts `queuedMessage`), read from the records
// acpmux really writes: a `queued` record (hub/queue.rs `enqueue`, its requeue in hub/digest.rs)
// with its `prompt` blocks, `control`, `trustGate`, `turnId`, and its sender as `fromAgent` or as
// `_meta.provenance` (prompt_provenance.rs `marked`). Every path that rebuilds the pane's queue row
// (`queuedEntry`: the record, a reorder or send-now, a send's state, acpmux's list in `mergeQueue`)
// keeps that message, and an edit (`queue_updated`, hub/queue_edit.rs) drops it, as acpmux drops
// the provenance and `fromAgent` (hub/queue.rs `restore_queue`).
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { mergeQueue, queuedMessage } from "./direct";
import type { AcpmuxRow } from "./model";
import { settleReact } from "../../../test/support/domTeardown";

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const saved = {
  window: "window" in scope,
  document: "document" in scope,
  values: { window: scope.window, document: scope.document },
};

beforeAll(() => {
  scope.window = dom.window;
  scope.document = dom.window.document;
});
afterAll(async () => {
  await settleReact();
  for (const key of ["window", "document"] as const)
    if (saved[key]) scope[key] = saved.values[key];
    else delete scope[key];
});

type Daemon = {
  emit: (target: string, step: unknown, at?: number) => void;
  touch: (target: string, fields: Record<string, unknown>, moved?: boolean) => void;
};
type Entry = {
  id: string;
  prompt: string;
  next?: boolean;
  inlineQueued?: true;
  message?: { name?: string; text?: string };
};
type Shown = { summary?: unknown; queue?: Entry[]; rows?: readonly AcpmuxRow[] };

const blocks = (text: string) => [{ type: "text", text }];

/// A `queued` record as hub/queue.rs `enqueue` writes it, with `fromAgent` for `acpmux send --from`.
const fromAgentRecord = (promptId: string, text: string, agent: string) => ({
  text,
  client: "acpmux",
  promptId,
  turnId: `t-${promptId}`,
  prompt: blocks(text),
  control: "local",
  trustGate: false,
  fromAgent: agent,
});

/// The same record for a session's message: no `fromAgent`, its sender in `_meta.provenance`
/// (prompt_provenance.rs `marked`).
const provenanceRecord = (promptId: string, text: string) => ({
  text,
  client: "acpmux",
  promptId,
  turnId: `t-${promptId}`,
  prompt: blocks(text),
  control: "local",
  trustGate: false,
  _meta: { provenance: { kind: "agent_message", from: "acp:s-deputy", fromName: "coord-deputy" } },
});

/// hub/digest.rs's requeue of a prompt a digest took back: `position` and `requeued`, as above.
const requeuedRecord = (promptId: string, text: string, agent: string) => ({
  ...fromAgentRecord(promptId, text, agent),
  position: 1,
  requeued: true,
});

test("queuedMessage reads acpmux's own queued record shapes", () => {
  expect(queuedMessage(fromAgentRecord("p1", "Build is green", "builder"))).toEqual({
    name: "builder",
    text: "Build is green",
    raw: "Build is green",
  });
  expect(queuedMessage(provenanceRecord("p2", "Rebase first"))).toEqual({
    name: "coord-deputy",
    sessionId: "s-deputy",
    text: "Rebase first",
    raw: "Rebase first",
  });
  expect(queuedMessage(requeuedRecord("p3", "From builder: Lint is green", "builder"))?.text).toBe("Lint is green");
  // The person's own prompt: the same record with no sender.
  const { fromAgent: _, ...person } = fromAgentRecord("p4", "Also update the comment", "builder");
  expect(queuedMessage({ ...person, client: "cmux-pane#1" })).toBeUndefined();
  // A `queue_updated` record (hub/queue_edit.rs) names no sender: an edit is the person's.
  const { _meta: _m, ...edited } = provenanceRecord("p2", "Rebase onto main first");
  expect(queuedMessage(edited)).toBeUndefined();
});

test("acpmux's list (mergeQueue) keeps the record's message, and its null fromAgent drops it", () => {
  const message = queuedMessage(provenanceRecord("p1", "Rebase first"))!;
  const current = [{ id: "p1", prompt: "Rebase first", message }];
  // acpmux names a provenance sender by its `fromName` (hub/turns.rs `agent_sender`), and the
  // record's message (with its session) stays; so it does from an older acpmux that lists none.
  for (const listed of [
    { promptId: "p1", prompt: "Rebase first", client: "acpmux", fromAgent: "coord-deputy" },
    { promptId: "p1", prompt: "Rebase first", client: "acpmux" },
  ])
    expect(mergeQueue(current, [listed])[0]?.message).toEqual(message);
  // `fromAgent: null` is the person's prompt: an edit acpmux made that the pane missed.
  expect(
    mergeQueue(current, [{ promptId: "p1", prompt: "Rebase first", fromAgent: null }])[0]?.message,
  ).toBeUndefined();
});

async function pane() {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const socket = new MockAcpmuxSocket(() => Promise.resolve());
  const daemon = socket as unknown as Daemon;
  const view = { shown: {} as Shown };
  const snapshots: Array<() => void> = [];
  const until = async (check: () => boolean) => {
    while (!check()) await new Promise<void>((resolve) => snapshots.push(resolve));
  };
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (snapshot) => {
      view.shown = snapshot as unknown as Shown;
      for (const wake of snapshots.splice(0)) wake();
    },
    undefined,
    () => socket as unknown as WebSocket,
  );
  await until(() => view.shown.summary !== undefined);
  return { daemon, view, until, id: mockHost.sessionId!, close: () => client.close?.() };
}

const senders = (shown: Shown) => (shown.queue ?? []).map((entry) => [entry.id, entry.message?.name ?? null]);

test("inline Antigravity prompts keep their enqueue order when another prompt runs first", async () => {
  const { daemon, view, until, id, close } = await pane();
  const mux = (kind: string, msg: Record<string, unknown>) => daemon.emit(id, { mux: kind, msg });
  const start = (promptId: string, text: string) =>
    mux("user_message", { promptId, turnId: `t-${promptId}`, text, prompt: blocks(text) });
  const queue = (promptId: string, text: string) =>
    mux("queued", { promptId, turnId: `t-${promptId}`, text, prompt: blocks(text), inlineQueued: true });
  const tool = (name: string) =>
    daemon.emit(id, {
      update: { sessionUpdate: "tool_call", toolCallId: name, kind: "execute", status: "in_progress", title: name },
    });
  const rows = () => view.shown.rows ?? [];
  const submission = (promptId: string) => rows().find((row) => row.promptId === promptId && row.inlineQueue);
  const toolRow = (name: string) => rows().findIndex((row) => row.items?.some((item) => item.tool?.title === name));
  try {
    start("run", "Start running");
    tool("before queue");
    queue("first", "Queued first");
    tool("after queue");
    queue("second", "Queued second");
    await until(() => submission("second")?.inlineQueue === "queued");
    expect(view.shown.queue).toMatchObject([
      { id: "first", inlineQueued: true },
      { id: "second", inlineQueued: true },
    ]);
    const before = toolRow("before queue");
    const after = toolRow("after queue");
    expect(before).toBeGreaterThanOrEqual(0);
    expect(rows().indexOf(submission("first")!)).toBeGreaterThan(before);
    expect(rows().indexOf(submission("first")!)).toBeLessThan(after);
    expect(rows().indexOf(submission("second")!)).toBeGreaterThan(after);
    const second = submission("second")!;

    mux("queue_updated", {
      promptId: "second",
      turnId: "t-second",
      text: "Edited second",
      prompt: blocks("Edited second"),
    });
    mux("queue_order", { promptId: "second", order: ["second", "first"], next: true });
    await until(() => view.shown.queue?.[0]?.id === "second");
    expect(submission("second")).toMatchObject({
      id: second.id,
      at: second.at,
      text: "Edited second",
      inlineQueue: "queued",
    });

    mux("turn_result", { turnId: "t-run", status: "cancelled" });
    mux("dequeued", { promptId: "second", turnId: "t-second" });
    start("second", "Edited second");
    await until(() => submission("second")?.inlineQueue === "starting");
    mux("turn_started", { promptId: "second", turnId: "t-second" });
    await until(() => submission("second")?.inlineQueue === "started");
    expect(submission("second")).toMatchObject({ id: second.id, at: second.at });
    expect(rows().filter((row) => row.text === "Edited second")).toHaveLength(1);
    expect(rows().find((row) => row.carries === second.id)).toMatchObject({ turnId: "t-second", text: "" });

    mux("queue_removed", { promptId: "first", turnId: "t-first" });
    await until(() => !submission("first"));
    expect(submission("second")?.inlineQueue).toBe("started");
  } finally {
    close();
  }
});

test("a queued agent's message keeps its sender on every rebuild of its row, and through an edit", async () => {
  const { daemon, view, until, id, close } = await pane();
  try {
    daemon.emit(id, { mux: "queued", msg: fromAgentRecord("p-bot", "Build is green", "builder") });
    daemon.emit(id, { mux: "queued", msg: provenanceRecord("p-dep", "Rebase first") });
    daemon.emit(id, { mux: "queued", msg: requeuedRecord("p-req", "Lint is green", "linter") });
    await until(() => view.shown.queue?.length === 3);
    expect(senders(view.shown)).toEqual([
      ["p-bot", "builder"],
      ["p-dep", "coord-deputy"],
      ["p-req", "linter"],
    ]);
    // Sent now (`queue_order` with `next`): every row is rebuilt.
    daemon.emit(id, { mux: "queue_order", msg: { promptId: "p-req", next: true, order: ["p-req", "p-bot", "p-dep"] } });
    await until(() => view.shown.queue?.[0]?.id === "p-req");
    expect(senders(view.shown)).toEqual([
      ["p-req", "linter"],
      ["p-bot", "builder"],
      ["p-dep", "coord-deputy"],
    ]);
    // acpmux's own list, as hub/views.rs lists it: a provenance sender by its `fromName`.
    daemon.touch(id, {
      queue: [
        { promptId: "p-req", prompt: "Lint is green", client: "acpmux", fromAgent: "linter" },
        { promptId: "p-bot", prompt: "Build is green", client: "acpmux", fromAgent: "builder" },
        { promptId: "p-dep", prompt: "Rebase first", client: "acpmux", fromAgent: "coord-deputy" },
      ],
    });
    await until(() => view.shown.queue?.[0]?.id === "p-req" && view.shown.queue.length === 3);
    expect(senders(view.shown)).toEqual([
      ["p-req", "linter"],
      ["p-bot", "builder"],
      ["p-dep", "coord-deputy"],
    ]);
    // The edit's record (hub/queue_edit.rs): it keeps its sender's provenance and names the
    // editor beside it (`editedBy`). The row stays the agent's, never the person's.
    daemon.emit(id, {
      mux: "queue_updated",
      msg: {
        promptId: "p-dep",
        turnId: "t-p-dep",
        text: "Rebase onto main first",
        prompt: blocks("Rebase onto main first"),
        control: "local",
        trustGate: false,
        _meta: {
          provenance: {
            kind: "agent_message",
            from: "fromAgent",
            fromName: "coord-deputy",
            to: id,
            verified: false,
            transport: "unix",
            editedBy: { actor: "owner" },
          },
        },
      },
    });
    await until(() => view.shown.queue?.[2]?.prompt === "Rebase onto main first");
    expect(senders(view.shown)).toEqual([
      ["p-req", "linter"],
      ["p-bot", "builder"],
      ["p-dep", "coord-deputy"],
    ]);
    expect((view.shown.queue?.[2]?.message as { edited?: boolean } | undefined)?.edited).toBe(true);
    // A later reorder rebuilds the rows again: the edited row stays the agent's, the others keep theirs.
    daemon.emit(id, { mux: "queue_order", msg: { promptId: "p-dep", next: true, order: ["p-dep", "p-req", "p-bot"] } });
    await until(() => view.shown.queue?.[0]?.id === "p-dep");
    expect(senders(view.shown)).toEqual([
      ["p-dep", "coord-deputy"],
      ["p-req", "linter"],
      ["p-bot", "builder"],
    ]);
  } finally {
    close();
  }
});
