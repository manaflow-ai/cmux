import { describe, expect, test } from "bun:test";
import { questionFromPermission, selection } from "../src/agent-session/acpmux/question/model";

describe("Wave 146 120Hz perf optimizations", () => {
  test("question/model questionFromPermission handles Claude AskUserQuestion and Codex questions without flatMap/split arrays", () => {
    const claude = questionFromPermission({
      permissionId: "perm-1",
      session: "s1",
      request: {
        options: [
          { optionId: "opt-allow", name: "Allow", kind: "allow_once" },
          { optionId: "opt-reject", name: "Deny", kind: "reject_once" },
        ],
        toolCall: {
          toolCallId: "tc-1",
          _meta: { claude: { tool: "AskUserQuestion" } },
          rawInput: {
            questions: [
              {
                question: "Pick a target",
                header: "Target",
                multiSelect: false,
                options: [
                  { label: "Local", description: "Run here", preview: "ls -la" },
                  { label: "Local", description: "Duplicate label gets #2" },
                ],
              },
            ],
          },
        },
      },
    });
    expect(claude).toBeDefined();
    expect(claude!.source.answerOption).toBe("opt-allow");
    expect(claude!.source.rejectOption).toBe("opt-reject");
    expect(claude!.items[0]?.options.map((o) => o.id)).toEqual(["Local", "Local#2"]);
    expect(claude!.items[0]?.options[0]?.preview).toEqual({ text: "ls -la", format: "monospace" });

    const codex = questionFromPermission({
      permissionId: "perm-2",
      session: "s2",
      request: {
        options: [{ optionId: "allow", name: "Yes", kind: "allow_once" }],
        toolCall: {
          toolCallId: "tc-2",
          _meta: { codex: {} },
          rawInput: {
            questions: [
              {
                id: "q-env",
                question: "Environment?",
                options: [{ label: "Dev", description: "Local dev" }],
              },
            ],
          },
        },
      },
    });
    expect(codex?.source.harness).toBe("codex");
    expect(codex?.items[0]?.id).toBe("q-env");
    expect(selection(["a"], "  custom  ")).toEqual({ optionIDs: ["a"], other: "custom" });
    expect("other" in selection(["a"], "   ")).toBe(false);
  });
});
