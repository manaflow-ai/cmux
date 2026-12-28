// Shared per-Window hub for `cmux-theme` events (WebTheme.swift `cmuxTheme.apply`). Consolidates
// every <Slot>, useDecoration, useShellCardHeaderHeight, colorScheme, backdrop, adaptiveSelection,
// findPaint, glass lens, and page listener onto one window listener per Window (0->1 attach, 1->0
// detach) with error-isolated dispatch and per-subscription identity.

/** The event the host dispatches on the page's window after it updates theme variables or slots. */
export const CMUX_THEME_EVENT = "cmux-theme";

type ListenerEntry = { fn: () => void };

type ThemeHub = {
  entries: Set<ListenerEntry>;
  dispatch: () => void;
};

const themeHubs = new WeakMap<Window, ThemeHub>();

/** Calls `listener` on every `cmux-theme` event on `view`; returns an idempotent unsubscribe. */
export function onCmuxThemeChange(listener: () => void, view?: Window | null): () => void {
  const win = view === undefined ? (typeof window === "undefined" ? null : window) : view;
  if (!win || typeof win.addEventListener !== "function") return () => {};
  let hub = themeHubs.get(win);
  if (!hub) {
    const entries = new Set<ListenerEntry>();
    const dispatch = () => {
      for (const entry of Array.from(entries)) {
        if (!entries.has(entry)) continue;
        try {
          entry.fn();
        } catch (error) {
          console.error("[themeEvent] cmux-theme listener failed:", error);
        }
      }
    };
    hub = { entries, dispatch };
    themeHubs.set(win, hub);
    win.addEventListener(CMUX_THEME_EVENT, dispatch);
  }
  const current = hub;
  const entry: ListenerEntry = { fn: listener };
  current.entries.add(entry);
  let active = true;
  return () => {
    if (!active) return;
    active = false;
    current.entries.delete(entry);
    if (current.entries.size === 0 && themeHubs.get(win) === current) {
      themeHubs.delete(win);
      win.removeEventListener?.(CMUX_THEME_EVENT, current.dispatch);
    }
  };
}
