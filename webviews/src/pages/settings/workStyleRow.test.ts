import { describe, expect, test } from "bun:test";
import "./testCatalog";
import { menuChoices, pickMenuChoice } from "./editors/menuChoices";
import { PHASE1_PAGES, PHASE1_SUMMARIES, PHASE1_TITLES } from "./phase1Overhaul";
import { rowsByKey } from "./schema";
import type { SettingsStore } from "./store";

const KEY = "tabs.newTabTemplate";
const row = rowsByKey.get(KEY)!;

describe("General > Window > Work style", () => {
  test("sits directly under Titlebar", () => {
    expect(PHASE1_PAGES.general[0].rows.slice(0, 3)).toEqual(["window.titlebar", KEY, "window.titlebarButtons"]);
    expect(PHASE1_TITLES[KEY]).toBe("Work style");
    expect(PHASE1_SUMMARIES[KEY]).toBe("Choose what opens in a new window, workspace, or tab.");
  });

  test("shows Chat and Terminal", () => {
    expect(menuChoices(row, "terminal")).toEqual({
      selected: "terminal",
      options: [
        { value: "minimal", label: "Chat" },
        { value: "terminal", label: "Terminal" },
      ],
    });
    for (const value of [null, undefined, "minimal", "classic"]) {
      expect(menuChoices(row, value).selected).toBe("minimal");
    }
  });

  test("choosing Terminal saves the override and choosing Chat clears it", () => {
    const calls: string[] = [];
    const store = {
      set: (key: string, value: unknown) => (calls.push(`set ${key} ${String(value)}`), Promise.resolve()),
      reset: (key: string) => (calls.push(`reset ${key}`), Promise.resolve()),
    } as unknown as SettingsStore;
    pickMenuChoice(store, row, "terminal");
    pickMenuChoice(store, row, "minimal");
    expect(calls).toEqual([`set ${KEY} terminal`, `reset ${KEY}`]);
  });
});
