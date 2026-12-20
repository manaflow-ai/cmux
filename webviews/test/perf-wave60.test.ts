import { describe, expect, it } from "bun:test";
import { toolArtifacts } from "../src/agent-session/acpmux/conversation/artifactWrites";
import { decorateTimes, splitTimeTokens } from "../src/agent-session/acpmux/conversation/timeHoverModel";
import { agentIdIn, conversationIdIn, worktreeIn } from "../src/agent-session/acpmux/subagents/subagentFold";
import { anchorComment, lineTextFor } from "../src/comments/anchor";
import { chiefTasks, nextExpiry } from "../src/pages/home-channels/chiefTasks";
import { headerKey, tableWidthsOver, type SavedTable } from "../src/pages/markdown/tables";

describe("TS/Web Wave #60 parity & edge cases", () => {
  describe("artifactWrites: lazy JSON.parse & non-HTML fast path", () => {
    it("skips non-HTML edits while still capturing HTML diffs, Write HTML content, and unicode-escaped .html paths", () => {
      expect(
        toolArtifacts({
          id: "t1",
          title: "Edit src/app.ts",
          kind: "edit",
          status: "completed",
          inputSummary: "not json",
          diffs: [{ path: "src/app.ts", oldText: "a", newText: "b" }],
        }),
      ).toEqual([]);

      expect(
        toolArtifacts({
          id: "t2",
          title: "Write page",
          kind: "edit",
          status: "completed",
          inputSummary: '{"file_path":"/tmp/demo.\\u0068tml","content":"<!doctype html><html><body>ok</body></html>"}',
        }),
      ).toEqual([
        {
          kind: "html",
          lang: "html",
          code: "<!doctype html><html><body>ok</body></html>",
          path: "/tmp/demo.html",
        },
      ]);
    });
  });

  describe("comments/anchor: zero-regex lineContent & early-exit anchorComment", () => {
    const diff = {
      additionLines: ["line 1\r\n", "dup\n", "unique target\n", "dup\r\n"],
      hunks: [
        {
          additionStart: 10,
          additionCount: 4,
          additionLineIndex: 0,
          deletionStart: 10,
          deletionCount: 0,
          deletionLineIndex: 0,
        },
      ],
    };

    it("strips CRLF and LF identically and returns anchored, moved, or outdated accurately", () => {
      expect(lineTextFor(diff, "additions", 10)).toBe("line 1");
      expect(lineTextFor(diff, "additions", 12)).toBe("unique target");
      expect(anchorComment(diff, { side: "additions", endLine: 12, lineText: "unique target" })).toEqual({
        state: "anchored",
        line: 12,
      });
      expect(anchorComment(diff, { side: "additions", endLine: 10, lineText: "unique target" })).toEqual({
        state: "moved",
        line: 12,
        delta: 2,
      });
      expect(anchorComment(diff, { side: "additions", endLine: 10, lineText: "dup" })).toEqual({
        state: "outdated",
      });
    });
  });

  describe("pages/markdown/tables: surrogate-exact headerKey & O(N) tableWidthsOver", () => {
    it("matches FNV-1a code-point hashing on ASCII, emoji, and lone surrogates and relocates shifted tables", () => {
      const k1 = headerKey(["Name", "Score 🚀", "Delta"]);
      const k2 = headerKey(["Other", "Col"]);
      expect(k1).toMatch(/^3-[0-9a-f]{8}$/);
      expect(headerKey(["\uD800", "\uDC00"])).not.toBe(headerKey(["\uD800\uDC00"]));

      let saved: SavedTable[] = [
        { i: 0, h: k1, w: [100, 120, 80] },
        { i: 1, h: k2, w: [60, 70] },
      ];
      const tw = tableWidthsOver(() => "/doc.md", {
        load: () => saved,
        save: (_p, value) => {
          saved = value?.tables ?? [];
        },
      });
      // Table 0 shifted down to index 1 after inserting a new table at index 0
      const kNew = headerKey(["Inserted"]);
      tw.set(0, kNew, [150], [kNew, k1, k2]);
      expect(tw.get(0, kNew)).toEqual([150]);
      expect(tw.get(1, k1)).toEqual([100, 120, 80]);
      expect(tw.get(2, k2)).toEqual([60, 70]);
    });
  });

  describe("pages/home-channels/chiefTasks: streaming parsers & zero-alloc nextExpiry", () => {
    it("parses Title lines, keeps spawn alignment parity with no-space colon lines, and computes nextExpiry", () => {
      const now = 2_000_000;
      const tasks = chiefTasks(
        [
          {
            run: { id: "r1", author: "chief-1", startedAt: 1_900_000 },
            steps: [
              {
                kind: "tool",
                at: 1_900_000,
                tool: {
                  name: "spawn",
                  input: { tasks: ["Ignored task", "\nGroup: ops\nTitle: Audit PR\nBody line"] },
                  output: "- a1:no-space\n- a2: hidden: running\n",
                  startedAt: 1_900_000,
                },
              },
              {
                kind: "note",
                at: 1_950_000,
                text: "[a2] \n\nCompleted cleanly\nsecond line",
              },
            ],
          },
        ] as any,
        now,
      );

      expect(tasks).toHaveLength(1);
      expect(tasks[0]).toMatchObject({ id: "a2", title: "Audit PR", state: "done", result: "Completed cleanly" });
      expect(nextExpiry(tasks)).toBe(1_950_000 + 10 * 60_000);
      expect(nextExpiry([])).toBeUndefined();
    });
  });

  describe("subagentFold: agentIdIn, conversationIdIn, worktreeIn", () => {
    it("respects word boundaries, overlapping conversationId captures, and worktree extraction", () => {
      expect(agentIdIn("fooagentId: bad\nagentId: good_1\nagentId:   ")).toBe("good_1");
      expect(agentIdIn("agentId: first\nagentId: second")).toBe("second");
      expect(agentIdIn("agentId: agentId: abc")).toBe("agentId");
      expect(agentIdIn("fooagentId: bad\nagentId: agentId: abc")).toBe("agentId");
      expect(Object.isFrozen(toolArtifacts({ id: "t_empty", title: "Read", kind: "read", status: "completed" }))).toBe(
        true,
      );
      expect(conversationIdIn("conversationId:conversationId:abc")).toBe("conversationId");
      expect(conversationIdIn('{"conversationId": "conv-42"}')).toBe("conv-42");
      expect(worktreeIn("notes\nworktreePath: /tmp/my wt\nworktreeBranch: lane/x\n")).toEqual({
        path: "/tmp/my wt",
        branch: "lane/x",
      });
    });
  });

  describe("timeHoverModel: decorateTimes & splitTimeTokens", () => {
    it("skips inline backtick runs and splits embedded time tokens cleanly", () => {
      const decorated = decorateTimes(
        "Deploy at 3:30 PM UTC (`not 4:00 PM UTC`) and 2026-12-20T18:00:00Z",
        1_700_000_000_000,
      );
      expect(decorated).toContain("`not 4:00 PM UTC`");
      const parts = splitTimeTokens(decorated);
      const tokens = parts.filter((p) => typeof p !== "string");
      expect(tokens).toHaveLength(2);
    });
  });
});
