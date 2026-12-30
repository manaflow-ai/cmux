import { expect, test } from "bun:test";
import { CloudClient } from "@cloud-ts/client";
import type { FromControl, StoredEvent, ThreadInfo, ToControl } from "@cloud-ts/protocol";
import { Store } from "../apps/web/src/store.ts";
import { compact } from "../server/control/src/db.ts";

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
  const live = client.live((m) => store.receive(m), undefined, {
    onSilent() {},
    socket: () => (line = socket()),
    after(ms, run) {
      if (ms === 300) redial = run;
      return () => {};
    },
  });
  const store: Store = new Store({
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
    wire, store, cache, view: () => store.view(thread.id),
    event: (e: StoredEvent) => receive({ op: "event", threadId: thread.id, e }),
    snapshot: (events: StoredEvent[], lastSeq = events.at(-1)?.seq ?? 0, status: ThreadInfo["status"] = "idle") =>
      receive({ op: "snapshot", threadId: thread.id, thread: { ...thread, status, lastSeq }, events: compact(events) }),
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
    if (acknowledged) p.event(user);
    const key = p.view().items[0]!.key;
    p.reconnect();
    expect(p.wire.at(-1)).toEqual({ op: "sub", threadId: thread.id, since: acknowledged ? 1 : 0 });
    p.snapshot([...(acknowledged ? [] : [user]), record(2, { t: "turn_end", id: "previous", stop: "end_turn" })]);
    expect(p.view().busy).toBe(true);
    const tail = [record(3, { t: "text", text: "ok" }), end];
    p.snapshot(tail);
    p.snapshot(tail);
    expect(p.view()).toMatchObject({ busy: false, working: false, items: [{ k: "user", key, id: "p1" }, { k: "text", text: "ok" }] });
    expect(p.wire.filter((m) => m.op === "prompt")).toHaveLength(1);

    const again = page(p.cache);
    expect(again.wire).toEqual([{ op: "sub", threadId: thread.id, since: 5 }]);
    expect(again.view().items).toEqual(p.view().items);
    again.store.prompt(thread.id, "continue");
    again.snapshot([end]);
    expect(again.view().busy).toBe(true);
    again.snapshot([record(6, { t: "user", text: "continue", id: "p2" }), record(7, { t: "turn_end", id: "p2", stop: "end_turn" })]);
    expect(again.view().busy).toBe(false);
    const users = again.view().items.filter((i) => i.k === "user");
    expect(users.map((i) => i.id)).toEqual(["p1", "p2"]);
    expect(new Set(users.map((i) => i.key)).size).toBe(2);
  });
}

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
