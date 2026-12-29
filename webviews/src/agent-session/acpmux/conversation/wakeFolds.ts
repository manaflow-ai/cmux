// The transcript's open folds in a hidden chat's wake state (AgentPaneWakeState.swift `folds`): a page
// let go while hidden (agents.hiddenChats.discard, browser.hibernation) is built again with the chat's
// tool cards, thoughts, "Worked for" and subagent groups open or closed as the reader left them
// (Leo, 2026-11-07: "if it really isn't being used after a while, can't things be more aggressive?").
import { isTranscriptView, type TranscriptView } from "./transcriptView";

/// The most fold ids each list keeps: the newest ones (a Set keeps insertion order), so a long chat's
/// wake state stays small while the folds the reader touched last come back.
export const WAKE_FOLD_LIMIT = 200;

/// After this much time away from a chat (chat switch, hidden tab, or hibernated wake), stale
/// manually-opened tool/turn folds close on return while `opened` and `viewToggles` stay intact.
export const FOLD_AWAY_RESET_MS = 15 * 60 * 1000;

/// What the page hands the host (`pane.wakeState`) and gets back with its handshake (`wake.folds`).
export type WakeFolds = {
  session: string;
  expanded?: string[];
  opened?: string[];
  viewToggles?: Partial<Record<TranscriptView, string[]>>;
  savedAt?: number;
};

/// Closes stale manually-opened `expanded` folds once the reader has been away for at least
/// `FOLD_AWAY_RESET_MS`, keeping `opened` (auto-opened subagent groups the reader closed) and
/// `viewToggles` (Thinking/Verbose view overrides) intact.
export function foldsAfterTimeAway(folds: PaneFolds, leftAt: number | undefined, now = Date.now()): PaneFolds {
  if (leftAt === undefined || !Number.isFinite(leftAt) || now - leftAt < FOLD_AWAY_RESET_MS) return folds;
  if (folds.expanded.size === 0) return folds;
  return {
    expanded: new Set(),
    opened: folds.opened,
    viewToggles: folds.viewToggles,
  };
}

/// The folds as the pane holds them (App.tsx `expanded`, `openedGroups`, `viewToggles`).
export type PaneFolds = {
  expanded: ReadonlySet<string>;
  opened: ReadonlySet<string>;
  viewToggles: ReadonlyMap<TranscriptView, ReadonlySet<string>>;
};

function newestFromSet(ids: ReadonlySet<string>): string[] {
  const size = ids.size;
  if (size === 0) return [];
  const out: string[] = [];
  let skip = size > WAKE_FOLD_LIMIT ? size - WAKE_FOLD_LIMIT : 0;
  for (const id of ids) {
    if (skip > 0) {
      skip -= 1;
      continue;
    }
    out.push(id);
  }
  return out;
}

/// Chat `session`'s open folds for the wake state, bounded; undefined when nothing is open or toggled.
export function wakeFolds(session: string | undefined, folds: PaneFolds, now = Date.now()): WakeFolds | undefined {
  if (!session) return undefined;
  let toggles: Partial<Record<TranscriptView, string[]>> | undefined;
  for (const [view, toggled] of folds.viewToggles) {
    if (toggled.size > 0) {
      if (toggles === undefined) toggles = {};
      toggles[view] = newestFromSet(toggled);
    }
  }
  const hasExpanded = folds.expanded.size > 0;
  const hasOpened = folds.opened.size > 0;
  if (!hasExpanded && !hasOpened && toggles === undefined) return undefined;
  const out: WakeFolds = { session, savedAt: now };
  if (hasExpanded) out.expanded = newestFromSet(folds.expanded);
  if (hasOpened) out.opened = newestFromSet(folds.opened);
  if (toggles !== undefined) out.viewToggles = toggles;
  return out;
}

function readIdSet(value: unknown): Set<string> {
  const out = new Set<string>();
  if (!Array.isArray(value) || value.length === 0) return out;
  const len = value.length;
  if (len <= WAKE_FOLD_LIMIT) {
    for (let i = 0; i < len; i += 1) {
      const item = value[i];
      if (typeof item === "string") out.add(item);
    }
    return out;
  }
  // Find the earliest index of the newest WAKE_FOLD_LIMIT string items without allocating a copy.
  let seen = 0;
  let start = 0;
  for (let i = len - 1; i >= 0; i -= 1) {
    if (typeof value[i] === "string") {
      seen += 1;
      if (seen === WAKE_FOLD_LIMIT) {
        start = i;
        break;
      }
    }
  }
  for (let i = start; i < len; i += 1) {
    const item = value[i];
    if (typeof item === "string") out.add(item);
  }
  return out;
}

/// The handshake's `wake.folds` for chat `session`; undefined when absent, malformed or another chat's.
export function readWakeFolds(value: unknown, session: string | undefined, now = Date.now()): PaneFolds | undefined {
  if (!session || !value || typeof value !== "object") return undefined;
  const folds = value as {
    session?: unknown;
    expanded?: unknown;
    opened?: unknown;
    viewToggles?: unknown;
    savedAt?: unknown;
  };
  if (folds.session !== session) return undefined;
  const viewToggles = new Map<TranscriptView, ReadonlySet<string>>();
  if (folds.viewToggles && typeof folds.viewToggles === "object") {
    const rawToggles = folds.viewToggles as Record<string, unknown>;
    for (const view in rawToggles) {
      if (!Object.hasOwn(rawToggles, view) || !isTranscriptView(view)) continue;
      const toggled = readIdSet(rawToggles[view]);
      if (toggled.size > 0) viewToggles.set(view, toggled);
    }
  }
  const savedAt = typeof folds.savedAt === "number" && Number.isFinite(folds.savedAt) ? folds.savedAt : undefined;
  const expired = savedAt !== undefined && now - savedAt >= FOLD_AWAY_RESET_MS;
  const expanded = expired ? new Set<string>() : readIdSet(folds.expanded);
  const opened = readIdSet(folds.opened);
  if (savedAt !== undefined && expanded.size === 0 && opened.size === 0 && viewToggles.size === 0) return undefined;
  return { expanded, opened, viewToggles };
}
