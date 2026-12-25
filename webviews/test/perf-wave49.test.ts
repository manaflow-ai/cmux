import { describe, expect, test } from "bun:test";
import { fenceStep } from "../src/agent-session/acpmux/conversation/fenceRule";
import { closesFence, fenceOpening } from "../src/agent-session/acpmux/slashCommands";
import { decorateTimes, splitTimeTokens } from "../src/agent-session/acpmux/conversation/timeHoverModel";
import { transcriptPullRequests } from "../src/agent-session/acpmux/summary/transcriptPullRequests";
import { commandArgs } from "../src/agent-session/acpmux/cmuxCommands";
import { chatOutputs } from "../src/agent-session/acpmux/session-info/chatOutputs";
import { outputMarkdown } from "../src/agent-session/acpmux/summary/workflowView";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import type { SlashCommand } from "../src/agent-session/acpmux/slashCommands";

describe("Wave #49 performance & parity", () => {
  test("fenceRule/fenceStep: tracks backtick fence lengths including nested fences and Unicode whitespace", () => {
    expect(fenceStep(0, "plain line")).toBe(0);
    expect(fenceStep(0, "```ts")).toBe(3);
    expect(fenceStep(3, "const x = 1;")).toBe(3);
    expect(fenceStep(3, "``")).toBe(3);
    expect(fenceStep(3, "   ```  ")).toBe(0);
    expect(fenceStep(4, "```")).toBe(4);
    expect(fenceStep(4, "````")).toBe(0);
    expect(fenceStep(3, "\u00a0```\u00a0")).toBe(0);
    expect(fenceStep(0, "```x``` y")).toBe(0);
  });

  test("slashCommands: fenceOpening and closesFence handle backticks, tildes, indent limit, and tabs", () => {
    expect(fenceOpening("   ```ts")).toEqual({ mark: "```", info: "ts" });
    expect(fenceOpening("    ```ts")).toBeUndefined();
    expect(fenceOpening("~~~info`ok")).toEqual({ mark: "~~~", info: "info`ok" });
    expect(fenceOpening("```a`b")).toBeUndefined();

    expect(closesFence("   ```\t ", "```")).toBe(true);
    expect(closesFence("    ```", "```")).toBe(false);
    expect(closesFence("```", "````")).toBe(false);
    expect(closesFence("~~~~  ", "~~~")).toBe(true);
    expect(closesFence("~~~", "```")).toBe(false);
    expect(closesFence("```x", "```")).toBe(false);
  });

  test("cmuxCommands/commandArgs: ASCII + Unicode case-insensitive matching, whitespace boundary, and multiline args", () => {
    const cmd = { name: "continue", description: "", source: "cmux" } as SlashCommand;
    expect(commandArgs("/continue", cmd)).toBe("");
    expect(commandArgs("  /CONTINUE  codex --fast ", cmd)).toBe("codex --fast");
    expect(commandArgs("/continue\nline 2", cmd)).toBe("line 2");
    expect(commandArgs("/continued arg", cmd)).toBeUndefined();
    expect(commandArgs("continue arg", cmd)).toBeUndefined();
    expect(commandArgs("/other arg", cmd)).toBeUndefined();
    const uniCmd = { name: "café", description: "", source: "cmux" } as SlashCommand;
    expect(commandArgs("/CAFÉ latte", uniCmd)).toBe("latte");
  });

  test("timeHoverModel/splitTimeTokens: decodes marked timestamps accurately", () => {
    const marked = decorateTimes("Check at 14:30 UTC and 15:45 UTC.", Date.UTC(2026, 11, 20, 12, 0));
    const parts = splitTimeTokens(marked);
    const tokens = parts.filter((p) => typeof p !== "string");
    expect(tokens.length).toBe(2);
    expect(tokens[0]!.source).toBe("14:30 UTC");
    expect(tokens[1]!.source).toBe("15:45 UTC");
  });

  test("transcriptPullRequests: parses PR URLs and --jq .title plain output vs JSON output", () => {
    const rows = [
      {
        id: "r1",
        kind: "activity",
        items: [
          {
            id: "i1",
            tool: {
              status: "completed",
              exitCode: 0,
              command: "gh pr view https://github.com/manaflow-ai/cmux/pull/555 --jq .title",
              output: "Speed up parser",
            },
          },
          {
            id: "i2",
            tool: {
              status: "completed",
              exitCode: 0,
              command: "gh pr view https://github.com/manaflow-ai/cmux/pull/556 --json title",
              output: '{"title":"JSON title"}',
            },
          },
        ],
      },
    ] as unknown as AcpmuxRow[];
    const prs = transcriptPullRequests(rows);
    expect(prs.map((p) => [p.number, p.title])).toEqual([
      [555, "Speed up parser"],
      [556, "JSON title"],
    ]);
  });

  test("chatOutputs: skips plain prose and extracts links/inline code outside fences", () => {
    const rows = [
      { id: "a1", kind: "assistant", text: "Plain text without any links or code spans." },
      {
        id: "a2",
        kind: "assistant",
        text: "See `report.pdf` and [guide](/repo/summary.pdf).\n```ts\n`ignored.pdf`\n```\nDone.",
      },
    ] as unknown as AcpmuxRow[];
    const out = chatOutputs(rows, "/repo");
    expect(out.map((item) => item.displayPath)).toContain("report.pdf");
    expect(out.map((item) => item.displayPath)).toContain("summary.pdf");
    expect(out.map((item) => item.displayPath)).not.toContain("ignored.pdf");
  });

  test("workflowView/outputMarkdown: handles truncated JSON prose fields and scalar fallback", () => {
    expect(
      outputMarkdown({
        result: undefined,
        lastMessage: '{"status":"ok","content":"Completed analysis of modules',
      } as Parameters<typeof outputMarkdown>[0]),
    ).toContain("Completed analysis");
    expect(
      outputMarkdown({
        result: undefined,
        lastMessage: '{"ok":true,"count":7,"tail',
      } as Parameters<typeof outputMarkdown>[0]),
    ).toBe("- **ok**: true\n- **count**: 7\n- …");
  });
});
