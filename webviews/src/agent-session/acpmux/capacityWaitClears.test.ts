// A chat's capacity wait ("Waiting for capacity") goes once acpmux's row has none. acpmux leaves
// `capacityWait` out of a row without a wait (protocol/session.rs `skip_serializing_if`), and a
// `session_changed` carries the whole row, so a change without the field ends the wait. Before,
// the pane merged the change over its old summary and kept the old wait until the turn ended,
// while the continuation's model already answered (Lawrence, 2026-12-07: "we have capacity now
// but the error message still exists").
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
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

const settle = async (done: () => boolean) => {
  for (let tries = 0; tries < 500 && !done(); tries += 1) await new Promise((resolve) => setTimeout(resolve, 0));
};

type Hooks = { deliver: (message: unknown) => void; sessions: Record<string, unknown>[] };
type Snapshot = { sessionId?: string; capacityWait?: { reason?: string }; summary?: { status?: string } };

test("a row change without capacityWait ends the pane's capacity wait", async () => {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const { newSessionSummary } = await import("./mockFixture");
  const wait = { reason: "capacity", turnId: "cut-1", resumesAt: Date.now() + 10_000, error: "API Error: 503" };
  let change = (_session: Record<string, unknown>) => undefined as void;
  let waiting: Record<string, unknown> = {};
  class Waiting extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const hooks = this as unknown as Hooks;
      waiting = { ...newSessionSummary("cap-1", "~/code/cmux", Date.now()), capacityWait: wait };
      hooks.sessions.push(waiting);
      change = (session) =>
        hooks.deliver({ jsonrpc: "2.0", method: "_acpmux/session_changed", params: { kind: "updated", session } });
    }
  }
  let snapshot: Snapshot = {};
  const client = await AcpmuxDirectClient.connect(
    { ...mockHost, sessionId: "cap-1" },
    (next) => (snapshot = next as Snapshot),
    undefined,
    () => new Waiting() as unknown as WebSocket,
  );
  try {
    await settle(() => snapshot.sessionId === "cap-1" && snapshot.capacityWait !== undefined);
    expect(snapshot.capacityWait?.reason).toBe("capacity");
    // The continuation runs and its model answered: acpmux sends the row with no `capacityWait`.
    const { capacityWait: _gone, ...answered } = { ...waiting, status: "running" };
    change(answered);
    await settle(() => snapshot.summary?.status === "running");
    expect(snapshot.summary?.status).toBe("running");
    expect(snapshot.capacityWait).toBeUndefined();
  } finally {
    client.close?.();
  }
});
