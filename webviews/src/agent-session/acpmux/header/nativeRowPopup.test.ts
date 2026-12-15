import { afterEach, describe, expect, it, mock } from "bun:test";
import {
  closeNativeRowPopup,
  nativeRowPopupSnapshot,
  receiveNativeRowPopup,
  resetNativeRowPopupForTests,
} from "./nativeRowPopup";
import { nativeRowPopupAnchor } from "./useNativeRowPopup";
import type { RowToolBinding } from "./nativeRowTools";

// Leo 2026-12-09: "can you have the swift buttons then the display is in react? the popover/react?"
const menuTool: RowToolBinding = {
  tool: {
    id: "chat-menu",
    symbol: "ellipsis",
    label: "More",
    enabled: true,
    toggled: false,
    menu: [{ id: "fork", label: "Fork", enabled: true }],
  },
};
const plainTool: RowToolBinding = {
  tool: { id: "terminal", symbol: "terminal", label: "Terminal", enabled: true, toggled: false },
};
const bindings = () => [menuTool, plainTool];
const rect = { x: 300, y: -30, width: 24, height: 24 };

afterEach(() => resetNativeRowPopupForTests());

describe("native row popups", () => {
  it("opens the page's popup at the button for a tool with a click menu", () => {
    const callNative = mock(() => Promise.resolve());
    expect(receiveNativeRowPopup({ id: "chat-menu", popup: rect }, bindings, callNative)).toBe(true);
    expect(nativeRowPopupSnapshot()).toMatchObject({ id: "chat-menu", rect, menu: menuTool.tool.menu });
    expect(callNative).not.toHaveBeenCalled();
  });

  it("leaves a plain press and a menu row to the old dispatch", () => {
    expect(receiveNativeRowPopup({ id: "terminal" }, bindings)).toBe(false);
    expect(receiveNativeRowPopup({ id: "chat-menu", menuItemId: "fork" }, bindings)).toBe(false);
    expect(receiveNativeRowPopup({ id: "terminal", popup: rect }, bindings)).toBe(true);
    expect(nativeRowPopupSnapshot()).toBeNull();
  });

  it("tells the host why it closed, except when the host closed it", () => {
    const callNative = mock(() => Promise.resolve());
    receiveNativeRowPopup({ id: "chat-menu", popup: rect }, bindings, callNative);
    closeNativeRowPopup("escape");
    expect(callNative).toHaveBeenCalledWith("pane.tabRowTools.popupClosed", { id: "chat-menu", reason: "escape" });
    receiveNativeRowPopup({ id: "chat-menu", popup: rect }, bindings, callNative);
    receiveNativeRowPopup({ id: "chat-menu", popup: null }, bindings, callNative);
    expect(nativeRowPopupSnapshot()).toBeNull();
    expect(callNative).toHaveBeenCalledTimes(1);
  });

  it("anchors at the button's bottom edge, inside the page, so Base UI never hides it", () => {
    const box = nativeRowPopupAnchor(rect).getBoundingClientRect();
    expect(box.top).toBe(0);
    expect(box.height).toBeGreaterThanOrEqual(1);
    expect(box.left).toBe(300);
    expect(box.width).toBe(24);
    const below = nativeRowPopupAnchor({ x: 0, y: 40, width: 24, height: 24 }).getBoundingClientRect();
    expect(below.top).toBe(63);
  });
});
