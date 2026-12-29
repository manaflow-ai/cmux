// The color scheme the page paints in: the host theme's (`window.cmuxTheme`, WebTheme.swift: a
// custom Ghostty theme decides it, not the system), else the system's. Media pick their light or
// dark file by it. An external store, read with useSyncExternalStore (no effects).
import { getMediaQuery, matchesMedia } from "../../ui/mediaQuery";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

const DARK_SCHEME_QUERY = "(prefers-color-scheme: dark)";
type ThemeWindow = Window & { cmuxTheme?: { current?: { colorScheme?: string } | null } };

const listeners = new Set<() => void>();
let watchedWindow: Window | null = null;
let attachedWindow: Window | null = null;
let attachedMedia: MediaQueryList | undefined;
let unsubscribeVisibility: (() => void) | undefined;
const notify = () => {
  for (const listener of listeners) listener();
};

function attachListeners(win: Window): void {
  if (attachedWindow) return;
  attachedWindow = win;
  attachedMedia = getMediaQuery(DARK_SCHEME_QUERY, win);
  attachedWindow.addEventListener("cmux-theme", notify);
  attachedMedia?.addEventListener?.("change", notify);
}

function detachListeners(): void {
  if (!attachedWindow) return;
  attachedWindow.removeEventListener("cmux-theme", notify);
  attachedMedia?.removeEventListener?.("change", notify);
  attachedWindow = null;
  attachedMedia = undefined;
}

function read(): "light" | "dark" {
  const win = globalThis.window as ThemeWindow | undefined;
  const host = win?.cmuxTheme?.current?.colorScheme;
  if (host === "light" || host === "dark") return host;
  return win && matchesMedia(DARK_SCHEME_QUERY, win) ? "dark" : "light";
}

export function subscribeColorScheme(listener: () => void): () => void {
  const win = globalThis.window;
  if (!win) return () => undefined;
  listeners.add(listener);
  if (!watchedWindow) {
    watchedWindow = win;
    const doc = win.document;
    if (!isPageHidden(doc)) attachListeners(win);
    unsubscribeVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) detachListeners();
      else if (listeners.size > 0 && watchedWindow) {
        attachListeners(watchedWindow);
        notify();
      }
    }, doc);
  }
  return () => {
    listeners.delete(listener);
    if (listeners.size === 0) {
      unsubscribeVisibility?.();
      unsubscribeVisibility = undefined;
      detachListeners();
      watchedWindow = null;
    }
  };
}

export const getColorScheme = read;
