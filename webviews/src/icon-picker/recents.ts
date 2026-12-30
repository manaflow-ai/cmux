// Recent and frequent icons (frecency) and the remembered skin tone. The picker reads and writes
// one small `PickerPrefs` record through `PickerPrefsStore`; the host decides where it lives
// (the app's personal state, so every window shares it). Pure functions, unit tested.
import type { SkinTone } from "./emojiData";
import { isSymbolMode, type SymbolMode } from "./symbols";

export interface RecentEntry {
  /** iconKey() of the icon, base (untoned) form for emoji. */
  readonly key: string;
  readonly count: number;
  /** Milliseconds since the epoch of the last use. */
  readonly last: number;
}

export interface PickerPrefs {
  readonly tone: SkinTone;
  readonly recents: readonly RecentEntry[];
  /** The Symbols tab's rendering mode; absent is monochrome. */
  readonly symbolMode?: SymbolMode;
}

export interface PickerPrefsStore {
  load(): PickerPrefs | Promise<PickerPrefs>;
  save(prefs: PickerPrefs): void;
}

export const EMPTY_PREFS: PickerPrefs = { tone: 0, recents: [] };
export const MAX_RECENTS = 36;
const HALF_LIFE_MS = 7 * 24 * 3600 * 1000;

/** Use count decayed by age: one use today outranks three uses a month ago. */
export function frecency(entry: RecentEntry, now: number): number {
  const age = Math.max(0, now - entry.last);
  return entry.count * 0.5 ** (age / HALF_LIFE_MS);
}

export function recordUse(prefs: PickerPrefs, key: string, now: number): PickerPrefs {
  const scored: Array<{ entry: RecentEntry; score: number }> = [];
  let count = 0;
  let found = false;
  for (let i = 0; i < prefs.recents.length; i += 1) {
    const entry = prefs.recents[i]!;
    if (entry.key === key) {
      if (!found) {
        count = entry.count;
        found = true;
      }
      continue;
    }
    scored.push({ entry, score: frecency(entry, now) });
  }
  const updated: RecentEntry = { key, count: count + 1, last: now };
  scored.unshift({ entry: updated, score: frecency(updated, now) });
  if (scored.length > 1) scored.sort((a, b) => b.score - a.score);
  const limit = scored.length < MAX_RECENTS ? scored.length : MAX_RECENTS;
  const recents: RecentEntry[] = [];
  for (let i = 0; i < limit; i += 1) recents.push(scored[i]!.entry);
  return { ...prefs, recents };
}

/** Keys best first. */
export function rankedKeys(prefs: PickerPrefs, now: number): string[] {
  const len = prefs.recents.length;
  if (len === 0) return [];
  if (len === 1) return [prefs.recents[0]!.key];
  const scored: Array<{ key: string; score: number }> = [];
  for (let i = 0; i < len; i += 1) {
    const entry = prefs.recents[i]!;
    scored.push({ key: entry.key, score: frecency(entry, now) });
  }
  scored.sort((a, b) => b.score - a.score);
  const keys: string[] = [];
  for (let i = 0; i < scored.length; i += 1) keys.push(scored[i]!.key);
  return keys;
}

/** A search tie-breaker: a small bonus (at most 9, below one match tier) for recent keys. */
export function searchBoost(
  prefs: PickerPrefs,
  indexOfKey: (key: string) => number | undefined,
  now: number,
): Map<number, number> {
  const boost = new Map<number, number>();
  const keys = rankedKeys(prefs, now);
  for (let rank = 0; rank < keys.length; rank += 1) {
    const index = indexOfKey(keys[rank]!);
    if (index !== undefined) boost.set(index, Math.max(1, 9 - rank));
  }
  return boost;
}

export function decodePrefs(value: unknown): PickerPrefs {
  if (!value || typeof value !== "object") return EMPTY_PREFS;
  const raw = value as { tone?: unknown; recents?: unknown; symbolMode?: unknown };
  const tone = typeof raw.tone === "number" && raw.tone >= 0 && raw.tone <= 5 ? (Math.floor(raw.tone) as SkinTone) : 0;
  const recents: RecentEntry[] = [];
  if (Array.isArray(raw.recents)) {
    for (let i = 0; i < raw.recents.length && recents.length < MAX_RECENTS; i += 1) {
      const entry = raw.recents[i] as Partial<RecentEntry> | null | undefined;
      if (
        entry &&
        typeof entry.key === "string" &&
        entry.key.length <= 200 &&
        typeof entry.count === "number" &&
        typeof entry.last === "number"
      ) {
        recents.push(entry as RecentEntry);
      }
    }
  }
  return isSymbolMode(raw.symbolMode) ? { tone, recents, symbolMode: raw.symbolMode } : { tone, recents };
}
