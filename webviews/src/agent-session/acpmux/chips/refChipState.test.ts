import { describe, expect, test } from "bun:test";
import { refGlyph } from "./refChipState";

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
