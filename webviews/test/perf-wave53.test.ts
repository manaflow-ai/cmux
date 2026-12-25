import { describe, expect, test } from "bun:test";
import { allDiffFileStatuses, filterDiffItems, matchesPathQuery } from "../src/file-filter";
import { firstFileLine, markdownFenceLanguages } from "../src/diff-language";
import { importSyntaxFor, isImportOnlyHunk, withoutImportOnlyHunks } from "../src/diff-viewer/importHunks";
import { contentKey, hunkPatch, hunkRefs, type SummaryFileDiff } from "../src/diff-viewer/hunkSummaries";
import { collectFindMatches, IncrementalDiffFind } from "../src/find/model";
import { diffStatSpriteSheet, fileTreeStatsDecoration, nameColoredGitStatus } from "../src/file-tree-stats";
import type { DiffItem } from "../src/diff-stream";

describe("TS/Web Wave #53 parity & regressions", () => {
  test("file-filter handles multi-term queries, prevName fallback, empty query, and duplicate status arrays", () => {
    const items = [
      { id: "1", fileDiff: { name: "src/pages/Home.tsx", type: "new" } },
      {
        id: "2",
        fileDiff: { name: "src/pages/Settings.tsx", prevName: "src/legacy/Prefs.tsx", type: "rename-changed" },
      },
      { id: "3", fileDiff: { name: "src/util/math.ts", type: "change" } },
    ];
    const viewed = (item: { id: string }) => (item.id === "3" ? "viewed" : "unviewed") as "viewed" | "unviewed";

    expect(matchesPathQuery("src/pages/Home.tsx", "  PAGES  home ")).toBe(true);
    expect(matchesPathQuery("src/pages/Home.tsx", "   ")).toBe(true);
    expect(
      filterDiffItems(items, { query: "prefs", statuses: allDiffFileStatuses, hideViewed: false }, viewed).map(
        (i) => i.id,
      ),
    ).toEqual(["2"]);
    expect(
      filterDiffItems(items, { query: "", statuses: allDiffFileStatuses, hideViewed: true }, viewed).map((i) => i.id),
    ).toEqual(["1", "2"]);
    // Duplicate status array of length 4 still filters strictly to "added"
    expect(
      filterDiffItems(
        items,
        { query: "src", statuses: ["added", "added", "added", "added"], hideViewed: false },
        viewed,
      ).map((i) => i.id),
    ).toEqual(["1"]);
  });

  test("diff-language scans addition/deletion fences and strips CRLF/LF on firstFileLine", () => {
    const diff = {
      additionLines: ["#!/usr/bin/env bash\r\n", "plain line\n", "  ```typescript\n", "```\n", "~~~rs\r\n", "~~~\n"],
      deletionLines: ["```{.py,.line}\n", "```\n", "    ```ignored_four_spaces\n"],
    };
    expect(firstFileLine(diff)).toBe("#!/usr/bin/env bash");
    expect(markdownFenceLanguages(diff)).toEqual(["typescript", "rust", "python"]);
  });

  test("diff-viewer/importHunks streams hunks accurately across mixed, pure-import, and no-import patches", () => {
    const tsSyntax = importSyntaxFor("src/app.ts")!;
    expect(isImportOnlyHunk("@@ -1,2 +1,3 @@\n import a from 'a';\r\n+import b from 'b';\r\n", tsSyntax)).toBe(true);
    expect(isImportOnlyHunk("@@ -1,2 +1,3 @@\n+const x = 1;\n", tsSyntax)).toBe(false);

    const mixed = [
      "diff --git a/src/app.ts b/src/app.ts",
      "--- a/src/app.ts",
      "+++ b/src/app.ts",
      "@@ -1,2 +1,3 @@",
      " import a from './a';",
      "+import b from './b';",
      "@@ -20,2 +21,3 @@",
      " const x = 1;",
      "+const y = 2;",
      "@@ -40,2 +42,3 @@",
      " import {",
      "+  foo,",
      " } from './lib';",
      "",
    ].join("\n");
    const stripped = withoutImportOnlyHunks(mixed);
    expect(stripped).toBe(
      [
        "diff --git a/src/app.ts b/src/app.ts",
        "--- a/src/app.ts",
        "+++ b/src/app.ts",
        "@@ -20,2 +21,3 @@",
        " const x = 1;",
        "+const y = 2;",
        "",
      ].join("\n"),
    );

    const noImports = [
      "diff --git a/src/app.ts b/src/app.ts",
      "--- a/src/app.ts",
      "+++ b/src/app.ts",
      "@@ -1,2 +1,3 @@",
      " const x = 1;",
      "+const y = 2;",
      "",
    ].join("\n");
    expect(withoutImportOnlyHunks(noImports)).toBe(noImports);

    const allImports = [
      "diff --git a/src/app.ts b/src/app.ts",
      "--- a/src/app.ts",
      "+++ b/src/app.ts",
      "@@ -1,2 +1,3 @@",
      " import a from './a';",
      "+import b from './b';",
      "",
    ].join("\n");
    expect(withoutImportOnlyHunks(allImports)).toBeNull();
  });

  test("diff-viewer/hunkSummaries produces exact unified patch and streaming FNV contentKey", () => {
    const fileDiff: SummaryFileDiff = {
      name: "src/a.ts",
      additionLines: ["ctx\r\n", "added\n"],
      deletionLines: ["ctx\r\n", "old\r\n"],
      hunks: [
        {
          additionStart: 1,
          additionCount: 2,
          deletionStart: 1,
          deletionCount: 2,
          hunkContext: "fn()",
          hunkContent: [
            { type: "context", lines: 1, additionLineIndex: 0, deletionLineIndex: 0 },
            { type: "change", deletions: 1, deletionLineIndex: 1, additions: 1, additionLineIndex: 1 },
          ],
        },
      ],
    };
    const patch = hunkPatch(fileDiff, fileDiff.hunks[0]!);
    expect(patch).toBe("@@ -1,2 +1,2 @@ fn()\n ctx\n-old\n+added");
    const refs = hunkRefs("item-1", fileDiff);
    expect(refs).toHaveLength(1);
    expect(refs[0]!.key).toBe(contentKey("src/a.ts", patch));
    expect(refs[0]!.preview).toBe("added");
    expect(refs[0]!.additions).toBe(1);
    expect(refs[0]!.deletions).toBe(1);
  });

  test("find/model collectFindMatches and IncrementalDiffFind match on CRLF, short lines, and Unicode İ", () => {
    const items = [
      {
        id: "f1",
        fileDiff: {
          additionLines: ["\r\n", "İstanbul alpha\r\n", "short\n"],
          deletionLines: ["\r\n", "OLD ALPHA\n", "short\n"],
          hunks: [
            {
              additionStart: 1,
              additionLineIndex: 0,
              deletionStart: 1,
              deletionLineIndex: 0,
              hunkContent: [
                { type: "context", lines: 1 },
                { type: "change", deletions: 1, additions: 1 },
                { type: "context", lines: 1 },
              ],
            },
          ],
        },
      },
    ] as unknown as DiffItem[];

    const direct = collectFindMatches(items, "istanbul");
    const inc = new IncrementalDiffFind().update(items, "istanbul");
    expect(direct).toEqual([
      {
        itemId: "f1",
        side: "additions",
        lineNumber: 2,
        start: 0,
        length: 8,
        occurrence: 0,
        lineText: "İstanbul alpha",
      },
    ]);
    expect(inc).toEqual(direct);
    expect(collectFindMatches(items, "alpha").map((m) => m.side)).toEqual(["deletions", "additions"]);
  });

  test("file-tree-stats preserves decoration, spriteSheet, and nameColoredGitStatus semantics", () => {
    const measure = (t: string) => t.length * 7;
    const deco = fileTreeStatsDecoration(
      { added: 12, deleted: 3 },
      { additions: "Added", deletions: "Deleted" },
      measure,
    );
    expect(deco?.title).toBe("Added 12, Deleted 3");
    expect(deco?.icon.name).toBe("cmux-diff-stat-12-3");
    const sheet = diffStatSpriteSheet(
      [
        { added: 12, deleted: 3 },
        { added: 12, deleted: 3 },
      ],
      measure,
    );
    expect(sheet.match(/cmux-diff-stat-12-3/g)).toHaveLength(1);
    expect(
      nameColoredGitStatus(
        [
          { path: "a.ts", status: "added" },
          { path: "b.ts", status: "untracked" },
        ],
        ["a.ts", "b.ts", "c.ts"],
      ),
    ).toEqual([
      { path: "a.ts", status: "added" },
      { path: "c.ts", status: "modified" },
    ]);
  });
});
