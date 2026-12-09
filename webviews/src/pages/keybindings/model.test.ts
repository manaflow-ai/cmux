// l10n-allow-file: unit test fixtures for the keybindings presentation model and store.
import { expect, test } from "bun:test";
import {
  bindingCounts,
  buildGroupedRows,
  filterBindings,
  formatCommandTitle,
  shortcutCategory,
  sortBindings,
  textMatches,
} from "./model";
import { MockKeybindingsProvider } from "./mockProvider";
import { KeybindingsStore } from "./store";
import type { Binding } from "./types";

function makeBinding(overrides: Partial<Binding>): Binding {
  return {
    id: 0,
    key: "cmd+t",
    display: "⌘T",
    command: "newTab.default",
    title: "New Tab",
    when: null,
    source: "default",
    conflicts: [],
    ...overrides,
  };
}

test("formatCommandTitle strips trailing ellipses while keeping internal range ellipses", () => {
  expect(formatCommandTitle("Command Palette…")).toBe("Command Palette");
  expect(formatCommandTitle("Go to Workspace...")).toBe("Go to Workspace");
  expect(formatCommandTitle("Settings…")).toBe("Settings");
  expect(formatCommandTitle("Rename Tab…")).toBe("Rename Tab");
  expect(formatCommandTitle("Search Keyboard Shortcuts…")).toBe("Search Keyboard Shortcuts");
  expect(formatCommandTitle("Select Tab 1…9")).toBe("Select Tab 1…9");
  expect(formatCommandTitle("Close Tab")).toBe("Close Tab");
});

test("shortcutCategory maps real cmux actions into the five V2 Settings groups", () => {
  expect(shortcutCategory(makeBinding({ command: "commandPalette" }))).toBe("General & Palette");
  expect(shortcutCategory(makeBinding({ command: "openSettings" }))).toBe("General & Palette");
  expect(shortcutCategory(makeBinding({ command: "toggleSidebar" }))).toBe("General & Palette");
  expect(shortcutCategory(makeBinding({ command: "newTab.default" }))).toBe("Tabs & Panes");
  expect(shortcutCategory(makeBinding({ command: "splitRight", source: "ghostty" }))).toBe("Tabs & Panes");
  expect(shortcutCategory(makeBinding({ command: "closeWorkspace" }))).toBe("Tabs & Panes");
  expect(shortcutCategory(makeBinding({ command: "palette.newAgentChat" }))).toBe("Agent Chat & Chief");
  expect(shortcutCategory(makeBinding({ command: "agentPane.searchChats" }))).toBe("Agent Chat & Chief");
  expect(shortcutCategory(makeBinding({ command: "browserReload" }))).toBe("Browser & Terminal");
  expect(shortcutCategory(makeBinding({ command: "openBrowser" }))).toBe("Browser & Terminal");
  expect(shortcutCategory(makeBinding({ command: "toggleTerminalCopyMode" }))).toBe("Browser & Terminal");
  expect(shortcutCategory(makeBinding({ command: "palette.startAgentFromAnyApp", heldElsewhere: true }))).toBe(
    "System-Wide",
  );
  expect(shortcutCategory(makeBinding({ command: "palette.captureScreenshotToChat" }))).toBe("System-Wide");
});

test("buildGroupedRows orders categories cleanly and marks first/last card rows", () => {
  const bindings = sortBindings([
    makeBinding({ id: 1, command: "browserReload", title: "Reload Page" }),
    makeBinding({ id: 2, command: "commandPalette", title: "Command Palette…" }),
    makeBinding({ id: 3, command: "openSettings", title: "Settings…" }),
    makeBinding({ id: 4, command: "splitRight", title: "Split Right" }),
  ]);

  const { rows, meta } = buildGroupedRows(bindings);
  expect(rows.map((b) => b.command)).toEqual(["commandPalette", "openSettings", "splitRight", "browserReload"]);
  expect(meta[0]).toEqual({
    isFirstInGroup: true,
    isLastInGroup: false,
    groupTitle: "General & Palette",
    groupCount: 2,
    isFirstGroup: true,
  });
  expect(meta[1]).toEqual({ isFirstInGroup: false, isLastInGroup: true });
  expect(meta[2]).toEqual({
    isFirstInGroup: true,
    isLastInGroup: true,
    groupTitle: "Tabs & Panes",
    groupCount: 1,
    isFirstGroup: false,
  });
  expect(meta[3]).toEqual({
    isFirstInGroup: true,
    isLastInGroup: true,
    groupTitle: "Browser & Terminal",
    groupCount: 1,
    isFirstGroup: false,
  });
});

test("textMatches still matches raw command IDs, when clauses, and categories under the hood", () => {
  const binding = makeBinding({
    command: "palette.open",
    title: "Command Palette…",
    when: "!codeEditorFocused",
  });
  expect(textMatches(binding, "palette.open")).toBe(true);
  expect(textMatches(binding, "codeEditorFocused")).toBe(true);
  expect(textMatches(binding, "General & Palette")).toBe(true);
  expect(textMatches(binding, "nonexistent")).toBe(false);
});

test("filterBindings and bindingCounts support All, Modified, and Conflicts tabs", () => {
  const bindings: Binding[] = [
    makeBinding({ id: 0, command: "palette.open", title: "Command Palette", source: "default", conflicts: [1] }),
    makeBinding({ id: 1, command: "history.open", title: "Show History", source: "user", conflicts: [0] }),
    makeBinding({ id: 2, command: "tab.new", title: "New Tab", source: "default", conflicts: [] }),
    makeBinding({ id: 3, command: "workspace.new", title: "New Workspace", source: "user", unset: true }),
  ];

  expect(bindingCounts(bindings)).toEqual({ all: 4, modified: 2, conflicts: 2 });
  expect(filterBindings(bindings, { text: "", conflictsOnly: false, filter: "all" })).toHaveLength(4);
  expect(
    filterBindings(bindings, { text: "", conflictsOnly: false, filter: "modified" }).map((b) => b.command),
  ).toEqual(["history.open", "workspace.new"]);
  expect(
    filterBindings(bindings, { text: "", conflictsOnly: true, filter: "conflicts" }).map((b) => b.command),
  ).toEqual(["palette.open", "history.open"]);
});

test("KeybindingsStore supports Modified filter and Reset All", async () => {
  const provider = new MockKeybindingsProvider();
  const store = new KeybindingsStore(provider, { newKey: () => "k" });
  await store.start();

  expect(store.getSnapshot().resettable.size).toBeGreaterThan(0);

  store.setFilter("modified");
  expect(store.getSnapshot().filter).toBe("modified");
  expect(store.getSnapshot().conflictsOnly).toBe(false);
  expect(store.getSnapshot().rows.every((b) => b.source === "user" || b.removed)).toBe(true);

  await store.resetAll();
  expect(store.getSnapshot().resettable.size).toBe(0);
  expect(store.getSnapshot().rows).toHaveLength(0);

  store.setFilter("all");
  expect(store.getSnapshot().rows.length).toBeGreaterThan(0);
  store.stop();
});
