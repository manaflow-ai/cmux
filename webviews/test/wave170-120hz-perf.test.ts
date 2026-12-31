import { describe, expect, test } from "bun:test";
import { MAX_NEW_TAB_USES, omnibarUses } from "../src/agent-session/acpmux/omnibar";
import { FILE_KINDS, kindTotals } from "../src/fileKinds";

describe("Wave 170 — omnibarUses & kindTotals allocation-free parity", () => {
  test("omnibarUses filters invalid entries, sorts descending, caps at MAX_NEW_TAB_USES, and stays prototype-safe", () => {
    expect(omnibarUses(null)).toBeUndefined();
    expect(omnibarUses([])).toBeUndefined();
    expect(omnibarUses({ a: 0, b: -3, c: Number.NaN, d: Number.POSITIVE_INFINITY, e: "1" })).toBeUndefined();

    const single = omnibarUses({ "tab:only": 2.5 });
    expect(single).toEqual({ "tab:only": 2.5 });

    const withProto = Object.create(null) as Record<string, unknown>;
    withProto.__proto__ = 9;
    withProto["tab:a"] = 4;
    withProto["tab:b"] = 12;
    const parsed = omnibarUses(withProto)!;
    expect(Object.keys(parsed)).toEqual(["tab:b", "__proto__", "tab:a"]);
    expect(parsed.__proto__).toBe(9);

    const many: Record<string, number> = {};
    for (let i = 1; i <= MAX_NEW_TAB_USES + 25; i += 1) {
      many[`k:${i}`] = i;
    }
    const capped = omnibarUses(many)!;
    const keys = Object.keys(capped);
    expect(keys.length).toBe(MAX_NEW_TAB_USES);
    expect(keys[0]).toBe(`k:${MAX_NEW_TAB_USES + 25}`);
    expect(keys[keys.length - 1]).toBe("k:26");
  });

  test("kindTotals already returns non-empty buckets in FILE_KINDS order", () => {
    const totals = kindTotals([
      { path: "README.md", additions: 5, deletions: 1 },
      { path: "src/app.ts", additions: 10, deletions: 2 },
      { path: "src/app.test.ts", additions: 4, deletions: 0 },
      { path: "package-lock.json", additions: 100, deletions: 50 },
    ]);
    const reordered = FILE_KINDS.flatMap((kind) => totals.filter((total) => total.kind === kind));
    expect(totals).toEqual(reordered);
    expect(totals.map((t) => t.kind)).toEqual(["code", "tests", "docs", "generated"]);
  });
});
