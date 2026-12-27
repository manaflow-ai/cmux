/// The effort chip each harness's chats last showed (Leo 2026-10-13: a new chat's composer drew
/// grey bars there, then its chips). A new chat draws it at once, before its session reports, and
/// the session's own value replaces it in place. Per viewer; a missing or blocked store only leaves
/// that place empty until the session reports. The access chip names the mode acpmux starts the chat
/// in instead (`_acpmux/start_mode`, startMode.ts): the last chat's mode is not the next one's.
///
/// This Mac and Cloud (Cloud and Auto Cloud) keep apart (Leo 2026-11-28: "Keep separate saved state
/// for This Mac versus Cloud + Autocloud." "Backend option lists must not overwrite them."): a
/// Cloud chat's reported level is kept under `cloud:<harness>`, so it never repaints This Mac's next
/// chat, and This Mac's never a Cloud one's. A chat on another Mac (a peer) keeps nothing here.
export type LastChips = { effort?: string };

/// Where a chat runs, for its chip memory: this Mac, or a Cloud machine (Cloud and Auto Cloud).
export type ChipPlace = "local" | "cloud";

/// The storage key of one harness's chips in one place. This Mac's stays the bare harness id, as
/// saved before the split, so a kept level still draws after an update.
export function lastChipsKey(harness: string, place: ChipPlace): string {
  return place === "cloud" ? `cloud:${harness}` : harness;
}

const STORAGE_KEY = "cmux.acpmux.lastChips";
/// Raw storage text last parsed and its parsed map; invalidated automatically when another tab or test writes.
let lastChipsCache: { raw: string; all: Record<string, LastChips> } | undefined;

export function loadLastChips(): Record<string, LastChips> {
  let raw = "{}";
  try {
    raw = globalThis.localStorage?.getItem(STORAGE_KEY) ?? "{}";
  } catch {
    return {};
  }
  if (lastChipsCache?.raw === raw) return lastChipsCache.all;
  let all: Record<string, LastChips> = {};
  try {
    const parsed: unknown = JSON.parse(raw);
    if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) all = parsed as Record<string, LastChips>;
  } catch {
    // Damaged storage reads as empty.
  }
  lastChipsCache = { raw, all };
  return all;
}

export function rememberLastChips(harness: string, chips: LastChips, place: ChipPlace = "local"): void {
  try {
    const all = loadLastChips();
    const key = lastChipsKey(harness, place);
    if (all[key]?.effort === chips.effort) return;
    const next = { ...all, [key]: chips };
    const raw = JSON.stringify(next);
    if (globalThis.localStorage && globalThis.localStorage.getItem(STORAGE_KEY) !== raw)
      globalThis.localStorage.setItem(STORAGE_KEY, raw);
    if (globalThis.localStorage) lastChipsCache = { raw, all: next };
  } catch {
    // Storage unavailable: the next new chat leaves those places empty until it reports.
  }
}

/// Cap on in-memory picked effort levels per (harness, place) in LRU order.
export const MAX_PICKED_LEVELS = 64;

/// The level the person last picked per harness and place on this page (a chip, a menu row): the only
/// level `rememberLastChips` keeps (ComposerPickers.tsx). A level a session reports without one (a
/// backend option list, a model's own default) leaves the kept one as it was.
const pickedLevels = new Map<string, string>();

export function noteLevelPicked(harness: string, place: ChipPlace, value: string): void {
  const key = lastChipsKey(harness, place);
  pickedLevels.delete(key);
  pickedLevels.set(key, value);
  while (pickedLevels.size > MAX_PICKED_LEVELS) {
    const oldest = pickedLevels.keys().next().value;
    if (oldest === undefined) break;
    pickedLevels.delete(oldest);
  }
}

export function levelPicked(harness: string, place: ChipPlace): string | undefined {
  const key = lastChipsKey(harness, place);
  const value = pickedLevels.get(key);
  if (value !== undefined) {
    pickedLevels.delete(key);
    pickedLevels.set(key, value);
  }
  return value;
}

/** Tests only: a new launch, with no level picked. */
export function forgetLevelPicksForTests(): void {
  pickedLevels.clear();
  lastChipsCache = undefined;
}
