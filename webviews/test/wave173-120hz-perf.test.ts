import { describe, expect, test } from "bun:test";
import { inboxMessages } from "../src/agent-session/acpmux/conversation/inboxNotice";

describe("Wave 173 — inboxMessages single-pass parity", () => {
  test("parses valid records and skips invalid entries without flatMap allocations", () => {
    const parsed = inboxMessages([
      null,
      undefined,
      { text: 123 },
      { from: "alice", fromName: "Alice", text: "Hello", promptId: "p1", at: 100 },
      { from: "bob", text: "World", at: 200 },
    ]);
    expect(parsed.length).toBe(2);
    expect(parsed[0]).toMatchObject({ from: "Alice", text: "Hello", promptId: "p1", at: 100 });
    expect(parsed[1]).toMatchObject({ from: "bob", text: "World", at: 200 });
  });
});
