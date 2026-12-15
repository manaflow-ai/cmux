import { afterEach, expect, test } from "bun:test";
import { createLanes, type Lanes, type LanesEnv } from "../schedule";
import { SessionListHost } from "./host";
import { listenForSessionList, receiveSessionList, resetSessionListReceiver } from "./receiver";
import {
  LIST_MAX_QUESTIONS,
  SessionListStore,
  type SessionListChange,
  type SessionListRow,
  type SessionListSnapshot,
} from "./store";

type Call = { method: string; params: Record<string, unknown> };

function engine() {
  let now = 0;
  let hidden = false;
  let frames: (() => void)[] = [];
  const tasks: (() => void)[] = [];
  const listeners = new Map<string, Set<() => void>>();
  const errors: unknown[] = [];
  const env: LanesEnv = {
    now: () => now,
    requestFrame: (callback) => frames.push(callback),
    postTask: (callback) => tasks.push(callback),
    setTimer: () => () => {},
    hidden: () => hidden,
    listen: (type, callback) => {
      const set = listeners.get(type) ?? new Set<() => void>();
      set.add(callback);
      listeners.set(type, set);
      return () => set.delete(callback);
    },
    reportError: (error) => errors.push(error),
  };
  const settle = () => new Promise<void>((resolve) => setTimeout(resolve, 0));
  return {
    env,
    errors,
    async frame() {
      const callbacks = frames;
      frames = [];
      for (const callback of callbacks) callback();
      await settle();
      for (let count = 0; count < 100 && tasks.length; count += 1) {
        tasks.shift()!();
        await settle();
      }
    },
    setHidden(value: boolean) {
      hidden = value;
      for (const callback of listeners.get("visibilitychange") ?? []) callback();
    },
    lanes(): Lanes {
      return createLanes(env);
    },
  };
}

const row = (id: string) => ({ sessionId: id, chatId: id, title: id });
const rowsChange = (sid: string, ids: string[]) => ({
  kind: "rows",
  sid,
  slot: "all",
  upserts: ids.map(row),
  remove: [],
  complete: true,
});

const pageChange = (sid: string, id: string, complete = true) => ({
  kind: "page" as const,
  sid,
  id,
  rows: [row("page-row")],
  hasBefore: false,
  hasAfter: false,
  complete,
  coldUnread: false,
  deeper: [],
  missing: [],
  unknown: [],
});

const lanesMade: Lanes[] = [];
afterEach(() => {
  for (const lanes of lanesMade) lanes.dispose();
  lanesMade.length = 0;
  resetSessionListReceiver();
});

test("registers before open, applies a batch once, and takes after subscribers", async () => {
  const clock = engine();
  const lanes = clock.lanes();
  lanesMade.push(lanes);
  const calls: Call[] = [];
  const host = new SessionListHost(
    async (method, params) => {
      calls.push({ method, params });
      if (method === "list.open") {
        receiveSessionList({ batch: 1, changes: [rowsChange(params.sid as string, ["a", "b"])] }, lanes);
        return { sid: params.sid };
      }
      return {};
    },
    new SessionListStore(),
    () => "s.1",
  );
  const opened = await host.open();
  expect(opened).toEqual({ sid: "s.1" });
  const snapshots: string[][] = [];
  host.store.subscribe("s.1", (snapshot) => snapshots.push(snapshot.slots.get("all")!.map((item) => item.sessionId)));
  await clock.frame();
  expect(snapshots).toEqual([["a", "b"]]);
  expect(calls.filter((call) => call.method === "list.taken").map((call) => call.params.batch)).toEqual([1]);
});

test("malformed and unknown changes never prevent one taken", async () => {
  const clock = engine();
  const lanes = clock.lanes();
  lanesMade.push(lanes);
  const calls: Call[] = [];
  const host = new SessionListHost(
    async (method, params) => {
      calls.push({ method, params });
      return method === "list.open" ? { sid: params.sid } : {};
    },
    new SessionListStore(),
    () => "s.1",
  );
  await host.open();
  listenForSessionList(lanes);
  receiveSessionList(
    {
      batch: 2,
      changes: [
        42,
        { kind: "rows", sid: "unknown", slot: "all", upserts: [], remove: [], complete: true },
        rowsChange("s.1", ["ok"]),
      ],
    },
    lanes,
  );
  await clock.frame();
  expect(
    host.store
      .snapshot("s.1")!
      .slots.get("all")!
      .map((item) => item.sessionId),
  ).toEqual(["ok"]);
  expect(calls.filter((call) => call.method === "list.taken").map((call) => call.params.batch)).toEqual([2]);
});

test("a serialized driver batch is applied once by the document store", async () => {
  const clock = engine();
  const lanes = clock.lanes();
  lanesMade.push(lanes);
  const calls: Call[] = [];
  const host = new SessionListHost(
    async (method, params) => {
      calls.push({ method, params });
      return method === "list.open" ? { sid: params.sid } : {};
    },
    new SessionListStore(),
    () => "s.serialized",
  );
  await host.open();
  const snapshots: string[][] = [];
  host.store.subscribe("s.serialized", (snapshot) =>
    snapshots.push(snapshot.slots.get("all")?.map((item) => item.sessionId) ?? []),
  );
  const batch = JSON.stringify({ batch: 8, changes: [rowsChange("s.serialized", ["driver-row"])] });
  receiveSessionList(JSON.parse(batch), lanes);
  await clock.frame();
  expect(snapshots).toEqual([["driver-row"]]);
  expect(calls.filter((call) => call.method === "list.taken")).toHaveLength(1);
});

test("question ids are opaque and a page event may beat its operation reply", async () => {
  const clock = engine();
  const lanes = clock.lanes();
  lanesMade.push(lanes);
  let answer: ((value: unknown) => void) | undefined;
  const host = new SessionListHost(
    async (method, params) => {
      if (method === "list.open") return { sid: params.sid };
      if (method === "list.page") {
        receiveSessionList({ batch: 3, changes: [pageChange(params.sid as string, "q1")] }, lanes);
        return new Promise((resolve) => (answer = resolve));
      }
      return {};
    },
    new SessionListStore(),
    () => "local.1",
  );
  await host.open();
  const seen: string[] = [];
  host.store.subscribe("local.1", (snapshot) => seen.push([...snapshot.questions.keys()][0] ?? ""));
  const page = host.page("local.1", { key: { origin: "local", chatId: "head" } }, "family");
  await clock.frame();
  expect(seen).toEqual([]);
  answer!({ id: "q1" });
  expect(await page).toBe("q1");
  expect(seen).toEqual(["q1"]);
  expect(host.store.snapshot("local.1")!.questions.get("q1")!.rows[0]!.sessionId).toBe("page-row");
});

test("question and wanted-key bounds are enforced, and completed questions free a slot", () => {
  const store = new SessionListStore();
  store.open("s.1");
  for (let index = 0; index < LIST_MAX_QUESTIONS; index += 1) store.questionAsked("s.1", `q${index}`, "family");
  expect(() => store.questionAsked("s.1", "q16", "family")).toThrow("list.busy");
  store.apply(pageChange("s.1", "q0"));
  store.commit("s.1");
  expect(() => store.questionAsked("s.1", "q16", "family")).not.toThrow();
});

test("on clears a lost state and closes one question without closing its sid", async () => {
  const clock = engine();
  const lanes = clock.lanes();
  lanesMade.push(lanes);
  const calls: Call[] = [];
  const host = new SessionListHost(
    async (method, params) => {
      calls.push({ method, params });
      return method === "list.open" ? { sid: params.sid } : {};
    },
    new SessionListStore(),
    () => "s.on",
  );
  await host.open();
  const id = (await host.page("s.on", {}, "family")) as string;
  host.store.apply({ kind: "off", sid: "s.on", code: "lost" });
  host.store.commit("s.on");
  expect(host.store.snapshot("s.on")?.off).toBe("lost");
  receiveSessionList({ batch: 9, changes: [{ kind: "on", sid: "s.on" }] }, lanes);
  await clock.frame();
  expect(host.store.snapshot("s.on")?.off).toBeUndefined();
  expect(await host.closeQuestion("s.on", id)).toEqual({ ok: true });
  expect(calls.filter((call) => call.method === "list.close")).toEqual([
    { method: "list.close", params: { sid: "s.on", id } },
  ]);
  expect(host.store.has("s.on")).toBe(true);
});

test("page refuses unknown caller fields before posting wire-shaped data", async () => {
  const host = new SessionListHost(
    async (method, params) => (method === "list.open" ? { sid: params.sid } : {}),
    new SessionListStore(),
    () => "s.request",
  );
  await host.open();
  expect(await host.page("s.request", { cursor: "wire" }, "family")).toEqual({ ok: false, code: "list.request" });
});

function countedRows(count: number, prefix: string) {
  let reads = 0;
  const rows: SessionListRow[] = Array.from({ length: count }, (_, index) => ({
    sessionId: `${prefix}-${index}`,
    get updatedMs() {
      reads += 1;
      return (index * 73) % count;
    },
  }));
  const expected = rows
    .map((row, index) => ({ row, rank: (index * 73) % count }))
    .sort((a, b) => b.rank - a.rank)
    .map(({ row }) => row);
  return { rows, expected, reads: () => reads };
}

test("live list sorting reads each activity key only once per projection", () => {
  for (const count of [128, 1_024]) {
    const store = new SessionListStore();
    const sid = "s.live";
    const fixture = countedRows(count, "live");
    store.open(sid);
    store.apply({ kind: "rows", sid, slot: "live", upserts: fixture.rows, remove: [], complete: true });
    const before = fixture.reads();
    store.commit(sid);
    const projected = store.snapshot(sid)!.slots.get("live")!;
    // sessionListOrder reads a present activity twice (type check and value).
    expect(fixture.reads() - before).toBe(count * 2);
    expect(projected.map((row) => row.sessionId)).toEqual(fixture.expected.map((row) => row.sessionId));
    expect(projected.every((row, index) => row === fixture.expected[index])).toBe(true);
    expect(Object.isFrozen(projected)).toBe(true);
  }
});

test("question pages also compute each order key once", () => {
  const store = new SessionListStore();
  const sid = "s.page";
  const fixture = countedRows(200, "page");
  store.open(sid);
  store.questionAsked(sid, "q", "family");
  store.apply({ ...pageChange(sid, "q"), rows: fixture.rows });
  const before = fixture.reads();
  store.commit(sid);
  const projected = store.snapshot(sid)!.questions.get("q")!.rows;
  expect(fixture.reads() - before).toBe(400);
  expect(projected.map((row) => row.sessionId)).toEqual(fixture.expected.map((row) => row.sessionId));
  expect(projected.every((row, index) => row === fixture.expected[index])).toBe(true);
  expect(Object.isFrozen(projected)).toBe(true);
});

test("list projection keeps fallback activity, origin and chat id ties in order", () => {
  const store = new SessionListStore();
  const sid = "s.ties";
  const rows: SessionListRow[] = [
    { sessionId: "first", chatId: "same", origin: "local", updatedMs: 7 },
    { sessionId: "z", origin: "remote", updatedMs: 7 },
    { sessionId: "old", lastActivity: 1 },
    { sessionId: "b", origin: "local", lastActivity: 7 },
    { sessionId: "second", chatId: "same", origin: "local", updatedMs: 7 },
    { sessionId: "new", updatedMs: 10, lastActivity: 0 },
    { sessionId: "a", origin: "local", updatedMs: 7 },
    { sessionId: "default" },
  ];
  store.open(sid);
  store.apply({ kind: "rows", sid, slot: "all", upserts: rows, remove: [], complete: true });
  store.commit(sid);
  expect(
    store
      .snapshot(sid)!
      .slots.get("all")!
      .map((row) => row.sessionId),
  ).toEqual(["new", "a", "b", "first", "second", "z", "old", "default"]);
});

test("session list publications preserve unchanged collection snapshots", () => {
  const store = new SessionListStore();
  const sid = "s.stable";
  store.open(sid);
  const publish = (change: SessionListChange) => {
    for (const touched of store.apply(change)) store.commit(touched);
    return store.snapshot(sid)!;
  };
  publish({ ...rowsChange(sid, ["a", "b"]), kind: "rows" });
  store.questionAsked(sid, "q", "family");
  publish(pageChange(sid, "q"));
  const initial = publish({ kind: "origin", sid, origin: "local", state: "ready" });
  const seen: SessionListSnapshot[] = [];
  const stop = store.subscribe(sid, (snapshot) => seen.push(snapshot));
  try {
    for (let i = 0; i < 20; i += 1) {
      const next = publish({ kind: "origin", sid, origin: "local", state: "ready" });
      expect(next.slots).toBe(initial.slots);
      expect(next.slotComplete).toBe(initial.slotComplete);
      expect(next.questions).toBe(initial.questions);
      expect(next.origins).toBe(initial.origins);
    }
    // Preserve the existing publication contract even when every collection is unchanged.
    expect(seen).toHaveLength(21);
    const lost = publish({ kind: "off", sid, code: "lost" });
    expect(lost.off).toBe("lost");
    expect(lost.slots).toBe(initial.slots);
    expect(lost.slotComplete).toBe(initial.slotComplete);
    expect(lost.questions).toBe(initial.questions);
    expect(lost.origins).toBe(initial.origins);
    const recovered = publish({ kind: "on", sid });
    expect(recovered.off).toBeUndefined();
    expect(recovered.slots).toBe(initial.slots);
    expect(recovered.slotComplete).toBe(initial.slotComplete);
    expect(recovered.questions).toBe(initial.questions);
    expect(recovered.origins).toBe(initial.origins);

    const origin = publish({ kind: "origin", sid, origin: "local", state: "offline" });
    expect(origin.origins).not.toBe(initial.origins);
    expect(origin.origins.get("local")?.state).toBe("offline");
    expect(origin.slots).toBe(initial.slots);
    expect(origin.slotComplete).toBe(initial.slotComplete);
    expect(origin.questions).toBe(initial.questions);
    expect(initial.origins.get("local")?.state).toBe("ready");

    const rows = publish({ ...rowsChange(sid, ["c"]), kind: "rows" });
    expect(rows.slots).not.toBe(initial.slots);
    expect(rows.slots.get("all")?.map((item) => item.sessionId)).toEqual(["a", "b", "c"]);
    expect(rows.questions).toBe(initial.questions);
    expect(rows.origins).toBe(origin.origins);
    expect(initial.slots.get("all")?.map((item) => item.sessionId)).toEqual(["a", "b"]);

    const page = publish({ ...pageChange(sid, "q"), rows: [row("new-page")] });
    expect(page.questions).not.toBe(initial.questions);
    expect(page.questions.get("q")?.rows.map((item) => item.sessionId)).toEqual(["new-page"]);
    expect(page.slots).toBe(rows.slots);
    expect(page.slotComplete).toBe(rows.slotComplete);
    expect(page.origins).toBe(origin.origins);
    expect(initial.questions.get("q")?.rows.map((item) => item.sessionId)).toEqual(["page-row"]);
  } finally {
    stop();
    store.close(sid);
  }
});

test("a shared row update rebuilds all affected session list projections", () => {
  const store = new SessionListStore();
  const a = "s.a";
  const b = "s.b";
  store.open(a);
  store.open(b);
  const publish = (change: SessionListChange) => {
    for (const touched of store.apply(change)) store.commit(touched);
  };
  publish({ ...rowsChange(a, ["shared"]), kind: "rows" });
  publish({ ...rowsChange(b, ["shared"]), kind: "rows" });
  store.questionAsked(b, "q", "family");
  publish({ ...pageChange(b, "q"), rows: [row("shared")] });
  const beforeA = store.snapshot(a)!;
  const beforeB = store.snapshot(b)!;
  publish({
    kind: "rows",
    sid: a,
    slot: "all",
    upserts: [{ ...row("shared"), title: "Updated" }],
    remove: [],
    complete: false,
  });
  const afterA = store.snapshot(a)!;
  const afterB = store.snapshot(b)!;
  expect(afterA.slots.get("all")?.[0]?.title).toBe("Updated");
  expect(afterA.slotComplete.get("all")).toBe(false);
  expect(afterA.questions).toBe(beforeA.questions);
  expect(afterB.slots.get("all")?.[0]?.title).toBe("Updated");
  expect(afterB.questions.get("q")?.rows[0]?.title).toBe("Updated");
  expect(afterB.origins).toBe(beforeB.origins);
  expect(beforeA.slots.get("all")?.[0]?.title).toBe("shared");
  expect(beforeA.slotComplete.get("all")).toBe(true);
  expect(beforeB.questions.get("q")?.rows[0]?.title).toBe("shared");
  store.close(a);
  store.close(b);
});

// Found by store.property.test.ts (every published snapshot equals a whole rebuild): a change that
// writes a question or a shared row without marking it dirty published the old one.
test("an error for a shown question publishes it failed", () => {
  const store = new SessionListStore();
  store.open("s.err");
  store.questionAsked("s.err", "q1", "family");
  store.apply(pageChange("s.err", "q1", false));
  store.commit("s.err");
  expect(store.snapshot("s.err")!.questions.get("q1")?.state).toBe("pending");
  store.apply({ kind: "error", sid: "s.err", id: "q1", code: "list.failed" });
  store.commit("s.err");
  expect(store.snapshot("s.err")!.questions.get("q1")?.state).toBe("failed");
  expect(store.snapshot("s.err")!.questions.get("q1")?.error).toBe("list.failed");
});

test("a page held for a renamed question refreshes the other sids that show its rows", () => {
  const store = new SessionListStore();
  store.open("s.a");
  store.open("s.b");
  store.apply({ kind: "rows", sid: "s.b", slot: "all", upserts: [row("shared")], remove: [], complete: true });
  store.commit("s.b");
  // The page beats its operation reply: it waits for the question's remote name.
  store.apply({ ...pageChange("s.a", "remote"), rows: [{ ...row("shared"), title: "Updated" }] });
  store.questionAsked("s.a", "local", "family");
  const touched = store.renameQuestion("s.a", "local", "remote");
  for (const sid of touched) store.commit(sid);
  expect([...touched].sort()).toEqual(["s.a", "s.b"]);
  expect(store.snapshot("s.a")!.questions.get("remote")?.rows[0]?.title).toBe("Updated");
  expect(store.snapshot("s.b")!.slots.get("all")?.[0]?.title).toBe("Updated");
});

test("a page whose rows name their chat by chatId alone refreshes the other sids that show them", () => {
  const store = new SessionListStore();
  store.open("s.a");
  store.open("s.b");
  store.apply({ kind: "rows", sid: "s.b", slot: "all", upserts: [row("shared")], remove: [], complete: true });
  store.commit("s.b");
  store.questionAsked("s.a", "q", "family");
  const touched = store.apply({
    ...pageChange("s.a", "q"),
    rows: [{ chatId: "shared", title: "Updated" } as unknown as SessionListRow],
  });
  for (const sid of touched) store.commit(sid);
  expect(store.snapshot("s.b")!.slots.get("all")?.[0]?.title).toBe("Updated");
});
