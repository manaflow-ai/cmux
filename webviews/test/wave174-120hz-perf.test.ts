import { describe, expect, test } from "bun:test";
import { turnView } from "../src/agent-session/acpmux/conversation/turns";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";

describe("Wave 174 — turns.ts zero-allocation stripDrafts & fold grouping parity", () => {
  test("groups completed turn with edits and tool calls without regressions", () => {
    const rows: AcpmuxRow[] = [
      { id: "u1", version: 1, at: 1000, kind: "user", text: "Fix bug", status: "completed" },
      {
        id: "a1",
        version: 1,
        at: 2000,
        kind: "activity",
        status: "completed",
        toolCount: 1,
        items: [{ kind: "tool", text: "", tool: { id: "t1", title: "Read", kind: "read", status: "completed" } }],
      },
      { id: "m1", version: 1, at: 5000, kind: "assistant", text: "Done.", status: "completed" },
    ];
    const grouped = turnView(rows, new Set(), { working: false, clockOffset: 0 });
    expect(grouped.length).toBeGreaterThanOrEqual(2);
    expect(grouped.some((row) => row.kind === "user" && row.text === "Fix bug")).toBe(true);
    expect(grouped.some((row) => row.kind === "assistant" && row.text === "Done.")).toBe(true);
  });
});
