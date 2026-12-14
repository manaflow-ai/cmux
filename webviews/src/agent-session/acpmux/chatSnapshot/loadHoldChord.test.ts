import { describe, expect, it } from "vitest";
import { JSDOM } from "jsdom";
import { SNAPSHOT_LOAD_HOLD_STORAGE_KEY } from "./shared";
import { watchSnapshotLoadHoldChord } from "./live";

describe("load hold chord", () => {
  it("toggles the hold key on ctrl+option+shift+H and starts off", () => {
    const win = new JSDOM("<!doctype html>", { url: "https://cmux.test/" }).window;
    win.localStorage.removeItem(SNAPSHOT_LOAD_HOLD_STORAGE_KEY);
    const stop = watchSnapshotLoadHoldChord(win.document);
    const press = () =>
      win.dispatchEvent(
        new win.KeyboardEvent("keydown", { code: "KeyH", ctrlKey: true, altKey: true, shiftKey: true }),
      );
    expect(win.localStorage.getItem(SNAPSHOT_LOAD_HOLD_STORAGE_KEY)).toBeNull();
    press();
    expect(win.localStorage.getItem(SNAPSHOT_LOAD_HOLD_STORAGE_KEY)).toBe("9000");
    press();
    expect(win.localStorage.getItem(SNAPSHOT_LOAD_HOLD_STORAGE_KEY)).toBeNull();
    stop();
  });
});
