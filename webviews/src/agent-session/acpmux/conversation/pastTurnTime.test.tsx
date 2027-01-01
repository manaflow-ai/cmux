// l10n-allow-file: test fixture replies, not shipped UI.
// The line over a past turn cmux did not run itself (a chat adopted, or moved to Cloud). Its agent replays the words
// without times, so it read "Worked for 0s" (acpmux hub/load_history.rs `untimed`).
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { renderToStaticMarkup } from "react-dom/server";
import { settleReact } from "../../../../test/support/domTeardown";
import type { AcpmuxRow } from "../model";
import { WorkedFor } from "./TurnRows";
import { WORKED, turnView } from "./turns";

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

const row = (id: string, at: number, kind: AcpmuxRow["kind"], fields: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  version: 1,
  at,
  kind,
  ...fields,
});

/// Each "Worked for" line's words over `rows`.
const lines = (rows: AcpmuxRow[]) =>
  turnView(rows, new Set(), { agentFamily: "antigravity" })
    .filter((entry) => entry.kind === WORKED)
    .map((entry) =>
      renderToStaticMarkup(<WorkedFor row={entry} expanded={false} onToggle={() => {}} />).replace(/<[^>]*>/g, ""),
    );

/// The line's words for a turn that answered `took` ms after its prompt.
function line(took: number, summary: Partial<AcpmuxRow>): string | undefined {
  const end = 10_000 + took;
  const rows = [
    row("prompt", 10_000, "user", { text: "hi" }),
    row("answer", end, "assistant", { text: "hello", assistantPhase: "final_answer" }),
    row("summary", end, "turnSummary", { status: "completed", toolCount: 0, ...summary }),
  ];
  return lines(rows)[0];
}

test("a past turn whose times are unknown names no number", () => {
  expect(line(4, { untimed: true })).toBe("Worked");
});

test("a real short answer keeps its time", () => {
  expect(line(400, { durationMs: 400, turnStartedAtMs: 10_000 })).toBe("Worked for 0s");
  expect(line(3_000, { durationMs: 3_000, turnStartedAtMs: 10_000 })).toBe("Worked for 3s");
});

test("acpmux's records of a past chat: only the turn with recovered times names one", async () => {
  const { AcpmuxDirectClient } = await import("../direct");
  const { MockAcpmuxSocket, mockHost } = await import("../mock");
  const socket = new MockAcpmuxSocket(() => Promise.resolve());
  const daemon = socket as unknown as { record: (target: string, step: unknown, at?: number) => unknown };
  const from = Date.now() - 600_000;
  const turn = (id: string, at: number, took: number, end: Record<string, unknown>) => {
    const record = (ms: number, step: unknown) => daemon.record(mockHost.sessionId!, step, from + ms);
    record(at, { mux: "turn_started", msg: { turnId: id } });
    record(at, { mux: "user_message", msg: { text: `ask ${id}`, turnId: id } });
    const reply = { sessionUpdate: "agent_message_chunk", content: { type: "text", text: `reply ${id}` } };
    record(at + took, { update: reply });
    record(at + took, { mux: "turn_end", msg: { stopReason: "end_turn", turnId: id, ...end } });
    record(at + took, { mux: "turn_result", msg: { status: "completed", turnId: id, ...end } });
  };
  turn("timed", 0, 37_000, {});
  turn("untimed", 60_000, 4, { untimed: true });
  let rows: AcpmuxRow[] = [];
  let wake = () => {};
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (snapshot) => {
      rows = snapshot.rows as AcpmuxRow[];
      wake();
    },
    undefined,
    () => socket as unknown as WebSocket,
  );
  try {
    const drawn = () => ["timed", "untimed"].every((id) => rows.some((r) => r.kind === "turnSummary" && r.turnId === id));
    // ends: the mock's history holds both turns
    while (!drawn()) await new Promise<void>((resolve) => (wake = resolve));
    expect(lines(rows).slice(-2)).toEqual(["Worked for 37s", "Worked"]);
  } finally {
    client.close?.();
  }
});
