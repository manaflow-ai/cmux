// l10n-allow-file: fixture IDs and comments are not shipped UI.
// The session list as a row log with a cursor (acpmux hub/row_log.rs, Leo, 2026-11-12: "it's
// unacceptable to be having so many of these connectivity issues"). An acpmux with
// `session-list-follow-v1` stamps every list reply and `session_changed` with `listSeq`; a client
// that held the list whole asks a reconnect's or a lag's watch with `afterSeq` and reads only the
// rows changed and gone since, never the whole list again. An older acpmux is read as before.
import { expect, test } from "bun:test";
import { SESSION_LIST_FIELDS, SessionPager } from "../src/agent-session/acpmux/sessionPages";

type Row = { sessionId: string; updatedAt: number; title?: string; peer?: string };
type Call = { method: string; params: Record<string, unknown> };

/** A daemon that answers `replies` in turn, and a client holding `held`. */
function scripted(held: Row[], ...replies: unknown[]) {
  const calls: Call[] = [];
  const client = { held };
  const pager = new SessionPager<Row>(
    async (method, params) => {
      calls.push({ method, params });
      return replies.shift();
    },
    () => client.held,
  );
  pager.follows = true;
  return { calls, pager, client };
}

const row = (sessionId: string, updatedAt: number, extra: Partial<Row> = {}): Row => ({
  sessionId,
  updatedAt,
  ...extra,
});

/** Reads the first list (current to `seq` of run `epoch`) and holds it whole. */
async function listed(pager: SessionPager<Row>, client: { held: Row[] }) {
  const first = await pager.first();
  if (!first) throw new Error("no first page");
  client.held = pager.settle(first.sessions);
  pager.done(first.run);
}

test("a reconnect asks one watch from its cursor and no session pages", async () => {
  const { calls, pager, client } = scripted(
    [],
    { sessions: [row("a", 3), row("b", 2)], listSeq: 5, listEpoch: "e1" },
    { follow: true, sessions: [], gone: [], listSeq: 5, listEpoch: "e1", more: false },
  );
  await listed(pager, client);
  calls.length = 0;
  const again = await pager.first();
  expect(calls).toEqual([
    {
      method: "_acpmux/watch",
      params: { enabled: true, limit: 200, afterSeq: 5, listEpoch: "e1", fields: SESSION_LIST_FIELDS },
    },
  ]);
  // Nothing changed: the held rows, whole, with no page after.
  expect(again?.sessions.map((s) => s.sessionId)).toEqual(["a", "b"]);
  expect(again?.next).toBeUndefined();
});

test("discarded notices reset the list despite newer selected-chat notices", async () => {
  const { calls, pager, client } = scripted(
    [],
    { sessions: [row("selected", 1), row("other", 1)], listSeq: 5, listEpoch: "e1" },
    { sessions: [row("selected", 7), row("other", 6, { title: "renamed" })], listSeq: 7, listEpoch: "e1" },
  );
  await listed(pager, client);
  pager.share("hidden-cursor-reset");
  pager.keep();
  pager.invalidate(); // Discarded other-chat change 6.
  pager.fresh(7); // Selected-chat change must not hide the missing row.
  await listed(pager, client);
  expect(calls.at(-1)?.params.afterSeq).toBeUndefined();
  expect(client.held.find((session) => session.sessionId === "other")?.title).toBe("renamed");
});

test("a failed reset and notices missed during a read keep the cursor invalid", async () => {
  const calls: Call[] = [];
  const client = { held: [] as Row[] };
  let fail = false;
  const pager = new SessionPager<Row>(
    async (method, params) => {
      calls.push({ method, params });
      if (fail) throw new Error("offline");
      return { sessions: [row("selected", 1)], listSeq: 5, listEpoch: "e1" };
    },
    () => client.held,
  );
  pager.follows = true;
  await listed(pager, client);
  pager.invalidate();
  fail = true;
  await expect(pager.first()).rejects.toThrow("offline");
  fail = false;
  await listed(pager, client);
  expect(calls.at(-1)?.params.afterSeq).toBeUndefined();
  const reading = pager.first();
  pager.invalidate(); // Hidden after the request, before its response.
  pager.fresh(8);
  const page = await reading;
  client.held = pager.settle(page!.sessions);
  pager.done(page!.run);
  await listed(pager, client);
  expect(calls.at(-1)?.params.afterSeq).toBeUndefined();
});

test("a follow puts its rows in place, adds new ones and removes the gone", async () => {
  const { pager, client } = scripted(
    [],
    {
      sessions: [row("a", 3), row("b", 2), row("c", 1), row("p", 1, { peer: "vm" })],
      listSeq: 5,
      listEpoch: "e1",
    },
    {
      follow: true,
      sessions: [row("b", 9, { title: "renamed" }), row("d", 7)],
      // `c` went here; `p` went only on its peer, and the own row named `a` on vm never existed.
      gone: [{ sessionId: "c" }, { sessionId: "p", peer: "vm" }, { sessionId: "a", peer: "vm" }],
      listSeq: 9,
      listEpoch: "e1",
      more: false,
    },
  );
  await listed(pager, client);
  const followed = await pager.first();
  expect(followed?.sessions).toEqual([row("b", 9, { title: "renamed" }), row("d", 7), row("a", 3)]);
});

test("a follow's row replaces only its own copy: a local chat and a peer's of the same id stay two rows", async () => {
  const { pager, client } = scripted(
    [],
    { sessions: [row("s", 3), row("s", 2, { peer: "vm" })], listSeq: 5, listEpoch: "e1" },
    {
      follow: true,
      sessions: [row("s", 9, { peer: "vm", title: "renamed" })],
      gone: [],
      listSeq: 6,
      listEpoch: "e1",
      more: false,
    },
  );
  await listed(pager, client);
  const followed = await pager.first();
  expect(followed?.sessions).toEqual([row("s", 9, { peer: "vm", title: "renamed" }), row("s", 3)]);
});

test("a follow cut at its page size follows on from the position it reached", async () => {
  const { calls, pager, client } = scripted(
    [],
    { sessions: [row("a", 1)], listSeq: 2, listEpoch: "e1" },
    { follow: true, sessions: [row("b", 2)], gone: [], listSeq: 4, listEpoch: "e1", more: true },
    { follow: true, sessions: [row("c", 3)], gone: [{ sessionId: "a" }], listSeq: 6, listEpoch: "e1", more: false },
  );
  await listed(pager, client);
  calls.length = 0;
  const first = await pager.first();
  expect(calls.map((call) => call.params.afterSeq)).toEqual([2, 4]);
  expect(first?.sessions.map((s) => s.sessionId)).toEqual(["c", "b"]);
  client.held = pager.settle(first!.sessions);
  pager.done(first!.run);
  // The next follow starts where the last one ended.
  await pager.first();
  expect(calls.at(-1)?.params).toMatchObject({ afterSeq: 6, listEpoch: "e1" });
});

test("a follow that says more but leaves its position where it was asked ends, not asked again", async () => {
  const calls: Call[] = [];
  const client = { held: [] as Row[] };
  let answered = 0;
  const pager = new SessionPager<Row>(
    async (method, params) => {
      calls.push({ method, params });
      answered += 1;
      if (answered === 1) return { sessions: [row("a", 1)], listSeq: 2, listEpoch: "e1" };
      if (answered > 6) throw new Error("asked the same follow again and again");
      // Every follow after the first list stays at 4 and says there is more.
      return { follow: true, sessions: [row("b", 2)], gone: [], listSeq: 4, listEpoch: "e1", more: true };
    },
    () => client.held,
  );
  pager.follows = true;
  await listed(pager, client);
  calls.length = 0;
  const followed = await pager.first();
  // From 2 to 4 moved; asked at 4, the reply at 4 did not, so the follow ends there.
  expect(calls.map((call) => call.params.afterSeq)).toEqual([2, 4]);
  expect(followed?.sessions.map((s) => s.sessionId)).toEqual(["b", "a"]);
});

test("a reset answers the first page, which replaces the rows held", async () => {
  const { calls, pager, client } = scripted(
    [],
    { sessions: [row("a", 1), row("b", 2)], listSeq: 5, listEpoch: "e1" },
    // Another daemon run: it cannot follow e1's cursor.
    { reset: true, sessions: [row("x", 8)], listSeq: 2, listEpoch: "e2" },
    { follow: true, sessions: [], gone: [], listSeq: 2, listEpoch: "e2", more: false },
  );
  await listed(pager, client);
  const reset = await pager.first();
  expect(reset?.sessions.map((s) => s.sessionId)).toEqual(["x"]);
  client.held = pager.settle(reset!.sessions);
  pager.done(reset!.run);
  await pager.first();
  expect(calls.at(-1)?.params).toMatchObject({ afterSeq: 2, listEpoch: "e2" });
});

test("a notice older than the list the row came with does not replace it", async () => {
  const { calls, pager, client } = scripted(
    [],
    { sessions: [row("a", 5, { title: "new" })], listSeq: 9, listEpoch: "e1" },
    { follow: true, sessions: [], gone: [], listSeq: 12, listEpoch: "e1", more: false },
  );
  // Heard while the list was out: one change older than the reply, one newer.
  const listing = pager.first();
  pager.changedSession(row("a", 4, { title: "old" }), 7);
  pager.changedSession(row("b", 6), 10);
  const first = await listing;
  client.held = pager.settle(first!.sessions);
  pager.done(first!.run);
  expect(client.held).toEqual([row("b", 6), row("a", 5, { title: "new" })]);
  // After the list: a lower position is refused, a higher one taken and the cursor moves to it.
  expect(pager.fresh(8)).toBe(false);
  expect(pager.fresh(12)).toBe(true);
  // A notice with no position (an older acpmux) is always taken.
  expect(pager.fresh(undefined)).toBe(true);
  calls.length = 0;
  await pager.first();
  expect(calls[0]?.params).toMatchObject({ afterSeq: 12 });
});

test("a list not yet whole leaves no cursor: the next is read anew", async () => {
  const { calls, pager } = scripted(
    [],
    { sessions: [row("a", 1)], nextCursor: "c1", listSeq: 5, listEpoch: "e1" },
    { sessions: [row("a", 1)], listSeq: 6, listEpoch: "e1" },
  );
  await pager.first();
  // The connection dropped before the later pages came (no `done`).
  await pager.first();
  expect(calls.map((call) => call.params)).toEqual([
    { enabled: true, limit: 200, fields: SESSION_LIST_FIELDS },
    { enabled: true, limit: 200, fields: SESSION_LIST_FIELDS },
  ]);
});

test("an older acpmux is asked as before", async () => {
  // No capability: even with positions in its replies the watch never carries a cursor.
  const old = scripted([], { sessions: [row("a", 1)], listSeq: 5, listEpoch: "e1" }, { sessions: [row("a", 1)] });
  old.pager.follows = false;
  await listed(old.pager, old.client);
  await old.pager.first();
  expect(old.calls.map((call) => call.params)).toEqual([
    { enabled: true, limit: 200, fields: SESSION_LIST_FIELDS },
    { enabled: true, limit: 200, fields: SESSION_LIST_FIELDS },
  ]);
  // The capability but no positions in its replies (nothing to follow from).
  const bare = scripted([], { sessions: [row("a", 1)] }, { sessions: [row("a", 1)] });
  await listed(bare.pager, bare.client);
  await bare.pager.first();
  expect(bare.calls.map((call) => call.params)).toEqual([
    { enabled: true, limit: 200, fields: SESSION_LIST_FIELDS },
    { enabled: true, limit: 200, fields: SESSION_LIST_FIELDS },
  ]);
  expect(bare.pager.fresh(3)).toBe(true);
});

// A hidden page pauses its watch (direct.ts `pauseListWhileHidden`): acpmux sends it no other chat's
// change, and the selected chat's notices that still come leave the cursor where the pause froze
// it, so the page shown follows from there: one read of the rows changed while hidden.
test("a paused watch keeps its cursor and the next read follows from it", async () => {
  const { calls, pager, client } = scripted(
    [],
    { sessions: [row("a", 3), row("b", 2)], listSeq: 5, listEpoch: "e1" },
    {},
    {
      follow: true,
      sessions: [row("b", 9, { title: "renamed while hidden" })],
      gone: [],
      listSeq: 12,
      listEpoch: "e1",
      more: false,
    },
  );
  await listed(pager, client);
  calls.length = 0;
  expect(pager.pause()).toBe(true);
  expect(pager.paused).toBe(true);
  // Paused already: no second request.
  expect(pager.pause()).toBe(false);
  // The selected chat's change still comes, newer than the rows held, and is kept, but the cursor stays.
  expect(pager.fresh(11)).toBe(true);
  const shown = await pager.first();
  expect(calls).toEqual([
    { method: "_acpmux/watch", params: { enabled: false, limit: 1 } },
    {
      method: "_acpmux/watch",
      params: { enabled: true, limit: 200, afterSeq: 5, listEpoch: "e1", fields: SESSION_LIST_FIELDS },
    },
  ]);
  expect(pager.paused).toBe(false);
  expect(shown?.sessions.find((s) => s.sessionId === "b")?.title).toBe("renamed while hidden");
});

test("a read waits for the pause still out, so acpmux turns the watch on after it", async () => {
  const order: string[] = [];
  let answerPause: (value: unknown) => void = () => {};
  const pager = new SessionPager<Row>(async (_method, params) => {
    order.push(params.enabled === false ? "off" : "on");
    if (params.enabled === false) return new Promise((resolve) => (answerPause = resolve));
    return { sessions: [row("a", 3)], listSeq: 5, listEpoch: "e1" };
  });
  pager.follows = true;
  expect(pager.pause()).toBe(true);
  const reading = pager.first();
  await Promise.resolve();
  expect(order).toEqual(["off"]);
  answerPause({});
  const first = await reading;
  expect(order).toEqual(["off", "on"]);
  expect(first?.sessions.map((s) => s.sessionId)).toEqual(["a"]);
  expect(pager.paused).toBe(false);
});

test("a watch is not paused while a list is being read", async () => {
  let answer: (value: unknown) => void = () => {};
  const pager = new SessionPager<Row>(() => new Promise((resolve) => (answer = resolve)));
  const reading = pager.first();
  expect(pager.pause()).toBe(false);
  answer({ sessions: [], listSeq: 1, listEpoch: "e1" });
  await reading;
});
