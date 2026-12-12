// appearance.statusIndicator.style (Settings > Loading Indicator > Indicator style) on the pages. The app
// writes it on `<html>` as `data-status-indicator-style` with the rest of the theme (WebTheme's script,
// agent-session/shared/theme.ts `applyAgentTheme`), and resends it when the setting changes. `Spinner`
// reads it here, so every running mark on every page (sidebar, chat status, composer, transcript)
// follows the one setting and redraws the moment it changes, without a reload.
import { useSyncExternalStore } from "react";

/** CmuxNextDesign `StatusIndicatorStyle`, raw values. `arc` is the default and the drawing before the setting existed. */
export type StatusIndicatorStyle = "arc" | "native" | "dot" | "braille" | "none";

export const STATUS_INDICATOR_STYLES: readonly StatusIndicatorStyle[] = ["arc", "native", "dot", "braille", "none"];

export const STATUS_INDICATOR_STYLE_ATTRIBUTE = "data-status-indicator-style";

/** The root's style; an absent or unknown value is the default arc, so a page without the theme draws as before. */
export function readStatusIndicatorStyle(root: Element | null | undefined): StatusIndicatorStyle {
  const value = root?.getAttribute(STATUS_INDICATOR_STYLE_ATTRIBUTE);
  return (STATUS_INDICATOR_STYLES as readonly string[]).includes(value ?? "") ? (value as StatusIndicatorStyle) : "arc";
}

const documentRoot = () => (typeof document === "undefined" ? null : document.documentElement);

const getSnapshot = () => readStatusIndicatorStyle(documentRoot());

// One observer for the page however many spinners draw, made with the first subscriber and dropped with the last.
const listeners = new Set<() => void>();
let observer: MutationObserver | null = null;

function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  const root = documentRoot();
  if (!observer && root && typeof MutationObserver !== "undefined") {
    observer = new MutationObserver(() => {
      for (const notify of listeners) notify();
    });
    observer.observe(root, { attributes: true, attributeFilter: [STATUS_INDICATOR_STYLE_ATTRIBUTE] });
  }
  return () => {
    listeners.delete(listener);
    if (listeners.size === 0) {
      observer?.disconnect();
      observer = null;
    }
  };
}

/** The page's loading indicator style, live. */
export function useStatusIndicatorStyle(): StatusIndicatorStyle {
  return useSyncExternalStore(subscribe, getSnapshot, getSnapshot);
}
