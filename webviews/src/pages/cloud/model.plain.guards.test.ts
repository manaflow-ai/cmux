import { describe, expect, test } from "bun:test";
import { plain } from "./model";

describe("cloud plain() keyboard guards", () => {
  test("rejects defaultPrevented, IME (isComposing / keyCode 229), and modifier chords; accepts plain keys", () => {
    expect(plain({ metaKey: false, ctrlKey: false, altKey: false })).toBe(true);
    expect(plain({ metaKey: true, ctrlKey: false, altKey: false })).toBe(false);
    expect(plain({ metaKey: false, ctrlKey: true, altKey: false })).toBe(false);
    expect(plain({ metaKey: false, ctrlKey: false, altKey: true })).toBe(false);
    expect(plain({ metaKey: false, ctrlKey: false, altKey: false, defaultPrevented: true })).toBe(false);
    expect(plain({ metaKey: false, ctrlKey: false, altKey: false, isComposing: true })).toBe(false);
    expect(plain({ metaKey: false, ctrlKey: false, altKey: false, keyCode: 229 })).toBe(false);
    expect(plain({ metaKey: false, ctrlKey: false, altKey: false, nativeEvent: { isComposing: true } })).toBe(false);
    expect(plain({ metaKey: false, ctrlKey: false, altKey: false, nativeEvent: { keyCode: 229 } })).toBe(false);
  });
});
