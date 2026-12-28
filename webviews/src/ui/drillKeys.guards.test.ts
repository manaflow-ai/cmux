import { describe, expect, test } from "bun:test";
import { drillKeyAction } from "./drillKeys";

describe("drillKeyAction IME and defaultPrevented guards", () => {
  const state = { query: "abc", caretStart: 3, caretEnd: 3 };

  test("ignores defaultPrevented and IME composition on Enter, Escape, Tab, and Arrow keys", () => {
    for (const key of ["Enter", "Escape", "Tab", "ArrowDown", "ArrowUp", "ArrowRight"]) {
      expect(drillKeyAction({ key, defaultPrevented: true }, state)).toBeNull();
      expect(drillKeyAction({ key, isComposing: true }, state)).toBeNull();
      expect(drillKeyAction({ key, keyCode: 229 }, state)).toBeNull();
      expect(drillKeyAction({ key, nativeEvent: { isComposing: true } }, state)).toBeNull();
      expect(drillKeyAction({ key, nativeEvent: { keyCode: 229 } }, state)).toBeNull();
    }
  });

  test("handles plain Enter, Escape, and ArrowDown normally", () => {
    expect(drillKeyAction({ key: "Enter" }, state)).toEqual({ kind: "choose" });
    expect(drillKeyAction({ key: "Escape" }, state)).toEqual({ kind: "clear" });
    expect(drillKeyAction({ key: "ArrowDown" }, state)).toEqual({ kind: "move", delta: 1 });
  });
});
