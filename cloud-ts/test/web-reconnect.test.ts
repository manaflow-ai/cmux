import { expect, test } from "bun:test";
import { CloudClient } from "@cloud-ts/client";
import type { FromControl, StoredEvent, ThreadInfo, ToControl } from "@cloud-ts/protocol";
import { Store } from "../apps/web/src/store.ts";
import { compact } from "../server/control/src/db.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

const thread: ThreadInfo = { id: "th", sessionId: "session", machineId: "machine", agent: "echo", model: null, title: "chat", status: "idle", createdAt: 1, lastSeq: 0, marks: {} };
const record = (seq: number, ev: StoredEvent["ev"]): StoredEvent => ({ seq, ts: seq, ev });
const user = record(1, { t: "user", id: "p1", text: "continue" });
const end = record(5, { t: "turn_end", id: "p1", stop: "end_turn" });

// Use the web app's actual socket and store. Only the wire and reconnect clock are stand-ins.
function page(cache = new Map<string, string>()) {
  const wire: ToControl[] = [];
  const client = new CloudClient({ baseUrl: "http://localhost" });
  const socket = () => Object.assign(new EventTarget(), {
    readyState: WebSocket.OPEN, send: (raw: string) => wire.push(JSON.parse(raw)), close() {},
  }) as unknown as WebSocket;
  let line: WebSocket;
  let redial: () => void;
  const live = client.live((m) => store.receive(m), (state) => {
    if (state === "closed") store.disconnected();
  }, {
    onSilent() {},
    socket: () => (line = socket()),
    after(ms, run) {
      if (ms === 300) redial = run;
      return () => {};
    },
  });
  const store: Store = new Store({
    get connected() { return live.connected; },
    send: (m) => live.send(m),
    lists: async () => ({ threads: [thread], machines: [] }),
    createThread: () => { throw new Error("unexpected allocation"); },
  }, {
    getItem: (k) => cache.get(k) ?? null,
    setItem: (k, v) => cache.set(k, v),
    removeItem: (k) => cache.delete(k),
  }, (run) => run());
  store.open(thread.id);
  const receive = (m: FromControl) => line.onmessage!(new MessageEvent("message", { data: JSON.stringify(m) }));
  return {
    sentId() {
      const m = wire.findLast((msg) => msg.op === "prompt");
      if (m?.op !== "prompt") throw new Error("no send");
      return m.submissionId;
    },
    closing() {
      Object.assign(line, { readyState: WebSocket.CLOSING });
    },
    close() {
      const retired = line;
      retired.onclose!(new CloseEvent("close"));
      return { retired, redial };
    },
    receive, wire, store, cache, view: () => store.view(thread.id),
    event: (e: StoredEvent) => receive({ op: "event", threadId: thread.id, e }),
    snapshot: (events: StoredEvent[], lastSeq = events.at(-1)?.seq ?? 0, status: ThreadInfo["status"] = "idle") =>
      receive({ op: "snapshot", promptReceipts: true, threadId: thread.id, thread: { ...thread, status, lastSeq }, events: compact(events) }),
    reconnect(inFlight?: StoredEvent) {
      const late = line.onmessage!.bind(line);
      line.onclose!(new CloseEvent("close"));
      const deliver = (e: StoredEvent) => late(new MessageEvent("message", { data: JSON.stringify({ op: "event", threadId: thread.id, e }) }));
      if (inFlight) deliver(inFlight);
      redial();
      return deliver;
    },
  };
}

for (const acknowledged of [true, false]) {
  test(`reconnect after send (user event received: ${acknowledged}) restores Reply only for that prompt`, () => {
    const p = page();
    p.snapshot([]);
    p.store.prompt(thread.id, "continue");
    const mine = record(1, { t: "user", id: "p1", text: "continue", submissionId: p.sentId() });
    if (acknowledged) p.event(mine);
    const key = p.view().items[0]!.key;
    p.reconnect();
    expect(p.wire.at(-1)).toEqual({ op: "sub", threadId: thread.id, since: acknowledged ? 1 : 0 });
    p.snapshot([...(acknowledged ? [] : [mine]), record(2, { t: "turn_end", id: "previous", stop: "end_turn" })]);
    expect(p.view().busy).toBe(true);
    const tail = [record(3, { t: "text", text: "ok" }), end];
    p.snapshot(tail);
    p.snapshot(tail);
    expect(p.view()).toMatchObject({ busy: false, working: false, items: [{ k: "user", key, id: "p1" }, { k: "text", text: "ok" }] });
    expect(p.wire.filter((m) => m.op === "prompt")).toHaveLength(1);

    const again = page(p.cache);
    expect(again.wire).toEqual([{ op: "sub", threadId: thread.id, since: 5 }]);
    expect(again.view().items).toEqual(p.view().items);
    again.snapshot([], 5);
    again.store.prompt(thread.id, "continue");
    again.snapshot([end]);
    expect(again.view().busy).toBe(true);
    again.snapshot([record(6, { t: "user", text: "continue", id: "p2", submissionId: again.sentId() }), record(7, { t: "turn_end", id: "p2", stop: "end_turn" })]);
    expect(again.view().busy).toBe(false);
    const users = again.view().items.filter((i) => i.k === "user");
    expect(users.map((i) => i.id)).toEqual(["p1", "p2"]);
    expect(new Set(users.map((i) => i.key)).size).toBe(2);
  });
}

for (const delivery of ["live", "before receipt", "after receipt"]) {
  test(`a failed session restore releases Reply without a turn (disconnect: ${delivery})`, () => {
    const p = page();
    p.snapshot([]);
    p.store.prompt(thread.id, "continue");
    const mine = record(1, { t: "user", id: "p1", text: "continue", submissionId: p.sentId() });
    const error = record(2, { t: "error", message: "restore refused" });
    const failed = record(3, { t: "status", status: "error", detail: "restore refused" });
    if (delivery !== "before receipt") p.event(mine);
    if (delivery === "live") {
      p.event(error);
      // A settings refusal can also produce an error. Only the session status is terminal.
      expect(p.view().busy).toBe(true);
      p.event(failed);
    } else {
      p.reconnect();
      p.snapshot(delivery === "before receipt" ? [mine, error, failed] : [error, failed], 3, "error");
    }
    expect(p.view()).toMatchObject({ busy: false, working: false, items: [{ k: "user", id: "p1" }, { k: "error", message: "restore refused" }] });
    expect(p.wire.filter((m) => m.op === "prompt")).toHaveLength(1);
    p.store.prompt(thread.id, "continue");
    p.event(record(4, { t: "user", id: "p2", text: "continue", submissionId: p.sentId() }));
    p.event(failed);
    expect(p.view().busy).toBe(true);
    p.event(record(5, { t: "turn_end", id: "p2", stop: "end_turn" }));
    expect(p.view().busy).toBe(false);
    expect(p.wire.filter((m) => m.op === "prompt")).toHaveLength(2);
  });
}

test("a session failure leaves writes without receipts unconfirmed", () => {
  const p = page();
  p.snapshot([]);
  p.store.prompt(thread.id, "accepted");
  p.event(record(1, { t: "user", id: "p1", text: "accepted", submissionId: p.sentId() }));
  p.store.prompt(thread.id, "lost");
  const lost = p.sentId();
  p.reconnect();
  p.snapshot([record(2, { t: "error", message: "restore refused" }), record(3, { t: "status", status: "error" })], 3, "error");
  expect(p.view().items[1]).toMatchObject({ text: "lost", pending: true, unconfirmed: true });
  expect(p.view().busy).toBe(true);
  p.event(record(4, { t: "user", id: "p2", text: "lost", submissionId: lost }));
  p.event(record(5, { t: "turn_end", id: "p2", stop: "end_turn" }));
  expect(p.view().busy).toBe(false);
  expect(p.wire.filter((m) => m.op === "prompt")).toHaveLength(2);
});

test("a late duplicate cannot rewind since and make a compacted reply repeat its prefix", () => {
  const p = page();
  p.snapshot([user]);
  const first = record(2, { t: "text", text: "hello " });
  p.event(first);
  p.event(user);
  const stale = p.reconnect();
  const sub = p.wire.at(-1)!;
  if (sub.op !== "sub") throw new Error("expected a reconnect");
  const second = record(3, { t: "text", text: "world" });
  p.snapshot([first, second].filter((e) => e.seq > sub.since!));
  expect(p.view().items.at(-1)).toMatchObject({ text: "hello world" });
  expect(sub.since).toBe(2);
  stale(record(50, { t: "text", text: "retired socket" }));
  p.snapshot([user], 1, "working");
  expect(p.view().working).toBe(false);
  expect(p.view().items.at(-1)).toMatchObject({ text: "hello world" });
  p.reconnect();
  expect(p.wire.at(-1)).toEqual({ op: "sub", threadId: thread.id, since: 3 });
});

test("a closed socket and an empty snapshot cannot advance past unseen output", () => {
  const p = page();
  p.snapshot([user]);
  p.reconnect(record(20, { t: "text", text: "late" }));
  expect(p.wire.at(-1)).toEqual({ op: "sub", threadId: thread.id, since: 1 });
  p.snapshot([], 4);
  p.reconnect();
  expect(p.wire.at(-1)).toEqual({ op: "sub", threadId: thread.id, since: 1 });
  p.snapshot([record(2, { t: "text", text: "actual reply" })]);
  expect(p.view().items.at(-1)).toMatchObject({ text: "actual reply" });
});

for (const text of ["project:resume", "resume"]) {
  test(`a different device's resume cannot acknowledge a lost ${text} send`, () => {
    const a = page(), b = page();
    a.snapshot([]);
    b.snapshot([]);
    a.store.prompt(thread.id, text);
    a.reconnect();
    b.store.prompt(thread.id, "resume");
    const other = record(1, { t: "user", text: "resume", id: "b", submissionId: b.sentId() });
    const done = record(2, { t: "turn_end", id: "b", stop: "end_turn" });
    for (const p of [a, b]) p.snapshot([other, done]);
    expect(a.view().items).toMatchObject([{ text, pending: true, unconfirmed: true }, { text: "resume", id: "b" }]);
    expect(a.view().busy).toBe(true);
    expect(b.view().busy).toBe(false);
    expect(a.sentId()).not.toBe(b.sentId());
    expect(a.wire.filter((m) => m.op === "prompt")).toHaveLength(1);
    // An older peer's identical text without a receipt proves nothing either.
    a.event(record(3, { t: "user", text, id: "legacy" }));
    a.event(record(4, { t: "turn_end", id: "legacy", stop: "end_turn" }));
    expect(a.view().items[0]).toMatchObject({ text, pending: true });
    expect(a.view().busy).toBe(true);
    a.event(record(5, { t: "user", id: "a", text, submissionId: a.sentId() }));
    a.event(record(6, { t: "turn_end", id: "a", stop: "end_turn" }));
    expect(a.view().items[0]).toMatchObject({ text, id: "a" });
    expect(a.view().items[0]).not.toHaveProperty("unconfirmed");
    expect(a.view().busy).toBe(false);
  });
}

test("a turn can finish while another submission is still waiting for its own turn", () => {
  const p = page();
  p.snapshot([]);
  p.store.prompt(thread.id, "continue");
  p.event(record(1, { t: "user", text: "continue", id: "p1", submissionId: p.sentId() }));
  p.receive({ op: "thread", thread: { ...thread, status: "working" } });
  p.event(record(2, { t: "status", status: "working" }));
  p.event(record(3, { t: "turn_end", id: "other", stop: "cancelled" }));
  p.receive({ op: "thread", thread });
  expect(p.view().busy).toBe(true);
  p.event(record(4, { t: "turn_start", id: "p1" }));
  p.event(record(5, { t: "turn_end", id: "other", stop: "end_turn" }));
  expect(p.view().busy).toBe(true);
  p.event(record(6, { t: "turn_end", id: "p1", stop: "end_turn" }));
  expect(p.view().busy).toBe(false);
});

for (const steer of [false, true]) {
  test(`${steer ? "an accepted steer" : "a removed queue entry"} needs no independent end after reconnect`, () => {
    const p = page();
    p.snapshot([user, record(2, { t: "status", status: "working" }), record(3, { t: "turn_start", id: "p1" })], 3, "working");
    p.store.prompt(thread.id, "later", steer);
    p.event(record(4, { t: "user", text: "later", id: "p2", submissionId: p.sentId(), steer }));
    if (!steer) {
      p.event(record(5, { t: "queue", items: [{ text: "later", id: "p2" }] }));
      p.store.unqueue(thread.id, "p2");
      expect(p.view().queue).toHaveLength(1);
      p.event(record(6, { t: "queue", items: [] }));
    }
    expect(p.view().busy).toBe(true);
    p.reconnect();
    p.snapshot([record(7, { t: "turn_end", id: "p1", stop: "end_turn" }), record(8, { t: "status", status: "idle" })]);
    expect(p.view().busy).toBe(false);
    expect(p.view().queue).toHaveLength(0);
    expect(p.view().items.map((i) => i.k)).toEqual(steer ? ["user", "user"] : ["user"]);
  });
}

test("late open and close cannot drain the next socket's queued prompt", () => {
  const p = page();
  p.snapshot([]);
  const { retired, redial } = p.close();
  p.store.prompt(thread.id, "offline");
  retired.onopen!(new Event("open"));
  expect(p.wire.filter((m) => m.op === "prompt")).toHaveLength(0);
  redial();
  retired.onclose!(new CloseEvent("close"));
  expect(p.wire.map((m) => m.op)).toEqual(["sub", "sub", "prompt"]);
});

test("a live gap requests one compacted replay from the last contiguous event", () => {
  const p = page();
  p.snapshot([user]);
  const tail = [record(2, { t: "text", text: "hello " }), record(3, { t: "text", text: "world" })];
  p.event(tail[1]!);
  p.event(tail[0]!);
  p.event(tail[1]!);
  expect(p.wire).toEqual([{ op: "sub", threadId: thread.id, since: 0 }, { op: "sub", threadId: thread.id, since: 1 }]);
  p.snapshot(tail);
  expect(p.view().items.at(-1)).toMatchObject({ text: "hello world" });
});

test("live Control stores one turn for duplicate sends and replays its receipt to another socket", async () => {
  const dataDir = tempDir("web-receipt");
  const app = await start({ port: 0, dataDir, pool: {}, warmAgents: "", idlePauseMs: 0, development: false });
  const client = new CloudClient({ baseUrl: app.url });
  const seen: FromControl[] = [];
  const live = client.live((m) => seen.push(m));
  const until = async (check: () => boolean) => {
    for (let i = 0; i < 400; i++) {
      if (check()) return;
      await Bun.sleep(10);
    }
    throw new Error("missing echo event");
  };
  try {
    const { id } = await client.createThread({ agent: "echo", prompt: "begin" });
    await until(() => app.control.getThread(id)?.status === "idle");
    const since = app.control.getThread(id)!.lastSeq;
    const prompt = { op: "prompt", threadId: id, text: "continue", submissionId: "web-123" } as const;
    live.send({ op: "sub", threadId: id, since });
    live.send(prompt);
    live.send(prompt);
    // A later prompt on the same wire is a barrier behind the duplicate.
    live.send({ ...prompt, submissionId: "web-456" });
    await until(() => seen.filter((m) => m.op === "event" && m.e.ev.t === "turn_end").length >= 2);
    live.send({ ...prompt, text: "changed" });
    await until(() => seen.some((m) => m.op === "error"));
    expect(seen.find((m) => m.op === "error")).toMatchObject({ threadId: id, submissionId: "web-123", message: expect.stringContaining("different prompt") });
    const replay: FromControl[] = [];
    const again = client.live((m) => replay.push(m));
    try {
      again.send({ op: "sub", threadId: id, since });
      await until(() => replay.some((m) => m.op === "snapshot"));
      const snapshot = replay.find((m) => m.op === "snapshot")!;
      expect(snapshot.promptReceipts).toBe(true);
      const events = snapshot.events.map((e) => e.ev);
      const users = events.filter((e) => e.t === "user");
      expect(users.map((e) => e.submissionId)).toEqual(["web-123", "web-456"]);
      expect(new Set(users.map((e) => e.id)).size).toBe(2);
      expect(events.filter((e) => e.t === "turn_end").map((e) => e.id)).toEqual(users.map((e) => e.id));
      const http = await client.prompt(id, "bridge", { submissionId: "private-http-key" });
      await until(() => seen.some((m) => m.op === "event" && m.e.ev.t === "turn_end" && m.e.ev.id === http.promptId));
      const httpRow = app.control.events(id).map((e) => e.ev).find((e) => e.t === "user" && e.id === http.promptId);
      expect(httpRow).toMatchObject({ text: "bridge" });
      expect(httpRow).not.toHaveProperty("submissionId");
    } finally {
      again.close();
    }
  } finally {
    live.close();
    app.stop();
    removeDir(dataDir);
  }
}, 15_000);

test("a refusal belongs to one submission on one thread", () => {
  const p = page();
  p.snapshot([]);
  p.store.prompt(thread.id, "one");
  const submissionId = p.sentId();
  p.receive({ op: "error", message: "other request" });
  p.receive({ op: "error", threadId: "other", submissionId, message: "other chat" });
  p.receive({ op: "error", threadId: thread.id, submissionId: "another", message: "other send" });
  expect(p.view().busy).toBe(true);
  p.receive({ op: "error", threadId: thread.id, submissionId, message: "declined" });
  expect(p.view().busy).toBe(false);
  expect(p.view().items.at(-1)).toMatchObject({ k: "error", message: "declined" });
});

test("offline queue membership and removal survive compaction without repeating queue contents", () => {
  const p = page();
  p.snapshot([user, record(2, { t: "turn_start", id: "p1" })], 2, "working");
  p.store.prompt(thread.id, "remove this");
  p.reconnect();
  const queue = Array.from({ length: 100 }, (_, i) => record(i + 4, {
    t: "queue", items: [{ id: "p2", text: "remove this" }, { id: "p3", text: "keep" }],
  }));
  queue.push(record(104, { t: "queue", items: [{ id: "p3", text: "keep" }] }));
  expect(compact(queue)).toEqual([record(104, { t: "queue", items: [{ id: "p3", text: "keep" }], leftIds: ["p2"] })]);
  p.snapshot([
    record(3, { t: "user", text: "remove this", id: "p2", submissionId: p.sentId() }),
    ...queue, record(105, { t: "queue", items: [] }),
    record(106, { t: "turn_end", id: "p1", stop: "end_turn" }),
    record(107, { t: "status", status: "idle" }),
  ]);
  expect(p.view()).toMatchObject({ busy: false, queue: [], items: [{ id: "p1" }] });
  expect(page(p.cache).view().items).toEqual(p.view().items);
  // Leaving the queue can also precede a real start. Only that start restores the row.
  p.event(record(108, { t: "turn_start", id: "p2" }));
  expect(p.view().items.at(-1)).toMatchObject({ id: "p2", text: "remove this" });
});

for (const mode of ["live", "cached", "legacy"]) {
  test(`Stop closes the running turn's cards across a queued message (${mode})`, () => {
    const p = page();
    const turn = mode === "legacy" ? {} : { id: "p1" };
    p.snapshot([
      user, record(2, { t: "turn_start", ...turn }),
      record(3, { t: "tool", id: "tool", title: "Build", status: "running" }),
      record(4, { t: "question", id: "q", message: "Which port?", fields: [] }),
      record(5, { t: "permission", id: "r", title: "Run?", options: [] }),
      record(6, { t: "user", id: "p2", text: "later" }),
      record(7, { t: "queue", items: [{ id: "p2", text: "later" }] }),
    ], 7, "working");
    if (mode === "cached") p.store.close(thread.id);
    const a = mode === "cached" ? page(p.cache) : p;
    expect(a.view().queue).toEqual([{ id: "p2", text: "later" }]);
    const tail = [record(8, { t: "queue", items: [] }), record(9, { t: "turn_end", ...turn, stop: "cancelled" }), record(10, { t: "status", status: "idle" })];
    if (mode === "live") {
      a.receive({ op: "thread", thread });
      tail.forEach(a.event);
    } else {
      if (mode === "legacy") a.reconnect();
      expect(a.wire.at(-1)).toEqual({ op: "sub", threadId: thread.id, since: 7 });
      a.snapshot(tail);
    }
    expect(a.view()).toMatchObject({ busy: false, queue: [], items: [
      { id: "p1" }, { id: "tool", status: "failed" }, { id: "q", stale: true }, { id: "r", stale: true }, { k: "stop", stop: "cancelled" },
    ] });
    expect(page(a.cache).view().items).toEqual(a.view().items);
    expect(a.wire.every((m) => m.op === "sub")).toBe(true);
  });
}

for (const cached of [false, true]) {
  test(`Stop crosses a queued prompt and another tab's steer on an unnamed turn (cached: ${cached})`, () => {
    const p = page();
    p.snapshot([]);
    // An unrelated unconfirmed send is visible here but omitted from the cache.
    p.store.prompt(thread.id, "unconfirmed");
    p.snapshot([
      user, record(2, { t: "turn_start" }),
      record(3, { t: "tool", id: "tool", title: "Build", status: "pending" }),
      record(4, { t: "question", id: "q", message: "Which port?", fields: [] }),
      record(5, { t: "permission", id: "r", title: "Run?", options: [] }),
      record(6, { t: "user", id: "p2", text: "later" }),
      record(7, { t: "queue", items: [{ id: "p2", text: "later" }] }),
      record(8, { t: "user", id: "s", text: "adjust", steer: true }),
    ], 8, "working");
    if (cached) p.store.close(thread.id);
    else p.reconnect();
    const a = cached ? page(p.cache) : p;
    expect(a.wire.at(-1)).toEqual({ op: "sub", threadId: thread.id, since: 8 });
    expect(a.view().queue).toEqual([{ id: "p2", text: "later" }]);
    expect(a.view().items.slice(-4)).toMatchObject([{ status: "pending" }, { stale: false }, { stale: false }, { id: "s" }]);
    a.snapshot([
      record(9, { t: "queue", items: [] }), record(10, { t: "turn_end", stop: "cancelled" }),
      record(11, { t: "status", status: "idle" }),
    ]);
    const saved = page(a.cache);
    expect(saved.view()).toMatchObject({ busy: false, queue: [], items: [
      { id: "p1" }, { id: "tool", status: "failed" }, { id: "q", stale: true }, { id: "r", stale: true },
      { id: "s" }, { k: "stop", stop: "cancelled" },
    ] });
    expect(a.view().items.slice(cached ? 0 : 1)).toEqual(saved.view().items);
    expect(a.view().busy).toBe(!cached);
    if (!cached) expect(a.view().items[0]).toMatchObject({ text: "unconfirmed", pending: true, unconfirmed: true });
    expect(a.wire.filter((m) => m.op === "prompt")).toHaveLength(cached ? 0 : 1);
  });
}

const legacyKey = "cloud-ts.t." + thread.id;
const steered = [
  user, record(2, { t: "turn_start" }),
  record(3, { t: "tool", id: "tool", title: "Build", status: "pending" }),
  record(4, { t: "question", id: "q", message: "Which port?", fields: [] }),
  record(5, { t: "permission", id: "r", title: "Run?", options: [] }),
  record(6, { t: "user", id: "p2", text: "later" }),
  record(7, { t: "queue", items: [{ id: "p2", text: "later" }] }),
  record(8, { t: "user", id: "s", text: "adjust", steer: true }),
];
const stopped = [
  record(9, { t: "queue", items: [] }), record(10, { t: "turn_end", stop: "end_turn" }),
  record(11, { t: "status", status: "idle" }),
];

function oldCache(working: boolean) {
  // Before turn boundaries were saved, an accepted steer hid every preceding
  // card from cleanup. Even a cache past turn_end kept the open cards.
  const p = page();
  p.snapshot(steered, 8, "working");
  p.store.close(thread.id);
  const { items } = JSON.parse(p.cache.get(legacyKey)!);
  if (!working) items.find((i: { id: string }) => i.id === "p2").q = "left";
  return new Map([[legacyKey, JSON.stringify({ items, lastSeq: working ? 8 : 11, working })]]);
}

for (const working of [true, false]) {
  test(`an old cache with unverified cards replays once, even across disconnect (working: ${working})`, () => {
    const cache = oldCache(working);
    const before = cache.get(legacyKey);
    const p = page(cache);
    const sub: ToControl = { op: "sub", threadId: thread.id, since: 0 };
    expect(p.wire).toEqual([sub]);
    expect(p.view().items).toMatchObject([{ text: "continue" }, { text: "adjust" }]);
    expect(p.view().queue).toEqual(working ? [{ id: "p2", text: "later" }] : []);
    p.snapshot([], 0);
    expect(p.view().loaded).toBe(false);
    p.store.close(thread.id);
    expect(cache.get(legacyKey)).toBe(before);
    p.store.open(thread.id);
    const retired = p.reconnect();
    retired(record(12, { t: "text", text: "old socket" }));
    expect(p.wire).toEqual([sub, { op: "unsub", threadId: thread.id }, sub, sub]);
    const history = working ? steered : [...steered, ...stopped];
    p.snapshot(history, working ? 8 : 11, working ? "working" : "idle");
    const fresh = page();
    fresh.snapshot(history, working ? 8 : 11, working ? "working" : "idle");
    expect(p.view().items).toEqual(fresh.view().items);
    expect(p.view().queue).toEqual(fresh.view().queue);
    const again = page(cache);
    expect(again.wire).toEqual([{ ...sub, since: working ? 8 : 11 }]);
    if (working) {
      expect(again.view().items[2]).toMatchObject({ id: "q", stale: false });
      again.snapshot(stopped);
      fresh.snapshot(stopped);
    }
    expect(again.view()).toMatchObject({ busy: false, queue: [] });
    expect(again.view().items).toEqual(fresh.view().items);
    expect(again.view().items.slice(1, 4)).toMatchObject([{ status: "done" }, { stale: true }, { stale: true }]);
    expect(page(cache).wire).toEqual([{ ...sub, since: 11 }]);
    expect([...p.wire, ...again.wire].every((m) => m.op === "sub" || m.op === "unsub")).toBe(true);
  });
}

for (const named of [false, true]) {
  test(`an interrupted upgrade cannot resume after a rejected prefix (named: ${named})`, () => {
    const turn = named ? { id: "p1" } : {};
    const history = [
      user, record(2, { t: "turn_start", ...turn }), ...steered.slice(2), stopped[0]!,
      record(10, { t: "turn_end", stop: "end_turn", ...turn }), stopped[2]!,
      record(12, { t: "user", id: "next", text: "more" }),
      record(13, { t: "turn_start", id: "next" }),
      record(14, { t: "text", text: "résumé " }), record(15, { t: "text", text: "✓" }),
      record(16, { t: "turn_end", id: "next", stop: "end_turn" }), record(17, { t: "status", status: "idle" }),
    ];
    const cache = oldCache(false);
    const before = cache.get(legacyKey);
    const p = page(cache);
    const preview = p.view().items;
    p.snapshot(history.slice(0, 9), 17);
    expect(p.view().loaded).toBe(false);
    expect(cache.get(legacyKey)).toBe(before);
    p.reconnect();
    const sub: ToControl = { op: "sub", threadId: thread.id, since: 0 };
    expect(p.wire).toEqual([sub, sub]);

    // Reaching the saved cursor alone doesn't cover the advertised snapshot.
    p.snapshot(history.slice(0, 11), 17);
    p.event(user);
    expect(p.view().items).toEqual(preview);
    expect(cache.get(legacyKey)).toBe(before);
    p.reconnect();
    expect(p.wire).toEqual([sub, sub, sub]);
    p.snapshot(history);
    const fresh = page();
    fresh.snapshot(history);
    expect(cache.get(legacyKey)).toBe(fresh.cache.get(legacyKey));
    expect(p.view().items.at(-1)).toMatchObject({ k: "text", text: "résumé ✓" });
    const tail = { ...sub, since: 17 };
    p.reconnect();
    expect(p.wire).toEqual([sub, sub, sub, tail]);
    const reopened = page(cache);
    expect(reopened.wire).toEqual([tail]);
    expect(reopened.view().items).toEqual(fresh.view().items);
  });
}

test("an old working cache may receive its first card only after reconnect", () => {
  const cache = oldCache(true);
  const { items } = JSON.parse(cache.get(legacyKey)!);
  cache.set(legacyKey, JSON.stringify({ items: items.slice(0, 1), lastSeq: 2, working: true }));
  const a = page(cache);
  expect(a.wire).toEqual([{ op: "sub", threadId: thread.id, since: 0 }]);
  a.snapshot(steered, 8, "working");
  const reopened = page(cache);
  expect(reopened.wire[0]).toMatchObject({ since: 8 });
  reopened.snapshot(stopped);
  expect(reopened.view().items[2]).toMatchObject({ id: "q", stale: true });
});

test("only ambiguous cards need history, and a later open question stays answerable", () => {
  const clean = page();
  clean.snapshot([...steered, ...stopped]);
  const { items, lastSeq } = JSON.parse(clean.cache.get(legacyKey)!);
  expect(page(new Map([[legacyKey, JSON.stringify({ items, lastSeq })]])).wire[0]).toMatchObject({ since: 11 });
  const p = page(oldCache(false));
  p.snapshot([...steered, ...stopped, record(12, { t: "turn_start", id: "next" }),
    record(13, { t: "question", id: "next-q", message: "New port?", fields: [] }),
  ], 13, "working");
  expect(p.view().items[2]).toMatchObject({ id: "q", stale: true });
  expect(p.view().items.at(-1)).toMatchObject({ id: "next-q", stale: false });
  expect(p.wire).toEqual([{ op: "sub", threadId: thread.id, since: 0 }]);
  expect(page(p.cache).wire[0]).toMatchObject({ since: 13 });
});

test("a late named end cannot finish a newer unnamed turn or carry its cards across starts", () => {
  const p = page();
  p.snapshot([
    user, record(2, { t: "turn_start", id: "p1" }),
    record(3, { t: "question", id: "old", message: "Earlier?", fields: [] }),
    record(4, { t: "turn_start" }),
    record(5, { t: "tool", id: "new", title: "Build", status: "running" }),
    record(6, { t: "permission", id: "r", title: "Run?", options: [] }),
  ], 6, "working");
  p.event(record(7, { t: "turn_end", id: "p1", stop: "cancelled" }));
  expect(p.view().items).toMatchObject([{ id: "p1" }, { id: "old", stale: false }, { id: "new", status: "running" }, { id: "r", stale: false }]);
  p.snapshot([record(8, { t: "turn_end", stop: "end_turn" })]);
  expect(p.view()).toMatchObject({ busy: false, items: [
    { id: "p1" }, { id: "old", stale: false }, { id: "new", status: "done" }, { id: "r", stale: true },
  ] });
});

test("a steer does not end an open question, and only the owning turn can close it", () => {
  const p = page();
  p.snapshot([user, record(2, { t: "turn_start", id: "p1" }),
    record(3, { t: "question", id: "q", message: "Which port?", fields: [] }),
    record(4, { t: "user", id: "s", text: "adjust", steer: true }),
  ], 4, "working");
  p.reconnect();
  p.snapshot([record(5, { t: "turn_end", id: "other", stop: "cancelled" })], 5, "working");
  expect(p.view().items[1]).toMatchObject({ id: "q", stale: false });
  p.snapshot([record(6, { t: "turn_end", id: "p1", stop: "end_turn" })]);
  expect(p.view().items).toMatchObject([{ id: "p1" }, { id: "q", stale: true }, { id: "s" }]);
});

test("a steer on a cached working turn is part of that turn after reload", () => {
  const p = page();
  p.snapshot([user, record(2, { t: "turn_start", id: "p1" })], 2, "working");
  p.store.close(thread.id);
  const restored = page(p.cache);
  expect(restored.view().fromCache).toBe(true);
  restored.snapshot([], 2, "working");
  restored.store.steer(thread.id, "adjust");
  restored.snapshot([
    record(3, { t: "user", id: "s", text: "adjust", steer: true, submissionId: restored.sentId() }),
    record(4, { t: "turn_end", id: "other", stop: "end_turn" }),
  ], 4, "working");
  expect(restored.view().busy).toBe(true);
  restored.snapshot([end, record(6, { t: "status", status: "idle" })]);
  expect(restored.view().busy).toBe(false);
  expect(restored.view().items).toMatchObject([{ id: "p1" }, { id: "s" }]);
});

test("legacy unnumbered turn pair releases only an unambiguous acknowledged prompt", () => {
  for (const mode of ["own", "lost", "competing", "afterStatus"]) {
    const p = page();
    p.snapshot([]);
    p.store.prompt(thread.id, "continue");
    const events = [record(1, { t: "user", text: "continue", id: "p1", submissionId: mode === "lost" ? "other" : p.sentId() })];
    if (mode === "competing") events.push(record(2, { t: "user", text: "continue", id: "other" }));
    events.push(record(3, { t: "status", status: "working" }));
    if (mode === "afterStatus") events.push(record(4, { t: "user", text: "continue", id: "other" }));
    p.snapshot([...events, record(5, { t: "turn_start" }),
      record(6, { t: "turn_end", stop: "end_turn" }), record(7, { t: "status", status: "idle" })]);
    expect(p.view().busy).toBe(mode !== "own");
  }
});

test("a Control without receipts gets one send and only server-authored rows", () => {
  const p = page();
  p.receive({ op: "snapshot", threadId: thread.id, thread, events: [] });
  p.store.prompt(thread.id, "continue");
  expect(p.wire.at(-1)).toEqual({ op: "prompt", text: "continue", threadId: thread.id });
  expect(p.view().items).toHaveLength(0);
  p.event(user);
  p.event(record(2, { t: "turn_start" }));
  p.event(record(3, { t: "turn_end", stop: "end_turn" }));
  p.reconnect();
  expect(p.view()).toMatchObject({ busy: false, items: [{ id: "p1", text: "continue" }] });
  expect(p.wire.filter((m) => m.op === "prompt")).toHaveLength(1);
});

test("an empty queue alone does not remove an accepted prompt", () => {
  const p = page();
  p.snapshot([]);
  p.store.prompt(thread.id, "continue");
  p.snapshot([record(1, { t: "user", text: "continue", id: "a", submissionId: p.sentId() }),
    record(2, { t: "queue", items: [] }), record(3, { t: "turn_end", stop: "end_turn" })]);
  expect(p.view()).toMatchObject({ busy: true, items: [{ id: "a" }] });
});

for (const [before, after] of [[true, false], [true, true], [false, true]] as const) {
  test(`an offline send uses server rows until the replacement snapshot (receipts ${before} -> ${after})`, () => {
    const p = page();
    const snapshot = (supported: boolean) => p.receive({
      op: "snapshot", threadId: thread.id, thread, events: [], ...(supported ? { promptReceipts: true } : {}),
    });
    snapshot(before);
    const { redial } = p.close();
    p.store.prompt(thread.id, "offline");
    expect(p.wire.filter((m) => m.op === "prompt")).toHaveLength(0);
    expect(p.view().items).toHaveLength(0);
    redial();
    p.store.prompt(thread.id, "before snapshot");
    expect(p.view().items).toHaveLength(0);
    snapshot(after);
    const prompts = () => p.wire.filter((m) => m.op === "prompt");
    expect(prompts()).toEqual(["offline", "before snapshot"].map((text) => ({ op: "prompt", threadId: thread.id, text })));
    p.event(record(1, { t: "user", id: "a", text: "offline" }));
    p.event(record(2, { t: "turn_end", id: "a", stop: "end_turn" }));
    p.event(record(3, { t: "user", id: "b", text: "before snapshot" }));
    p.event(record(4, { t: "turn_end", id: "b", stop: "end_turn" }));
    expect(p.view()).toMatchObject({ busy: false, items: [{ id: "a" }, { id: "b" }] });
    p.store.prompt(thread.id, "follow");
    expect(!!p.sentId()).toBe(after);
    p.event(record(5, { t: "user", id: "c", text: "follow", submissionId: p.sentId() }));
    p.event(record(6, { t: "turn_end", id: "c", stop: "end_turn" }));
    expect(p.view()).toMatchObject({ busy: false, items: [{ id: "a" }, { id: "b" }, { id: "c" }] });
    p.reconnect();
    expect(prompts()).toHaveLength(3);
  });
}

test("a closing socket cannot lend its capability to a queued send or forget a prior attempt", () => {
  const p = page();
  p.snapshot([]);
  p.store.prompt(thread.id, "attempted");
  const first = p.sentId();
  expect(first).toBeTruthy();
  p.closing();
  p.store.prompt(thread.id, "queued");
  p.reconnect();
  p.receive({ op: "snapshot", threadId: thread.id, thread, events: [] });
  expect(p.wire.filter((m) => m.op === "prompt")).toEqual([
    { op: "prompt", threadId: thread.id, text: "attempted", submissionId: first },
    { op: "prompt", threadId: thread.id, text: "queued" },
  ]);
  expect(p.view().items).toMatchObject([{ text: "attempted", pending: true, unconfirmed: true }]);
});
