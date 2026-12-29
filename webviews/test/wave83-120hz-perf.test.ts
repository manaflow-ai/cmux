import { describe, expect, test } from "bun:test";
import type { DiffItem } from "../src/diff-stream";
import { filteredFileTreeSource } from "../src/diff-viewer/FilesSidebar";
import { mergeItemLanguages, mergeLanguages, relanguagedItems } from "../src/diff-viewer/item-languages";
import type { FileTreeSource } from "../src/diff-stream";
import { defaultDiffFileFilter } from "../src/file-filter";

function makeItem(id: string, name: string, lang: string): DiffItem {
  return {
    id,
    fileDiff: {
      name,
      prevName: undefined,
      lang: lang as never,
      type: "change",
      hunks: [],
      splitLineCount: 0,
      unifiedLineCount: 0,
      cacheKey: `k:${id}`,
    } as never,
  } as unknown as DiffItem;
}

describe("Wave 83 — item-languages zero-churn fast paths", () => {
  test("mergeLanguages preserves array reference when no new non-empty languages are added", () => {
    const current = ["text", "typescript"];
    expect(mergeLanguages(current, [])).toBe(current);
    expect(mergeLanguages(current, ["", "   ", "typescript", "text"])).toBe(current);
    const grown = mergeLanguages(current, ["typescript", "rust", "rust", "  "]);
    expect(grown).toEqual(["text", "typescript", "rust"]);
    expect(grown).not.toBe(current);
  });

  test("mergeItemLanguages preserves reference when all item preload languages are already present", () => {
    const current = ["text", "typescript"];
    const tsItem = makeItem("1", "src/app.ts", "typescript");
    expect(mergeItemLanguages(current, [tsItem])).toBe(current);
    const pyItem = makeItem("2", "scripts/build.py", "python");
    const next = mergeItemLanguages(current, [tsItem, pyItem]);
    expect(next).toContain("python");
    expect(next).not.toBe(current);
  });

  test("relanguagedItems preserves array and item references when languages are unchanged", () => {
    const items = [makeItem("1", "src/a.ts", "typescript"), makeItem("2", "src/b.py", "python")];
    const unchanged = relanguagedItems(items);
    expect(unchanged).toBe(items);
    expect(unchanged[0]).toBe(items[0]);
    expect(unchanged[1]).toBe(items[1]);
  });
});

describe("Wave 83 — FilesSidebar filteredFileTreeSource single-pass filtering", () => {
  test("filters paths and gitStatus in sync with visibleItems", () => {
    const source: FileTreeSource = {
      paths: ["a.ts", "b.ts", "c.ts"],
      pathCount: 3,
      pathToItemId: new Map([
        ["a.ts", "id-a"],
        ["b.ts", "id-b"],
        ["c.ts", "id-c"],
      ]),
      gitStatus: [
        { path: "a.ts", status: "modified" },
        { path: "b.ts", status: "added" },
        { path: "c.ts", status: "deleted" },
      ],
      revision: 1,
    } as unknown as FileTreeSource;
    const filtered = filteredFileTreeSource(source, { ...defaultDiffFileFilter(), query: "a" }, [
      makeItem("id-a", "a.ts", "typescript"),
      makeItem("id-c", "c.ts", "typescript"),
    ]);
    expect(filtered?.paths).toEqual(["a.ts", "c.ts"]);
    expect(filtered?.pathCount).toBe(2);
    expect(filtered?.gitStatus.map((e) => e.path)).toEqual(["a.ts", "c.ts"]);
  });
});
