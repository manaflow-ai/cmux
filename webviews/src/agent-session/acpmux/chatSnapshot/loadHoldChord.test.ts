import { describe, expect, it } from "vitest";
import { SNAPSHOT_LOAD_HOLD_STORAGE_KEY } from "./shared";
import { watchSnapshotLoadHoldChord } from "./live";

describe("load hold chord", () => {
  it("toggles the hold key on ctrl+option+shift+H and starts off", () => {
    window.localStorage.removeItem(SNAPSHOT_LOAD_HOLD_STORAGE_KEY);
    const stop = watchSnapshotLoadHoldChord(document);
    const press = () =>
      window.dispatchEvent(new KeyboardEvent("keydown", { code: "KeyH", ctrlKey: true, altKey: true, shiftKey: true }));
    expect(window.localStorage.getItem(SNAPSHOT_LOAD_HOLD_STORAGE_KEY)).toBeNull();
    press();
    expect(window.localStorage.getItem(SNAPSHOT_LOAD_HOLD_STORAGE_KEY)).toBe("9000");
    press();
    expect(window.localStorage.getItem(SNAPSHOT_LOAD_HOLD_STORAGE_KEY)).toBeNull();
    stop();
  });
});
