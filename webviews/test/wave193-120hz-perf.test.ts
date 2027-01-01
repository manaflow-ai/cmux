import { describe, expect, test } from "bun:test";
import { transcriptPullRequests } from "../src/agent-session/acpmux/summary/transcriptPullRequests";
import { activity, tool } from "../src/gallery/fixtures/acpmux";

describe("wave 193 120Hz perf parity", () => {
  test("transcriptPullRequests extracts issue creates and skips --help across multiline gh commands", () => {
    const command = "echo hi\ngh issue create --title 'Perf bug'\ngh issue view --help";
    const output =
      "https://github.com/manaflow-ai/cmux/issues/99101\nhttps://github.com/manaflow-ai/cmux/issues/99102\n";
    const rows = [activity([tool(command, "execute", "completed", { command, output, exitCode: 0 })], 1)];
    const result = transcriptPullRequests(rows);
    expect(result.map((r) => `${r.kind}:${r.repo}#${r.number}`)).toEqual([
      "issue:manaflow-ai/cmux#99101",
      "issue:manaflow-ai/cmux#99102",
    ]);
  });

  test("firstParagraph semantics match regex split/filter", () => {
    const firstParagraph = (summary: string) => {
      const cut = summary.indexOf("\n\n");
      return cut === -1 ? summary : summary.slice(0, cut);
    };
    const cases = ["", "single line", "one\ntwo", "first\n\nsecond\n\n\nthird", "\n\nleading\n\n"];
    for (const c of cases) {
      expect(firstParagraph(c)).toBe(c.split(/\n{2,}/)[0] ?? "");
    }
  });
});
