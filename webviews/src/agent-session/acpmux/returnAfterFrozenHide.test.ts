// A return to a chat that ended a turn while its page was hidden draws "New since you looked".
// Chromium freezes a hidden CEF page: no record of the turn reaches it until it shows again. On the
// show, `markSeen` found nothing after its cursor (the records were still on their way), drew no
// line, and the rows that came next were marked seen: the reply read as read. acpmux kept the count
// while the page could not run and answers it on the show's `_acpmux/view` (`lastReturn`,
// hub/seen.rs); the page threw it away (a dev build: 4 of 4 returns drew no line).
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import { importWithDom } from "../../../test/support/importWithDom";

const { resetChatRowsReceiver } = await importWithDom(() => import("./rows/receiver"));

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const had = { window: "window" in scope, document: "document" in scope };
const before = { window: scope.window, document: scope.document };
let shown: "hidden" | "visible" = "visible";
beforeAll(() => {
  scope.window = dom.window;
  scope.document = dom.window.document;
  Object.defineProperty(dom.window.document, "visibilityState", { configurable: true, get: () => shown });
});
afterAll(async () => {
  delete (dom.window.document as unknown as Record<string, unknown>).visibilityState;
  await settleReact();
  for (const key of ["window", "document"] as const)
    if (had[key]) scope[key] = before[key];
    else delete scope[key];
});

/// Waits for `done`; false past 2 s (a mock daemon answers in microtasks).
const settle = async (done: () => boolean) => {
  // timeout: a mock daemon answers in microtasks; past this the test fails, it never hangs
  const deadline = performance.now() + 2_000;
  while (!done()) {
    if (performance.now() > deadline) return false;
    await new Promise((resolve) => setTimeout(resolve, 0));
  }
  return true;
};
const turns = async (count = 20) => {
  for (let n = 0; n < count; n++) await new Promise((resolve) => setTimeout(resolve, 0));
};
const show = (state: "hidden" | "visible") => {
  shown = state;
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
};

// The pane a test made: closed, and the page shown again, even when the test failed.
let pane: { done: () => void } | undefined;
afterEach(() => {
  pane?.done();
  pane = undefined;
});

type Hooks = {
  answer: (method: string, params: any) => Promise<unknown>;
  emit: (target: string, step: unknown) => void;
  seq: number;
};

/// The pane on chat `a`, read through its last record, against a daemon that answers the first
/// attending view after a hidden one with `lastReturn(readThrough)` (hub/seen.rs `look_changed`).
async function paneOnReturn(lastReturn: (readThrough: number) => { since: number; turns: number }) {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const { mockSessions } = await import("./mockFixture");
  const a = mockSessions[0]!.sessionId;
  const views: any[] = [];
  let readThrough = -1;
  // acpmux's cursor when the person read further on another client.
  let elsewhere: number | undefined;
  let away = false;
  let daemon: Hooks | undefined;
  class Daemon extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const hooks = this as unknown as Hooks;
      daemon = hooks;
      const answer = hooks.answer.bind(this);
      hooks.answer = async (method, params) => {
        if (method === "_acpmux/attach" && params.sessionId === a) {
          const page = (await answer(method, params)) as { lastSeq: number };
          readThrough = page.lastSeq;
          return { ...page, readThrough };
        }
        if (method !== "_acpmux/view" || params.sessionId !== a) return answer(method, params);
        views.push(params);
        const cursor = elsewhere === undefined ? {} : { readThrough: elsewhere };
        if (!params.visible) away = true;
        else if (away && params.attending !== false) {
          away = false;
          return { lastReturn: lastReturn(readThrough), ...cursor };
        }
        return params.visible && params.attending !== false ? cursor : {};
      };
    }
  }
  const client = (await AcpmuxDirectClient.connect(
    { ...mockHost, sessionId: a },
    () => {},
    undefined,
    () => new Daemon() as unknown as WebSocket,
  )) as any;
  expect(await settle(() => client.attachedGeneration === client.selectionGeneration && readThrough >= 0)).toBe(true);
  await turns();
  const turnEnds = () => {
    daemon!.emit(a, { mux: "turn_started" });
    daemon!.emit(a, { update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "done" } } });
    daemon!.emit(a, { mux: "turn_result", msg: { status: "completed" } });
  };
  const done = () => {
    shown = "visible";
    client.close?.();
    resetChatRowsReceiver();
  };
  pane = { done };
  const readElsewhere = (seq: number) => {
    elsewhere = seq;
  };
  return { a, client, views, readThrough, turnEnds, readElsewhere, logEnd: () => daemon!.seq };
}

test("a return whose turn ended while the page was frozen draws the line from acpmux's count", async () => {
  const run = await paneOnReturn((readThrough) => ({ since: readThrough, turns: 1 }));
  show("hidden");
  expect(await settle(() => run.views.some((view) => view.visible === false))).toBe(true);
  // Frozen: the turn's records reach the page only after it shows again.
  show("visible");
  expect(await settle(() => run.client.since !== undefined)).toBe(true);
  expect(run.client.since).toMatchObject({ sessionId: run.a, seq: run.readThrough, turns: 1 });
  // The line is told to acpmux, so a reload or another device draws it at the same place.
  expect(await settle(() => run.views.some((v) => v.visible && v.cutoverSeq === run.readThrough))).toBe(true);
  // The turn's records arrive and the person sees them: the line stays where they left off.
  run.turnEnds();
  await turns();
  run.client.markSeenThrough(run.a, run.client.lastSeq);
  expect(await settle(() => run.client.cursor?.seq > run.readThrough)).toBe(true);
  expect(run.client.since).toMatchObject({ sessionId: run.a, seq: run.readThrough });
  expect(run.client.rows.has("sinceDivider")).toBe(true);
});

test("a return the page counted itself keeps the page's line", async () => {
  // Not frozen: the page read the turn while hidden, and its own line wins over acpmux's answer.
  const run = await paneOnReturn((readThrough) => ({ since: readThrough, turns: 3 }));
  show("hidden");
  run.turnEnds();
  await turns();
  show("visible");
  expect(await settle(() => run.views.some((view) => view.visible && view.attending !== false))).toBe(true);
  await turns();
  expect(run.client.since).toMatchObject({ sessionId: run.a, seq: run.readThrough, turns: 1 });
});

test("an older return acpmux still keeps draws no line over what the page already read", async () => {
  // acpmux keeps a return while anyone attends the chat (hub/seen.rs `left_off` takes it only when the
  // last one leaves): a return from before what this page read is not news to its reader.
  const run = await paneOnReturn((readThrough) => ({ since: readThrough - 1, turns: 1 }));
  show("hidden");
  expect(await settle(() => run.views.some((view) => view.visible === false))).toBe(true);
  show("visible");
  expect(await settle(() => run.views.some((view) => view.visible && view.attending !== false))).toBe(true);
  await turns();
  expect(run.client.since).toBeUndefined();
});

// Review of cmux#75845: the person read what came on their phone while this page was hidden. Its own
// cursor and acpmux's kept return both still put the line above replies they had read.
async function returnReadElsewhere(frozen: boolean) {
  const run = await paneOnReturn((readThrough) => ({ since: readThrough, turns: 1 }));
  show("hidden");
  expect(await settle(() => run.views.some((view) => view.visible === false))).toBe(true);
  if (!frozen) run.turnEnds();
  await turns();
  // The phone read to the log's end: the turn's three records, which a frozen page has not had yet.
  run.readElsewhere(run.logEnd() + (frozen ? 3 : 0));
  show("visible");
  expect(await settle(() => run.views.some((view) => view.visible && view.attending !== false))).toBe(true);
  await turns();
  if (frozen) run.turnEnds();
  await turns();
  expect(run.client.since).toBeUndefined();
  expect(run.client.rows.has("sinceDivider")).toBe(false);
}

test("a return the person read on another client draws no line, frozen", () => returnReadElsewhere(true));

test("a return the person read on another client draws no line, read while hidden", () => returnReadElsewhere(false));
