import { expect, test } from "bun:test";
import { currentTarget, sendTargetsOf } from "./sendTargets";

const answer = {
  targets: [
    { id: "chat:a", kind: "chat", name: "fix region scroll" },
    { id: "terminal:b", kind: "terminal", name: "zsh" },
    { id: "chief", kind: "chief", name: "Chief" },
    { id: "odd", kind: "browser", name: "not a target" },
  ],
  default: "chat:a",
};

test("the host's list keeps the chats, terminals and Chief, and its default", () => {
  const list = sendTargetsOf(answer);
  expect(list?.targets.map((item) => item.id)).toEqual(["chat:a", "terminal:b", "chief"]);
  expect(list?.default).toBe("chat:a");
  expect(sendTargetsOf({ targets: "no" })).toBeNull();
});

test("a pick sticks while it is listed, else the routing's default goes", () => {
  const list = sendTargetsOf(answer);
  expect(currentTarget(list, undefined)?.id).toBe("chat:a");
  expect(currentTarget(list, "terminal:b")?.id).toBe("terminal:b");
  expect(currentTarget(list, "gone")?.id).toBe("chat:a");
  expect(currentTarget(null, "chat:a")).toBeUndefined();
});
