import type { ReactNode } from "react";
import {
  Menu,
  MenuAnchorTrigger,
  MenuCheckboxItem,
  MenuItem,
  MenuPopup,
  MenuSeparator,
  Submenu,
} from "../../../ui/Menu";
import type { NativeRowPopupRequest } from "./nativeRowPopup";
import { dispatchNativeRowTool, type NativeRowMenuItem } from "./nativeRowTools";
import { nativeRowPopupAnchor, useNativeRowPopupClose } from "./useNativeRowPopup";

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
      {/* No web button opens it: its submenus need a trigger in the menu's tree (ui/Menu.tsx). */}
      <MenuAnchorTrigger />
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
    if (item.hidden) return;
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
