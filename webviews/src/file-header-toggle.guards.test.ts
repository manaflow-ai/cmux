import { describe, expect, test } from "bun:test";
import { isHeaderToggleKey } from "./file-header-toggle";

describe("isHeaderToggleKey keyboard guards", () => {
  const bar = {} as EventTarget;
  const child = {} as EventTarget;

  test("ignores defaultPrevented, IME, modified keys, and bubbled child events", () => {
    expect(isHeaderToggleKey({ key: "Enter", target: child, currentTarget: bar })).toBe(false);
    expect(isHeaderToggleKey({ key: "Enter", target: bar, currentTarget: bar, defaultPrevented: true })).toBe(false);
    expect(isHeaderToggleKey({ key: "Enter", target: bar, currentTarget: bar, isComposing: true })).toBe(false);
    expect(isHeaderToggleKey({ key: "Enter", target: bar, currentTarget: bar, keyCode: 229 })).toBe(false);
    expect(
      isHeaderToggleKey({ key: "Enter", target: bar, currentTarget: bar, nativeEvent: { isComposing: true } }),
    ).toBe(false);
    expect(isHeaderToggleKey({ key: " ", target: bar, currentTarget: bar, nativeEvent: { keyCode: 229 } })).toBe(false);
    expect(isHeaderToggleKey({ key: "Enter", target: bar, currentTarget: bar, metaKey: true })).toBe(false);
    expect(isHeaderToggleKey({ key: "Enter", target: bar, currentTarget: bar, ctrlKey: true })).toBe(false);
    expect(isHeaderToggleKey({ key: "Enter", target: bar, currentTarget: bar, altKey: true })).toBe(false);
    expect(isHeaderToggleKey({ key: "Enter", target: bar, currentTarget: bar, shiftKey: true })).toBe(false);
    expect(isHeaderToggleKey({ key: " ", target: bar, currentTarget: bar, shiftKey: true })).toBe(false);
  });

  test("accepts plain Enter and Space directly on the header bar", () => {
    expect(isHeaderToggleKey({ key: "Enter", target: bar, currentTarget: bar })).toBe(true);
    expect(isHeaderToggleKey({ key: " ", target: bar, currentTarget: bar })).toBe(true);
    expect(isHeaderToggleKey({ key: "Spacebar", target: bar, currentTarget: bar })).toBe(true);
  });
});
