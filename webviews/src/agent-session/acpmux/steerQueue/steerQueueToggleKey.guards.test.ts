import { describe, expect, test } from "bun:test";
import { isSteerQueueToggleKey } from "./model";

describe("isSteerQueueToggleKey keyboard guards", () => {
  test("ignores defaultPrevented, repeat, IME, and extra ctrl/alt modifiers", () => {
    expect(isSteerQueueToggleKey({ key: "J", metaKey: true, shiftKey: true, defaultPrevented: true })).toBe(false);
    expect(isSteerQueueToggleKey({ key: "J", metaKey: true, shiftKey: true, repeat: true })).toBe(false);
    expect(isSteerQueueToggleKey({ key: "J", metaKey: true, shiftKey: true, isComposing: true })).toBe(false);
    expect(isSteerQueueToggleKey({ key: "J", metaKey: true, shiftKey: true, keyCode: 229 })).toBe(false);
    expect(isSteerQueueToggleKey({ key: "J", metaKey: true, shiftKey: true, ctrlKey: true })).toBe(false);
    expect(isSteerQueueToggleKey({ key: "J", metaKey: true, shiftKey: true, altKey: true })).toBe(false);
    expect(isSteerQueueToggleKey({ key: "j", metaKey: true, shiftKey: false })).toBe(false);
  });

  test("matches plain Cmd+Shift+J", () => {
    expect(isSteerQueueToggleKey({ key: "J", metaKey: true, shiftKey: true })).toBe(true);
    expect(isSteerQueueToggleKey({ key: "j", metaKey: true, shiftKey: true })).toBe(true);
  });
});
