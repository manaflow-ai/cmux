// l10n-allow-file: test fixture row ids, not shipped UI.
// A steer the agent went on working after keeps its place at the turn's end (turns.ts
// `lateSteersLast`), also when that work was a subagent it started: its Agent call can draw no row of
// its own, only the start line. Leo's leo-0522-midturn-inbox replay: he steered while the agent was
// thinking, it then started a subagent and answered, and once the turn ended the subagent's start
// line drew over his steer (chat-sim d-steer-order). Leo, on cmux#52785: "we need to compare against
// current behaviour. current im still seeing a few weird folds/animations".
import { expect, test } from "bun:test";
import type { AcpmuxRow } from "../model";
import { AcpmuxDirectClient } from "../direct";
import { lateSteersLast, turnView } from "./turns";

const row = (id: string, kind: AcpmuxRow["kind"], at: number, extra: Partial<AcpmuxRow> = {}): AcpmuxRow =>
  ({ id, version: 1, at, kind, ...extra }) as AcpmuxRow;

const steer = row("steer", "user", 1_000, { text: "Check the cache step first.", steer: "landed" });
const thought = row("thought", "activity", 2_000, { items: [] });
const answer = row("answer", "assistant", 9_000, { text: "The cache key changed with every commit." });
const summary = row("summary", "turnSummary", 9_500, { status: "completed" });

test("a subagent started after the person's steer keeps the steer over its start line", () => {
  const started = row("subagentStarted:g", "subagentStarted", 3_000);
  const rows = [steer, thought, started, answer, summary];
  expect(lateSteersLast(rows).map((r) => r.id)).toEqual(["steer", "thought", "subagentStarted:g", "answer", "summary"]);
});

test("a subagent started before the steer still lets the late steer draw over the answer", () => {
  const started = row("subagentStarted:g", "subagentStarted", 500);
  const rows = [started, steer, answer, summary];
  expect(lateSteersLast(rows).map((r) => r.id)).toEqual(["subagentStarted:g", "steer", "answer", "summary"]);
  // The answer the agent was writing when the steer came still moves under it.
  const early = [started, answer, steer, summary];
  expect(lateSteersLast(early).map((r) => r.id)).toEqual(["subagentStarted:g", "steer", "answer", "summary"]);
});

test("a background turn's subagent is not this turn's work: the late steer still draws over the answer", () => {
  const started = row("subagentStarted:bg", "subagentStarted", 3_000, { inBackground: "bg-1" } as Partial<AcpmuxRow>);
  const rows = [steer, started, answer, summary];
  expect(lateSteersLast(rows).map((r) => r.id)).toEqual(["subagentStarted:bg", "steer", "answer", "summary"]);
});

test("multi-steer text exchanges stay in chronological order instead of jamming steers above replies", () => {
  const s3 = row("steer-3", "user", 1_000, { text: "Annotation 3", steer: "landed" });
  const r1 = row("reply-1", "assistant", 2_000, { text: "Addressed Annotation 3." });
  const s4 = row("steer-4", "user", 3_000, { text: "Annotation 4", steer: "landed" });
  const s5 = row("steer-5", "user", 3_500, { text: "Annotation 5", steer: "landed" });
  const r2 = row("reply-2", "assistant", 4_000, { text: "Addressed Annotations 4 and 5." });
  const s6 = row("steer-6", "user", 5_000, { text: "Annotation 3 again", steer: "landed" });
  const r3 = row("reply-3", "assistant", 6_000, { text: "Addressed latest Annotation 3." });
  const ended = row("summary", "turnSummary", 6_500, { status: "completed" });
  const rows = [s3, r1, s4, s5, r2, s6, r3, ended];
  expect(lateSteersLast(rows).map((r) => r.id)).toEqual([
    "steer-3",
    "reply-1",
    "steer-4",
    "steer-5",
    "reply-2",
    "steer-6",
    "reply-3",
    "summary",
  ]);
});

test("consecutive late steers without an intervening reply still draw above the closing answer", () => {
  const started = row("subagentStarted:g", "subagentStarted", 500);
  const s1 = row("steer-1", "user", 1_000, { text: "First late steer", steer: "landed" });
  const s2 = row("steer-2", "user", 1_500, { text: "Second late steer", steer: "landed" });
  const rows = [started, answer, s1, s2, summary];
  expect(lateSteersLast(rows).map((r) => r.id)).toEqual([
    "subagentStarted:g",
    "steer-1",
    "steer-2",
    "answer",
    "summary",
  ]);
});

test("an unended turn without turnSummary (e.g. retainedSnapshot during restart) never reorders steers", () => {
  const s1 = row("steer-1", "user", 1_000, { text: "Annotation 3", steer: "landed" });
  const r1 = row("reply-1", "assistant", 2_000, { text: "Reply 1" });
  const s2 = row("steer-2", "user", 3_000, { text: "Annotation 4", steer: "landed" });
  const s3 = row("steer-3", "user", 3_500, { text: "Annotation 5", steer: "landed" });
  const r2 = row("reply-2", "assistant", 4_000, { text: "Reply 2" });
  const s4 = row("steer-4", "user", 5_000, { text: "Annotation 3 again", steer: "waiting" });
  const rows = [s1, r1, s2, s3, r2, s4];
  expect(lateSteersLast(rows, false).map((r) => r.id)).toEqual([
    "steer-1",
    "reply-1",
    "steer-2",
    "steer-3",
    "reply-2",
    "steer-4",
  ]);
});

test("retainedSnapshot + turnView keeps replies between annotation steers on restart-to-update", () => {
  const sessionId = "restart-steers-chat";
  const msg = (seq: number, at: number, kind: string, body: Record<string, unknown>) => ({
    seq,
    at,
    dir: kind === "agent_message_chunk" ? ("in" as const) : ("mux" as const),
    sessionId,
    kind,
    msg: body,
  });
  const reply = (seq: number, at: number, text: string, segment: number) =>
    msg(seq, at, "agent_message_chunk", {
      method: "session/update",
      params: {
        update: {
          sessionUpdate: "agent_message_chunk",
          content: { type: "text", text },
          _meta: { acpmux: { segment } },
        },
      },
    });
  const events = [
    msg(1, 1_000, "user_message", { text: "Start review", promptId: "p0" }),
    msg(2, 1_100, "turn_started", { promptId: "p0", turnId: "t1" }),
    reply(3, 1_200, "Initial response.", 1),
    msg(4, 2_000, "user_message", { text: "Annotation 3", promptId: "p1", steer: true, turnId: "t1" }),
    msg(5, 2_100, "steer_read", { promptId: "p1", turnId: "t1" }),
    reply(6, 2_200, "Reply after Annotation 3.", 2),
    msg(7, 3_000, "user_message", { text: "Annotation 4", promptId: "p2", steer: true, turnId: "t1" }),
    msg(8, 3_100, "user_message", { text: "Annotation 5", promptId: "p3", steer: true, turnId: "t1" }),
    msg(9, 3_200, "steer_read", { promptId: "p2", turnId: "t1" }),
    msg(10, 3_250, "steer_read", { promptId: "p3", turnId: "t1" }),
    reply(11, 3_300, "Reply after Annotations 4 and 5.", 3),
    msg(12, 4_000, "user_message", { text: "Annotation 3 next", promptId: "p4", steer: true, turnId: "t1" }),
    msg(13, 4_100, "steer_read", { promptId: "p4", turnId: "t1" }),
    reply(14, 4_200, "Reply after final Annotation 3.", 4),
  ];

  // Unended running turn restored via retainedSnapshot (live = false, no turn_result).
  const openSnapshot = AcpmuxDirectClient.retainedSnapshot(sessionId, {
    events,
    summary: { sessionId, status: "running", updatedAt: 4_200 },
    turnOpener: undefined,
    historyExhausted: true,
    queue: [],
    configSeq: 0,
    usageFromSeq: 0,
  });
  expect(openSnapshot).toBeDefined();
  const openTexts = turnView(openSnapshot!.rows, new Set(), { working: false })
    .filter((r) => r.kind === "user" || r.kind === "assistant")
    .map((r) => r.text);
  expect(openTexts).toEqual([
    "Start review",
    "Initial response.",
    "Annotation 3",
    "Reply after Annotation 3.",
    "Annotation 4",
    "Annotation 5",
    "Reply after Annotations 4 and 5.",
    "Annotation 3 next",
    "Reply after final Annotation 3.",
  ]);

  // Same transcript once ended with turn_result.
  const endedSnapshot = AcpmuxDirectClient.retainedSnapshot(sessionId, {
    events: [...events, msg(15, 4_300, "turn_result", { status: "completed", turnId: "t1" })],
    summary: { sessionId, status: "idle", updatedAt: 4_300 },
    turnOpener: undefined,
    historyExhausted: true,
    queue: [],
    configSeq: 0,
    usageFromSeq: 0,
  });
  expect(endedSnapshot).toBeDefined();
  const endedTexts = turnView(endedSnapshot!.rows, new Set(), { working: false })
    .filter((r) => r.kind === "user" || r.kind === "assistant")
    .map((r) => r.text);
  expect(endedTexts).toEqual([
    "Start review",
    "Initial response.",
    "Annotation 3",
    "Reply after Annotation 3.",
    "Annotation 4",
    "Annotation 5",
    "Reply after Annotations 4 and 5.",
    "Annotation 3 next",
    "Reply after final Annotation 3.",
  ]);
});
