import { describe, expect, test } from "bun:test";
import "./testCatalog";
import { menuChoices, pickMenuChoice } from "./editors/menuChoices";
import { PHASE1_PAGES, PHASE1_TITLES } from "./phase1Overhaul";
import { rowsByKey } from "./schema";
import type { SettingsStore } from "./store";

// The first-run choice (Agents First or Terminal First, `tabs.newTabTemplate`) had no row in the Phase 1
// layout, so a person could not find it in Settings after the first run. It is now General's first row,
// Work style: Chat or Terminal.
const KEY = "tabs.newTabTemplate";
const row = rowsByKey.get(KEY)!;

describe("General > Workflow > Work style", () => {
  test("is the first row of General", () => {
    expect(PHASE1_PAGES.general[0].rows[0]).toBe(KEY);
    expect(PHASE1_TITLES[KEY]).toBe("Work style");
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
