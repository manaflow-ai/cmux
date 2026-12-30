import { describe, expect, test } from "bun:test";
import { footnotePiece, parseMarkdown } from "../src/agent-session/acpmux/conversation/markdownModel";
import { acpmuxSend } from "../src/agent-session/acpmux/conversation/acpmuxSends";
import { transcriptPullRequestKey } from "../src/agent-session/acpmux/summary/transcriptPullRequests";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";

describe("Wave 163 120Hz perf regressions", () => {
  describe("markdownModel", () => {
    test("parseMarkdown preserves table escaped pipes and Unicode-whitespace fence info split", () => {
      const blocks = parseMarkdown(
        "| a \\| b | c |\n| --- | --- |\n| 1 | 2 |\n\n```ts\u3000title=demo\nconst x = 1;\n```",
        {
          commonmark: true,
        },
      );
      expect(blocks.length).toBe(2);
      const table = blocks[0]!;
      expect(table.type).toBe("table");
      if (table.type === "table") {
        expect(table.header).toEqual(["a | b", "c"]);
      }
      const code = blocks[1]!;
      expect(code.type).toBe("code");
      if (code.type === "code") {
        expect(code.lang).toBe("ts");
      }
    });

    test("footnotePiece tracks fence parity without match() array allocation", () => {
      expect(footnotePiece("```ts\nconst x = 1;\n")).toEqual({ ids: [], sealed: false });
      expect(footnotePiece("```ts\nconst x = 1;\n```\nSee [^1].")).toEqual({ ids: ["1"], sealed: true });
    });
  });

  describe("acpmuxSends", () => {
    test("parses ssh URI host with user prefix and variable expansion cleanly", () => {
      const sent = acpmuxSend("ssh ssh://dev@test-host-1:22 'acpmux send worker-1 \"hello\"'");
      expect(sent?.target).toBe("test-host-1/worker-1");
    });
  });

  describe("transcriptPullRequests", () => {
    test("transcriptPullRequestKey builds static row fingerprint without flatMap arrays", () => {
      const rows: AcpmuxRow[] = [
        {
          id: "r1",
          version: 1,
          at: 100,
          kind: "assistant",
          text: "Opened https://github.com/org/repo/pull/42",
        },
      ];
      const key = transcriptPullRequestKey(rows, true);
      expect(typeof key).toBe("string");
      expect(String(key)).toContain("0:");
    });
  });
});
