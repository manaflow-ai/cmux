import { createContext, useContext, useSyncExternalStore } from "react";

/// `agentPane.display.liveLineTokens`: whether the running turn's live line (Thinking.tsx) says the
/// tokens the turn has written so far after its time. The count is direct.ts `turnTokens`, added up
/// from acpmux's per-call usage (claude_stdio/prompt_cache.rs `outputTokens`), so it moves once per
/// model call. Off is the default line, which has left tokens out since cmux#42247. One count is the
/// reference desktop app's "3m 2s · 47.4K out" (output only, the app's own words for it); Out and in is "↓ 47.4K out ↑ 2.7M in" with the
/// split's hover (TurnTokens.tsx). Leo, 2026-11-27: "and likewise i hope y'all looked at allll the
/// featuresets and animations and whatnot of those apps to go..."
export type LiveLineTokens = "off" | "total" | "split";

export const LIVE_LINE_TOKENS_KEY = "agentPane.display.liveLineTokens";

export const liveLineTokensOf = (value: unknown): LiveLineTokens =>
  value === "total" || value === "split" ? value : "off";

let current: LiveLineTokens = "off";
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;

function notifyListeners(): void {
  const size = listeners.size;
  if (size === 0) return;
  if (size === 1) {
    for (const listener of listeners) {
      listener();
      return;
    }
  }
  if (listenersSnapshot === null) {
    listenersSnapshot = Array.from(listeners);
  }
  const snapshot = listenersSnapshot;
  for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
}

/// The host's `display` values (chatDisplay.ts `setChatDisplay`).
export function configureLiveLineTokens(values: Record<string, unknown>): void {
  const next = liveLineTokensOf(values[LIVE_LINE_TOKENS_KEY]);
  if (next === current) return;
  current = next;
  notifyListeners();
}

const subscribe = (listener: () => void) => {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
};
const snapshot = () => current;

/// A gallery scene's own choice, over the setting.
export const LiveLineTokensContext = createContext<LiveLineTokens | undefined>(undefined);

export function useLiveLineTokens(): LiveLineTokens {
  const provided = useContext(LiveLineTokensContext);
  const configured = useSyncExternalStore(subscribe, snapshot, snapshot);
  return provided ?? configured;
}
