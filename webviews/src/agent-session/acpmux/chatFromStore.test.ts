// A chat drawn from the row store through the pane's client (direct.ts, rows/chatSource.ts), against
// the mock daemon with the hold (`attach-hold-v1`) and a host that serves `chat.rows.*`: the switch
// is asked before the v1 attach, which is the hold; the store's rows are the snapshot's; a text op
// draws once and runs none of v1's rebuild; a chat left and opened again draws its kept window
// before any change, and its first window replaces it in one step. With the chat list still out, the
// open asks the switch and draws from its attach alone (decision 289). The recording's rows are of kind
// `assistant`, which the adapter draws nothing of; here they are read as `text` rows.
import { afterAll, beforeAll, expect, test, beforeEach } from "bun:test";
import { readFileSync } from "node:fs";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import { hasStreamingReply } from "./followUpMode";
import type { AcpmuxRow } from "./model";
import { HOLD_KINDS } from "./rows/holdKinds";
import { resetChatRowsReceiver, listenForChatRows } from "./rows/receiver";
import type { Lanes } from "./schedule";

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const had = { window: "window" in scope, document: "document" in scope };
const before = { window: scope.window, document: scope.document };
beforeAll(() => {
  scope.window = dom.window;
  scope.document = dom.window.document;
  scope.cmuxAcpmuxMockCapabilities = ["attach-hold-v1"];
});
afterAll(async () => {
  delete scope.cmuxAcpmuxMockCapabilities;
  (await import("./native")).setNativeHost(undefined);
  await settleReact();
  for (const key of ["window", "document"] as const)
    if (had[key]) scope[key] = before[key];
    else delete scope[key];
});
/// The document's receiver applies each batch at once, in the receiving task: these tests are about
/// what a batch draws, not when (rows/receiver.test.ts covers the frame pacing).
beforeEach(() => {
  const slice = { timeLeft: () => Number.POSITIVE_INFINITY, shouldYield: () => false };
  const lanes: Lanes = {
    frame: (_key, fn) => void fn(slice),
    idle: (_key, fn) => void fn(slice),
    inputPending: () => false,
    yield: () => Promise.resolve(),
    flush: () => {},
    dispose: () => {},
  };
  listenForChatRows(lanes);
});

const settle = async (done: () => boolean) => {
  // timeout: a mock daemon and host answer in microtasks; past 2 s a wait names what it waited on, not a hang.
  const deadline = performance.now() + 2_000;
  while (!done()) {
    if (performance.now() > deadline) throw new Error(`timed out waiting for ${done.toString()}`);
    await new Promise((resolve) => setTimeout(resolve, 0));
  }
};

const FIXTURES = `${import.meta.dir}/../../../../Packages/macOS/CmuxNext/Tests/Fixtures/AgentChatStream`;
/// The chat recording's change strings by step, for sid `sid`, its rows read as text rows.
function recorded(step: string, sid: string): string[] {
  const out: string[] = [];
  let inside = false;
  for (const text of readFileSync(`${FIXTURES}/chat.jsonl`, "utf8").split("\n")) {
    if (!text.trim()) continue;
    const line = JSON.parse(text) as unknown;
    if (line && typeof line === "object" && "step" in line) inside = line.step === step;
    else if (inside && typeof line === "string")
      out.push(line.replaceAll('"kind":"assistant"', '"kind":"text"').replaceAll('"rows.1"', JSON.stringify(sid)));
  }
  return out;
}

type Row = { id: string; kind: string };
type Hooks = { answer: (method: string, params: any) => Promise<unknown> };

test("a chat on the store: switch first, the hold, its rows, and its kept window", async () => {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const { mockSessions } = await import("./mockFixture");
  const { setNativeHost } = await import("./native");
  const [a, b] = mockSessions.map((session) => session.sessionId);
  // A page a host already opened a chat on: its open guesses the switch and asks it before any attach.
  (await import("./rows/chatSource")).resetChatRowsState("on");
  // Daemon requests and host posts, in the order the page made them.
  const asked: { to: string; method: string; params: any }[] = [];
  const sids = new Map<string, string>();
  // While set, the host answers an open only once it settles.
  let gate: Promise<void> | undefined;
  setNativeHost(async (method, params) => {
    asked.push({ to: "host", method, params });
    if (method !== "chat.rows.open") return null;
    sids.set(String(params.chat), String(params.sid));
    await gate;
    return { sid: params.sid };
  });
  class Held extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const hooks = this as unknown as Hooks;
      const answer = hooks.answer.bind(this);
      hooks.answer = async (method, params) => {
        asked.push({ to: "daemon", method, params });
        if (method !== "_acpmux/attach" || params.hold !== true) return answer(method, params);
        const page = (await answer(method, { sessionId: params.sessionId })) as any;
        return { session: page.session, lastSeq: page.lastSeq, presence: {}, readThrough: null, hold: true };
      };
    }
  }
  let snapshots = 0;
  let rows: Row[] = [];
  const client = await AcpmuxDirectClient.connect(
    { ...mockHost, sessionId: a },
    (snapshot) => {
      snapshots += 1;
      rows = snapshot.rows as Row[];
    },
    undefined,
    () => new Held() as unknown as WebSocket,
  );
  const direct = client as any;
  // As the host calls it: the document's receiver, which the client installed before its first open.
  // Each batch under its own number, as AcpmuxChatRowsHost numbers them: since #47334 a batch under the
  // number of the one last applied is the host's repeat of it, taken again and not applied.
  let batch = 0;
  const feed = (changes: string[]) =>
    (globalThis as { cmuxChatRows?: { receive(event: unknown): void } }).cmuxChatRows!.receive({
      batch: (batch += 1),
      changes,
    });
  try {
    await settle(() => asked.some((ask) => ask.method === "_acpmux/attach" && ask.params.sessionId === a));
    // The switch is asked, then the v1 attach is the hold: no page, no log read.
    const open = asked.findIndex((ask) => ask.method === "chat.rows.open" && ask.params.chat === a);
    const attach = asked.findIndex((ask) => ask.method === "_acpmux/attach" && ask.params.sessionId === a);
    expect(open).toBeGreaterThanOrEqual(0);
    expect(open).toBeLessThan(attach);
    expect(asked[attach]!.params).toEqual({
      sessionId: a,
      hold: true,
      eventStream: true,
      kinds: [...HOLD_KINDS],
      visible: expect.any(Boolean),
      attending: expect.any(Boolean),
    });

    // The store's window is the snapshot's rows.
    feed(recorded("window", sids.get(a)!));
    feed(recorded("ops", sids.get(a)!).slice(0, 2));
    await settle(() => rows.some((row) => row.id === "row-12"));
    expect(rows.map((row) => row.id)).toEqual(Array.from({ length: 12 }, (_, n) => `row-${n + 1}`));

    // One text op: one snapshot, and none of v1's rebuild or reduce.
    let v1 = 0;
    for (const name of ["rebuild", "reduce"]) {
      const real = direct[name].bind(direct);
      direct[name] = (...args: unknown[]) => {
        v1 += 1;
        return real(...args);
      };
    }
    const drawn = snapshots;
    const shown = rows;
    feed(recorded("ops", sids.get(a)!).filter((line) => line.includes('"op":"text"')));
    expect(snapshots).toBe(drawn + 1);
    expect(v1).toBe(0);
    expect(rows.filter((row, at) => row !== shown[at]).map((row) => row.id)).toEqual(["row-12"]);

    // Another chat: the first is closed, keeping its settled rows (row 12 is still open).
    await client.select(b!);
    expect(asked.some((ask) => ask.method === "chat.rows.close" && ask.params.sid === sids.get(a))).toBe(true);
    feed(recorded("window", sids.get(b!)!));

    // Back to the first: its kept window is drawn before any change, and stays while its open is out.
    let answer = () => {};
    gate = new Promise((resolve) => (answer = resolve));
    const back = client.select(a!);
    expect(rows.map((row) => row.id)).toEqual(Array.from({ length: 11 }, (_, n) => `row-${n + 1}`));
    const kept = rows;
    await settle(() => asked.at(-1)?.method === "chat.rows.open" && asked.at(-1)?.params.chat === a);
    answer();
    await back;
    expect(rows).toBe(kept);
    // Its first window replaces it in one step.
    const before = snapshots;
    feed(recorded("window", sids.get(a)!));
    expect(snapshots).toBe(before + 1);
    expect(rows.map((row) => row.id)).toEqual(Array.from({ length: 11 }, (_, n) => `row-${n + 1}`));
    expect(rows).not.toBe(kept);

    // Left for no chat: its sub on the store is closed, not kept open behind the pane.
    direct.leave();
    await settle(() => asked.some((ask) => ask.method === "chat.rows.close" && ask.params.sid === sids.get(a)));
  } finally {
    client.close?.();
    resetChatRowsReceiver();
  }
});

test("a daemon that grants no row store: one select per chat, and the next chat is not asked of the store", async () => {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const { mockSessions } = await import("./mockFixture");
  const { setNativeHost } = await import("./native");
  const [a, b] = mockSessions.map((session) => session.sessionId);
  (await import("./rows/chatSource")).resetChatRowsState("on");
  const asked: { to: string; method: string; params: any }[] = [];
  const sids = new Map<string, string>();
  setNativeHost(async (method, params) => {
    asked.push({ to: "host", method, params });
    if (method !== "chat.rows.open") return null;
    sids.set(String(params.chat), String(params.sid));
    return { sid: params.sid };
  });
  class Logged extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const hooks = this as unknown as Hooks;
      const answer = hooks.answer.bind(this);
      hooks.answer = async (method, params) => {
        asked.push({ to: "daemon", method, params });
        if (method !== "_acpmux/attach" || params.hold !== true) return answer(method, params);
        const page = (await answer(method, { sessionId: params.sessionId })) as any;
        return { session: page.session, lastSeq: page.lastSeq, presence: {}, readThrough: null, hold: true };
      };
    }
  }
  const client = await AcpmuxDirectClient.connect(
    { ...mockHost, sessionId: a },
    () => {},
    undefined,
    () => new Logged() as unknown as WebSocket,
  );
  const attaches = (chat: string) =>
    asked.filter((ask) => ask.method === "_acpmux/attach" && ask.params.sessionId === chat);
  try {
    await settle(() => sids.has(a!));
    // The daemon's upgrade is refused: the host's client ends the chat's sub with `surface_off`.
    (globalThis as { cmuxChatRows?: { receive(event: unknown): void } }).cmuxChatRows!.receive({
      batch: 1,
      changes: [JSON.stringify({ kind: "chatError", sid: sids.get(a!), method: "sub", id: null, code: "surface_off" })],
    });
    // The chat falls to v1 once: its hold, then one plain attach.
    await settle(() => attaches(a!).some((ask) => ask.params.hold !== true));
    expect(attaches(a!).filter((ask) => ask.params.hold !== true)).toHaveLength(1);

    // The next chat is not asked of the store: one plain attach, no hold, no second select.
    const posted = asked.length;
    await client.select(b!);
    await settle(() => attaches(b!).length > 0);
    const after = asked.slice(posted);
    expect(after.some((ask) => ask.method === "chat.rows.open")).toBe(false);
    expect(attaches(b!)).toHaveLength(1);
    expect(attaches(b!)[0]!.params.hold).toBeUndefined();

    // The client connects again (`open`, as its reconnect does): that daemon may grant the store,
    // so the next chat is asked of it again.
    await (client as any).open();
    const reconnected = asked.length;
    await client.select(a!);
    await settle(() => asked.slice(reconnected).some((ask) => ask.method === "chat.rows.open"));
    expect(asked.slice(reconnected).find((ask) => ask.method === "chat.rows.open")!.params.chat).toBe(a);
  } finally {
    client.close?.();
    resetChatRowsReceiver();
  }
});

/// A daemon with the hold whose chat list never answers, and a host that answers `chat.rows.open`
/// with `open`: the open's chat comes from its early attach alone (decision 289). With `list`, the
/// list answers once it settles.
/// `surfaces`: the daemon's handshake names them as the `acpmux.v2` surfaces it serves, and the
/// page reaches it at a loopback address, as the app's pane does (its origin guess then holds).
/// `afterHold`: that handshake answers only once the chat's hold is asked.
async function listOut(
  open: (params: any) => Promise<unknown>,
  list?: Promise<void>,
  said?: "on",
  surfaces?: string[],
  afterHold = false,
) {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const { mockSessions } = await import("./mockFixture");
  const { setNativeHost } = await import("./native");
  const { resetChatRowsState } = await import("./rows/chatSource");
  resetChatRowsState(said);
  const a = mockSessions[0]!.sessionId;
  const asked: { to: string; method: string; params: any }[] = [];
  setNativeHost(async (method, params) => {
    asked.push({ to: "host", method, params });
    return method === "chat.rows.open" ? open(params) : null;
  });
  class ListOut extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const hooks = this as unknown as Hooks;
      const answer = hooks.answer.bind(this);
      hooks.answer = async (method, params) => {
        asked.push({ to: "daemon", method, params });
        if (method === "_acpmux/watch") return list ? list.then(() => answer(method, params)) : new Promise(() => {});
        if (method === "initialize" && surfaces) {
          if (afterHold) await settle(() => asked.some((ask) => ask.method === "_acpmux/attach" && ask.params.hold));
          const reply = (await answer(method, params)) as any;
          return { ...reply, _meta: { acpmux: { ...reply._meta.acpmux, v2Surfaces: surfaces } } };
        }
        if (method !== "_acpmux/attach" || params.hold !== true) return answer(method, params);
        const page = (await answer(method, { sessionId: params.sessionId })) as any;
        return { session: page.session, lastSeq: page.lastSeq, presence: {}, readThrough: null, hold: true };
      };
    }
  }
  let rows: Row[] = [];
  const connecting = AcpmuxDirectClient.connect(
    { ...mockHost, sessionId: a, ...(surfaces ? { endpoint: "ws://127.0.0.1:1/acp" } : {}) },
    (snapshot) => {
      rows = snapshot.rows as Row[];
    },
    undefined,
    () => new ListOut() as unknown as WebSocket,
  ).then((client) => client as any);
  const hostPosts = () => asked.filter((ask) => ask.to === "host" && ask.method.startsWith("chat.rows."));
  const attaches = () => asked.filter((ask) => ask.method === "_acpmux/attach" && ask.params.sessionId === a);
  return { a, b: mockSessions[1]!.sessionId, asked, connecting, rows: () => rows, hostPosts, attaches };
}

test("an early attach the open dropped while its switch was out, for a chat no longer shown, is never sent", async () => {
  const { AcpmuxDirectClient } = await import("./direct");
  // The client as its open asks the attach with the list, before `connect` answers: the pick below
  // lands while that open is still out, as a person's click can.
  const proto = AcpmuxDirectClient.prototype as any;
  const askEarly = proto.askEarly;
  let opening: any;
  const caught = (client: unknown) => (opening = client);
  proto.askEarly = function (this: unknown, ...args: unknown[]) {
    caught(this);
    return askEarly.apply(this, args);
  };
  let listed = () => {};
  const list = new Promise<void>((resolve) => (listed = resolve));
  let answerA = () => {};
  const gateA = new Promise<void>((resolve) => (answerA = resolve));
  // The first open (the early attach's switch, for the tab's chat) waits on `answerA`.
  let first = true;
  const run = await listOut(
    async (params) => {
      if (first) {
        first = false;
        await gateA;
      }
      return { sid: params.sid };
    },
    list,
    "on",
  );
  try {
    await settle(() => run.hostPosts().some((post) => post.method === "chat.rows.open" && post.params.chat === run.a));
    proto.askEarly = askEarly;
    // Another chat is picked with the switch for the first still out (well within `OPEN_ANSWER_MS`);
    // then the list answers, and the open drops the early attach of the chat no longer shown.
    const picking = opening.select(run.b);
    listed();
    await settle(() => opening.selectedSessionId === run.b && !opening.earlyAttach);
    answerA();
    await picking;
    await run.connecting;
    for (let turn = 0; turn < 10; turn += 1) await new Promise((resolve) => setTimeout(resolve, 0));
    expect(run.attaches()).toHaveLength(0);
  } finally {
    proto.askEarly = askEarly;
    opening?.close?.();
    resetChatRowsReceiver();
  }
});

test("with the list still out, a host without chat.rows: the chat draws from its attach, one host post", async () => {
  const run = await listOut(() =>
    Promise.reject(
      Object.assign(new Error("unknown"), {
        code: "native.invalid_request",
        details: { protocol: "cmux.protocol.unknown_op" },
      }),
    ),
  );
  const client = await run.connecting;
  try {
    await settle(() => run.rows().length > 0);
    // A page no host has opened a chat on guesses no switch (0-RTT, #55175): its plain attach goes out
    // with initialize, then one open is asked of the host and refused, and the chat attaches plain
    // again, not the hold. Once per page: the refusal leaves the switch off for every later open.
    expect(run.hostPosts().map((post) => post.method)).toEqual(["chat.rows.open"]);
    expect(run.attaches()).toHaveLength(2);
    expect(run.attaches().map((ask) => ask.params.hold)).toEqual([undefined, undefined]);
    const open = run.asked.findIndex((ask) => ask.method === "chat.rows.open");
    const attaches = run.asked.flatMap((ask, at) => (ask.method === "_acpmux/attach" ? [at] : []));
    expect(attaches[0]).toBeLessThan(open);
    expect(open).toBeLessThan(attaches[1]!);
    expect(client.selectedSessionId).toBe(run.a);
  } finally {
    client.close?.();
    resetChatRowsReceiver();
  }
});

test("with the list still out, a host that opens: the hold's reply gives the row and the first window draws", async () => {
  let sid = "";
  const run = await listOut(
    async (params) => {
      sid = String(params.sid);
      return { sid };
    },
    undefined,
    "on",
  );
  const client = await run.connecting;
  try {
    await settle(() => run.attaches().length > 0);
    expect(run.attaches()[0]!.params).toEqual({
      sessionId: run.a,
      hold: true,
      eventStream: true,
      kinds: [...HOLD_KINDS],
      visible: expect.any(Boolean),
      attending: expect.any(Boolean),
    });
    (globalThis as { cmuxChatRows?: { receive(event: unknown): void } }).cmuxChatRows!.receive({
      batch: 1,
      changes: recorded("window", sid),
    });
    await settle(() => run.rows().length === 11);
    expect(run.rows().map((row) => row.id)).toEqual(Array.from({ length: 11 }, (_, n) => `row-${n + 1}`));
    // The chat's row came from the hold's reply: the list never answered.
    expect(client.sessions.map((row: { sessionId: string }) => row.sessionId)).toContain(run.a);
    expect(run.hostPosts().filter((post) => post.method === "chat.rows.open")).toHaveLength(1);
  } finally {
    client.close?.();
    resetChatRowsReceiver();
  }
});

/// The chat's saved copy as the host serves it to a restarted page (`__snapshot/chat.js`), here only
/// its word on the switch (chatSnapshot/shared.ts `ChatSnapshot.rows`).
const SNAPSHOT_GLOBAL = "__cmuxChatSnapshot";

test("a restarted page whose saved copy says the store was on: its first attach is the hold, no v1 page", async () => {
  scope[SNAPSHOT_GLOBAL] = { rows: "on" };
  let sid = "";
  // A fresh page: page memory says nothing of the switch, only the copy does.
  const run = await listOut(async (params) => {
    sid = String(params.sid);
    return { sid };
  });
  const client = await run.connecting;
  try {
    await settle(() => run.attaches().length > 0);
    // The switch is asked with the handshake, before any attach, and the one attach is the hold.
    const open = run.asked.findIndex((ask) => ask.method === "chat.rows.open" && ask.params.chat === run.a);
    const attach = run.asked.findIndex((ask) => ask.method === "_acpmux/attach" && ask.params.sessionId === run.a);
    expect(open).toBeGreaterThanOrEqual(0);
    expect(open).toBeLessThan(attach);
    expect(run.attaches()[0]!.params.hold).toBe(true);
    (globalThis as { cmuxChatRows?: { receive(event: unknown): void } }).cmuxChatRows!.receive({
      batch: 1,
      changes: recorded("window", sid),
    });
    await settle(() => run.rows().length === 11);
    expect(run.attaches().map((ask) => ask.params.hold)).toEqual([true]);
    expect(run.hostPosts().filter((post) => post.method === "chat.rows.open")).toHaveLength(1);
  } finally {
    client.close?.();
    resetChatRowsReceiver();
    delete scope[SNAPSHOT_GLOBAL];
  }
});

test("a saved copy that says on, to a daemon without the hold this time: the chat opens on v1", async () => {
  scope[SNAPSHOT_GLOBAL] = { rows: "on" };
  // The daemon no longer names the hold (an older one, or a remote host's): the guess misses.
  scope.cmuxAcpmuxMockCapabilities = [];
  // The list answers: a missed guess opens the chat again as the handshake says, after the list.
  const run = await listOut(async (params) => ({ sid: params.sid }), Promise.resolve());
  const client = await run.connecting;
  try {
    await settle(() => run.rows().length > 0);
    // Whatever went out on the guess, the chat's attach is v1's plain one and its store sub is let go.
    expect(run.attaches().at(-1)!.params.hold).toBeUndefined();
    const opened = run.hostPosts().filter((post) => post.method === "chat.rows.open");
    const closed = run.hostPosts().filter((post) => post.method === "chat.rows.close");
    expect(closed).toHaveLength(opened.length);
    expect(client.selectedSessionId).toBe(run.a);
  } finally {
    client.close?.();
    resetChatRowsReceiver();
    delete scope[SNAPSHOT_GLOBAL];
    scope.cmuxAcpmuxMockCapabilities = ["attach-hold-v1"];
  }
});

// The shipped default: a daemon with the hold and no `acpmux.v2` chat surface. Each new page asked the
// store for its chat, the daemon refused the sub, and the chat attached three times (the early
// attach, the hold, the plain one after the fall) with a detach between. The handshake now names the
// surfaces, so the page asks the store for nothing there.
test("a daemon whose handshake names no chat surface: one plain attach with the handshake, no host open", async () => {
  const run = await listOut(async (params) => ({ sid: params.sid }), Promise.resolve(), undefined, []);
  const client = await run.connecting;
  try {
    await settle(() => run.rows().length > 0);
    for (let turn = 0; turn < 10; turn += 1) await new Promise((resolve) => setTimeout(resolve, 0));
    expect(run.hostPosts()).toEqual([]);
    expect(run.attaches()).toHaveLength(1);
    expect(run.attaches()[0]!.params.hold).toBeUndefined();
    // The one attach went out with the handshake, before the chat list was asked (0-RTT, kept).
    const attach = run.asked.findIndex((ask) => ask.method === "_acpmux/attach");
    const list = run.asked.findIndex((ask) => ask.method === "_acpmux/watch");
    expect(attach).toBeLessThan(list);
    expect(run.asked.some((ask) => ask.method === "_acpmux/detach")).toBe(false);
    // The next chat is not asked of the store either.
    await client.select(run.b);
    await settle(() => run.asked.some((ask) => ask.method === "_acpmux/attach" && ask.params.sessionId === run.b));
    expect(run.hostPosts()).toEqual([]);
    expect(client.selectedSessionId).toBe(run.b);
  } finally {
    client.close?.();
    resetChatRowsReceiver();
  }
});

// A page whose saved copy says on guesses the hold before its handshake (0-RTT). The handshake then
// names no chat surface: whatever went out on the guess is a miss, and the chat draws from one plain
// attach. `afterHold`: the hold itself is out when the handshake answers, else only the host's open.
for (const afterHold of [false, true])
  test(`a saved copy that says on, to a daemon that names no chat surface (${afterHold ? "its hold already sent" : "its switch asked"}): the chat opens on v1`, async () => {
    const { chatRowsState } = await import("./rows/chatSource");
    scope[SNAPSHOT_GLOBAL] = { rows: "on" };
    const run = await listOut(
      async (params) => ({ sid: params.sid }),
      Promise.resolve(),
      undefined,
      ["list"],
      afterHold,
    );
    const client = await run.connecting;
    try {
      // The chat draws from a plain attach: a hold gives it no page, and no fall of its sub is waited for.
      await settle(() => run.rows().length > 0);
      for (let turn = 0; turn < 10; turn += 1) await new Promise((resolve) => setTimeout(resolve, 0));
      expect(run.attaches().map((ask) => ask.params.hold)).toEqual(afterHold ? [true, undefined] : [undefined]);
      // The guess asked the host once, and that open is closed.
      const opened = run.hostPosts().filter((post) => post.method === "chat.rows.open");
      const closed = run.hostPosts().filter((post) => post.method === "chat.rows.close");
      expect(opened).toHaveLength(1);
      expect(closed).toHaveLength(1);
      expect(client.chatRows.holds(run.a)).toBe(false);
      expect(client.selectedSessionId).toBe(run.a);
      // The chat's next saved copy says no `on`, so the page after this one guesses plain.
      expect(chatRowsState()).not.toBe("on");
      expect(client.chatRows.hostSaidOn()).toBe(false);
    } finally {
      client.close?.();
      resetChatRowsReceiver();
      delete scope[SNAPSHOT_GLOBAL];
    }
  });

test("a daemon whose handshake names the chat surface: the chat is asked of the store, as before the field", async () => {
  let sid = "";
  const run = await listOut(
    async (params) => {
      sid = String(params.sid);
      return { sid };
    },
    Promise.resolve(),
    "on",
    ["books", "chat", "list"],
  );
  const client = await run.connecting;
  try {
    await settle(() => run.attaches().length > 0 && sid !== "");
    expect(run.attaches()[0]!.params.hold).toBe(true);
    (globalThis as { cmuxChatRows?: { receive(event: unknown): void } }).cmuxChatRows!.receive({
      batch: 1,
      changes: recorded("window", sid),
    });
    await settle(() => run.rows().length === 11);
    expect(run.attaches().map((ask) => ask.params.hold)).toEqual([true]);
  } finally {
    client.close?.();
    resetChatRowsReceiver();
  }
});

// A New Tab's first send (issue 44964): the switch starts a session, then opens it. The daemon refuses
// the brand-new chat's sub, so the store falls it to v1 while the open's hold is still out; the fall
// opens the chat again, as v1, and that open attaches it. The switch's open is of the same chat, so it
// resolves it: never undefined, which the switch reads as "cmux did not start a session".
test("a new chat whose sub is refused while its hold is out: the open resolves the chat", async () => {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const { mockSessions } = await import("./mockFixture");
  const { setNativeHost } = await import("./native");
  const { resetChatRowsState } = await import("./rows/chatSource");
  resetChatRowsState();
  const a = mockSessions[0]!.sessionId;
  const asked: { to: string; method: string; params: any }[] = [];
  const sids = new Map<string, string>();
  let started = "";
  let release = () => {};
  const held = new Promise<void>((resolve) => (release = resolve));
  setNativeHost(async (method, params) => {
    asked.push({ to: "host", method, params });
    if (method !== "chat.rows.open") return null;
    sids.set(String(params.chat), String(params.sid));
    return { sid: params.sid };
  });
  class Held extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const hooks = this as unknown as Hooks;
      const answer = hooks.answer.bind(this);
      hooks.answer = async (method, params) => {
        asked.push({ to: "daemon", method, params });
        if (method !== "_acpmux/attach" || params.hold !== true) return answer(method, params);
        // The new chat's hold answers only once the test lets it.
        if (params.sessionId === started) await held;
        const page = (await answer(method, { sessionId: params.sessionId })) as any;
        return { session: page.session, lastSeq: page.lastSeq, presence: {}, readThrough: null, hold: true };
      };
    }
  }
  let socket: any;
  let rows: unknown[] = [];
  const client = (await AcpmuxDirectClient.connect(
    { ...mockHost, sessionId: a },
    (snapshot) => {
      rows = snapshot.rows;
    },
    undefined,
    () => (socket = new Held()) as unknown as WebSocket,
  )) as any;
  const feed = (changes: string[]) =>
    (globalThis as { cmuxChatRows?: { receive(event: unknown): void } }).cmuxChatRows!.receive({ batch: 1, changes });
  try {
    await settle(() => asked.some((ask) => ask.method === "_acpmux/attach" && ask.params.sessionId === a));
    started = (await client.startSession("claude")) as string;
    expect(started).toBeTruthy();
    const opening: Promise<string | undefined> = client.select(started);
    await settle(() =>
      asked.some((ask) => ask.method === "_acpmux/attach" && ask.params.sessionId === started && ask.params.hold),
    );
    feed([
      JSON.stringify({ kind: "chatError", sid: sids.get(started)!, method: "sub", id: null, code: "invalid_request" }),
    ]);
    // The fall opens the chat again, as v1.
    await settle(() =>
      asked.some((ask) => ask.method === "_acpmux/attach" && ask.params.sessionId === started && !ask.params.hold),
    );
    release();
    const got = await opening;
    expect(got).toBe(started);
    expect(client.selectedSessionId).toBe(started);
    expect(await client.shownAndAttached(started)).toBe(true);
    // The fallen chat is v1's: its prompt and the agent's answer, streamed live, are drawn.
    socket.emit(started, { mux: "user_message", msg: { text: "reply with just the word pong" } });
    socket.emit(started, { mux: "turn_started" });
    socket.emit(started, { update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "pong" } } });
    const drawn = () => JSON.stringify(rows);
    await settle(() => drawn().includes("pong"));
    expect(drawn()).toContain("reply with just the word pong");
  } finally {
    release();
    client.close?.();
    resetChatRowsReceiver();
  }
});

// The dogfood of issue 44964: the daemon refuses a brand-new chat's sub before the host answers its
// `chat.rows.open`, so the page has the chatError while its open is still out. That fall is the
// chat's: it opens as v1, draws its prompt and the answer streamed live, and opening it again draws
// them again. It used to be dropped, leaving the chat on a sid the store had let go: "Thinking"
// forever, and 0 rows on a reselect.
test("a new chat whose sub is refused before its open is answered: it draws as v1", async () => {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const { mockSessions } = await import("./mockFixture");
  const { setNativeHost } = await import("./native");
  const { resetChatRowsState } = await import("./rows/chatSource");
  resetChatRowsState();
  const a = mockSessions[0]!.sessionId;
  const asked: { to: string; method: string; params: any }[] = [];
  let started = "";
  const receive = (changes: string[]) =>
    (globalThis as { cmuxChatRows?: { receive(event: unknown): void } }).cmuxChatRows!.receive({ batch: 1, changes });
  setNativeHost(async (method, params) => {
    asked.push({ to: "host", method, params });
    if (method !== "chat.rows.open") return null;
    if (params.chat === started)
      receive([
        JSON.stringify({ kind: "chatError", sid: params.sid, method: "sub", id: null, code: "invalid_request" }),
      ]);
    return { sid: params.sid };
  });
  class Held extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const hooks = this as unknown as Hooks;
      const answer = hooks.answer.bind(this);
      hooks.answer = async (method, params) => {
        asked.push({ to: "daemon", method, params });
        if (method !== "_acpmux/attach" || params.hold !== true) return answer(method, params);
        const page = (await answer(method, { sessionId: params.sessionId })) as any;
        return { session: page.session, lastSeq: page.lastSeq, presence: {}, readThrough: null, hold: true };
      };
    }
  }
  let socket: any;
  let rows: unknown[] = [];
  const client = (await AcpmuxDirectClient.connect(
    { ...mockHost, sessionId: a },
    (snapshot) => {
      rows = snapshot.rows;
    },
    undefined,
    () => (socket = new Held()) as unknown as WebSocket,
  )) as any;
  const drawn = () => JSON.stringify(rows);
  try {
    await settle(() => asked.some((ask) => ask.method === "_acpmux/attach" && ask.params.sessionId === a));
    started = (await client.startSession("claude")) as string;
    expect(await client.select(started)).toBe(started);
    await settle(() =>
      asked.some((ask) => ask.method === "_acpmux/attach" && ask.params.sessionId === started && !ask.params.hold),
    );
    socket.emit(started, { mux: "user_message", msg: { text: "reply with just the word pong" } });
    socket.emit(started, { mux: "turn_started" });
    socket.emit(started, { update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "pong" } } });
    socket.emit(started, { mux: "turn_result", msg: { status: "completed" } });
    await settle(() => drawn().includes("pong"));
    expect(drawn()).toContain("reply with just the word pong");
    // Opened again, it draws from v1 again: the prompt and the answer stay.
    expect(await client.select(started)).toBe(started);
    await settle(() => drawn().includes("pong"));
    expect(drawn()).toContain("reply with just the word pong");
  } finally {
    client.close?.();
    resetChatRowsReceiver();
  }
});

// The switch's start (issue 44964, the create path): a selection that moves while `session/new` is
// out (a fall's open again, a list's fallback) must not drop the session the switch started, which
// left it running with no tab and the switch saying "cmux did not start a session".
test("a switch's start survives a selection that moved while session/new was out", async () => {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const { mockSessions } = await import("./mockFixture");
  const { setNativeHost } = await import("./native");
  const { resetChatRowsState } = await import("./rows/chatSource");
  resetChatRowsState();
  const [a, b] = mockSessions.map((session) => session.sessionId);
  const asked: { method: string; params: any }[] = [];
  let release = () => {};
  const held = new Promise<void>((resolve) => (release = resolve));
  setNativeHost(async () => null);
  class Starting extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const hooks = this as unknown as Hooks;
      const answer = hooks.answer.bind(this);
      hooks.answer = async (method, params) => {
        asked.push({ method, params });
        if (method === "session/new") await held;
        return answer(method, params);
      };
    }
  }
  const client = (await AcpmuxDirectClient.connect(
    { ...mockHost, sessionId: a },
    () => {},
    undefined,
    () => new Starting() as unknown as WebSocket,
  )) as any;
  try {
    await settle(() => asked.some((ask) => ask.method === "_acpmux/attach" && ask.params.sessionId === a));
    const starting: Promise<string | undefined> = client.startSession("claude");
    await settle(() => asked.some((ask) => ask.method === "session/new"));
    await client.select(b!);
    release();
    const started = await starting;
    expect(started).toBeTruthy();
    expect(asked.some((ask) => ask.method === "_acpmux/kill")).toBe(false);
  } finally {
    release();
    client.close?.();
    resetChatRowsReceiver();
  }
});

test("step-boundary usage_update on a hold clears streaming on open store rows and resumes on late chunks", async () => {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const { mockSessions } = await import("./mockFixture");
  const { setNativeHost } = await import("./native");
  (await import("./rows/chatSource")).resetChatRowsState("on");
  const a = mockSessions[0]!.sessionId;
  const sids = new Map<string, string>();
  setNativeHost(async (method, params) => {
    if (method !== "chat.rows.open") return null;
    sids.set(String(params.chat), String(params.sid));
    return { sid: params.sid };
  });
  class Held extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const hooks = this as unknown as Hooks;
      const answer = hooks.answer.bind(this);
      hooks.answer = async (method, params) => {
        if (method !== "_acpmux/attach" || params.hold !== true) return answer(method, params);
        const page = (await answer(method, { sessionId: params.sessionId })) as any;
        return { session: page.session, lastSeq: page.lastSeq, presence: {}, readThrough: null, hold: true };
      };
    }
  }
  let socket: any;
  let rows: AcpmuxRow[] = [];
  const client = await AcpmuxDirectClient.connect(
    { ...mockHost, sessionId: a },
    (snapshot) => {
      rows = snapshot.rows as AcpmuxRow[];
    },
    undefined,
    () => (socket = new Held()) as unknown as WebSocket,
  );
  let batch = 0;
  const feed = (changes: string[]) =>
    (globalThis as { cmuxChatRows?: { receive(event: unknown): void } }).cmuxChatRows!.receive({
      batch: (batch += 1),
      changes,
    });
  try {
    await settle(() => sids.has(a) && socket !== undefined);
    const sid = sids.get(a)!;
    feed([
      JSON.stringify({
        kind: "chatWindow",
        replaces: true,
        window: {
          sid,
          cursor: 1,
          edition: 1,
          hasBefore: false,
          hasAfter: false,
          rows: [
            { id: 1, rev: 1, kind: "user", turn: 1, at: 1797725000, open: false, body: { text: "Run waves" }, est: 1 },
          ],
          open: [
            {
              row: {
                id: 2,
                rev: 1,
                kind: "text",
                turn: 1,
                at: 1797725001,
                open: true,
                body: { text: "Launching Wave 60B." },
                est: 1,
              },
            },
          ],
        },
      }),
    ]);
    await settle(() => rows.some((row) => row.id === "row-2"));
    expect(hasStreamingReply(rows)).toBe(true);
    expect(rows.find((row) => row.id === "row-2")?.streaming).toBe(true);

    // Antigravity turnUsage clears streaming on the open store assistant row.
    socket.emit(
      a,
      {
        update: {
          sessionUpdate: "usage_update",
          used: 12000,
          size: 1000000,
          _meta: { antigravity: { turnUsage: { inputTokens: 12000, outputTokens: 250 } } },
        },
      },
      1797725002000,
    );
    await settle(() => rows.find((row) => row.id === "row-2")?.streaming === false);
    expect(hasStreamingReply(rows)).toBe(false);

    // Unchanged renders keep referential identity on the settled row.
    const settledRow = rows.find((row) => row.id === "row-2");
    client.snapshot();
    expect(rows.find((row) => row.id === "row-2")).toBe(settledRow);

    // A late text op growing the row resumes streaming: true.
    feed([
      JSON.stringify({
        kind: "chatOp",
        sid,
        replay: false,
        op: { op: "text", seq: 2, rowId: 2, text: " Wave 60B reported back." },
      }),
    ]);
    await settle(() => rows.find((row) => row.id === "row-2")?.streaming === true);
    expect(hasStreamingReply(rows)).toBe(true);
    expect(rows.find((row) => row.id === "row-2")?.text).toBe("Launching Wave 60B. Wave 60B reported back.");

    // Call-scoped usage_update (_meta.acpmux.call) also clears streaming.
    socket.emit(
      a,
      {
        update: {
          sessionUpdate: "usage_update",
          used: 15000,
          size: 1000000,
          _meta: { acpmux: { call: true } },
        },
      },
      1797725004000,
    );
    await settle(() => rows.find((row) => row.id === "row-2")?.streaming === false);
    expect(hasStreamingReply(rows)).toBe(false);
  } finally {
    client.close?.();
    resetChatRowsReceiver();
  }
});

test("step-boundary usage_update arriving on hold before the first store window settles matching open rows", async () => {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const { mockSessions } = await import("./mockFixture");
  const { setNativeHost } = await import("./native");
  (await import("./rows/chatSource")).resetChatRowsState("on");
  const a = mockSessions[0]!.sessionId;
  const sids = new Map<string, string>();
  const asked: { method: string; params: any }[] = [];
  setNativeHost(async (method, params) => {
    if (method !== "chat.rows.open") return null;
    sids.set(String(params.chat), String(params.sid));
    return { sid: params.sid };
  });
  class Held extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const hooks = this as unknown as Hooks;
      const answer = hooks.answer.bind(this);
      hooks.answer = async (method, params) => {
        asked.push({ method, params });
        if (method !== "_acpmux/attach" || params.hold !== true) return answer(method, params);
        const page = (await answer(method, { sessionId: params.sessionId })) as any;
        return { session: page.session, lastSeq: page.lastSeq, presence: {}, readThrough: null, hold: true };
      };
    }
  }
  let socket: any;
  let rows: AcpmuxRow[] = [];
  const client = await AcpmuxDirectClient.connect(
    { ...mockHost, sessionId: a },
    (snapshot) => {
      rows = snapshot.rows as AcpmuxRow[];
    },
    undefined,
    () => (socket = new Held()) as unknown as WebSocket,
  );
  let batch = 0;
  const feed = (changes: string[]) =>
    (globalThis as { cmuxChatRows?: { receive(event: unknown): void } }).cmuxChatRows!.receive({
      batch: (batch += 1),
      changes,
    });
  try {
    await settle(() => sids.has(a) && asked.some((ask) => ask.method === "_acpmux/attach" && ask.params.hold === true));
    const sid = sids.get(a)!;

    // usage_update arrives on the hold BEFORE the first chatWindow arrives.
    socket.emit(
      a,
      {
        update: {
          sessionUpdate: "usage_update",
          used: 11000,
          size: 1000000,
          _meta: { antigravity: { turnUsage: { inputTokens: 11000, outputTokens: 200 } } },
        },
      },
      1797725005000,
    );
    await settle(() => (client as any).pendingStoreUsageAt === 1797725005000);

    // First store window arrives with an open row created before the usage_update.
    feed([
      JSON.stringify({
        kind: "chatWindow",
        replaces: true,
        window: {
          sid,
          cursor: 1,
          edition: 1,
          hasBefore: false,
          hasAfter: false,
          rows: [
            { id: 1, rev: 1, kind: "user", turn: 1, at: 1797725000, open: false, body: { text: "Run waves" }, est: 1 },
          ],
          open: [
            {
              row: {
                id: 2,
                rev: 1,
                kind: "text",
                turn: 1,
                at: 1797725001,
                open: true,
                body: { text: "Waiting on subagents." },
                est: 1,
              },
            },
          ],
        },
      }),
    ]);
    await settle(() => rows.some((row) => row.id === "row-2"));
    expect(rows.find((row) => row.id === "row-2")?.streaming).toBe(false);
    expect(hasStreamingReply(rows)).toBe(false);

    // Late chunk still resumes streaming: true.
    feed([
      JSON.stringify({
        kind: "chatOp",
        sid,
        replay: false,
        op: { op: "text", seq: 2, rowId: 2, text: " Done." },
      }),
    ]);
    await settle(() => rows.find((row) => row.id === "row-2")?.streaming === true);
    expect(hasStreamingReply(rows)).toBe(true);
  } finally {
    client.close?.();
    resetChatRowsReceiver();
  }
});
