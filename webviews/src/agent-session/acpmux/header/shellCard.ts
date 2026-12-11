import { useSyncExternalStore } from "react";

type HostThemeWindow = Window & {
  cmuxTheme?: {
    current?: {
      variables?: Record<string, unknown>;
    } | null;
  };
};

function readShellCardHeaderHeight(): number {
  if (typeof window === "undefined") return 0;
  const raw = (window as HostThemeWindow).cmuxTheme?.current?.variables?.["--cmux-card-header-height"];
  if (typeof raw !== "string") return 0;
  const parsed = Number.parseFloat(raw);
  return Number.isFinite(parsed) && parsed > 0 ? parsed : 0;
}

function subscribe(onChange: () => void): () => void {
  if (typeof window === "undefined") return () => {};
  window.addEventListener("cmux-theme", onChange);
  return () => window.removeEventListener("cmux-theme", onChange);
}

/**
 * Pixel height of the Shell / Connected Tab Sheet in-card header (`WebTheme.swift` sets
 * `--cmux-card-header-height` only while `CornerFlush.isShellActive`); 0 in Flat or outside the app.
 */
export function useShellCardHeaderHeight(): number {
  return useSyncExternalStore(subscribe, readShellCardHeaderHeight, () => 0);
}
