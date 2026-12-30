import { describe, expect, test } from "bun:test";
import { markdownFenceLanguages, resolveDiffPreloadLanguages } from "../src/diff-language";
import { judgeMotion, type JudgeFrame } from "../src/layout/motionJudge";

describe("Wave 97 — diff-language fast paths", () => {
  test("resolveDiffPreloadLanguages returns single language directly for non-markdown files", () => {
    expect(resolveDiffPreloadLanguages("src/app.ts", "typescript", { additionLines: ["```python\n"] })).toEqual([
      "typescript",
    ]);
  });

  test("resolveDiffPreloadLanguages collects markdown fenced languages without double-Set allocation", () => {
    expect(
      resolveDiffPreloadLanguages("README.md", "markdown", {
        additionLines: ["```ts\n", "const x = 1;\n", "```\n"],
        deletionLines: ["~~~rust\n", "fn main() {}\n", "~~~\n", "```ts\n"],
      }),
    ).toEqual(["markdown", "typescript", "rust"]);

    expect(resolveDiffPreloadLanguages("README.md", "markdown", null)).toEqual(["markdown"]);
    expect(markdownFenceLanguages(null)).toEqual([]);
    expect(markdownFenceLanguages({ additionLines: ["plain line\n"] })).toEqual([]);
  });
});

describe("Wave 97 — layout/motionJudge deduplication and declared counts", () => {
  test("deduplicates open events in during and builds declared counts cleanly", () => {
    const rest = (y: number): JudgeFrame => ({
      samples: new Map([["box-a", { label: "a", surface: "tracked", box: { x: 0, y, width: 100, height: 40 } }]]),
      declared: [
        { key: 1, event: "expand", scope: "targets" },
        { key: 2, event: "expand", scope: "targets" },
      ],
    });
    const verdict = judgeMotion([rest(0), rest(0), rest(0), rest(20)]);
    expect(verdict.undeclared).toBe(1);
    expect(verdict.moves).toHaveLength(1);
    expect(verdict.moves[0]!.during).toEqual(["expand"]);
    expect(verdict.declared).toEqual({});
  });
});
