import { describe, expect, test } from "bun:test";
import { buildHunkAnchors, keepsPinnedHunkItem, nextHunkIndex } from "./viewer-hunks";

const hunk = (additionStart: number, additionCount = 2) => ({
  additionStart,
  additionCount,
  deletionStart: additionStart,
  deletionCount: 0,
  hunkSpecs: "",
});

describe("viewer-hunks", () => {
  test("buildHunkAnchors skips collapsed/viewed files", () => {
    const anchors = buildHunkAnchors([
      { id: "file-a", collapsed: false, fileDiff: { hunks: [hunk(10)] } as never },
      { id: "file-b", collapsed: true, fileDiff: { hunks: [hunk(20), hunk(40)] } as never },
      { id: "file-c", collapsed: false, fileDiff: { hunks: [hunk(30)] } as never },
    ]);
    expect(anchors).toEqual([
      { itemId: "file-a", lineNumber: 10, side: "additions" },
      { itemId: "file-c", lineNumber: 30, side: "additions" },
    ]);
  });

  test("keepsPinnedHunkItem prevents scroll-spy ping-pong when aligned-center hunk lands below scrollTop", () => {
    const tops = new Map([
      ["file-a", 0],
      ["file-b", 650],
      ["file-c", 1400],
    ]);
    // After jumping to file-b with align: "center", file-a is at scrollTop=400 while file-b starts at 650 (< 400+600).
    expect(keepsPinnedHunkItem("file-b", "file-a", 400, 600, (id) => tops.get(id))).toBe(true);
    // Once user scrolls down past file-b so file-c is at scrollTop=1400 (top(file-b)=650 < 1400), release the pin.
    expect(keepsPinnedHunkItem("file-b", "file-c", 1400, 600, (id) => tops.get(id))).toBe(false);
    // Once user scrolls far up so file-b is below viewport (top(file-b)=650 >= 0+500), release the pin.
    expect(keepsPinnedHunkItem("file-b", "file-a", 0, 500, (id) => tops.get(id))).toBe(false);
    // While deep inside a tall pinned file (scrollSpyItemId === pinnedItemId), keep the pin.
    expect(keepsPinnedHunkItem("file-b", "file-b", 900, 600, (id) => tops.get(id))).toBe(true);
  });

  test("nextHunkIndex advances monotonically across file boundaries when activeItemId stays on file-b", () => {
    const anchors = buildHunkAnchors([
      { id: "file-a", fileDiff: { hunks: [hunk(10)] } as never },
      { id: "file-b", fileDiff: { hunks: [hunk(20)] } as never },
      { id: "file-c", fileDiff: { hunks: [hunk(30)] } as never },
    ]);
    const i1 = nextHunkIndex(anchors, -1, "file-a", 1);
    expect(anchors[i1]?.itemId).toBe("file-a");
    const i2 = nextHunkIndex(anchors, i1, "file-a", 1);
    expect(anchors[i2]?.itemId).toBe("file-b");
    const i3 = nextHunkIndex(anchors, i2, "file-b", 1);
    expect(anchors[i3]?.itemId).toBe("file-c");
  });

  test("nextHunkIndex keeps relative file position when the active file is collapsed", () => {
    const items = [
      { id: "file-a", collapsed: false, fileDiff: { hunks: [hunk(10), hunk(20)] } as never },
      { id: "file-b", collapsed: true, fileDiff: { hunks: [hunk(30)] } as never },
      { id: "file-c", collapsed: false, fileDiff: { hunks: [hunk(40)] } as never },
    ];
    const anchors = buildHunkAnchors(items);
    const order = items.map((item) => item.id);
    // Active file B is collapsed: Ctrl-N moves forward to C (not back to A), Ctrl-P moves back to A's last hunk.
    expect(anchors[nextHunkIndex(anchors, -1, "file-b", 1, order)]).toEqual({
      itemId: "file-c",
      lineNumber: 40,
      side: "additions",
    });
    expect(anchors[nextHunkIndex(anchors, -1, "file-b", -1, order)]).toEqual({
      itemId: "file-a",
      lineNumber: 20,
      side: "additions",
    });
  });
});
