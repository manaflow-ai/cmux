// The model picker's order among models of one line (Lawrence 2026-12-03, on a search for "fable"
// that listed Fable 5.1, Fable 5.2, Fable 5: "make search heuristic put bigger numbers first since
// usually we want models with bigger numbers"). Search kept the catalog's order, and a harness's
// own menu (Claude Code's) may name an older version before a newer one. Every list of the picker
// orders a line's models here: the higher version first, compared number by number (5.10 above
// 5.9 above 5), the newer snapshot date first at one version, and a name with no version after the
// numbered ones of its line. A search puts the stronger match first (the whole name, then words
// that start the name's words, then words inside the name, then the id or harness name) and orders
// versions among matches of one strength.
//
// With nothing typed, a harness's menu sets the order of its lines and each line's bigger version
// takes the line's first place (Lawrence, later on Dec 3: Claude Code's menu named Fable 5.1, he
// wants 5.2); the agent's Default stays where the menu put it.
//
// A line is the name's words that hold no digit ("Fable", "Claude Fable", "GPT Sol", "DeepSeek
// Flash" of "DeepSeek V4.1 Flash"), so GPT-6.2 Astra never jumps ahead of GPT-6.1 Sol. Lines keep the
// places they had in the list: only the models of one line trade places, so a harness's own order
// of its lines (Opus before Fable) stands.

import { isDefaultChoiceName } from "./defaultChoice";

/// A snapshot date in a name ("2025-06-14", "2025-06", "20250614"): a release's date, never its version.
const DATE = /(?<!\d)((?:19|20)\d{2})[-./]?(0[1-9]|1[0-2])(?:[-./]?(0[1-9]|[12]\d|3[01]))?(?!\d)/u;
/// The first version in a name: digits with dots between ("5", "5.10", "6.1", the "4.1" of "V4.1"),
/// never a size or a variant the digits run into ("70B", "1M", "4o").
const VERSION = /\d+(?:\.\d+)*(?![\p{L}\d])/u;
/// Words after a line's name that name no other line: "Fable Latest" is a Fable.
const ALIAS_WORDS = new Set(["latest", "preview", "beta", "alpha", "exp", "experimental", "stable"]);

export type VersionKey = {
  /// The line: the name's words that hold no digit, lowercased ("claude fable", "gpt sol").
  line: string;
  /// The version's numbers ("5.10" is [5, 10]); none for a name without one.
  version: number[];
  /// The snapshot date as yyyymmdd (a month alone is day 0); 0 for none.
  date: number;
};

const words = (text: string) => text.toLowerCase().match(/[\p{L}\p{N}]+/gu) ?? [];

/// Keys and name parts by name: a catalog lists one name many times (each provider, each search),
/// and a router's thousands of names are read on every key. One bounded map holds both so
/// `newestFirst` (`versionKey`) followed immediately by `matchStrength` (`nameParts`) shares a
/// single lookup via the one-entry cache below.
type NameEntry = { key: VersionKey; parts?: NameParts };
const KEYS_KEPT = 50_000;
const entriesKept = new Map<string, NameEntry>();
let lastEntryName = "";
let lastEntry: NameEntry | undefined;

function nameEntry(name: string): NameEntry {
  if (name === lastEntryName && lastEntry) return lastEntry;
  let entry = entriesKept.get(name);
  if (!entry) {
    const head = name.split(" · ")[0] ?? name;
    const dated = DATE.exec(head);
    const date = dated ? Number(dated[1]) * 10_000 + Number(dated[2]) * 100 + Number(dated[3] ?? 0) : 0;
    const undated = dated ? head.slice(0, dated.index) + " " + head.slice(dated.index + dated[0].length) : head;
    const found = VERSION.exec(undated);
    const key: VersionKey = {
      // A word with digits is the version or a size, except its letters before them: "R1" and "V3"
      // are the lines "r" and "v", so DeepSeek R1 and DeepSeek V3 stay apart.
      line: words(undated)
        .map((word) => (/\d/u.test(word) ? (/^\p{L}+(?=\d)/u.exec(word)?.[0] ?? "") : word))
        .filter(Boolean)
        .join(" "),
      version: found ? found[0].split(".").map(Number) : [],
      date,
    };
    if (entriesKept.size >= KEYS_KEPT) entriesKept.clear();
    entry = { key };
    entriesKept.set(name, entry);
  }
  lastEntryName = name;
  lastEntry = entry;
  return entry;
}

/// The line, version and date a model's name states. The part after " · " is a detail
/// ("Opus 5.5 · 1M context"), never the version.
export function versionKey(name: string): VersionKey {
  return nameEntry(name).key;
}

/// Negative when `a` comes first: the higher version (a missing number counts lowest, so 5.1 is
/// above 5), a version above none, then the newer date, a date above none.
export function compareVersions(a: VersionKey, b: VersionKey): number {
  const av = a.version;
  const bv = b.version;
  const al = av.length;
  const bl = bv.length;
  if (al === 0 || bl === 0) {
    if (al !== bl) return bl - al;
    return b.date - a.date;
  }
  const d0 = bv[0]! - av[0]!;
  if (d0 !== 0) return d0;
  if (al === 1 && bl === 1) return b.date - a.date;
  const len = al > bl ? al : bl;
  for (let index = 1; index < len; index += 1) {
    const difference = (bv[index] ?? -1) - (av[index] ?? -1);
    if (difference !== 0) return difference;
  }
  return b.date - a.date;
}

const ALNUM_CHAR = /[\p{L}\p{N}]/u;
function isAlnumChar(text: string, index: number): boolean {
  const code = text.charCodeAt(index);
  if (code < 128) return (code >= 97 && code <= 122) || (code >= 65 && code <= 90) || (code >= 48 && code <= 57);
  return ALNUM_CHAR.test(text[index]!);
}

function maskOf(text: string): number {
  let mask = 0;
  for (let i = 0; i < text.length; i += 1) {
    const code = text.charCodeAt(i);
    if (code >= 97 && code <= 122) mask |= 1 << (code - 97);
    else if (code >= 48 && code <= 57) mask |= 1 << (26 + ((code - 48) % 5));
    else if (code > 127) mask |= 1 << 31;
  }
  return mask >>> 0;
}

/// How well a query's model words match a name, strongest 0: the whole name of a numbered model
/// (letters and digits, "fable 5" is "Fable 5"), every word starting a word of the name, every word inside the name,
/// else 3 (it matched the id or the harness name).
export function matchStrength(name: string, queryWords: readonly string[]): number {
  const count = queryWords.length;
  if (count === 0) return 0;
  const { text, wordOffsets, flatName, mask, numbered } = nameParts(name);
  const { flats, flatQuery, queryMask } = compiled(queryWords);
  // Fast bitmask reject: if the name lacks any letter/digit required by the query words, it can only be tier 3.
  if ((mask & queryMask) >>> 0 !== queryMask) return 3;
  // A name with no version that the query spells names its line ("fable"), not one model: its
  // numbered models stay ahead of it.
  if (flatQuery !== "" && flatQuery === flatName && numbered) return 0;
  let allStart = true;
  let allInside = true;
  for (let index = 0; index < count; index += 1) {
    const word = queryWords[index]!;
    const flat = flats[index]!;
    const firstAt = text.indexOf(word);
    if (flat === "") {
      allStart = false;
      if (firstAt < 0) allInside = false;
      else {
        for (let rest = index + 1; rest < count; rest += 1) {
          const w = queryWords[rest]!;
          const f = flats[rest]!;
          if (!text.includes(w) && !(f !== "" && flatName.includes(f))) {
            allInside = false;
            break;
          }
        }
      }
      break;
    }
    let started = false;
    for (let at = firstAt; at >= 0; at = text.indexOf(word, at + 1)) {
      if (at === 0 || !isAlnumChar(text, at - 1)) {
        started = true;
        break;
      }
    }
    if (!started && (firstAt < 0 || word.length > 1)) {
      // "opus55" starts "Opus 5.5": the word's letters and digits start a run of the name's words.
      const f0 = flat.charCodeAt(0);
      const single = flat.length === 1;
      for (let w = 0; w < wordOffsets.length; w += 1) {
        const off = wordOffsets[w]!;
        if (flatName.charCodeAt(off) === f0 && (single || flatName.startsWith(flat, off))) {
          started = true;
          break;
        }
      }
    }
    if (!started) {
      allStart = false;
      if (firstAt < 0 && !flatName.includes(flat)) {
        allInside = false;
        break;
      }
      // Check remaining words only for `inside` (tier 2 vs 3).
      for (let rest = index + 1; rest < count; rest += 1) {
        const w = queryWords[rest]!;
        const f = flats[rest]!;
        if (!text.includes(w) && !(f !== "" && flatName.includes(f))) {
          allInside = false;
          break;
        }
      }
      break;
    }
  }
  if (allStart) return 1;
  return allInside ? 2 : 3;
}

/// A query's words with only their letters and digits, and those joined: once per query, not per name.
let lastQuery:
  | { ref?: readonly string[]; key: string; flats: string[]; flatQuery: string; queryMask: number }
  | undefined;
function compiled(queryWords: readonly string[]): { flats: string[]; flatQuery: string; queryMask: number } {
  if (lastQuery?.ref === queryWords) return lastQuery;
  const key = queryWords.join("\u0000");
  if (lastQuery?.key !== key) {
    const flats = queryWords.map((word) => words(word).join(""));
    const flatQuery = flats.join("");
    lastQuery = { ref: queryWords, key, flats, flatQuery, queryMask: maskOf(flatQuery) };
  } else lastQuery.ref = queryWords;
  return lastQuery;
}

/// A name lowercased, its word offsets in `flatName`, `flatName`, letter/digit bitmask, and whether it states a version: once per name.
type NameParts = { text: string; wordOffsets: Uint16Array; flatName: string; mask: number; numbered: boolean };
function nameParts(name: string): NameParts {
  const entry = nameEntry(name);
  if (entry.parts) return entry.parts;
  const nameWords = words(name);
  const wordOffsets = new Uint16Array(nameWords.length);
  let offset = 0;
  for (let i = 0; i < nameWords.length; i += 1) {
    wordOffsets[i] = offset;
    offset += nameWords[i]!.length;
  }
  const flatName = nameWords.join("");
  const parts: NameParts = {
    text: name.toLowerCase(),
    wordOffsets,
    flatName,
    mask: maskOf(flatName),
    numbered: entry.key.version.length > 0,
  };
  entry.parts = parts;
  return parts;
}

/// The line a model belongs to: its own, or for a name with no version that ends in alias words
/// the numbered line those words follow ("Claude Fable Latest" joins "claude fable").
function lineOf(key: VersionKey, numbered: ReadonlySet<string>): string {
  if (key.version.length > 0) return key.line;
  const parts = key.line.split(" ");
  while (parts.length > 1 && ALIAS_WORDS.has(parts.at(-1)!)) {
    parts.pop();
    const line = parts.join(" ");
    if (numbered.has(line)) return line;
  }
  return key.line;
}

type RankedItem<T> = { row: T; index: number; name: string; key: VersionKey; strength: number };

const RANK_POS = 2 ** 20;
const RANK_MAX_V = 2 ** 31;

/** Sorts `members` by descending `VersionKey` then ascending `index`; uses a native Float64Array
 * sort when every entry has a single bounded non-negative integer version and no snapshot date. */
function sortMembers<T>(members: RankedItem<T>[]): void {
  const count = members.length;
  if (count >= 16 && count < RANK_POS) {
    let packable = true;
    for (let i = 0; i < count; i += 1) {
      const k = members[i]!.key;
      const v = k.version;
      if (k.date !== 0 || v.length !== 1 || v[0]! < 0 || v[0]! >= RANK_MAX_V || (v[0]! | 0) !== v[0]!) {
        packable = false;
        break;
      }
    }
    if (packable) {
      const keys = new Float64Array(count);
      const copy = members.slice();
      // `members` is in ascending `item.index` order within one strength run, so packing slot `i`
      // breaks version ties identically to `a.index - b.index` with zero JS comparator callbacks.
      for (let i = 0; i < count; i += 1) {
        keys[i] = (RANK_MAX_V - copy[i]!.key.version[0]!) * RANK_POS + i;
      }
      keys.sort();
      for (let i = 0; i < count; i += 1) members[i] = copy[keys[i]! % RANK_POS]!;
      return;
    }
  }
  members.sort((a, b) => compareVersions(a.key, b.key) || a.index - b.index);
}

function sortLinePlaces<T>(items: RankedItem<T>[], lines: Map<string, number[]>): void {
  if (lines.size === 1) {
    const places = lines.values().next().value!;
    if (places.length === items.length && items.length >= 2) {
      sortMembers(items);
      return;
    }
  }
  for (const places of lines.values()) {
    const count = places.length;
    if (count < 2) continue;
    const members: RankedItem<T>[] = [];
    for (let i = 0; i < count; i += 1) members.push(items[places[i]!]!);
    sortMembers(members);
    for (let slot = 0; slot < count; slot += 1) items[places[slot]!] = members[slot]!;
  }
}

/** Core `newestFirst` operating on `rows[start..end)` without slicing when nothing moves. */
function newestFirstRange<T>(
  rows: readonly T[],
  start: number,
  end: number,
  nameOf: (row: T) => string,
  strength?: (row: T) => number,
  fixed?: (row: T) => boolean,
): RankedItem<T>[] | undefined {
  const len = end - start;
  if (len < 2) return undefined;
  let items: RankedItem<T>[] = [];
  let hasUnnumbered = false;
  let minStrength = Infinity;
  let maxStrength = -Infinity;
  let smallIntStrength = true;
  for (let index = 0; index < len; index += 1) {
    const row = rows[start + index]!;
    const name = nameOf(row);
    const key = versionKey(name);
    const s = strength ? strength(row) : 0;
    if (s < minStrength) minStrength = s;
    if (s > maxStrength) maxStrength = s;
    if (smallIntStrength && (s < 0 || s > 8 || (s | 0) !== s)) smallIntStrength = false;
    if (key.version.length === 0) hasUnnumbered = true;
    items.push({ row, index, name, key, strength: s });
  }
  const mixedStrength = strength !== undefined && minStrength < maxStrength;
  // Stronger matches first; stable so each strength keeps the list's order.
  // Small integer strengths (0..8, covering matchStrength 0..3 and fuzzy 4) bucket in O(n).
  if (mixedStrength) {
    if (smallIntStrength) {
      const buckets: RankedItem<T>[][] = [];
      for (let b = 0; b <= maxStrength; b += 1) buckets.push([]);
      for (let i = 0; i < len; i += 1) {
        const item = items[i]!;
        buckets[item.strength]!.push(item);
      }
      const grouped: RankedItem<T>[] = [];
      for (let b = minStrength; b <= maxStrength; b += 1) {
        const bucket = buckets[b]!;
        for (let i = 0; i < bucket.length; i += 1) grouped.push(bucket[i]!);
      }
      items = grouped;
    } else {
      items.sort((a, b) => a.strength - b.strength);
    }
  }
  let numbered: Set<string> | undefined;
  if (hasUnnumbered) {
    numbered = new Set();
    for (let i = 0; i < len; i += 1) {
      const key = items[i]!.key;
      if (key.version.length > 0) numbered.add(key.line);
    }
  }
  // Group lines per contiguous strength run so mixed-strength lists need no `${strength}\0${line}` keys.
  const lines = new Map<string, number[]>();
  let runStrength = items[0]!.strength;
  for (let at = 0; at < len; at += 1) {
    const item = items[at]!;
    if (mixedStrength && item.strength !== runStrength) {
      if (lines.size > 0) {
        sortLinePlaces(items, lines);
        lines.clear();
      }
      runStrength = item.strength;
    }
    // The agent's Default is no line's version, and a `fixed` row (one that can't be picked) never
    // takes another's place: each stays in its own.
    if (isDefaultChoiceName(item.name) || fixed?.(item.row)) continue;
    const line = numbered ? lineOf(item.key, numbered) : item.key.line;
    const places = lines.get(line);
    if (places) places.push(at);
    else lines.set(line, [at]);
  }
  if (lines.size > 0) sortLinePlaces(items, lines);
  for (let at = 0; at < len; at += 1) {
    if (items[at]!.index !== at) return items;
  }
  return undefined;
}

/// `rows` with each line's models newest first in the places that line's models had, and with a
/// search's stronger matches (`strength`, 0 strongest) ahead of weaker ones. Rows of one line, one
/// strength and one version keep their order. The same array when nothing moves.
export function newestFirst<T>(
  rows: readonly T[],
  nameOf: (row: T) => string,
  strength?: (row: T) => number,
  fixed?: (row: T) => boolean,
): readonly T[] {
  const ordered = newestFirstRange(rows, 0, rows.length, nameOf, strength, fixed);
  if (!ordered) return rows;
  const out: T[] = [];
  for (let at = 0; at < ordered.length; at += 1) out.push(ordered[at]!.row);
  return out;
}

/// `newestFirst` within each run of rows that share a section (a harness), sections kept in place:
/// a search lists each harness's matches together, in rail order.
export function newestFirstBySection<T>(
  rows: readonly T[],
  sectionOf: (row: T) => unknown,
  nameOf: (row: T) => string,
  strength?: (row: T) => number,
): readonly T[] {
  const len = rows.length;
  if (len < 2) return rows;
  let out: T[] | undefined;
  for (let start = 0; start < len;) {
    const section = sectionOf(rows[start]!);
    let end = start + 1;
    while (end < len && sectionOf(rows[end]!) === section) end += 1;
    const ordered = end - start >= 2 ? newestFirstRange(rows, start, end, nameOf, strength) : undefined;
    if (ordered) {
      if (!out) {
        out = [];
        for (let i = 0; i < start; i += 1) out.push(rows[i]!);
      }
      for (let i = 0; i < ordered.length; i += 1) out.push(ordered[i]!.row);
    } else if (out) {
      for (let i = start; i < end; i += 1) out.push(rows[i]!);
    }
    start = end;
  }
  return out ?? rows;
}

/// A harness's list (`shown`) and its folded rest (`more`, More models), each with its lines newest
/// first; then a row of `more` takes a shown row's place only with a strictly bigger version of the
/// same line and the same detail ("· 1M context"): the menu that names Fable 5.1 while 5.2 is folded
/// shows 5.2 there and folds 5.1. A date alone, or a row with no version (an alias, "Latest",
/// "GPT-4o"), never takes or loses a row across the cut. `fixed` rows (the agent's Default, a row the
/// person can't pick) never move; a `keep` row (the running model) that loses its place stays shown,
/// right after the row that took it.
export function newestFirstInPlaces<T>(
  shown: readonly T[],
  more: readonly T[],
  nameOf: (row: T) => string,
  options: { fixed?: (row: T) => boolean; keep?: (row: T) => boolean } = {},
): { shown: T[]; more: T[] } {
  const fixed = (row: T) => options.fixed?.(row) ?? false;
  const top = [...newestFirst(shown, nameOf, undefined, fixed)];
  let rest = [...newestFirst(more, nameOf, undefined, fixed)];
  if (top.length === 0 || rest.length === 0) return { shown: top, more: rest };
  const detailOf = (name: string) => {
    const sep = name.indexOf(" · ");
    if (sep < 0) return "";
    const next = name.indexOf(" · ", sep + 3);
    return next < 0 ? name.slice(sep + 3) : name.slice(sep + 3, next);
  };

  type RestEntry = { row: T; key: ReturnType<typeof versionKey>; removed: boolean };
  const restEntries: RestEntry[] = [];
  const buckets = new Map<string, number[]>();
  for (let index = 0; index < rest.length; index += 1) {
    const candidate = rest[index]!;
    const name = nameOf(candidate);
    const key = versionKey(name);
    restEntries.push({ row: candidate, key, removed: false });
    if (fixed(candidate) || key.version.length === 0) continue;
    const bucketKey = `${key.line}\u0000${detailOf(name)}`;
    const bucket = buckets.get(bucketKey);
    if (bucket) bucket.push(index);
    else buckets.set(bucketKey, [index]);
  }

  const outTop: T[] = [];
  let moved = false;
  for (let at = 0; at < top.length; at += 1) {
    const row = top[at]!;
    const name = nameOf(row);
    const key = versionKey(name);
    if (fixed(row) || key.version.length === 0) {
      outTop.push(row);
      continue;
    }
    const bucket = buckets.get(`${key.line}\u0000${detailOf(name)}`);
    let best = -1;
    let bestKey: ReturnType<typeof versionKey> | undefined;
    if (bucket) {
      for (let i = 0; i < bucket.length; i += 1) {
        const index = bucket[i]!;
        const entry = restEntries[index]!;
        if (entry.removed) continue;
        if (!biggerVersion(entry.key.version, key.version)) continue;
        if (best < 0 || compareVersions(entry.key, bestKey!) < 0) {
          best = index;
          bestKey = entry.key;
        }
      }
    }
    if (best < 0) {
      outTop.push(row);
      continue;
    }
    const chosen = restEntries[best]!;
    outTop.push(chosen.row);
    moved = true;
    if (options.keep?.(row)) {
      chosen.removed = true;
      outTop.push(row);
    } else {
      chosen.row = row;
      chosen.key = key;
    }
  }
  if (moved) {
    const remaining: T[] = [];
    for (let i = 0; i < restEntries.length; i += 1) {
      const entry = restEntries[i]!;
      if (!entry.removed) remaining.push(entry.row);
    }
    rest = [...newestFirst(remaining, nameOf, undefined, fixed)];
  }
  return { shown: outTop, more: rest };
}

/// Whether version `a` is strictly bigger than `b`, number by number (5.10 above 5.9, 5.1 above 5).
function biggerVersion(a: readonly number[], b: readonly number[]): boolean {
  for (let index = 0; index < Math.max(a.length, b.length); index += 1) {
    const difference = (a[index] ?? -1) - (b[index] ?? -1);
    if (difference !== 0) return difference > 0;
  }
  return false;
}
