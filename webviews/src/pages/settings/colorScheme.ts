import { useSyncExternalStore } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { useSettingsSelector } from "./context";
import type { SettingsState } from "./store";

const darkQuery = "(prefers-color-scheme: dark)";
function subscribeScheme(onChange: () => void): () => void {
  const query = window.matchMedia?.(darkQuery);
  if (!query) return () => {};
  let attached = false;
  let lastMatches = query.matches;
  const handleChange = () => {
    lastMatches = query.matches;
    onChange();
  };
  const attach = () => {
    if (attached) return;
    attached = true;
    query.addEventListener("change", handleChange);
  };
  const detach = () => {
    if (!attached) return;
    attached = false;
    query.removeEventListener("change", handleChange);
  };
  if (!isPageHidden()) attach();
  const stopVisibility = onPageVisibilityChange((hidden) => {
    if (hidden) {
      detach();
    } else {
      attach();
      if (query.matches !== lastMatches) {
        lastMatches = query.matches;
        onChange();
      }
    }
  });
  return () => {
    stopVisibility();
    detach();
  };
}
const readScheme = (): "dark" | "light" => (window.matchMedia?.(darkQuery).matches ? "dark" : "light");

/** The host's light or dark alone: a row that reads it renders when it changes, not on every store change. */
const hostScheme = (state: SettingsState) => state.host?.theme?.system_scheme;

/** The Mac's light or dark, live: the side of a light/dark theme pair in effect. The host sends it
 * (`theme.system_scheme`); the page's own prefers-color-scheme is its window's, which a light or
 * dark App Theme sets, so it is only the fallback before the host answers. */
export function useColorScheme(): "dark" | "light" {
  const page = useSyncExternalStore(subscribeScheme, readScheme, (): "dark" | "light" => "dark");
  return useSettingsSelector(hostScheme) ?? page;
}

/** This page's window's light or dark (its prefers-color-scheme), the side a window's Light & Dark
 * background draws: a window's appearance follows the App Theme, not only the Mac. */
export function useWindowColorScheme(): "dark" | "light" {
  return useSyncExternalStore(subscribeScheme, readScheme, (): "dark" | "light" => "dark");
}
