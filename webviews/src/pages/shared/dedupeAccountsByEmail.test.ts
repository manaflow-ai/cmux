import { describe, expect, test } from "bun:test";
import { dedupeAccountsByEmail } from "./dedupeAccountsByEmail";

// Which rows are one account, and which represents it, is acpmux's (account_merge.rs and its
// tests): this only groups by the keys and ranks it writes.
describe("dedupeAccountsByEmail", () => {
  test("groups rows of one scope and key, ranked by acpmux, in first-appearance order", () => {
    const groups = dedupeAccountsByEmail([
      { item: "a1", scope: "codex", mergeKey: "a@x.com\u0000personal", mergeRank: 100, signedIn: true },
      { item: "b", scope: "codex", mergeKey: "b@x.com\u0000personal", mergeRank: 10 },
      { item: "a2", scope: "codex", mergeKey: "a@x.com\u0000personal", mergeRank: 200, signedIn: true },
    ]);
    expect(groups.map((g) => g.members)).toEqual([["a2", "a1"], ["b"]]);
    expect(groups[0]!.email).toBe("a@x.com");
    expect(groups[0]!.primary).toBe("a2");
  });

  test("rows without a key and rows of other scopes stay their own", () => {
    const groups = dedupeAccountsByEmail([
      { item: "key", scope: "claude", mergeKey: null },
      { item: "c", scope: "claude", mergeKey: "a@x.com\u0000personal" },
      { item: "x", scope: "codex", mergeKey: "a@x.com\u0000personal" },
      { item: "token", scope: "claude" },
    ]);
    expect(groups.map((g) => g.members)).toEqual([["key"], ["c"], ["x"], ["token"]]);
    expect(groups[0]!.email).toBeNull();
  });

  test("ties keep list order, and the group's plan is its biggest signed-in one", () => {
    const groups = dedupeAccountsByEmail([
      { item: "pro", mergeKey: "k", mergeRank: 1, plan: "pro", planRank: 2, signedIn: true },
      { item: "max", mergeKey: "k", mergeRank: 1, plan: "max", planRank: 5, signedIn: true },
      { item: "ultra-out", mergeKey: "k", mergeRank: 0, plan: "ultra", planRank: 6, signedIn: false },
    ]);
    expect(groups[0]!.members).toEqual(["pro", "max", "ultra-out"]);
    expect(groups[0]!.bestPlan).toBe("max");
    expect(groups[0]!.anySignedIn).toBe(true);
  });
});
