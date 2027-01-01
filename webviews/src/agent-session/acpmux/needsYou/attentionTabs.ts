// The tabs an agent marked as needing the person (tab-attention-v1, `cmux attention request`), as
// the host pushes them for every agent page (`attentionTabs`, CmuxNextAgentPane
// AgentPaneAttentionTabs): what to do there and the workspace and tab by their titles, never an
// id. Needs you lists each as a `tab` item (model.ts); its Go to asks the host to show the tab
// (`chat.attention.open`). A module store like newtab/nowPlaying.ts, so a push that arrives before
// the header mounts is kept. Leo, 2026-10-22: "idk where things are man i dont see anything other
// than the current workspace".
import { useSyncExternalStore } from "react";

export type AttentionTab = {
  /// The host's key for the tab (its machine and tab id); the page only echoes it back to Go to.
  tabId: string;
  /// The agent's one line: what the person must do in the tab.
  reason: string;
  workspaceTitle: string;
  tabTitle: string;
  /// When the agent marked it (epoch ms).
  atMs: number;
};

/// The host op a tab item's Go to calls (`cmux.agent.chat.attention.open {tabId}`).
export const ATTENTION_OPEN_OP = "chat.attention.open";

/// Longest text a pushed field keeps (the daemon caps a reason at 200 bytes).
const MAX_TEXT = 512;

const EMPTY: readonly AttentionTab[] = [];
const NOOP = () => {};
const compareAtMsDesc = (a: AttentionTab, b: AttentionTab) => b.atMs - a.atMs;
let tabs: readonly AttentionTab[] = EMPTY;
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;

const text = (value: unknown) => (typeof value === "string" ? value.slice(0, MAX_TEXT) : "");

/// The pushed list's well-formed entries, newest mark first: a `tab` entry with a tab id and a reason.
export function parseAttentionTabs(value: unknown): AttentionTab[] {
  if (!Array.isArray(value)) return [];
  const parsed: AttentionTab[] = [];
  let sorted = true;
  let prevAtMs = Infinity;
  for (let i = 0; i < value.length; i += 1) {
    const raw = value[i];
    if (!raw || typeof raw !== "object") continue;
    const entry = raw as Record<string, unknown>;
    const tabId = text(entry.tabId);
    const reason = text(entry.reason).trim();
    // `atMs` is the daemon's whole, nonnegative epoch ms: anything else is no mark, as on the host.
    const atMs = entry.atMs;
    if (entry.kind !== "tab" || !tabId || !reason) continue;
    if (typeof atMs !== "number" || !Number.isSafeInteger(atMs) || atMs < 0) continue;
    if (atMs > prevAtMs) sorted = false;
    prevAtMs = atMs;
    parsed.push({
      tabId,
      reason,
      workspaceTitle: text(entry.workspaceTitle),
      tabTitle: text(entry.tabTitle),
      atMs,
    });
  }
  if (!sorted && parsed.length > 1) parsed.sort(compareAtMsDesc);
  return parsed;
}

/// Replaces the list from a host push; anything malformed is dropped.
export function setAttentionTabs(value: unknown): void {
  const next = parseAttentionTabs(value);
  tabs = next.length === 0 ? EMPTY : next;
  const size = listeners.size;
  if (size === 0) return;
  if (size === 1) {
    listeners.values().next().value!();
    return;
  }
  let snapshot = listenersSnapshot;
  if (snapshot === null) {
    snapshot = Array.from(listeners);
    listenersSnapshot = snapshot;
  }
  for (let i = 0; i < snapshot.length; i += 1) {
    const listener = snapshot[i]!;
    if (listeners.has(listener)) listener();
  }
}

export function attentionTabs(): readonly AttentionTab[] {
  return tabs;
}

function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
}

function subscribeNone(): () => void {
  return NOOP;
}

function noTabs(): readonly AttentionTab[] {
  return EMPTY;
}

/// The host's attention list. With `on` false (a feature that is switched off) it neither
/// subscribes nor rerenders on host pushes, and reads as empty.
export function useAttentionTabs(on = true): readonly AttentionTab[] {
  return useSyncExternalStore(on ? subscribe : subscribeNone, on ? attentionTabs : noTabs, on ? attentionTabs : noTabs);
}
