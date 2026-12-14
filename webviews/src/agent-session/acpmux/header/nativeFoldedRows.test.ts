import { describe, expect, it } from "bun:test";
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
  tool("terminal", "terminal", "Terminal"),
  tool("browser", "globe", "Browser"),
  tool("needsYou", "tray", "Needs you", { menu: [{ id: "ask-1", label: "Allow edit?", enabled: true }] }),
  tool("chat-menu", "ellipsis", "More", { menu: [{ id: "fork", label: "Fork", enabled: true }] }),
];

describe("native folded rows", () => {
  it("lists the folded buttons in row order with their icon and label, and runs them as a press", () => {
    ran.length = 0;
    const rows = nativeFoldedRows(["inspector", "terminal", "browser"], bindings);
    expect(rows.map((row) => row !== "separator" && [row.label, row.icon])).toEqual([
      ["Session Info", "view.list.short"],
      ["Terminal", "terminal"],
      ["Browser", "browser"],
    ]);
    for (const row of rows) if (row !== "separator") row.onSelect?.();
    expect(ran).toEqual(["inspector", "terminal", "browser"]);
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

  it("reads only string ids from the host", () => {
    expect(parseNativeRowPopupFolded(["browser", 3, "", "terminal"])).toEqual(["browser", "terminal"]);
    expect(parseNativeRowPopupFolded(undefined)).toEqual([]);
  });
});
