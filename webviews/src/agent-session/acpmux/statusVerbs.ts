import { createContext, useContext, useSyncExternalStore } from "react";
import type { Translate } from "./i18n";

/// The default cadence is slow enough to read while a user scans the transcript, without making a
/// long turn look stuck on one word.
export const STATUS_VERB_INTERVAL_MS = 2_400;

export type StatusVerbConfig =
  | { mode: "rotate"; verbs: readonly [] }
  | { mode: "thinking"; verbs: readonly ["Thinking"] }
  | { mode: "custom"; verbs: readonly string[] };

const THINKING_VERBS = ["Thinking"] as const;
// l10n-allow: selector fallback; rendered callers use the translated `thinking` string.
const FALLBACK_STATUS_VERB = "Thinking";

export const DEFAULT_STATUS_VERB_CONFIG: StatusVerbConfig = {
  mode: "thinking",
  verbs: THINKING_VERBS,
};

const THINKING_CONFIG: StatusVerbConfig = DEFAULT_STATUS_VERB_CONFIG;
const ROTATE_VERBS = [] as const;
const ROTATE_CONFIG: StatusVerbConfig = { mode: "rotate", verbs: ROTATE_VERBS };
const WHITESPACE_RUN_RE = /\s+/g;

const cleanVerb = (value: unknown): string | undefined => {
  if (typeof value !== "string") return undefined;
  const verb = value.trim().replace(WHITESPACE_RUN_RE, " ");
  return verb.length > 0 ? verb : undefined;
};

const verbsFrom = (value: unknown): string[] => {
  const raw = Array.isArray(value) ? value : typeof value === "string" ? value.split(",") : undefined;
  if (!raw || raw.length === 0) return [];
  const out: string[] = [];
  const seen = raw.length > 1 ? new Set<string>() : undefined;
  for (let i = 0; i < raw.length; i += 1) {
    const verb = cleanVerb(raw[i]);
    if (verb === undefined) continue;
    if (seen) {
      if (seen.has(verb)) continue;
      seen.add(verb);
    }
    out.push(verb);
  }
  return out;
};

/// The setting's mode and comma-separated custom list, as they arrive from ChatDisplay's map.
export function resolveStatusVerbConfig(values: unknown): StatusVerbConfig {
  if (!values || typeof values !== "object" || Array.isArray(values)) return DEFAULT_STATUS_VERB_CONFIG;
  const record = values as Record<string, unknown>;
  const mode = record["agentPane.display.statusVerbs.mode"];
  const custom = record["agentPane.display.statusVerbs.custom"];
  if (mode === "rotate") return ROTATE_CONFIG;
  if (mode === "thinking") return THINKING_CONFIG;
  if (mode === "custom") {
    const verbs = verbsFrom(custom);
    return verbs.length > 0 ? { mode: "custom", verbs } : THINKING_CONFIG;
  }
  return DEFAULT_STATUS_VERB_CONFIG;
}

const sameConfig = (left: StatusVerbConfig, right: StatusVerbConfig): boolean => {
  if (left === right) return true;
  if (left.mode !== right.mode || left.verbs.length !== right.verbs.length) return false;
  for (let i = 0; i < left.verbs.length; i += 1) {
    if (left.verbs[i] !== right.verbs[i]) return false;
  }
  return true;
};

let current: StatusVerbConfig = DEFAULT_STATUS_VERB_CONFIG;
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;

/// Update the setting from the native display event. The store is intentionally tiny and event
/// driven; status rows do not allocate a timer of their own.
export function configureStatusVerbs(value: unknown): void {
  const next = resolveStatusVerbConfig(value);
  if (sameConfig(next, current)) return;
  current = next;
  const size = listeners.size;
  if (size === 0) return;
  if (size === 1) {
    listeners.values().next().value!();
    return;
  }
  let snapshot = listenersSnapshot;
  if (snapshot === null) {
    snapshot = [...listeners];
    listenersSnapshot = snapshot;
  }
  for (let i = 0; i < snapshot.length; i += 1) {
    const listener = snapshot[i]!;
    if (listeners.has(listener)) listener();
  }
}

const subscribe = (listener: () => void) => {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
};
const snapshot = () => current;

export const StatusVerbContext = createContext<StatusVerbConfig | undefined>(undefined);

/// The configured status verbs, with a context override for deterministic gallery scenes.
export function useStatusVerbConfig(): StatusVerbConfig {
  const provided = useContext(StatusVerbContext);
  const configured = useSyncExternalStore(subscribe, snapshot, snapshot);
  return provided ?? configured;
}

/// Select a verb without reading time or mutating state. A negative elapsed time is treated as the
/// first frame, which keeps a clock correction from selecting a surprising word.
export function statusVerbAt(elapsedMs: number, config: StatusVerbConfig = DEFAULT_STATUS_VERB_CONFIG): string {
  if (config.mode === "thinking" || config.verbs.length === 0) return FALLBACK_STATUS_VERB;
  const elapsed = Number.isFinite(elapsedMs) ? Math.max(0, elapsedMs) : 0;
  const index = Math.floor(elapsed / STATUS_VERB_INTERVAL_MS) % config.verbs.length;
  return config.verbs[index] ?? FALLBACK_STATUS_VERB;
}

/// Custom words remain verbatim. The built-in per-turn list is English wordplay and is supplied by
/// the conversation context only when the Rotate setting is enabled.
export function statusVerbLabels(t: Translate, config: StatusVerbConfig): readonly string[] {
  if (config.mode === "custom" && config.verbs.length > 0) return config.verbs;
  return [t("thinking")];
}
