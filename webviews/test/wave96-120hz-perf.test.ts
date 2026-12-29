import { describe, expect, test } from "bun:test";
import { countGridTracks, mergeHeldIndices } from "../src/pages/github/ChecksDashboard";
import { fileCells } from "../src/pages/github/GitHubPage";
import { keepUnchanged, sameValue } from "../src/pages/github/keepUnchanged";
import { buildTree, urlCount } from "../src/pages/bookmarks/model";
import { BookmarksStore } from "../src/pages/bookmarks/store";
import type { Bookmark } from "../src/pages/bookmarks/types";

describe("Wave 96 — github/keepUnchanged zero-alloc sameValue & identical-order fast path", () => {
  test("sameValue handles nested arrays/objects and key-count mismatches", () => {
    expect(sameValue({ a: 1, b: [2, { c: "x" }] }, { a: 1, b: [2, { c: "x" }] })).toBe(true);
    expect(sameValue({ a: 1 }, { a: 1, b: undefined })).toBe(false);
    expect(sameValue({ a: 1, b: undefined }, { a: 1 })).toBe(false);
    expect(sameValue([1, 2], [1, 2, 3])).toBe(false);
    expect(sameValue([1, 2], { 0: 1, 1: 2 })).toBe(false);
    expect(sameValue(null, {})).toBe(false);
  });

  test("keepUnchanged preserves previous array identity on identical order and keeps unchanged entries on reorder", () => {
    const first = { id: "a", n: 1 };
    const second = { id: "b", n: 2 };
    const prev = [first, second];

    const sameOrder = keepUnchanged(
      prev,
      [
        { id: "a", n: 1 },
        { id: "b", n: 2 },
      ],
      (x) => x.id,
    );
    expect(sameOrder).toBe(prev);

    const reordered = keepUnchanged(
      prev,
      [
        { id: "b", n: 2 },
        { id: "a", n: 1 },
      ],
      (x) => x.id,
    );
    expect(reordered).not.toBe(prev);
    expect(reordered[0]).toBe(second);
    expect(reordered[1]).toBe(first);

    const changed = keepUnchanged(
      prev,
      [
        { id: "a", n: 1 },
        { id: "b", n: 3 },
      ],
      (x) => x.id,
    );
    expect(changed[0]).toBe(first);
    expect(changed[1]).not.toBe(second);
    expect(changed[1]!.n).toBe(3);
  });
});

describe("Wave 96 — github/ChecksDashboard & GitHubPage hot helpers", () => {
  test("countGridTracks counts space-separated tracks without split allocations", () => {
    expect(countGridTracks("")).toBe(1);
    expect(countGridTracks("   ")).toBe(1);
    expect(countGridTracks("280px")).toBe(1);
    expect(countGridTracks("280px 280px")).toBe(2);
    expect(countGridTracks("  120px   120px  120px  ")).toBe(3);
  });

  test("mergeHeldIndices preserves near identity when held items are in-window and merges sorted outside items", () => {
    const near = [10, 11, 12, 13];
    expect(mergeHeldIndices(near, [10, 12, -1, 999], 50)).toBe(near);

    expect(mergeHeldIndices([10, 11, 12], [0, 49, 5, 49, 11, -1, 50], 50)).toEqual([0, 5, 10, 11, 12, 49]);
    // Non-contiguous near array falls back to binary search cleanly
    expect(mergeHeldIndices([2, 10, 20], [10, 15, 2, 0], 30)).toEqual([0, 2, 10, 15, 20]);
  });

  test("fileCells produces exact 5-cell distributions", () => {
    expect(fileCells(0, 0)).toEqual(["none", "none", "none", "none", "none"]);
    expect(fileCells(3, 0)).toEqual(["add", "add", "add", "none", "none"]);
    expect(fileCells(0, 2)).toEqual(["del", "del", "none", "none", "none"]);
    expect(fileCells(10, 10)).toEqual(["add", "add", "add", "del", "del"]);
  });
});

describe("Wave 96 — bookmarks model & store hot paths", () => {
  const sample: Bookmark[] = [
    {
      id: "u1",
      browser_profile_id: "default",
      kind: "url",
      parent: "bar",
      index: 0,
      title: "One",
      url: "https://one.example",
      created_ms: 1,
    },
    { id: "f1", browser_profile_id: "default", kind: "folder", parent: "bar", index: 1, title: "Sub", created_ms: 2 },
    {
      id: "u2",
      browser_profile_id: "default",
      kind: "url",
      parent: "bar",
      index: 2,
      title: "Two",
      url: "https://two.example",
      created_ms: 3,
    },
  ];

  test("urlCount counts direct URL children without intermediate filter array", () => {
    const tree = buildTree(sample);
    expect(urlCount(tree, "bar")).toBe(2);
    expect(urlCount(tree, "f1")).toBe(0);
  });

  test("forgetMissingIcons drops null entries while preserving valid keys including __proto__", () => {
    const store = new BookmarksStore(null);
    const icons: Record<string, { src: string; mask: boolean } | null> = {};
    Object.defineProperty(icons, "__proto__", {
      value: { src: "data:image/png;base64,AAA", mask: false },
      writable: true,
      enumerable: true,
      configurable: true,
    });
    icons["u1"] = { src: "data:image/png;base64,BBB", mask: true };
    icons["u2"] = null;
    (store as unknown as { snapshot: { icons: typeof icons } }).snapshot.icons = icons;

    const before = store.getSnapshot();
    (store as unknown as { forgetMissingIcons(): void }).forgetMissingIcons();
    const after = store.getSnapshot();
    expect(after).not.toBe(before);
    expect(Object.prototype.hasOwnProperty.call(after.icons, "u2")).toBe(false);
    expect(after.icons["u1"]).toEqual({ src: "data:image/png;base64,BBB", mask: true });
    expect(Object.prototype.hasOwnProperty.call(after.icons, "__proto__")).toBe(true);
    expect(Object.getOwnPropertyDescriptor(after.icons, "__proto__")?.value).toEqual({
      src: "data:image/png;base64,AAA",
      mask: false,
    });

    // Calling again when no null icons exist is a no-op (preserves snapshot identity)
    (store as unknown as { forgetMissingIcons(): void }).forgetMissingIcons();
    expect(store.getSnapshot()).toBe(after);
  });
});
