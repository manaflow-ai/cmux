import { describe, expect, test } from "bun:test";
import { postsBetween, pushKey } from "../src/agent-session/acpmux/idleProbe";

describe("Wave 143 120Hz perf optimizations", () => {
  test("idleProbe postsBetween computes positive deltas via direct property iteration", () => {
    const before = { "session/update": 4, "pane/focus": 2 };
    const after = { "session/update": 7, "pane/focus": 2, "pane/resize": 3 };
    const delta = postsBetween(before, after);
    expect([...delta.entries()]).toEqual([
      ["session/update", { count: 3, sample: "" }],
      ["pane/resize", { count: 3, sample: "" }],
    ]);
  });

  test("idleProbe pushKey classifies session updates, methods, replies, and malformed frames", () => {
    expect(pushKey(JSON.stringify({ method: "session/update", params: { update: { sessionUpdate: "chunk" } } }))).toBe(
      "session/update chunk",
    );
    expect(pushKey(JSON.stringify({ method: "pane/focus" }))).toBe("pane/focus");
    expect(pushKey(JSON.stringify({ id: 1, result: true }))).toBe("reply");
    expect(pushKey("not-json")).toBe("?");
  });
});
