// l10n-allow-file: test fixture text, not shipped UI.
// A turn that a move to another machine cut at its tool-call boundary goes on there (acpmux
// `transfer.rs` `begin_move_live`): it ends under the "Handed off to {machine}" divider as work handed
// off, never "You stopped". Before, the source's copy of the turn read as stopped by the person. Leo,
// 2026-12-09: "can we make it as if a session in progress just had an extra long tool call response or
// something?"
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import type { AcpmuxSnapshot } from "./model";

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

type Step =
  | { update: Record<string, unknown>; meta?: Record<string, unknown> }
  | { mux: string; msg?: Record<string, unknown> };
type Daemon = { record: (target: string, step: Step, at?: number) => unknown };

async function rowsAfter(history: Step[]) {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const socket = new MockAcpmuxSocket(() => Promise.resolve());
  const daemon = socket as unknown as Daemon;
  const target = mockHost.sessionId!;
  const start = Date.now() - 60_000;
  for (const [index, step] of history.entries()) daemon.record(target, step, start + index * 1_000);
  let snapshot: AcpmuxSnapshot | undefined;
  const wakes: Array<() => void> = [];
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (next) => {
      snapshot = next;
      for (const wake of wakes.splice(0)) wake();
    },
    undefined,
    () => socket as unknown as WebSocket,
  );
  const last = history.at(-1) as { mux: string };
  for (
    let tries = 0;
    tries < 200 &&
    !snapshot?.rows.some(
      (row) => row.kind === "moved" && (last.mux !== "transferred_in" || row.moved?.landedMs !== undefined),
    );
    tries += 1
  )
    await new Promise<void>((resolve) => {
      wakes.push(resolve);
    });
  for (let tries = 0; tries < 20; tries += 1) await new Promise((resolve) => setTimeout(resolve, 0));
  client.close?.();
  return snapshot!.rows;
}

const moving = {
  mux: "moved",
  msg: { to: "mac-b", from: "mac-a", moveId: "m-1", undo: { machine: "mac-a", mode: "auto" } },
};

test("a turn a move cut goes on on the target: handed off, never stopped", async () => {
  const rows = await rowsAfter([
    { mux: "user_message", msg: { text: "Write step1 then step2", promptId: "p-1" } },
    { mux: "turn_started", msg: { promptId: "p-1", turnId: "t-1" } },
    moving,
    { mux: "turn_end", msg: { stopReason: "cancelled", turnId: "t-1" } },
    { mux: "turn_result", msg: { status: "cancelled", turnId: "t-1" } },
    { mux: "transferred_in", msg: { transferId: "x-1" } },
  ]);
  const summary = rows.find((row) => row.kind === "turnSummary" && row.turnId === "t-1");
  expect(summary).toMatchObject({ status: "completed", continued: true });
  const divider = rows.find((row) => row.kind === "moved");
  expect(divider?.moved?.landedMs).toBeGreaterThan(0);
  expect(divider?.moved?.moving).toBe(false);
});

test("a turn the person stops with no move in flight still reads as stopped", async () => {
  const rows = await rowsAfter([
    { mux: "user_message", msg: { text: "Write step1", promptId: "p-1" } },
    { mux: "turn_started", msg: { promptId: "p-1", turnId: "t-1" } },
    { mux: "turn_end", msg: { stopReason: "cancelled", turnId: "t-1" } },
    { mux: "turn_result", msg: { status: "cancelled", turnId: "t-1" } },
    moving,
  ]);
  const summary = rows.find((row) => row.kind === "turnSummary" && row.turnId === "t-1");
  expect(summary?.status).toBe("cancelled");
  expect(summary?.continued).toBeUndefined();
});
