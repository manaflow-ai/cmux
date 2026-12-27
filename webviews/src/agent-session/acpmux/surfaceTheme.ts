import { noteChatTheme } from "./chatSnapshot/live";

export interface SurfaceThemePayload {
  web?: unknown;
  agent?: Record<string, unknown>;
  key?: unknown;
}

export interface HostThemePayload extends SurfaceThemePayload {
  /** Precomputed `.agentPane` theme shipped alongside `.newTabPage` so leaving New Tab switches synchronously on frame 0. */
  chatTheme?: SurfaceThemePayload;
}

type ApplyAgentTheme = (agent: Record<string, unknown>) => void;

let activeThemeKey: string | undefined;
let newTabTheme: SurfaceThemePayload | undefined;
let chatTheme: SurfaceThemePayload | undefined;
let lastApplyAgent: ApplyAgentTheme | undefined;

function applySurfacePayload(payload: SurfaceThemePayload, applyAgent?: ApplyAgentTheme): void {
  const key = typeof payload.key === "string" && payload.key.length > 0 ? payload.key : undefined;
  if (key && key === activeThemeKey) return;
  activeThemeKey = key;
  noteChatTheme(payload.key);
  (window as { cmuxTheme?: { apply(value: unknown): void } }).cmuxTheme?.apply(payload.web);
  if (payload.agent) applyAgent?.(payload.agent);
}

/** Applies a host `theme` event and caches any paired `.agentPane` chatTheme for instant New Tab handoff. */
export function applyHostThemeEvent(theme: HostThemePayload, applyAgent?: ApplyAgentTheme): void {
  if (applyAgent) lastApplyAgent = applyAgent;
  if (theme.chatTheme) {
    newTabTheme = { web: theme.web, agent: theme.agent, key: theme.key };
    chatTheme = theme.chatTheme;
  } else if (typeof theme.key === "string" && theme.key !== chatTheme?.key) {
    newTabTheme = undefined;
    chatTheme = undefined;
  }
  applySurfacePayload(theme, applyAgent ?? lastApplyAgent);
}

/**
 * Synchronously switches between `.newTabPage` and `.agentPane` CSS theme tokens inside the same
 * layout effect that unmounts/remounts New Tab, avoiding a 1-3 frame background flash while waiting
 * for `newTab.viewShown` -> Swift `applyTheme()` -> Chromium `theme` event round-trip.
 */
export function applyNewTabSurfaceTheme(shown: boolean): void {
  const target = shown ? newTabTheme : chatTheme;
  if (!target) return;
  applySurfacePayload(target, lastApplyAgent);
}

export function resetSurfaceThemeForTests(): void {
  activeThemeKey = undefined;
  newTabTheme = undefined;
  chatTheme = undefined;
  lastApplyAgent = undefined;
}
