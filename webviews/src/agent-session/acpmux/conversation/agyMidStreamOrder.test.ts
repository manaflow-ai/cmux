// l10n-allow-file: recorded Antigravity transcript fixtures, not shipped UI.
// Regression test for Antigravity mid-stream follow-ups/annotations:
// 1. Queued behind a streaming reply: Gemini's multi-chunk sentence stays one unbroken bubble,
//    followed cleanly by the user's annotation in turn 2.
// 2. Explicit mid-stream steer handoff with deferred `steer_read` (emitted on `cuts_reply`):
//    the in-flight sentence tail stays glued to the same bubble (no mid-word split or `just now`
//    footer before `2s**`), `Annotation 1` stays below it (never shot above by `lateSteersLast`),
//    and the post-thought answer lands below `Annotation 1`.
import { expect, test } from "bun:test";
import { AcpmuxDirectClient, type EventRecord } from "../direct";
import { hasStreamingReply } from "../followUpMode";
import type { AcpmuxRow } from "../model";
import { turnView } from "./turns";

function replay(events: EventRecord[]): AcpmuxRow[] {
  let rows: readonly AcpmuxRow[] = [];
  const client = AcpmuxDirectClient.replay("agy-chat", events, (snapshot) => {
    rows = snapshot.rows;
  });
  try {
    client.seekReplay(events.at(-1)!.seq);
  } finally {
    client.close();
  }
  return [...rows];
}

function makeEvents() {
  let seq = 0;
  const event = (kind: string, dir: "mux" | "in", msg: EventRecord["msg"]): EventRecord => ({
    seq: (seq += 1),
    kind,
    dir,
    msg,
    sessionId: "agy-chat",
    at: 1797725000000 + seq * 300,
  });
  const chunk = (text: string, segment: string) =>
    event("agent_message_chunk", "in", {
      method: "session/update",
      params: {
        update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text } },
        _meta: { acpmux: { segment } },
      },
    });
  const thought = (text: string) =>
    event("agent_thought_chunk", "in", {
      method: "session/update",
      params: {
        update: { sessionUpdate: "agent_thought_chunk", content: { type: "text", text } },
      },
    });
  return { event, chunk, thought };
}

test("queued annotation after streaming Antigravity reply keeps reply unbroken and places annotation after turn 1", () => {
  const { event, chunk } = makeEvents();
  const events: EventRecord[] = [
    event("user_message", "mux", { text: "Check freeze", promptId: "p-1" }),
    event("turn_started", "mux", { turnId: "t-1" }),
    chunk("• 0 ms Exec-Exit Boundary Freeze: Froze immediately on exit with **0 µs guest CPU over", "t-1.b.1"),
    event("queued", "mux", { promptId: "ann-1", text: "Annotation 1" }),
    chunk(" 2s** • POST /hint", "t-1.b.1"),
    event("turn_result", "mux", { status: "completed", turnId: "t-1" }),
    event("dequeued", "mux", { promptId: "ann-1" }),
    event("user_message", "mux", { text: "Annotation 1", promptId: "ann-1" }),
    event("turn_started", "mux", { turnId: "t-2" }),
    chunk("Addressing Annotation 1", "t-2.b.1"),
    event("turn_result", "mux", { status: "completed", turnId: "t-2" }),
  ];

  const view = turnView(replay(events), new Set(), { agentFamily: "antigravity" });
  const messages = view
    .filter((row) => row.kind === "user" || row.kind === "assistant")
    .map((row) => ({ kind: row.kind, text: row.text }));
  expect(messages).toEqual([
    { kind: "user", text: "Check freeze" },
    {
      kind: "assistant",
      text: "• 0 ms Exec-Exit Boundary Freeze: Froze immediately on exit with **0 µs guest CPU over 2s** • POST /hint",
    },
    { kind: "user", text: "Annotation 1" },
    { kind: "assistant", text: "Addressing Annotation 1" },
  ]);
});

test("deferred steer_read on explicit mid-stream Antigravity handoff keeps in-flight sentence unbroken and ordered above steer", () => {
  const { event, chunk, thought } = makeEvents();
  const events: EventRecord[] = [
    event("user_message", "mux", { text: "Check freeze", promptId: "p-1" }),
    event("turn_started", "mux", { turnId: "t-1" }),
    chunk("• 0 ms Exec-Exit Boundary Freeze: Froze immediately on exit with **0 µs guest CPU over", "t-1.b.1"),
    event("user_message", "mux", { text: "Annotation 1", promptId: "ann-1", steer: true }),
    // In-flight sentence tail keeps the same segment because handoff deferred steer_read.
    chunk(" 2s** • POST /hint", "t-1.b.1"),
    // Flushed at cuts_reply before the thought/tool step answering the steer.
    event("steer_read", "mux", { promptId: "ann-1", turnId: "t-1" }),
    thought("considering Annotation 1"),
    chunk("Addressing Annotation 1", "t-1.b.2"),
    event("turn_result", "mux", { status: "completed", turnId: "t-1" }),
  ];

  const view = turnView(replay(events), new Set(), { agentFamily: "antigravity" });
  const messages = view
    .filter((row) => row.kind === "user" || row.kind === "assistant")
    .map((row) => ({ kind: row.kind, text: row.text }));
  expect(messages).toEqual([
    { kind: "user", text: "Check freeze" },
    {
      kind: "assistant",
      text: "• 0 ms Exec-Exit Boundary Freeze: Froze immediately on exit with **0 µs guest CPU over 2s** • POST /hint",
    },
    { kind: "user", text: "Annotation 1" },
    { kind: "assistant", text: "Addressing Annotation 1" },
  ]);
});

test("step-boundary usage_update clears row.streaming so hasStreamingReply turns false while waiting on subagents", () => {
  const { event, chunk } = makeEvents();
  const c1 = chunk("Launching Wave 60B and waiting on subagents.", "t-1.b.1");
  const usage = event("usage_update", "in", {
    method: "session/update",
    params: {
      update: {
        sessionUpdate: "usage_update",
        used: 12000,
        size: 1000000,
        _meta: { antigravity: { turnUsage: { inputTokens: 12000, outputTokens: 250 } } },
      },
    },
  });
  const lateChunk = chunk(" Wave 60B reported back.", "t-1.b.1");
  const callUsage = event("usage_update", "in", {
    method: "session/update",
    params: {
      update: {
        sessionUpdate: "usage_update",
        used: 15000,
        size: 1000000,
        _meta: { acpmux: { call: true } },
      },
    },
  });
  const events: EventRecord[] = [
    event("user_message", "mux", { text: "Run waves", promptId: "p-1" }),
    event("turn_started", "mux", { turnId: "t-1" }),
    c1,
    usage,
    lateChunk,
    callUsage,
  ];

  let rows: readonly AcpmuxRow[] = [];
  const client = AcpmuxDirectClient.replay("agy-chat", events, (snapshot) => {
    rows = snapshot.rows;
  });
  try {
    client.seekReplay(c1.seq);
    expect(hasStreamingReply(rows)).toBe(true);

    client.seekReplay(usage.seq);
    expect(hasStreamingReply(rows)).toBe(false);
    const afterUsage = rows.filter((row) => row.kind === "assistant");
    expect(afterUsage).toHaveLength(1);
    expect(afterUsage[0]!.streaming).toBe(false);

    // Late chunk in the same segment preserves segment continuity and re-enables streaming.
    client.seekReplay(lateChunk.seq);
    expect(hasStreamingReply(rows)).toBe(true);
    const afterLate = rows.filter((row) => row.kind === "assistant");
    expect(afterLate).toHaveLength(1);
    expect(afterLate[0]!.text).toBe("Launching Wave 60B and waiting on subagents. Wave 60B reported back.");

    // Claude-style call usage also clears row.streaming.
    client.seekReplay(callUsage.seq);
    expect(hasStreamingReply(rows)).toBe(false);
  } finally {
    client.close();
  }
});

test("foldOlder ending on agent_message_chunk clears streaming on the older-page row", () => {
  const { event, chunk } = makeEvents();
  const olderPrompt = event("user_message", "mux", { text: "First turn", promptId: "p-1" });
  const olderTurn = event("turn_started", "mux", { turnId: "t-1" });
  // Older page ends mid-reply right before the newer page's usage_update/turn_end.
  const olderChunk = chunk("Older page reply before split.", "t-1.b.1");
  const heldUsage = event("usage_update", "in", {
    method: "session/update",
    params: {
      update: {
        sessionUpdate: "usage_update",
        used: 9000,
        size: 1000000,
        _meta: { antigravity: { turnUsage: { inputTokens: 9000, outputTokens: 180 } } },
      },
    },
  });

  let rows: readonly AcpmuxRow[] = [];
  const client = AcpmuxDirectClient.replay("agy-chat", [heldUsage], (snapshot) => {
    rows = snapshot.rows;
  });
  try {
    client.seekReplay(heldUsage.seq);
    (client as unknown as { foldOlder: (older: EventRecord[]) => void }).foldOlder([
      olderPrompt,
      olderTurn,
      olderChunk,
    ]);
    client.snapshot();

    const assistantRows = rows.filter((row) => row.kind === "assistant");
    expect(assistantRows).toHaveLength(1);
    expect(assistantRows[0]!.text).toBe("Older page reply before split.");
    expect(assistantRows[0]!.streaming).toBe(false);
    expect(hasStreamingReply(rows)).toBe(false);
  } finally {
    client.close();
  }
});
