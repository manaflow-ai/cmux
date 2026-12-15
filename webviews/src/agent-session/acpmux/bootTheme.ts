// The pane's theme from the document's first script, so its first frame is drawn in it. Leo, 2026-12-09:
// "opening new tab under load i see unthemed empty compoer for a brief second / opening new workspaces it
// shifts the composer a little bit and flickers and there's the same unthemed flicker".
//
// The host's document-start script (AgentPanePageHost `initialDocumentScript`) sets BOOT_AGENT_THEME_GLOBAL to
// the pane's theme values, the `agent` part of the `theme` page event. Before, those came only with that event,
// which the page gets once pane.js ran and subscribed: the composer's first frames drew on the stylesheet's
// fallbacks, and under load for a second or more. The event still comes and wins (pageHost.ts `theme`).
import type { AgentSessionTheme } from "../shared/types";
import { agentThemeColors } from "../shared/themeVariables";

/// The global the host's document-start script sets (AgentPanePageHost.swift `bootThemeScript`).
export const BOOT_AGENT_THEME_GLOBAL = "__cmuxAgentTheme";

/// The theme the host set at document start, or undefined: none set, or not an object.
export function bootAgentTheme(win: Window = window): Partial<AgentSessionTheme> | undefined {
  const value = (win as unknown as Record<string, unknown>)[BOOT_AGENT_THEME_GLOBAL];
  return value && typeof value === "object" && !Array.isArray(value)
    ? (value as Partial<AgentSessionTheme>)
    : undefined;
}

/// Sets the theme's light or dark and its `--agent-*` colors on the root, as `applyAgentTheme` does for
/// them, with no more imports than the variable table: the New Tab boot script runs this at HTML parse.
export function applyBootThemeColors(
  theme: Partial<AgentSessionTheme>,
  root: HTMLElement = document.documentElement,
): void {
  if (typeof theme.isDark === "boolean") {
    root.dataset.theme = theme.isDark ? "dark" : "light";
    root.classList.toggle("dark", theme.isDark);
    root.classList.toggle("light", !theme.isDark);
    root.style.colorScheme = theme.isDark ? "dark" : "light";
  }
  for (const [variable, value] of agentThemeColors(theme))
    if (value !== undefined) root.style.setProperty(variable, value);
}
