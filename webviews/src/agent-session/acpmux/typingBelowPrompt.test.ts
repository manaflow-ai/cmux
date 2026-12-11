// Leo, on the turn's end: no row may move when a turn completes, by any end (Stop, error, done).
// A summary that says "running" before the prompt's record is reduced made the typing row with no
// event, so it sorted above the prompt, and turn_started kept it there. The turn's end deleted it
// from above the prompt, and every row above the end moved by its height (64 px live, Stop at Normal).
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import type { AcpmuxRow } from "./model";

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

type Shown = { isWorking: boolean; rows?: AcpmuxRow[]; summary?: { title?: string } };

async function pane() {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const socket = new MockAcpmuxSocket(() => Promise.resolve());
  const daemon = socket as unknown as Daemon;
  const view = { shown: { isWorking: false } as Shown };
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
  const id = mockHost.sessionId!;
  let marks = 0;
  const settled = async () => {
    const title = `mark-${(marks += 1)}`;
    daemon.touch(id, { title });
    await until(() => view.shown.summary?.title === title);
  };
  return { daemon, view, id, settled, close: () => client.close?.() };
}

const order = (shown: Shown) => (shown.rows ?? []).map((row) => `${row.kind}`);
const at = (shown: Shown, kind: string, text?: string) =>
  (shown.rows ?? []).findIndex(
    (row) => row.kind === kind && (text === undefined || (row as { text?: string }).text === text),
  );

test("a summary that says running before the prompt's record still draws the typing row below the prompt", async () => {
  const { daemon, view, id, settled, close } = await pane();
  try {
    daemon.touch(id, { status: "idle", turn: null });
    await settled();
    // An earlier turn, ended.
    daemon.emit(id, { mux: "user_message", msg: { text: "first", promptId: "p1" } });
    daemon.emit(id, { mux: "turn_started", msg: { turnId: "t1", promptId: "p1" } });
    daemon.emit(id, { mux: "turn_end", msg: { turnId: "t1", status: "completed" } });
    daemon.touch(id, { status: "idle", turn: null });
    await settled();
    // The next turn's summary lands before its prompt's record.
    daemon.touch(id, { status: "running", turn: { turnId: "t2" } });
    await settled();
    daemon.emit(id, { mux: "user_message", msg: { text: "second", promptId: "p2" } });
    daemon.emit(id, { mux: "turn_started", msg: { turnId: "t2", promptId: "p2" } });
    await settled();
    const prompt = at(view.shown, "user", "second");
    const typing = at(view.shown, "typing");
    expect(prompt, order(view.shown).join(" ")).toBeGreaterThanOrEqual(0);
    expect(typing, order(view.shown).join(" ")).toBeGreaterThan(prompt);
    // The Stop's end: every row before the typing row keeps its place.
    const before = (view.shown.rows ?? []).slice(0, typing).map((row) => row.id);
    daemon.emit(id, { mux: "turn_end", msg: { turnId: "t2", status: "cancelled" } });
    daemon.touch(id, { status: "idle", turn: null });
    await settled();
    expect((view.shown.rows ?? []).slice(0, before.length).map((row) => row.id)).toEqual(before);
    expect(at(view.shown, "typing")).toBe(-1);
  } finally {
    close();
  }
});
