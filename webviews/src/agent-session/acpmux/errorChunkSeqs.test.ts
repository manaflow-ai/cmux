// l10n-allow-file: test fixture prompts and harness errors, not shipped UI.
// When a harness streams its terminal error as a trailing agent_message_chunk (such as
// Antigravity ACP Server's "\n⚠ NOT_FOUND (code 404): Requested entity was not found.\n")
// and acpmux names those chunk seqs in turn_result.errorChunkSeqs, the client hides the
// echoed error chunks so the turn shows only its failed summary card (keeping any earlier
// legitimate partial reply text intact).
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import type { AcpmuxRow } from "./model";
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

type Recorded = { seq: number };
type Daemon = { record: (target: string, step: unknown, at?: number) => Recorded };
const T0 = Date.now() - 600_000;

async function rowsAfter(
  build: (record: (ms: number, step: unknown) => number) => void,
  ready: (rows: AcpmuxRow[]) => boolean,
) {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const socket = new MockAcpmuxSocket(() => Promise.resolve());
  const daemon = socket as unknown as Daemon;
  build((ms, step) => daemon.record(mockHost.sessionId!, step, T0 + ms).seq);
  let rows: AcpmuxRow[] = [];
  const wakes: Array<() => void> = [];
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (snapshot) => {
      rows = snapshot.rows as AcpmuxRow[];
      for (const wake of wakes.splice(0)) wake();
    },
    undefined,
    () => socket as unknown as WebSocket,
  );
  try {
    while (!ready(rows)) await new Promise<void>((resolve) => wakes.push(resolve));
    return rows;
  } finally {
    client.close?.();
  }
}

test("turn_result.errorChunkSeqs hides a sole streamed Antigravity error bubble", async () => {
  const rows = await rowsAfter(
    (record) => {
      record(0, { mux: "user_message", msg: { text: "Fix all edge cases", turnId: "t1" } });
      record(0, { mux: "turn_started", msg: { turnId: "t1" } });
      const errSeq = record(4_000, {
        update: {
          sessionUpdate: "agent_message_chunk",
          content: { type: "text", text: "\n⚠ NOT_FOUND (code 404): Requested entity was not found.\n" },
        },
      });
      record(4_006, {
        mux: "turn_error",
        msg: { turnId: "t1", error: "NOT_FOUND (code 404): Requested entity was not found." },
      });
      record(4_010, {
        mux: "turn_result",
        msg: {
          turnId: "t1",
          status: "failed",
          errorText: "NOT_FOUND (code 404): Requested entity was not found.",
          errorSource: "antigravity",
          errorChunkSeqs: [errSeq],
        },
      });
    },
    (rows) => rows.some((row) => row.kind === "turnSummary" && row.turnId === "t1"),
  );
  const start = rows.findIndex((row) => row.kind === "user" && row.text === "Fix all edge cases");
  expect(start).toBeGreaterThan(-1);
  const turnRows = rows.slice(start);
  expect(turnRows.filter((row) => row.kind === "assistant")).toEqual([]);
  const summary = turnRows.find((row) => row.kind === "turnSummary" && row.turnId === "t1")!;
  expect(summary.status).toBe("failed");
  expect(summary.error).toBe("NOT_FOUND (code 404): Requested entity was not found.");
});

test("turn_result.errorChunkSeqs strips only the trailing error chunk after partial reply text", async () => {
  const rows = await rowsAfter(
    (record) => {
      record(0, { mux: "user_message", msg: { text: "Check the PR", turnId: "t2" } });
      record(0, { mux: "turn_started", msg: { turnId: "t2" } });
      record(1_000, {
        update: {
          sessionUpdate: "agent_message_chunk",
          content: { type: "text", text: "Checking the latest CI run..." },
        },
      });
      const errSeq = record(2_000, {
        update: {
          sessionUpdate: "agent_message_chunk",
          content: {
            type: "text",
            text: "\n⚠ There was a network issue connecting to the server, please try again.\n",
          },
        },
      });
      record(2_006, {
        mux: "turn_error",
        msg: { turnId: "t2", error: "There was a network issue connecting to the server, please try again." },
      });
      record(2_010, {
        mux: "turn_result",
        msg: {
          turnId: "t2",
          status: "failed",
          errorText: "There was a network issue connecting to the server, please try again.",
          errorSource: "antigravity",
          errorChunkSeqs: [errSeq],
        },
      });
    },
    (rows) => rows.some((row) => row.kind === "turnSummary" && row.turnId === "t2"),
  );
  const start = rows.findIndex((row) => row.kind === "user" && row.text === "Check the PR");
  expect(start).toBeGreaterThan(-1);
  const turnRows = rows.slice(start);
  const replies = turnRows.filter((row) => row.kind === "assistant");
  expect(replies).toHaveLength(1);
  expect(replies[0]!.text).toBe("Checking the latest CI run...");
  const summary = turnRows.find((row) => row.kind === "turnSummary" && row.turnId === "t2")!;
  expect(summary.status).toBe("failed");
  expect(summary.error).toBe("There was a network issue connecting to the server, please try again.");
});
