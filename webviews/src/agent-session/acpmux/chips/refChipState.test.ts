import { describe, expect, test } from "bun:test";
import { followRefChip, refChipsDue, refGlyph, refStateLive } from "./refChipState";

describe("refGlyph", () => {
  test("a pull request's glyph follows its state", () => {
    expect(refGlyph("pull", "open")).toBe("git.pullrequest");
    expect(refGlyph("pull", undefined)).toBe("git.pullrequest");
    expect(refGlyph("pull", "merged")).toBe("git.pullrequest.merged");
    expect(refGlyph("pull", "closed")).toBe("git.pullrequest.closed");
    expect(refGlyph("pull", "draft")).toBe("git.pullrequest.draft");
  });
  test("an issue's glyph follows its state", () => {
    expect(refGlyph("issue", "open")).toBe("git.issue");
    expect(refGlyph("issue", "closed")).toBe("git.issue.closed");
    expect(refGlyph("issue", "not_planned")).toBe("git.issue.notplanned");
  });
});

describe("a shown chip follows its item", () => {
  test("open, draft and unknown items can still change; merged, closed and not planned are settled", () => {
    expect([undefined, "open", "draft"].map(refStateLive)).toEqual([true, true, true]);
    expect(["merged", "closed", "not_planned"].map(refStateLive)).toEqual([false, false, false]);
  });
  test("a link is due each minute while any chip shows it, and not after the last one goes", () => {
    const url = "https://github.com/acme/widgets/pull/101";
    const first = followRefChip(url);
    const second = followRefChip(url);
    expect(refChipsDue()).toEqual([url]);
    first();
    expect(refChipsDue()).toEqual([url]);
    second();
    expect(refChipsDue()).toEqual([]);
  });
});
