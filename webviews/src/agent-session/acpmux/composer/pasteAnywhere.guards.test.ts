import { describe, expect, test } from "bun:test";
import { isPasteKey } from "./pasteAnywhere";

describe("isPasteKey IME keyCode 229 guard", () => {
  test("rejects IME composing and keyCode 229 paste keys while accepting plain Cmd-V", () => {
    const base = { key: "v", code: "KeyV", metaKey: true, ctrlKey: false, isComposing: false };
    expect(isPasteKey(base)).toBe(true);
    expect(isPasteKey({ ...base, isComposing: true })).toBe(false);
    expect(isPasteKey({ ...base, keyCode: 229 })).toBe(false);
    expect(isPasteKey({ ...base, ctrlKey: true })).toBe(false);
  });
});
