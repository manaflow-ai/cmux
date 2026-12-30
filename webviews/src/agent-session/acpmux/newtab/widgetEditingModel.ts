// The New Tab widget grid's edit mode (Apple's: Edit Widgets, then the tiles jiggle, each with its
// minus badge, a size menu and a drag to arrange; Done or Escape ends it). Restored from the page's
// earlier edit mode (4f3b29a4073c^ widgetEditingModel.ts and WidgetEditing.tsx's movedCell and
// droppedCell); the layout itself is the daemon's (`apps.widgets.layout.edit`), never the page's.
import { useEffect, useState } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

/// `order` with `id` moved `by` places (-1 earlier, 1 later), clamped to the grid.
export function movedCell(order: readonly string[], id: string, by: number): string[] {
  const from = order.indexOf(id);
  if (from < 0) return order.slice();
  const next: string[] = [];
  for (let i = 0; i < order.length; i += 1) {
    const item = order[i]!;
    if (item !== id) next.push(item);
  }
  next.splice(Math.max(0, Math.min(order.length - 1, from + by)), 0, id);
  return next;
}

/// `order` with `id` dropped before `target` (or after it, `after`).
export function droppedCell(order: readonly string[], id: string, target: string, after: boolean): string[] {
  if (id === target || order.indexOf(id) < 0) return order.slice();
  const next: string[] = [];
  let targetIndex = -1;
  for (let i = 0; i < order.length; i += 1) {
    const item = order[i]!;
    if (item === id) continue;
    if (targetIndex < 0 && item === target) targetIndex = next.length;
    next.push(item);
  }
  next.splice(targetIndex + (after ? 1 : 0), 0, id);
  return next;
}

function sameOrder(a: readonly string[], b: readonly string[]): boolean {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    if (a[i] !== b[i]) return false;
  }
  return true;
}

/// The daemon's `move {instance, before?}` that turns `order` into `next` for the tile that moved:
/// it goes before the tile after it in `next` (the end when it is last). Undefined when nothing moved.
export function moveEdit(
  order: readonly string[],
  next: readonly string[],
  id: string,
): { op: "move"; instance: string; before?: string } | undefined {
  if (sameOrder(order, next)) return undefined;
  const before = next[next.indexOf(id) + 1];
  return before ? { op: "move", instance: id, before } : { op: "move", instance: id };
}

/// Whether the grid is in edit mode; Escape ends it unless a menu, list or sheet takes it first.
/// Hibernates the document keydown listener while hidden.
export function useWidgetEditing(initial = false) {
  const [editing, setEditing] = useState(initial);
  useEffect(() => {
    if (!editing) return;
    const listener = (event: globalThis.KeyboardEvent) => {
      if (event.key !== "Escape" || event.defaultPrevented || event.isComposing || event.keyCode === 229) return;
      if (event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return;
      // An open menu, list or sheet takes its own Escape first.
      if (document.querySelector('[role="menu"], [role="listbox"], [role="dialog"], .ui-popup')) return;
      event.preventDefault();
      setEditing(false);
    };
    let attached = false;
    const attach = () => {
      if (attached) return;
      attached = true;
      // ui-allow: Escape ends the edit mode wherever focus is on the page, as Done does.
      document.addEventListener("keydown", listener);
    };
    const detach = () => {
      if (!attached) return;
      attached = false;
      document.removeEventListener("keydown", listener);
    };
    if (!isPageHidden()) attach();
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) detach();
      else attach();
    });
    return () => {
      stopVisibility();
      detach();
    };
  }, [editing]);
  return { editing, setEditing };
}
export type WidgetEditing = ReturnType<typeof useWidgetEditing>;
