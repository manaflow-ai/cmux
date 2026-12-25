import { expect, test } from "bun:test";
import { callPreviewLines } from "../src/agent-session/acpmux/conversation/callPreviewLines";

test("closed tools leave large output unread, and an open preview stops after enough lines", () => {
  let reads = 0;
  const diff = {
    get oldText() {
      reads++;
      return "old\n".repeat(20);
    },
    get newText() {
      reads++;
      return "new\n".repeat(20);
    },
  };
  const tool = { diffs: Array.from({ length: 100_000 }, () => diff) };
  expect(callPreviewLines(tool, false, 8)).toBe(0);
  expect(reads).toBe(0);
  expect(callPreviewLines(tool, true, 8)).toBe(8);
  expect(reads).toBe(1);

  const hidden = {
    get diffs(): never {
      throw new Error("closed call read its diffs");
    },
    get output(): never {
      throw new Error("closed call read its output");
    },
  };
  expect(callPreviewLines(hidden, false, 8)).toBe(0);
});

test("the estimate matches the original combined text across piece boundaries", () => {
  const fixtures: Parameters<typeof callPreviewLines>[0][] = [
    { output: "" },
    { output: "\n" },
    { output: "a" },
    { output: "a\n" },
    { output: "a\n\n" },
    { output: "\n\n\n\n\n\n\n\n\n\n" },
    { output: "\n".repeat(20) + "a" },
    { output: "ignored", diffs: [{ oldText: " ", newText: "\n" }] },
    { output: "ignored", diffs: [{ oldText: "\n".repeat(20) }, { newText: "x" }] },
    {
      diffs: [
        { oldText: "a", newText: "b\n" },
        { oldText: "c", newText: "" },
      ],
    },
    { diffs: [{ oldText: "a", newText: "\n" }, { oldText: "\n" }, {}] },
    { diffs: [{ oldText: "\uFEFF\u2028", newText: "\t\r\n" }] },
    { diffs: [{ oldText: "😀", newText: "\r\n" }, { newText: "a\u2029" }] },
    { output: "empty diffs fall back to output", diffs: [] },
  ];
  for (const tool of fixtures) {
    const text = tool.diffs?.length
      ? tool.diffs.map((diff) => `${diff.oldText ?? ""}${diff.newText ?? ""}`).join("")
      : (tool.output ?? "");
    for (const limit of [1, 2, 8, 32]) {
      const expected = text.trim() ? Math.min(limit, text.replace(/\n$/, "").split("\n").length) : 0;
      expect(callPreviewLines(tool, true, limit)).toBe(expected);
      expect(callPreviewLines(tool, false, limit)).toBe(0);
    }
  }
});
