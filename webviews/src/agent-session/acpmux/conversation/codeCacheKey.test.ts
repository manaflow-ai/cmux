import { describe, expect, test } from "bun:test";
import { codeCacheKey } from "../../../chat/transcript/conversation/codeCacheKey";

describe("code card highlight cache key", () => {
  test("a finished fence names its content, so a card built again finds its highlight", () => {
    const code = "const a = 1;\nexport function f() {\n  return a;\n}\n";
    expect(codeCacheKey(code, "ts")).toBeDefined();
    expect(codeCacheKey(code, "ts")).toBe(codeCacheKey(`${code}`, "ts"));
  });

  test("other content or another language is another key", () => {
    const code = "const a = 1;\n";
    expect(codeCacheKey(code, "ts")).not.toBe(codeCacheKey("const a = 2;\n", "ts"));
    expect(codeCacheKey(code, "ts")).not.toBe(codeCacheKey(code, "js"));
    // Same length, one character moved: both hashes and the length together tell them apart.
    expect(codeCacheKey("ab", "text")).not.toBe(codeCacheKey("ba", "text"));
  });

  test("a fence still streaming keeps no highlight", () => {
    expect(codeCacheKey("const a", "ts", true)).toBeUndefined();
  });
});
