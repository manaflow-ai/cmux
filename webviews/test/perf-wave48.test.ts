import { describe, expect, test } from "bun:test";
import { producedLinks } from "../src/agent-session/acpmux/session-info/producedLinks";
import { editedPaths } from "../src/agent-session/acpmux/toolPaths";
import { promptSlug, withPrompt, type SavedPrompt } from "../src/agent-session/acpmux/savedPrompts";
import { droppedOrder, movedOrder, orderTabs } from "../src/agent-session/acpmux/modelPickerOrder";
import type { AcpmuxActivity, AcpmuxRow } from "../src/agent-session/acpmux/model";

describe("Wave #48 performance & parity", () => {
  test("producedLinks: shell PR create/merge, lane-gh JSON, git push, and assistant reply claims", () => {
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
              command: "gh pr create --title test --body body",
              output: "https://github.com/manaflow-ai/cmux/pull/101\n",
            },
          },
          {
            id: "i2",
            tool: {
              status: "completed",
              exitCode: 0,
              command: "gh pr merge https://github.com/manaflow-ai/cmux/pull/101 --squash",
              output: "Merged",
            },
          },
          {
            id: "i3",
            tool: {
              status: "completed",
              exitCode: 0,
              command: "git push origin main",
              output: "To https://github.com/manaflow-ai/cmux.git\n   1111111..2222222  HEAD -> main\n",
            },
          },
          {
            id: "i4",
            tool: {
              status: "completed",
              exitCode: 0,
              command: "bun test",
              output: "ok",
            },
          },
        ],
      },
      {
        id: "r2",
        kind: "assistant",
        text: "Filed manaflow-ai/cmux#202 after ignoring ```\nopened #999\n```.",
      },
    ] as unknown as AcpmuxRow[];

    const links = producedLinks(rows);
    expect(links).toMatchObject([
      {
        kind: "pullRequest",
        repo: "manaflow-ai/cmux",
        number: 101,
        url: "https://github.com/manaflow-ai/cmux/pull/101",
        merged: true,
      },
      {
        kind: "commit",
        repo: "manaflow-ai/cmux",
        sha: "2222222",
        url: "https://github.com/manaflow-ai/cmux/commit/2222222",
      },
      { kind: "issue", repo: "manaflow-ai/cmux", number: 202, url: "https://github.com/manaflow-ai/cmux/issues/202" },
    ]);
  });

  test("toolPaths: editedPaths handles JSON, cut-off JSON (plain + escaped), non-JSON summary, and titles", () => {
    type Tool = NonNullable<AcpmuxActivity["tool"]>;
    expect(
      editedPaths({
        title: "Edit",
        inputSummary: '{"file_path":"src/a.ts","old_string":"x","new_string":"TRUNCATED',
      } as unknown as Tool),
    ).toEqual(["src/a.ts"]);

    expect(
      editedPaths({
        title: "Edit",
        inputSummary: '{"file_path":"src\\/b.ts","new_string":"TRUNC',
      } as unknown as Tool),
    ).toEqual(["src/b.ts"]);

    expect(
      editedPaths({
        title: "Write `src/c.ts`",
        inputSummary: "not json",
      } as unknown as Tool),
    ).toEqual(["src/c.ts"]);

    // Deduplication past 8-item Set threshold preserves first-seen order
    const many = Array.from({ length: 12 }, (_, i) => ({ path: `src/f${i % 10}.ts` }));
    expect(
      editedPaths({
        title: "MultiEdit",
        inputSummary: JSON.stringify({ changes: many }),
      } as unknown as Tool),
    ).toEqual(Array.from({ length: 10 }, (_, i) => `src/f${i}.ts`));
  });

  test("savedPrompts: withPrompt sorts case-insensitively and replaces matching names; promptSlug normalizes", () => {
    const initial: SavedPrompt[] = [
      { name: "zebra", text: "z", source: "saved" },
      { name: "Alpha", text: "a1", source: "settings" },
      { name: "beta", text: "b", source: "saved" },
    ];
    const next = withPrompt(initial, { name: "alpha", text: "a2", source: "saved" });
    expect(next.map((p) => [p.name, p.text])).toEqual([
      ["alpha", "a2"],
      ["beta", "b"],
      ["zebra", "z"],
    ]);
    expect(promptSlug("  Review PR #1!  ")).toBe("review-pr-1");
  });

  test("modelPickerOrder: orderTabs, movedOrder, and droppedOrder preserve exact ordering", () => {
    const tabs = [{ key: "starred", starred: true }, { key: "a" }, { key: "b" }, { key: "c" }, { key: "d" }];
    expect(orderTabs(tabs, ["c", "a"]).map((t) => t.key)).toEqual(["starred", "c", "a", "b", "d"]);
    expect(movedOrder(["a", "b", "c"], "c", 0)).toEqual(["c", "a", "b"]);
    expect(droppedOrder(["hidden1", "a", "hidden2", "b"], ["a", "b", "c"], "c", 0)).toEqual([
      "hidden1",
      "c",
      "hidden2",
      "a",
      "b",
    ]);
  });
});
