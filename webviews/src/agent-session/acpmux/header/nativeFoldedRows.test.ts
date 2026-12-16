import { describe, expect, it } from "bun:test";
import { HEADER_ACTIONS } from "./headerActions";
import { menuGroups } from "./chatHeaderToolsModel";
import { nativeFoldedRows } from "./nativeFoldedRows";
import { parseNativeRowPopupFolded } from "./nativeRowPopup";
import type { RowToolBinding } from "./nativeRowTools";

// Leo 2026-12-14: "what if we had the terminal/browser icon, maybe even session info, gradually shrink into the
// ellipsis at narrower widths?"
const ran: string[] = [];
const tool = (
  id: string,
  symbol: string,
  label: string,
  extra: Partial<RowToolBinding["tool"]> = {},
): RowToolBinding => ({
  tool: { id, symbol, label, enabled: true, toggled: false, ...extra },
  run: () => ran.push(id),
  runMenu: (item) => ran.push(`${id}/${item}`),
});
const bindings = () => [
  tool("inspector", "view.list.short", "Session Info"),
  tool("changes", "plusminus", "Changes"),
  tool("terminal", "terminal", "Terminal"),
  tool("browser", "globe", "Browser"),
  tool("needsYou", "tray", "Needs you", { menu: [{ id: "ask-1", label: "Allow edit?", enabled: true }] }),
  tool("chat-menu", "ellipsis", "More", { menu: [{ id: "fork", label: "Fork", enabled: true }] }),
];

describe("native folded rows", () => {
  it("lists the folded buttons in row order with their icon, label and shortcut, and runs them as a press", () => {
    ran.length = 0;
    const rows = nativeFoldedRows(["inspector", "changes", "terminal", "browser"], bindings);
    expect(rows.map((row) => row !== "separator" && [row.label, row.icon, row.shortcutAction])).toEqual([
      ["Session Info", "view.list.short", undefined],
      ["Changes", "diff.file", HEADER_ACTIONS.changes],
      ["Terminal", "terminal", HEADER_ACTIONS.terminal],
      ["Browser", "browser", HEADER_ACTIONS.browser],
    ]);
    for (const row of rows) if (row !== "separator") row.onSelect?.();
    expect(ran).toEqual(["inspector", "changes", "terminal", "browser"]);
  });

  it("prefers the quick action's own label and icon", () => {
    const rows = nativeFoldedRows(["browser"], bindings, [{ id: "browser", icon: "browser", label: "Open Browser" }]);
    expect(rows[0] !== "separator" && rows[0]!.label).toBe("Open Browser");
  });

  it("never lists the chat menu itself or an unknown id, and gives a menu tool its rows as a submenu", () => {
    ran.length = 0;
    const rows = nativeFoldedRows(["chat-menu", "gone", "needsYou"], bindings);
    expect(rows).toHaveLength(1);
    const row = rows[0]!;
    if (row === "separator") throw new Error("separator");
    expect(row.onSelect).toBeUndefined();
    expect(row.children?.map((child) => child.label)).toEqual(["Allow edit?"]);
    row.children?.[0]?.onSelect();
    expect(ran).toEqual(["needsYou/ask-1"]);
  });

  it("keeps nested ask headers and separators when flattening 2-level submenus like Needs you", () => {
    ran.length = 0;
    const nestedBindings = () => [
      tool("needsYou", "tray", "Needs you", {
        menu: [
          {
            id: "ask-1",
            label: "Allow edit? · Chief",
            enabled: true,
            children: [
              { id: "allow-1", label: "Allow", enabled: true },
              { id: "go-1", label: "Go to source", enabled: true },
            ],
          },
          {
            id: "ask-2",
            label: "Run tests? · Helper",
            enabled: true,
            children: [{ id: "allow-2", label: "Allow", enabled: true }],
          },
        ],
      }),
    ];
    const rows = nativeFoldedRows(["needsYou"], nestedBindings);
    const row = rows[0]!;
    if (row === "separator") throw new Error("separator");
    expect(row.children?.map((c) => [c.label, Boolean(c.disabled), Boolean(c.separatorBefore)])).toEqual([
      ["Allow edit? · Chief", true, false],
      ["Allow", false, false],
      ["Go to source", false, false],
      ["Run tests? · Helper", true, true],
      ["Allow", false, false],
    ]);
    row.children?.[1]?.onSelect();
    row.children?.[4]?.onSelect();
    expect(ran).toEqual(["needsYou/allow-1", "needsYou/allow-2"]);
  });

  it("places folded rows before regular chat menu rows separated by a divider with no duplicate keys", () => {
    const folded = nativeFoldedRows(["inspector", "terminal", "browser"], bindings);
    const regular = [
      { key: "fork", label: "Fork", icon: "git.fork", onSelect: () => undefined },
      { key: "delete", label: "Delete", icon: "action.delete", destructive: true, onSelect: () => undefined },
    ];
    const combined = menuGroups(folded, regular);
    expect(combined.map((item) => (item === "separator" ? "---" : item.key))).toEqual([
      "folded-inspector",
      "folded-terminal",
      "folded-browser",
      "---",
      "fork",
      "delete",
    ]);
    const keys = combined.filter((item) => item !== "separator").map((item) => item.key);
    expect(new Set(keys).size).toBe(keys.length);
  });

  it("reads only string ids from the host", () => {
    expect(parseNativeRowPopupFolded(["browser", 3, "", "terminal"])).toEqual(["browser", "terminal"]);
    expect(parseNativeRowPopupFolded(undefined)).toEqual([]);
  });
});
