// l10n-allow-file: test fixture replies, not shipped UI.
// An interleaved tool call / permission arriving mid-word while the same assistant `messageId`
// (`step-7642`) is streaming must keep the reply in one Markdown row instead of slicing an open
// inline backtick across two paragraphs (Leo, 2026-12-18: "oh gosh the formatting messed up again!").
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import type { EventRecord } from "../direct";
import type { AcpmuxRow } from "../model";
import { checkIntegrity, openSpans } from "../sim/integrity";
import { importWithDom } from "../../../../test/support/importWithDom";

const { AcpmuxDirectClient } = await importWithDom(() => import("../direct"));
const { turnView } = await importWithDom(() => import("./turns"));

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const saved = { window: scope.window, document: scope.document, had: "window" in scope };
beforeAll(() => {
  scope.window = dom.window;
  scope.document = dom.window.document;
});
afterAll(async () => {
  await settleReact();
  if (saved.had) Object.assign(scope, { window: saved.window, document: saved.document });
  else {
    delete scope.window;
    delete scope.document;
  }
});

const SESSION = "0190a000-0000-7000-8000-000000086405";
const HEAD =
  "- PR [#86404](https://github.com/manaflow-ai/cmux/pull/86404) (`fix(acpmux): scope Antigravity subagent tool calls, briefs, and omitted conversation";
const TAIL =
  "Ids`, on `feat-cmux-next`) is **open right now** (non-draft, currently `UNSTABLE` in CI; [#86389](https://github.com/manaflow-ai/cmux/pull/86389) was the draft).";
const FULL = HEAD + TAIL;

function buildInterleavedTrace(secondSegment: string, secondMessageId = "step-7642"): EventRecord[] {
  const events: EventRecord[] = [];
  let seq = 7370;
  let at = 1_760_000_000_000;
  const push = (dir: EventRecord["dir"], kind: string, msg: Record<string, unknown>) => {
    seq += 1;
    at += 200;
    events.push({ sessionId: SESSION, seq, at, dir, kind, msg });
  };
  push("mux", "user_message", { promptId: "p-1", text: "What is the PR status?", turnId: "t-1" });
  push("mux", "turn_started", { promptId: "p-1", turnId: "t-1" });
  push("in", "agent_message_chunk", {
    jsonrpc: "2.0",
    method: "session/update",
    params: {
      sessionId: SESSION,
      _meta: { acpmux: { segment: "t-1.b1.18" } },
      update: {
        sessionUpdate: "agent_message_chunk",
        messageId: "step-7642",
        content: { type: "text", text: HEAD },
      },
    },
  });
  // Interleaved tool_call + permission + tool_call_update mid-word.
  push("in", "tool_call", {
    jsonrpc: "2.0",
    method: "session/update",
    params: {
      sessionId: SESSION,
      update: {
        sessionUpdate: "tool_call",
        toolCallId: "call_interleaved",
        title: "run_command",
        kind: "execute",
        status: "pending",
      },
    },
  });
  push("in", "request_permission", {
    jsonrpc: "2.0",
    id: 901,
    method: "session/request_permission",
    params: {
      sessionId: SESSION,
      toolCall: { toolCallId: "call_interleaved", title: "run_command" },
      options: [{ optionId: "allow", kind: "allow_once", name: "Allow" }],
    },
  });
  push("mux", "permission_auto", {
    permissionId: "901",
    toolCallId: "call_interleaved",
    optionId: "allow",
  });
  push("out", "response", {
    jsonrpc: "2.0",
    id: 901,
    result: { outcome: { outcome: "selected", optionId: "allow" } },
  });
  push("in", "tool_call_update", {
    jsonrpc: "2.0",
    method: "session/update",
    params: {
      sessionId: SESSION,
      update: {
        sessionUpdate: "tool_call_update",
        toolCallId: "call_interleaved",
        status: "completed",
      },
    },
  });
  push("in", "agent_message_chunk", {
    jsonrpc: "2.0",
    method: "session/update",
    params: {
      sessionId: SESSION,
      _meta: { acpmux: { segment: secondSegment } },
      update: {
        sessionUpdate: "agent_message_chunk",
        messageId: secondMessageId,
        content: { type: "text", text: TAIL },
      },
    },
  });
  push("mux", "turn_end", { stopReason: "end_turn", turnId: "t-1" });
  push("mux", "turn_result", { promptId: "p-1", status: "completed", stopReason: "end_turn", turnId: "t-1" });
  return events;
}

function replay(events: readonly EventRecord[]): AcpmuxRow[] {
  let rows: readonly AcpmuxRow[] = [];
  const client = AcpmuxDirectClient.replay(SESSION, [...events], (snapshot) => {
    rows = snapshot.rows;
  });
  try {
    client.seekReplay(events.at(-1)!.seq);
  } finally {
    client.close();
  }
  return [...rows];
}

for (const [label, secondSegment] of [
  ["preserved segment (.18 -> .18)", "t-1.b1.18"],
  ["already-recorded bumped segment (.18 -> .19)", "t-1.b1.19"],
] as const) {
  test(`identical messageId stays one unbroken Markdown row across interleaved tool_call (${label})`, () => {
    const rows = replay(buildInterleavedTrace(secondSegment, "step-7642"));
    const assistantRows = rows.filter((row) => row.kind === "assistant");
    expect(assistantRows).toHaveLength(1);
    expect(assistantRows[0]!.text).toBe(FULL);
    expect(openSpans(assistantRows[0]!.text!)).toEqual([]);

    const drawn = turnView(rows, new Set(), { agentFamily: "antigravity" });
    const drawnReplies = drawn.filter((row) => row.kind === "assistant");
    expect(drawnReplies).toHaveLength(1);
    expect(drawnReplies[0]!.text).toBe(FULL);
    expect(checkIntegrity({ rows: drawn, turnEnded: true })).toEqual([]);
  });
}

test("different messageIds separated by a real parent tool_call still split into two rows", () => {
  const rows = replay(buildInterleavedTrace("t-1.b1.19", "step-7643"));
  const assistantRows = rows.filter((row) => row.kind === "assistant");
  expect(assistantRows).toHaveLength(2);
  expect(assistantRows[0]!.text).toBe(HEAD);
  expect(assistantRows[1]!.text).toBe(TAIL);
});

test("unnamed chunks (no messageId) separated by a real parent tool_call still split into two rows", () => {
  const events: EventRecord[] = [
    {
      sessionId: SESSION,
      seq: 1,
      at: 1000,
      dir: "mux",
      kind: "user_message",
      msg: { promptId: "p-1", text: "Check", turnId: "t-1" },
    },
    { sessionId: SESSION, seq: 2, at: 1100, dir: "mux", kind: "turn_started", msg: { promptId: "p-1", turnId: "t-1" } },
    {
      sessionId: SESSION,
      seq: 3,
      at: 1200,
      dir: "in",
      kind: "agent_message_chunk",
      msg: {
        jsonrpc: "2.0",
        method: "session/update",
        params: {
          sessionId: SESSION,
          _meta: { acpmux: { segment: "t-1.b1.1" } },
          update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "Running check." } },
        },
      },
    },
    {
      sessionId: SESSION,
      seq: 4,
      at: 1300,
      dir: "in",
      kind: "tool_call",
      msg: {
        jsonrpc: "2.0",
        method: "session/update",
        params: {
          sessionId: SESSION,
          update: { sessionUpdate: "tool_call", toolCallId: "c1", title: "ls", kind: "execute", status: "completed" },
        },
      },
    },
    {
      sessionId: SESSION,
      seq: 5,
      at: 1400,
      dir: "in",
      kind: "agent_message_chunk",
      msg: {
        jsonrpc: "2.0",
        method: "session/update",
        params: {
          sessionId: SESSION,
          _meta: { acpmux: { segment: "t-1.b1.2" } },
          update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "All clean." } },
        },
      },
    },
    {
      sessionId: SESSION,
      seq: 6,
      at: 1500,
      dir: "mux",
      kind: "turn_result",
      msg: { promptId: "p-1", status: "completed", turnId: "t-1" },
    },
  ];
  const rows = replay(events);
  const assistantRows = rows.filter((row) => row.kind === "assistant");
  expect(assistantRows).toHaveLength(2);
  expect(assistantRows[0]!.text).toBe("Running check.");
  expect(assistantRows[1]!.text).toBe("All clean.");
});
