// l10n-allow-file: composer and question test fixtures.
import { expect, test } from "bun:test";
import { questionFromPermission } from "../question/model";
import { withdrawForTypedReply } from "./hatHost";

test("a failed composer send does not decline an async question", async () => {
  const permissionId = "season";
  const question = questionFromPermission({
    permissionId,
    session: "s",
    request: {
      toolCall: {
        toolCallId: "q",
        rawInput: { questions: [{ id: "q0", question: "Which?", isOther: true }] },
        _meta: { codexAppServer: { question: true, delivery: "async" } },
      },
      options: [
        { optionId: "answer", name: "Answer", kind: "allow_once" },
        { optionId: "skip", name: "Skip", kind: "reject_once" },
      ],
    },
  })!;
  const original = Object.getOwnPropertyDescriptor(globalThis, "window");
  let declines = 0;
  const actions = {
    "chat.permission": async () => {
      declines++;
    },
  };
  Object.defineProperty(globalThis, "window", { configurable: true, value: { cmuxAcpmuxActions: actions } });
  try {
    const pending = { permissionId, pending: true, options: [], question };
    await expect(withdrawForTypedReply(pending, undefined, () => Promise.reject(new Error("offline")))).rejects.toThrow(
      "offline",
    );
    expect(declines).toBe(0);
  } finally {
    if (original) Object.defineProperty(globalThis, "window", original);
    else Reflect.deleteProperty(globalThis, "window");
  }
});
