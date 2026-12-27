// The color scheme the page paints in: the host theme's (`window.cmuxTheme`, WebTheme.swift: a
// custom Ghostty theme decides it, not the system), else the system's. Media pick their light or
// dark file by it. An external store, read with useSyncExternalStore (no effects).
import { getMediaQuery, matchesMedia } from "../../ui/mediaQuery";

const DARK_SCHEME_QUERY = "(prefers-color-scheme: dark)";
type ThemeWindow = Window & { cmuxTheme?: { current?: { colorScheme?: string } | null } };

const listeners = new Set<() => void>();
let attachedWindow: Window | null = null;
let attachedMedia: MediaQueryList | undefined;
const notify = () => {
  for (const listener of listeners) listener();
};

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
  if (!attachedWindow) {
    attachedWindow = win;
    attachedMedia = getMediaQuery(DARK_SCHEME_QUERY, win);
    attachedWindow.addEventListener("cmux-theme", notify);
    attachedMedia?.addEventListener?.("change", notify);
  }
  return () => {
    listeners.delete(listener);
    if (listeners.size === 0 && attachedWindow) {
      attachedWindow.removeEventListener("cmux-theme", notify);
      attachedMedia?.removeEventListener?.("change", notify);
      attachedWindow = null;
      attachedMedia = undefined;
    }
  };
}

export const getColorScheme = read;
