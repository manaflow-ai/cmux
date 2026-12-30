import { describe, expect, test } from "bun:test";
import { editedPaths, toolLabel } from "../src/agent-session/acpmux/toolPaths";
import { inlineParts, inlineThoughtRows } from "../src/agent-session/acpmux/conversation/inlineThoughts";
import {
  BACKGROUND_TURN,
  foldBackgroundTurns,
  foldedBackgroundIds,
  foldedWithoutWork,
} from "../src/agent-session/acpmux/conversation/backgroundTurns";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";

describe("Wave 167: 120Hz hot-path allocation cuts", () => {
  test("toolPaths toolLabel skips editedPaths for shell and MCP calls while preserving file call labels", () => {
    const shell = {
      id: "t1",
      title: "Bash",
      kind: "execute" as const,
      status: "completed" as const,
      command: "git status",
      inputSummary: "{not valid json",
    };
    expect(toolLabel(shell, "Bash", (cmd) => `Run ${cmd}`)).toBe("Checked git status");
    expect(toolLabel(shell, "Bash", (cmd) => `Run ${cmd}`, undefined, undefined, false)).toBe("Run git status");

    const fileEdit = {
      id: "t2",
      title: "Edit",
      kind: "edit" as const,
      status: "completed" as const,
      inputSummary: JSON.stringify({ changes: { "src/a.ts": {}, "src/b.ts": {} } }),
    };
    expect(editedPaths(fileEdit)).toEqual(["src/a.ts", "src/b.ts"]);
    expect(toolLabel(fileEdit, "Edit", (cmd) => cmd)).toBe("Edit src/a.ts");

    const locOnly = {
      id: "t3",
      title: "Write",
      kind: "edit" as const,
      status: "completed" as const,
      locations: [{ path: "/repo/notes.md" }],
    };
    expect(editedPaths(locOnly)).toEqual(["/repo/notes.md"]);
    expect(toolLabel(locOnly, "Write", (cmd) => cmd, "/repo")).toBe("Write notes.md");
  });

  test("inlineThoughts returns undefined without allocating on fenced tags and cleans parts in place", () => {
    expect(inlineParts("```xml\n<think>code</think>\n```")).toBeUndefined();
    const parsed = inlineParts("<think>step 1</think>\n\nFinal answer");
    expect(parsed).toEqual([
      { thought: true, text: "step 1" },
      { thought: false, text: "Final answer" },
    ]);

    const row: AcpmuxRow = {
      id: "r1",
      kind: "assistant",
      version: 1,
      at: 0,
      text: "<think>checking</think>\n\nDone.",
      assistantPhase: "final_answer",
      streaming: false,
    };
    const split = inlineThoughtRows(row);
    expect(split).toHaveLength(2);
    expect(split![0]!.kind).toBe("activity");
    expect(split![0]!.items?.[0]?.text).toBe("checking");
    expect(split![1]!.id).toBe("r1");
    expect(split![1]!.text).toBe("Done.");
  });

  test("backgroundTurns foldBackgroundTurns and foldedWithoutWork preserve quiet and non-quiet rows", () => {
    const plain: AcpmuxRow[] = [
      { id: "u1", kind: "user", version: 1, at: 0, text: "hi" },
      { id: "a1", kind: "assistant", version: 1, at: 0, text: "hello" },
    ];
    expect(foldBackgroundTurns(plain, new Set())).toBe(plain);

    const rows: AcpmuxRow[] = [
      {
        id: "bg-1",
        kind: BACKGROUND_TURN,
        version: 1,
        at: 0,
        background: { id: "b1", trigger: "scheduled", running: false, quiet: true, hasRows: true },
      },
      { id: "a2", kind: "assistant", version: 1, at: 0, text: "Nothing new.", inBackground: "b1" },
    ];
    const folded = foldedBackgroundIds(rows, new Set());
    expect(folded.has("b1")).toBe(true);
    expect(foldedWithoutWork(rows, 0, rows.length, folded)).toBe(folded);
    const visible = foldBackgroundTurns(rows, new Set());
    expect(visible.some((r) => r.id === "a2")).toBe(false);
  });
});
