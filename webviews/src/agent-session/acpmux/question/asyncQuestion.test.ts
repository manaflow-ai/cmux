// l10n-allow-file: test fixture questions and answers, not shipped UI.
// Codex's `request_user_input_async` (cmux-codex-acp `async_questions.rs`): the card the translator
// raises maps to an ordinary Codex question marked async, answers like one, and reads as Expired
// (not Stopped) when it ends with no answer and no Skip: the agent never waited on it.
import { expect, test } from "bun:test";
import fs from "node:fs";
import { fileURLToPath } from "node:url";
import { cancelledKey, questionFromPermission, reply, selection, type AgentQuestion } from "./model";
import { decidedQuestion } from "./record";
import { AcpmuxDirectClient, type EventRecord } from "../direct";

const FIXTURES = fileURLToPath(
  new URL("../../../../../Packages/Shared/CmuxAgentQuestion/Sources/CmuxAgentQuestion/Fixtures/", import.meta.url),
);
const record = JSON.parse(fs.readFileSync(`${FIXTURES}codex-async.request.json`, "utf8"));
const asked = (): AgentQuestion => questionFromPermission(record)!;

test("the async card is a Codex question the agent does not wait on", () => {
  const question = asked();
  expect(question.source.harness).toBe("codex");
  expect(question.source).toMatchObject({ async: true });
  expect(question.items[0]!.options.map((option) => option.label)).toEqual(["Spring", "Summer", "Autumn", "Winter"]);
  expect(question.items[0]!.allowsOther).toBe(true);
});

test("acpmux's normalized copy marks it async too", () => {
  const normalized = structuredClone(record);
  normalized.request.toolCall._meta = {
    acpmux: {
      question: {
        harness: "codex",
        agent: "Codex",
        delivery: "async",
        items: [
          { id: "q0", prompt: "What's your favorite season?", options: [], multiSelect: false, allowsOther: true },
        ],
      },
    },
  };
  expect(questionFromPermission(normalized)!.source).toMatchObject({ async: true });
});

test("a picked option and a typed answer go as Codex answers with the card's Answer option", () => {
  const question = asked();
  const picked = reply(question, { selections: { q0: selection(["Summer"]) } });
  expect(picked.optionId).toBe("answer");
  expect(picked.answers).toEqual({ q0: { answers: ["Summer"] } });
  const typed = reply(question, { selections: { q0: selection([], "Late autumn, when it rains") } });
  expect(typed.optionId).toBe("answer");
  expect(typed.answers).toEqual({ q0: { answers: ["Late autumn, when it rains"] } });
});

test("its record reads answered, skipped, or expired", () => {
  const question = asked();
  const answered = decidedQuestion(question, {
    outcome: "selected",
    optionId: "answer",
    _meta: { updatedInput: { answers: { q0: { answers: ["Winter"] } } } },
  });
  expect(answered.state).toEqual({ kind: "answered", answer: { selections: { q0: { optionIDs: ["Winter"] } } } });
  const skipped = decidedQuestion(question, { outcome: "selected", optionId: "skip" });
  expect(skipped.state).toEqual({ kind: "cancelled", reason: "skipped" });
  const expired = decidedQuestion(question, { outcome: "cancelled" });
  expect(expired.state).toEqual({ kind: "cancelled", reason: "expired" });
  expect(cancelledKey(expired)).toBe("question.expired");
  // A question the agent waits on still reads Stopped.
  const blocking = { ...question, source: { ...question.source, async: undefined } };
  expect(decidedQuestion(blocking, { outcome: "cancelled" }).state).toEqual({ kind: "cancelled", reason: "stopped" });
});

test("async cards survive the turn in order and leave on their own decisions", () => {
  const events: EventRecord[] = [];
  const add = (kind: string, msg: EventRecord["msg"]) => {
    events.push({ seq: events.length + 1, at: 1000 + events.length, sessionId: record.session, dir: "mux", kind, msg });
  };
  add("turn_started", { turnId: "t" });
  for (const id of ["a", "b"]) add("permission_request", { permissionId: id, request: record.request });
  add("turn_end", { turnId: "t" });
  add("turn_result", { turnId: "t", status: "completed" });
  for (const id of ["a", "b"]) add("permission_decision", { permissionId: id, outcome: { outcome: "cancelled" } });
  let shown: string | undefined;
  const client = AcpmuxDirectClient.replay(record.session, events, (snapshot) => {
    shown = snapshot.permission?.permissionId;
  });
  try {
    for (const [seq, expected] of [
      [3, "a"],
      [4, "a"],
      [5, "a"],
      [6, "b"],
      [7, undefined],
    ] as const) {
      client.seekReplay(seq);
      expect(shown).toBe(expected);
    }
  } finally {
    client.close();
  }
});
