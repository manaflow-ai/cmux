import { describe, expect, test } from "bun:test";
import type { KeyboardEvent } from "react";
import { plain } from "./context";

function reactKey(
  overrides: Partial<{
    metaKey: boolean;
    ctrlKey: boolean;
    altKey: boolean;
    defaultPrevented: boolean;
    keyCode: number;
    isComposing: boolean;
  }> = {},
): KeyboardEvent {
  return {
    metaKey: overrides.metaKey ?? false,
    ctrlKey: overrides.ctrlKey ?? false,
    altKey: overrides.altKey ?? false,
    defaultPrevented: overrides.defaultPrevented ?? false,
    keyCode: overrides.keyCode ?? 13,
    nativeEvent: { isComposing: overrides.isComposing ?? false },
  } as unknown as KeyboardEvent;
}

describe("feed plain() keyboard guards", () => {
  test("rejects defaultPrevented, IME (isComposing / keyCode 229), and modifiers; accepts plain keys", () => {
    expect(plain(reactKey())).toBe(true);
    expect(plain(reactKey({ metaKey: true }))).toBe(false);
    expect(plain(reactKey({ ctrlKey: true }))).toBe(false);
    expect(plain(reactKey({ altKey: true }))).toBe(false);
    expect(plain(reactKey({ defaultPrevented: true }))).toBe(false);
    expect(plain(reactKey({ isComposing: true }))).toBe(false);
    expect(plain(reactKey({ keyCode: 229 }))).toBe(false);
  });
});
