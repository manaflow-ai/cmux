import type { ContextMenuItem } from "../../../ui/ContextMenu";
import type { ChatMenuItem } from "./chatHeaderToolsModel";
import { boundedNativeText, type NativeRowMenuItem } from "./nativeRowTools";

export interface NativeMenuBinding {
  items: NativeRowMenuItem[];
  invoke(id: string): void;
}

/** Native fields are at most 64 graphemes and 256 UTF-8 bytes, including combining marks. */
export function nativeMenuText(text: string): string {
  return boundedNativeText(text);
}

function validId(id: string): boolean {
  return !!id && nativeMenuText(id) === id;
}

/** Publish a complete menu or retain its DOM fallback; never silently lose overflowed rows. */
export function nativeChatMenu(rows: readonly ChatMenuItem[]): NativeMenuBinding | undefined {
  const callbacks = new Map<string, () => void>();
  const items: NativeRowMenuItem[] = [];
  let separatorBefore = false;
  let count = 0;
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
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
    };
    if (row.destructive) item.role = "destructive";
    if (separatorBefore) item.separatorBefore = true;
    separatorBefore = false;
    if (row.children) {
      const childrenLen = row.children.length;
      if (childrenLen > 32 || (count += childrenLen) > 256) return;
      const children: NativeRowMenuItem[] = [];
      for (let j = 0; j < childrenLen; j += 1) {
        const child = row.children[j]!;
        const childId = `${id}/${child.key}`;
        if (!validId(childId)) return;
        const enabled = !row.disabled && child.disabled !== true;
        if (enabled) callbacks.set(childId, child.onSelect);
        const childItem: NativeRowMenuItem = {
          id: childId,
          label: nativeMenuText(child.label),
          enabled,
        };
        // A row that is on or off on its own (Auto, Wrap lines) draws its check natively too.
        if (child.on !== undefined) childItem.checked = child.on;
        if (child.separatorBefore) childItem.separatorBefore = true;
        children.push(childItem);
      }
      item.children = children;
    } else if (!row.disabled && row.onSelect) {
      const onSelect = row.onSelect;
      callbacks.set(id, () => onSelect());
    }
    items.push(item);
  }
  return { items, invoke: (id) => callbacks.get(id)?.() };
}

/** Both native and DOM customization use the same onSelect callbacks and enabled state. */
export function nativeCustomizeMenu(rows: readonly ContextMenuItem[]): NativeMenuBinding {
  const callbacks = new Map<string, () => void>();
  const len = Math.min(rows.length, 32);
  const items: NativeRowMenuItem[] = [];
  for (let i = 0; i < len; i += 1) {
    const row = rows[i]!;
    const id = `context:${row.id}`;
    if (!row.disabled) callbacks.set(id, row.onSelect);
    const item: NativeRowMenuItem = {
      id,
      label: nativeMenuText(typeof row.label === "string" ? row.label : (row.ariaLabel ?? "")),
      enabled: !row.disabled,
    };
    if (row.checked !== undefined) item.checked = row.checked;
    if (row.destructive) item.role = "destructive";
    if (row.separatorBefore) item.separatorBefore = true;
    items.push(item);
  }
  return { items, invoke: (id) => callbacks.get(id)?.() };
}
