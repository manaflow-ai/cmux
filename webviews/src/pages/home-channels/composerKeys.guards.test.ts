import { describe, expect, test } from "bun:test";
import { composerKeyAction } from "./composerKeys";

const base = {
  defaultPrevented: false,
  isComposing: false,
  metaKey: false,
  ctrlKey: false,
  altKey: false,
  shiftKey: false,
  keyCode: 0,
};

const opts = { canCancel: true, canEditLast: true, isEmpty: true };

describe("composerKeyAction keyboard guards", () => {
  test("ignores IME (isComposing / keyCode 229), defaultPrevented, and modified Escape/ArrowUp; handles plain Escape and empty ArrowUp", () => {
    expect(composerKeyAction({ ...base, key: "Escape" }, opts)).toBe("cancel");
    expect(composerKeyAction({ ...base, key: "ArrowUp" }, opts)).toBe("edit-last");
    expect(composerKeyAction({ ...base, key: "ArrowUp" }, { ...opts, isEmpty: false })).toBeUndefined();

    for (const key of ["Escape", "ArrowUp"]) {
      expect(composerKeyAction({ ...base, key, defaultPrevented: true }, opts)).toBeUndefined();
      expect(composerKeyAction({ ...base, key, isComposing: true }, opts)).toBeUndefined();
      expect(composerKeyAction({ ...base, key, keyCode: 229 }, opts)).toBeUndefined();
      expect(composerKeyAction({ ...base, key, metaKey: true }, opts)).toBeUndefined();
      expect(composerKeyAction({ ...base, key, ctrlKey: true }, opts)).toBeUndefined();
      expect(composerKeyAction({ ...base, key, altKey: true }, opts)).toBeUndefined();
      expect(composerKeyAction({ ...base, key, shiftKey: true }, opts)).toBeUndefined();
    }
  });
});
