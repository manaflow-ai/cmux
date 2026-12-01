import { describe, expect, test } from "bun:test";
import { tagWord } from "../../../chat/transcript/conversation/tagWord";

describe("tagWord", () => {
  test("upper-cases only the first letter", () => {
    expect(tagWord("failed")).toBe("Failed");
    expect(tagWord("blocked by hook")).toBe("Blocked by hook");
    expect(tagWord("Exit 1")).toBe("Exit 1");
    expect(tagWord("")).toBe("");
  });
  test("keeps a surrogate pair whole", () => {
    expect(tagWord("𝒶bc")).toBe("𝒶bc");
  });
});
