// The recently closed tabs, screens and workspaces the host pushes (`recentlyClosed`,
// CmuxNextAgentPane AgentPaneClosedItem; cx-d0d.60): History's closed entries, newest first. A
// module store like deviceChats.ts, so a push that arrives before the New Tab screen mounts is
// kept; the screen reads it with `useRecentlyClosed`.
import { useSyncExternalStore } from "react";

export type ClosedItem = {
  id: string;
  kind: "terminal" | "browser" | "agent" | "screen" | "workspace";
  title: string;
  detail?: string;
  closedAt: number;
  icon?: string;
  /// False while its machine is not connected: drawn dimmed, not clickable.
  available: boolean;
};

let items: ClosedItem[] = [];
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;

function notifyListeners(): void {
  if (listeners.size === 0) return;
  if (listenersSnapshot === null) {
    listenersSnapshot = Array.from(listeners);
  }
  const snapshot = listenersSnapshot;
  for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
}

function isClosedKind(value: unknown): value is ClosedItem["kind"] {
  return (
    value === "terminal" || value === "browser" || value === "agent" || value === "screen" || value === "workspace"
  );
}

/// Replaces the list from a host push; anything malformed is dropped.
export function setRecentlyClosed(value: unknown): void {
  const next: ClosedItem[] = [];
  if (Array.isArray(value)) {
    for (let i = 0; i < value.length; i += 1) {
      const item = value[i] as Partial<ClosedItem> | null;
      if (!item || typeof item.id !== "string" || typeof item.title !== "string") continue;
      if (!isClosedKind(item.kind)) continue;
      const parsed: ClosedItem = {
        id: item.id,
        kind: item.kind,
        title: item.title,
        closedAt: typeof item.closedAt === "number" ? item.closedAt : 0,
        available: item.available !== false,
      };
      if (typeof item.detail === "string" && item.detail) parsed.detail = item.detail;
      if (typeof item.icon === "string" && item.icon) parsed.icon = item.icon;
      next.push(parsed);
    }
  }
  items = next;
  notifyListeners();
}

export function recentlyClosed(): ClosedItem[] {
  return items;
}

function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    listeners.delete(listener);
    listenersSnapshot = null;
  };
}

export function useRecentlyClosed(): ClosedItem[] {
  return useSyncExternalStore(subscribe, recentlyClosed, recentlyClosed);
}
