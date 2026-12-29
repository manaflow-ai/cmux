import { afterEach, describe, expect, test } from "bun:test";
import { applyCommentAnnotations, sidebarCommentEntries } from "../src/comments/annotations";
import { commentBasename, commentsPromptText } from "../src/comments/format";
import type { DiffCommentRecord } from "../src/comments/types";
import type { DiffItem } from "../src/diff-stream";
import { choiceSetValues } from "../src/pages/settings/editors/ChoiceSetEditor";
import { durationLabel, isDuration } from "../src/pages/settings/editors/DurationEditor";
import type { SchemaRow } from "../src/pages/settings/schema";
import { parseImportCards } from "../src/ui/ImportCards";
import { comboboxDescription, popupAction, popupActionByValue, popupSearchId } from "../src/ui/popupDescriptors";
import { onWheel, resetPointerRestForTests } from "../src/ui/scrollHover";

function makeItem(id: string, name: string): DiffItem {
  return {
    id,
    name,
    rawPatch: "",
    fileDiff: {
      name,
      prevName: name,
      type: "change",
      additionLines: ["const a = 1;\n", "const b = 2;\n"],
      deletionLines: ["const a = 0;\n"],
      hunks: [
        {
          additionStart: 1,
          additionLineIndex: 0,
          deletionLineIndex: 0,
          additionCount: 2,
          deletionStart: 1,
          deletionCount: 1,
          hunkContent: [{ type: "change", deletions: 1, deletionLineIndex: 0, additions: 2, additionLineIndex: 0 }],
        },
      ],
    },
    annotations: [],
    version: 1,
  } as unknown as DiffItem;
}

function makeComment(
  id: string,
  filePath: string,
  startLine: number,
  lineText: string,
  message: string,
): DiffCommentRecord {
  return {
    id,
    filePath,
    side: "additions",
    startLine,
    endLine: startLine,
    lineText,
    message,
    createdAt: "2026-01-01T00:00:00Z",
    updatedAt: "2026-01-01T00:00:00Z",
  };
}

describe("Wave 103 120Hz perf regressions", () => {
  afterEach(() => {
    resetPointerRestForTests();
  });

  test("comments/annotations preserves item identity on no-op and pre-indexes multi-file diffs", () => {
    const items = [makeItem("i1", "src/a.ts"), makeItem("i2", "src/b.ts")];
    const unchanged = applyCommentAnnotations(items, [], null);
    expect(unchanged).toBe(items);

    const c1 = makeComment("c1", "src/b.ts", 2, "const b = 2;", "check b");
    const updated = applyCommentAnnotations(items, [c1], null);
    expect(updated).not.toBe(items);
    expect(updated[0]).toBe(items[0]);
    expect(updated[1]).not.toBe(items[1]);
    expect(updated[1]!.annotations).toHaveLength(1);

    const unchangedAgain = applyCommentAnnotations(updated, [c1], null);
    expect(unchangedAgain).toBe(updated);

    const entries = sidebarCommentEntries(items, [c1], true);
    expect(entries).toHaveLength(1);
    expect(entries[0]!.itemId).toBe("i2");
    expect(entries[0]!.anchor.state).toBe("anchored");
  });

  test("comments/format computes basename without split and builds sorted prompt text", () => {
    expect(commentBasename("src/ui/Listbox.tsx")).toBe("Listbox.tsx");
    expect(commentBasename("README.md")).toBe("README.md");
    expect(commentBasename("trailing/")).toBe("trailing/");

    const c1 = makeComment("c1", "src/b.ts", 10, "b", "second");
    const c2 = makeComment("c2", "src/a.ts", 2, "a", "first");
    const prompt = commentsPromptText([c1, c2]);
    expect(prompt.indexOf("src/a.ts")).toBeLessThan(prompt.indexOf("src/b.ts"));
    expect(commentsPromptText([c2])).toContain("src/a.ts");
  });

  test("scrollHover caches wheel listener snapshot and handles unsubscribe mid-dispatch", () => {
    const calls: string[] = [];
    let unsub2: (() => void) | undefined;
    const unsub1 = onWheel(() => {
      calls.push("one");
      unsub2?.();
    });
    unsub2 = onWheel(() => {
      calls.push("two");
    });
    if (typeof document !== "undefined") {
      document.dispatchEvent(new Event("wheel"));
      expect(calls).toEqual(["one", "two"]);
      document.dispatchEvent(new Event("wheel"));
      expect(calls).toEqual(["one", "two", "one"]);
    }
    unsub1();
    unsub2();
  });

  test("ImportCards validates cards and buttons in a single pass", () => {
    const parsed = parseImportCards({
      title: "Imports",
      cards: [
        {
          id: "c1",
          kind: "browser",
          title: "Safari",
          facts: "3 profiles",
          benefit: "Bring bookmarks",
          state: "ready",
          primary: { action: "import", title: "Import" },
          secondary: [
            { action: "skip", title: "Skip" },
            { action: "BAD!", title: "Invalid" },
          ],
          dismissed: false,
        },
        { id: "", title: "Broken" },
      ],
    });
    expect(parsed?.cards).toHaveLength(1);
    expect(parsed?.cards[0]?.secondary).toEqual([{ action: "skip", title: "Skip" }]);
  });

  test("popupDescriptors partitions pinned suggestions and resolves actions without spread arrays", () => {
    const desc = comboboxDescription({
      suggestions: ["alpha", "beta", "gamma"],
      pinnedSuggestions: ["alpha"],
      current: (v) => v === "beta",
      disabled: (v) => v === "gamma",
    });
    expect(desc.rows.map((r) => r.label)).toEqual(["beta", "gamma", "alpha"]);
    expect(popupSearchId(desc)).toStartWith("search:");
    const picked = popupActionByValue(desc, "beta");
    expect(picked?.label).toBe("beta");
    expect(popupAction(desc, picked?.id)?.label).toBe("beta");
    expect(popupActionByValue(desc, "gamma")).toBeUndefined();
  });

  test("ChoiceSetEditor choiceSetValues and DurationEditor helpers preserve exact semantics", () => {
    expect(choiceSetValues(["back", "forward", "reload"], ["reload", 42, "back", "unknown"])).toEqual([
      "back",
      "reload",
    ]);
    expect(choiceSetValues(["back"], null)).toEqual([]);

    const row = {
      key: "hibernate",
      default: 1800,
      range: { min: 300, max: 604800, step: 60, unit: "seconds", placeholder: 1800 },
    } as unknown as SchemaRow;
    expect(isDuration(row)).toBe(true);
    expect(durationLabel(0, "minute")).toContain("0");
    expect(durationLabel(3600)).toContain("1");
    expect(durationLabel(7 * 86400)).toContain("1");
  });
});
