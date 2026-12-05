import { expect, test } from "bun:test";
import { answerText, deliverAnswer } from "./deliverAnswer";
import { reply, selection, type AgentQuestion } from "./model";

// Leo's ask of 2026-12-05 (session 01a23508): one Claude question, three options, a click on the first.
const question: AgentQuestion = {
  id: "p-1",
  source: { session: "chat", permission: "p-1", harness: "claude", answerOption: "allow_once", rejectOption: "reject_once" },
  items: [
    {
      id: "q0",
      prompt: "Which fix should I ship?",
      header: "Fix",
      multiSelect: false,
      allowsOther: false,
      options: [
        { id: "o0", label: "Root fix" },
        { id: "o1", label: "Workaround" },
        { id: "o2", label: "Both" },
      ],
    },
  ],
  state: { kind: "pending" },
} as unknown as AgentQuestion;

const picked = reply(question, { selections: { q0: selection(["o0"]) } });

/// A host that refuses the first `chat.permission` calls with `errors`, in order, and records every call.
function host(...errors: unknown[]) {
  const calls: { method: string; params: Record<string, unknown> }[] = [];
  const call = async (method: string, params: Record<string, unknown>) => {
    calls.push({ method, params });
    if (method === "chat.permission" && !("inChat" in params) && errors.length > 0) throw errors.shift();
    return {};
  };
  return { calls, call };
}

const lateClick = Object.assign(new Error("needs your click"), { code: "transport.gesture_required" });

test("an answer the host refused for a late click goes in chat, never as a rejection", async () => {
  const { calls, call } = host(lateClick);
  await deliverAnswer(picked, question, call);
  expect(calls.map((c) => c.method)).toEqual(["chat.permission", "chat.permission", "chat.send"]);
  // The ask is declined as answered in chat, so acpmux tells the agent the answer follows.
  expect(calls[1]!.params).toMatchObject({ permissionId: "p-1", optionId: "reject_once", inChat: true });
  expect(calls[1]!.params.answers).toBeUndefined();
  expect(calls[2]!.params.text).toBe('Answer to "Which fix should I ship?": Root fix');
});

test("an answer to an ask that is gone goes in chat without a decline", async () => {
  const gone = Object.assign(new Error("no pending permission p-1"), { code: -32002 });
  const { calls, call } = host(gone);
  await deliverAnswer(picked, question, call);
  expect(calls.map((c) => c.method)).toEqual(["chat.permission", "chat.send"]);
  const agentGone = Object.assign(new Error("agent_gone"), { code: -32002, reason: "agent_gone" });
  const second = host(agentGone);
  await deliverAnswer(picked, question, second.call);
  expect(second.calls.map((c) => c.method)).toEqual(["chat.permission", "chat.send"]);
});

test("an ask already answered with an allow sends nothing more", async () => {
  const won = Object.assign(new Error("no pending permission p-1"), {
    code: -32002,
    data: { answeredBy: null, outcome: { outcome: "selected", optionId: "allow_once" } },
  });
  const { calls, call } = host(won);
  await deliverAnswer(picked, question, call);
  expect(calls.map((c) => c.method)).toEqual(["chat.permission"]);
});

test("a dropped connection is retried once, then the answer goes as the card's", async () => {
  const dropped = Object.assign(new Error("not open"), { code: "native.not_connected" });
  const { calls, call } = host(dropped);
  await deliverAnswer(picked, question, call);
  expect(calls.map((c) => c.method)).toEqual(["chat.permission", "chat.permission"]);
  expect(calls[1]!.params).toMatchObject({ optionId: "allow_once", answers: { "Which fix should I ship?": "Root fix" } });
});

test("any other refusal still rejects, for the card to show", async () => {
  const refused = Object.assign(new Error("person required"), { code: "transport.person_required" });
  const { calls, call } = host(refused);
  await expect(deliverAnswer(picked, question, call)).rejects.toBe(refused);
  expect(calls.map((c) => c.method)).toEqual(["chat.permission"]);
});

test("a decline never goes in chat", async () => {
  const decline = { session: "chat", permissionId: "p-1", optionId: "reject_once" };
  const { calls, call } = host(lateClick);
  await expect(deliverAnswer(decline, question, call)).rejects.toBe(lateClick);
  expect(calls.map((c) => c.method)).toEqual(["chat.permission"]);
  expect(answerText(question, decline)).toBeUndefined();
});

test("the shown chat's card keeps its own params and names no chat in the decline", async () => {
  const { calls, call } = host(lateClick);
  await deliverAnswer(picked, question, call, { permissionId: "p-1", optionId: "allow_once", answers: picked.answers });
  expect(calls[1]!.params.sessionId).toBeUndefined();
  expect(calls[1]!.params).toMatchObject({ permissionId: "p-1", inChat: true });
});

test("a Codex answer reads as one line per question", () => {
  const codex = { ...question, source: { ...question.source, harness: "codex" } } as AgentQuestion;
  const sent = reply(codex, { selections: { q0: selection(["o2"]) } });
  expect(answerText(codex, sent)).toBe('Answer to "Which fix should I ship?": Both');
});
