import { useEffect, useRef, useSyncExternalStore, type ReactNode } from "react";
import { Menu, MenuCheckboxItem, MenuItem, MenuPopup, MenuSeparator, Submenu } from "../../../ui/Menu";
import {
  closeNativeRowPopup,
  nativeRowPopupSnapshot,
  subscribeNativeRowPopup,
  type NativeRowPopupRect,
  type NativeRowPopupRequest,
} from "./nativeRowPopup";
import { dispatchNativeRowTool, type NativeRowMenuItem } from "./nativeRowTools";

/// The popup a native tab-row button opened (nativeRowPopup.ts), or null.
export function useNativeRowPopup(): NativeRowPopupRequest | null {
  return useSyncExternalStore(subscribeNativeRowPopup, nativeRowPopupSnapshot, nativeRowPopupSnapshot);
}

/// What the popup is placed against: the host button's bottom edge, one CSS pixel tall and kept inside the page. The
/// button sits on the Swift tab strip above this web view, so its own frame is above the page's top, and Base UI hides
/// a popup whose anchor is fully clipped (ui.css `.ui-positioner[data-anchor-hidden]`). Opening below the bottom edge
/// is where a popup under the button opens anyway, so the place is the same.
export function nativeRowPopupAnchor(rect: NativeRowPopupRect) {
  const bottom = rect.y + rect.height;
  const top = Math.max(0, bottom - 1);
  const height = Math.max(1, bottom - top);
  // A plain rect: what Floating UI reads of a virtual element (a DOMRect needs a DOM).
  const box = {
    x: rect.x,
    y: top,
    left: rect.x,
    top,
    width: rect.width,
    height,
    right: rect.x + rect.width,
    bottom: top + height,
  };
  return { getBoundingClientRect: () => ({ ...box, toJSON: () => box }) as DOMRect };
}

/// Closes the popup as the host must hear it: Escape gives the keyboard back to the button; a pick or a press outside
/// leaves it where it lands. Clicking anywhere outside this web view (native chrome, another pane) blurs it and closes.
export function useNativeRowPopupClose(request: NativeRowPopupRequest | null | undefined): (picked?: boolean) => void {
  const escaped = useRef(false);
  useEffect(() => {
    if (!request) return;
    escaped.current = false;
    const onKey = (event: KeyboardEvent) => {
      if (event.key === "Escape") escaped.current = true;
    };
    const onBlur = () => closeNativeRowPopup("outside");
    window.addEventListener("keydown", onKey, true);
    window.addEventListener("blur", onBlur);
    return () => {
      window.removeEventListener("keydown", onKey, true);
      window.removeEventListener("blur", onBlur);
    };
  }, [request]);
  return (picked = false) => closeNativeRowPopup(escaped.current ? "escape" : picked ? "pick" : "outside");
}

/// A native button's rows as this page's own menu, for a button that has no richer React popover (Needs You's
/// list): the rows and runs are the ones the host's menu had (`dispatchNativeRowTool`), drawn with the page's Menu.
export function NativeRowMenuPopup({ request }: { request: NativeRowPopupRequest }) {
  const close = useNativeRowPopupClose(request);
  const pick = (item: NativeRowMenuItem) => {
    if (item.url) window.open(item.url, "_blank", "noopener");
    dispatchNativeRowTool({ id: request.id, menuItemId: item.id }, request.bindings());
  };
  return (
    <Menu open onOpenChange={(open) => !open && close()}>
      <MenuPopup
        key={request.seq}
        className="acpmux-chat-menu-popover"
        side="bottom"
        align="end"
        anchor={nativeRowPopupAnchor(request.rect)}
        finalFocus={false}
      >
        {nativeRows(request.menu, pick)}
      </MenuPopup>
    </Menu>
  );
}

function nativeRows(items: readonly NativeRowMenuItem[], pick: (item: NativeRowMenuItem) => void): ReactNode[] {
  const nodes: ReactNode[] = [];
  items.forEach((item, index) => {
    if (item.separatorBefore && index > 0) nodes.push(<MenuSeparator key={`separator-${item.id}`} />);
    if (item.children?.length) {
      nodes.push(
        <Submenu
          key={item.id}
          className="acpmux-chat-menu-item"
          popupClassName="acpmux-chat-menu-popover"
          disabled={!item.enabled}
          label={<span className="acpmux-chat-menu-label">{item.label}</span>}
        >
          {nativeRows(item.children, pick)}
        </Submenu>,
      );
      return;
    }
    if (item.checked !== undefined) {
      nodes.push(
        <MenuCheckboxItem
          key={item.id}
          className="acpmux-chat-menu-item"
          disabled={!item.enabled}
          checked={item.checked}
          onCheckedChange={() => pick(item)}
        >
          <span className="acpmux-chat-menu-label">{item.label}</span>
        </MenuCheckboxItem>,
      );
      return;
    }
    nodes.push(
      <MenuItem
        key={item.id}
        className={
          item.role === "destructive" ? "acpmux-chat-menu-item ui-menu-item-destructive" : "acpmux-chat-menu-item"
        }
        disabled={!item.enabled}
        onSelect={() => pick(item)}
      >
        <span className="acpmux-chat-menu-label">{item.label}</span>
      </MenuItem>,
    );
  });
  return nodes;
}
