// The color scheme the page paints in: the host theme's (`window.cmuxTheme`, WebTheme.swift: a
// custom Ghostty theme decides it, not the system), else the system's. Media pick their light or
// dark file by it. An external store, read with useSyncExternalStore (no effects).
import { DARK_SCHEME_QUERY, matchesMedia, onMediaQueryChange } from "../../ui/mediaQuery";
import { onCmuxThemeChange } from "../../ui/themeEvent";

type ThemeWindow = Window & { cmuxTheme?: { current?: { colorScheme?: string } | null } };

function read(): "light" | "dark" {
  const win = globalThis.window as ThemeWindow | undefined;
  const host = win?.cmuxTheme?.current?.colorScheme;
  if (host === "light" || host === "dark") return host;
  return win && matchesMedia(DARK_SCHEME_QUERY, win) ? "dark" : "light";
}

export function subscribeColorScheme(listener: () => void): () => void {
  const win = globalThis.window;
  if (!win) return () => undefined;
  const stopTheme = onCmuxThemeChange(listener, win);
  const stopMedia = onMediaQueryChange(DARK_SCHEME_QUERY, listener, win);
  return () => {
    stopTheme();
    stopMedia();
  };
}

export const getColorScheme = read;
