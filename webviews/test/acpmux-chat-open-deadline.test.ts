import { expect, test } from "bun:test";
import { importWithDom } from "./support/importWithDom";

const { AcpmuxDirectClient } = await importWithDom(() => import("../src/agent-session/acpmux/direct"));

test("permission-group refreshes use the chat-open liveness deadline", () => {
  const client = Object.create(AcpmuxDirectClient.prototype) as {
    chatOpenMethod: (method: string) => boolean;
  };
  expect(client.chatOpenMethod("_acpmux/permission_groups")).toBe(true);
});
