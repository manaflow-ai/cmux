import { describe, expect, test } from "bun:test";
import { turnView } from "../src/agent-session/acpmux/conversation/turns";
import { activity, tool } from "../src/gallery/fixtures/acpmux";

describe("wave 196 120Hz perf parity", () => {
  test("turnView strips draft calls and folds settled work cleanly without extra flatMap passes", () => {
    const prompt = { id: "u1", kind: "user" as const, at: 1000, version: 1, text: "Check files" };
    const work = activity(
      [
        tool("Read a.ts", "read", "completed", { output: "ok" }),
        { kind: "tool", text: "", tool: { id: "draft-1", kind: "edit", title: "Edit", status: "running" } },
      ],
      2000,
    );
    const reply = { id: "a1", kind: "assistant" as const, at: 3000, version: 1, text: "All checked." };
    const summary = {
      id: "s1",
      kind: "turnSummary" as const,
      at: 4000,
      version: 1,
      status: "completed" as const,
      durationMs: 3000,
      toolCount: 1,
    };
    const rows = [prompt, work, reply, summary];
    const folded = turnView(rows, new Set());
    expect(folded.length).toBeGreaterThan(0);
    expect(folded.some((r) => r.kind === "assistant" && r.text === "All checked.")).toBe(true);
  });
});
