// The top of the page a portaled popup must keep clear of: the pane's native tab row draws over it
// while a chat's header tools sit in that row (acpmux header/tabRow.ts). A menu that reached into it
// opened under the tabs with its top cut off (Leo 2026-10-25: "why is the top part cut off? ... it's
// cut off because there's some stuff at the top right"). Find in Chat's bar is the top layer of its
// pane too: while it shows, tooltips and hover cards flip or shift below it instead of drawing over it
// (Leo 2026-11-07: "we don't want it to be coverable by other sorts of things. Like, for example,
// these hover previews").
import { useMemo, useSyncExternalStore } from "react";

/// Base UI's own `collisionPadding`, kept on every other edge.
const EDGE = 5;

let insetTop = 0;
const sources = new Map<string, number>();
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;

function notifyListeners(): void {
  if (listeners.size === 0) return;
  if (listeners.size === 1) {
    listeners.values().next().value!();
    return;
  }
  if (listenersSnapshot === null) listenersSnapshot = Array.from(listeners);
  const snapshot = listenersSnapshot;
  for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
}

/// The height, in CSS pixels, that `source` (the tab row, the find bar) covers at the page's top; 0
/// when it covers nothing. Popups keep below the deepest one.
export function setPopupInsetTop(height: number, source = "tabRow"): void {
  const value = Number.isFinite(height) && height > 0 ? height : 0;
  if (value) sources.set(source, value);
  else sources.delete(source);
  let next = 0;
  for (const h of sources.values()) if (h > next) next = h;
  if (next === insetTop) return;
  insetTop = next;
  notifyListeners();
}

const read = () => insetTop;

/// Calls `listener` whenever what covers the page's top changes; returns the unsubscriber.
export function onPopupInsetChange(listener: () => void): () => void {
  return subscribe(listener);
}

/// What `source` alone covers now (0 when it covers nothing): a renderer that already keeps clear of
/// the others its own way reads one source (titleTooltips.ts and Find's bar).
export function popupInsetOf(source: string): number {
  return sources.get(source) ?? 0;
}
const subscribe = (listener: () => void) => {
  listeners.add(listener);
  if (listenersSnapshot !== null) listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
};

/// Base UI's `collisionPadding` for a portaled popup: its default on every edge, past the inset at the top.
export function usePopupPadding(): { top: number; right: number; bottom: number; left: number } {
  const top = useSyncExternalStore(subscribe, read, read);
  return useMemo(() => ({ top: top + EDGE, right: EDGE, bottom: EDGE, left: EDGE }), [top]);
}
