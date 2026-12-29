import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { annotationOffset, annotationRange, annotationText } from "../src/annotations/annotationAnchor";
import { coversText, textLines, textNear } from "../src/annotations/markerClearance";
import { currentTarget, sendTargetsOf } from "../src/annotations/sendTargets";
import { DIFF_GIT_OPS, diffGitSource } from "../src/diff-viewer/git";
import { mergeItemPreloadLanguages, mergeLanguages, relanguagedItems } from "../src/diff-viewer/item-languages";
import type { DiffItem } from "../src/diff-stream";

describe("Wave 90 — diff-viewer/item-languages identity & zero-alloc fast paths", () => {
  test("mergeLanguages preserves array reference identity when no new language is added", () => {
    const initial = ["text", "typescript"];
    expect(mergeLanguages(initial, [])).toBe(initial);
    expect(mergeLanguages(initial, ["", "   ", "typescript", "text"])).toBe(initial);

    const grown = mergeLanguages(initial, ["typescript", "rust", "rust", "  "]);
    expect(grown).not.toBe(initial);
    expect(grown).toEqual(["text", "typescript", "rust"]);
    expect(initial).toEqual(["text", "typescript"]);
  });

  test("mergeItemPreloadLanguages skips intermediate arrays and preserves identity on no-op", () => {
    const item: DiffItem = {
      id: "1",
      fileDiff: {
        name: "src/app.ts",
        lang: "typescript",
        type: "change",
        hunks: [],
      } as unknown as DiffItem["fileDiff"],
    } as DiffItem;

    const first = mergeItemPreloadLanguages(["text"], [item]);
    expect(first).toContain("typescript");
    const second = mergeItemPreloadLanguages(first, [item]);
    expect(second).toBe(first);
    expect(mergeItemPreloadLanguages(first, [])).toBe(first);
  });

  test("relanguagedItems returns the exact input array when no item changes language", () => {
    const items: DiffItem[] = [
      {
        id: "1",
        fileDiff: {
          name: "src/app.ts",
          lang: "typescript",
          cmuxParsedLanguage: "typescript",
          type: "change",
          hunks: [],
        } as unknown as DiffItem["fileDiff"],
      } as DiffItem,
      { id: "2", fileDiff: null } as unknown as DiffItem,
    ];
    expect(relanguagedItems(items)).toBe(items);
  });
});

describe("Wave 90 — annotations/sendTargets single-pass parsing & lookup", () => {
  test("sendTargetsOf validates entries and truncates names cleanly", () => {
    const longName = "x".repeat(120);
    const parsed = sendTargetsOf({
      default: "t-2",
      targets: [
        null,
        { id: "t-1", kind: "chat", name: longName },
        { id: "bad", kind: "unknown", name: "nope" },
        { id: "t-2", kind: "chief", name: "Chief" },
        { id: 123, kind: "terminal", name: "bad-id" },
      ],
    });
    expect(parsed).toEqual({
      default: "t-2",
      targets: [
        { id: "t-1", kind: "chat", name: "x".repeat(80) },
        { id: "t-2", kind: "chief", name: "Chief" },
      ],
    });
    expect(sendTargetsOf(null)).toBeNull();
  });

  test("currentTarget resolves picked or default in one pass regardless of order", () => {
    const list = sendTargetsOf({
      default: "def",
      targets: [
        { id: "def", kind: "chief", name: "Chief" },
        { id: "pick", kind: "chat", name: "Chat 1" },
      ],
    });
    expect(currentTarget(list, "pick")?.id).toBe("pick");
    expect(currentTarget(list, "missing")?.id).toBe("def");
    expect(currentTarget(list, undefined)?.id).toBe("def");
    expect(currentTarget(null, "pick")).toBeUndefined();
  });
});

describe("Wave 90 — annotations/markerClearance & annotationAnchor direct loops", () => {
  test("textLines and textNear collect non-empty rects without Array.from", () => {
    const dom = new JSDOM(
      "<!doctype html><html><body><div id=s><div class=row><p>Above</p></div><div class=row><p>Target</p><span class=cv-annotation-marker>1</span></div></div></body></html>",
    );
    const doc = dom.window.document;
    const scroller = doc.getElementById("s")!;
    const rows = scroller.querySelectorAll(".row");
    const targetText = rows[1]!.querySelector("p")!.firstChild!;
    const origCreateRange = doc.createRange.bind(doc);
    let rectCalls = 0;
    doc.createRange = () => {
      const range = origCreateRange();
      range.getClientRects = () => {
        rectCalls += 1;
        return {
          length: 2,
          0: { left: 10, top: 20 * rectCalls, right: 90, bottom: 20 * rectCalls + 14, width: 80, height: 14 },
          1: { left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0 },
          item: () => null,
        } as unknown as DOMRectList;
      };
      return range;
    };

    const probe = origCreateRange();
    probe.setStart(targetText, 0);
    probe.setEnd(targetText, 6);
    const lines = textLines(rows[1]!);
    expect(lines.length).toBe(1);
    const near = textNear(probe, scroller, ".row");
    expect(near.length).toBe(2);
    expect(coversText(near, { left: 15, top: near[0]!.top + 2, right: 50, bottom: near[0]!.bottom - 2 })).toBe(true);
    expect(coversText(near, { left: 200, top: 200, right: 250, bottom: 220 })).toBe(false);
    dom.window.close();
  });

  test("annotationOffset, annotationRange, and annotationText stream TreeWalker with skip filtering", () => {
    const dom = new JSDOM(
      "<!doctype html><html><body><div id=r><span>Hello </span><span class=skip>IGNORED</span><span>world</span></div></body></html>",
    );
    const doc = dom.window.document;
    const origNodeFilter = globalThis.NodeFilter;
    Object.defineProperty(globalThis, "NodeFilter", {
      value: dom.window.NodeFilter,
      configurable: true,
      writable: true,
    });
    try {
      const root = doc.getElementById("r")!;
      expect(annotationText(root, ".skip")).toBe("Hello world");
      const worldNode = root.lastElementChild!.firstChild!;
      expect(annotationOffset(root, ".skip", worldNode, 3)).toBe(9);
      const range = annotationRange(root, ".skip", 6, 11);
      expect(range?.toString()).toBe("world");
    } finally {
      Object.defineProperty(globalThis, "NodeFilter", { value: origNodeFilter, configurable: true, writable: true });
      dom.window.close();
    }
  });
});

describe("Wave 90 — diff-viewer/git hoisted required ops", () => {
  test("diffGitSource validates hoisted required ops and attaches optional pullRequest", () => {
    const fakePage = { call: async () => ({}) } as never;
    const requiredOps = [
      DIFF_GIT_OPS.status,
      DIFF_GIT_OPS.diff,
      DIFF_GIT_OPS.commit,
      DIFF_GIT_OPS.push,
    ];
    expect(diffGitSource(null, requiredOps)).toBeUndefined();
    expect(diffGitSource(fakePage, requiredOps.slice(0, 3))).toBeUndefined();
    const withoutStage = diffGitSource(fakePage, requiredOps);
    expect(withoutStage).toBeDefined();
    expect(withoutStage?.stage).toBeUndefined();
    expect(withoutStage?.pullRequest).toBeUndefined();
    const withStageAndPr = diffGitSource(fakePage, [
      ...requiredOps,
      DIFF_GIT_OPS.stage,
      DIFF_GIT_OPS.unstage,
      DIFF_GIT_OPS.pullRequest,
    ]);
    expect(withStageAndPr?.stage).toBeTypeOf("function");
    expect(withStageAndPr?.pullRequest).toBeTypeOf("function");
  });
});
