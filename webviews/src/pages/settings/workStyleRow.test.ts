import { describe, expect, test } from "bun:test";
import "./testCatalog";
import { menuChoices, pickMenuChoice } from "./editors/menuChoices";
import { PHASE1_PAGES, PHASE1_TITLES } from "./phase1Overhaul";
import { rowsByKey } from "./schema";
import type { SettingsStore } from "./store";

// The first-run choice (Agents First or Terminal First, `tabs.newTabTemplate`) had no row in the Phase 1
// layout, so a person could not find it in Settings after the first run. It is now General's first row,
// Work style: Composer or Terminals.
const KEY = "tabs.newTabTemplate";
const row = rowsByKey.get(KEY)!;

describe("General > Workflow > Work style", () => {
  test("is the first row of General", () => {
    expect(PHASE1_PAGES.general[0].rows[0]).toBe(KEY);
    expect(PHASE1_TITLES[KEY]).toBe("Work style");
  });

  test("shows Composer and Terminals", () => {
    expect(menuChoices(row, "terminal")).toEqual({
      selected: "terminal",
      options: [
        { value: "minimal", label: "Composer" },
        { value: "terminal", label: "Terminals" },
      ],
    });
    for (const value of [null, undefined, "minimal", "classic"]) {
      expect(menuChoices(row, value).selected).toBe("minimal");
    }
  });

  test("choosing Terminals saves the override and Composer clears it", () => {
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
