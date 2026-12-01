import type { ContextMenuItem } from "../../../ui/ContextMenu";
import type { ChatMenuItem, ChatMenuChild } from "./chatHeaderToolsModel";
import { boundedNativeText, type NativeRowMenuItem } from "./nativeRowTools";

export interface NativeMenuBinding {
  items: NativeRowMenuItem[];
  invoke(id: string): void;
}

/** Native fields are at most 64 graphemes and 256 UTF-8 bytes, including combining marks. */
export function nativeMenuText(text: string): string {
  return boundedNativeText(text);
}

/** Publish a complete menu or retain its DOM fallback; never silently lose overflowed rows. */
export function nativeChatMenu(rows: readonly ChatMenuItem[]): NativeMenuBinding | undefined {
  const callbacks = new Map<string, () => void>();
  const items: NativeRowMenuItem[] = [];
  let separatorBefore = false;
  let count = 0;
  const validId = (id: string) => !!id && nativeMenuText(id) === id;
  for (const row of rows) {
    if (row === "separator") {
      separatorBefore = items.length > 0;
      continue;
    }
    if (items.length >= 32 || ++count > 256 || !validId(row.key)) return;
    const id = row.key;
    const item: NativeRowMenuItem = {
      id,
      label: nativeMenuText(row.label),
      enabled: row.disabled !== true,
      ...(row.destructive ? { role: "destructive" } : {}),
      ...(separatorBefore ? { separatorBefore: true } : {}),
    };
    separatorBefore = false;
    if (row.children) {
      // The native menu is one submenu deep: a row's own submenu (the Folder submenu's Open In ▸)
      // lists in its place, each row named with it ("Open In Cursor").
      const children = row.children.flatMap((child): ChatMenuChild[] =>
        child.children
          ? child.children.map((inner) => ({
              ...inner,
              label: `${child.label} ${inner.label}`,
              disabled: child.disabled || inner.disabled,
            }))
          : [child],
      );
      if (children.length > 32 || (count += children.length) > 256) return;
      if (children.some((child) => !validId(`${id}/${child.key}`))) return;
      item.children = children.map((child) => {
        const childId = `${id}/${child.key}`;
        if (!row.disabled && child.disabled !== true) callbacks.set(childId, child.onSelect);
        return {
          id: childId,
          label: nativeMenuText(child.label),
          enabled: !row.disabled && child.disabled !== true,
          // A row that is on or off on its own (Auto, Wrap lines) draws its check natively too.
          ...(child.on !== undefined ? { checked: child.on } : {}),
          ...(child.separatorBefore ? { separatorBefore: true } : {}),
        };
      });
    } else if (!row.disabled && row.onSelect) {
      callbacks.set(id, () => row.onSelect?.());
    }
    items.push(item);
  }
  return { items, invoke: (id) => callbacks.get(id)?.() };
}

/** Both native and DOM customization use the same onSelect callbacks and enabled state. */
export function nativeCustomizeMenu(rows: readonly ContextMenuItem[]): NativeMenuBinding {
  const callbacks = new Map<string, () => void>();
  const items = rows.slice(0, 32).map((row): NativeRowMenuItem => {
    const id = `context:${row.id}`;
    if (!row.disabled) callbacks.set(id, row.onSelect);
    return {
      id,
      label: nativeMenuText(typeof row.label === "string" ? row.label : (row.ariaLabel ?? "")),
      enabled: !row.disabled,
      ...(row.checked !== undefined ? { checked: row.checked } : {}),
      ...(row.destructive ? { role: "destructive" } : {}),
      ...(row.separatorBefore ? { separatorBefore: true } : {}),
    };
  });
  return { items, invoke: (id) => callbacks.get(id)?.() };
}
