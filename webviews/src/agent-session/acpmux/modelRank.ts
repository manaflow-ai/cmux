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

/// Keys by name: a catalog lists one name many times (each provider, each search), and a router's
/// thousands of names are read on every key. Bounded; past it, the next read starts over.
const KEYS_KEPT = 50_000;
const keysKept = new Map<string, VersionKey>();

/// The line, version and date a model's name states. The part after " · " is a detail
/// ("Opus 5.5 · 1M context"), never the version.
export function versionKey(name: string): VersionKey {
  let key = keysKept.get(name);
  if (key) return key;
  const head = name.split(" · ")[0] ?? name;
  const dated = DATE.exec(head);
  const date = dated ? Number(dated[1]) * 10_000 + Number(dated[2]) * 100 + Number(dated[3] ?? 0) : 0;
  const undated = dated ? head.slice(0, dated.index) + " " + head.slice(dated.index + dated[0].length) : head;
  const found = VERSION.exec(undated);
  key = {
    // A word with digits is the version or a size, except its letters before them: "R1" and "V3"
    // are the lines "r" and "v", so DeepSeek R1 and DeepSeek V3 stay apart.
    line: words(undated)
      .map((word) => (/\d/u.test(word) ? (/^\p{L}+(?=\d)/u.exec(word)?.[0] ?? "") : word))
      .filter(Boolean)
      .join(" "),
    version: found ? found[0].split(".").map(Number) : [],
    date,
  };
  if (keysKept.size >= KEYS_KEPT) keysKept.clear();
  keysKept.set(name, key);
  return key;
}

/// Negative when `a` comes first: the higher version (a missing number counts lowest, so 5.1 is
/// above 5), a version above none, then the newer date, a date above none.
export function compareVersions(a: VersionKey, b: VersionKey): number {
  if ((a.version.length === 0) !== (b.version.length === 0)) return b.version.length - a.version.length;
  for (let index = 0; index < Math.max(a.version.length, b.version.length); index += 1) {
    const difference = (b.version[index] ?? -1) - (a.version[index] ?? -1);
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

/// How well a query's model words match a name, strongest 0: the whole name of a numbered model
/// (letters and digits, "fable 5" is "Fable 5"), every word starting a word of the name, every word inside the name,
/// else 3 (it matched the id or the harness name).
export function matchStrength(name: string, queryWords: readonly string[]): number {
  const count = queryWords.length;
  if (count === 0) return 0;
  const { text, wordOffsets, flatName, numbered } = nameParts(name);
  const { flats, flatQuery } = compiled(queryWords);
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
      for (let w = 0; w < wordOffsets.length; w += 1) {
        if (flatName.startsWith(flat, wordOffsets[w]!)) {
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
let lastQuery: { ref?: readonly string[]; key: string; flats: string[]; flatQuery: string } | undefined;
function compiled(queryWords: readonly string[]): { flats: string[]; flatQuery: string } {
  if (lastQuery?.ref === queryWords) return lastQuery;
  const key = queryWords.join("\u0000");
  if (lastQuery?.key !== key) {
    const flats = queryWords.map((word) => words(word).join(""));
    lastQuery = { ref: queryWords, key, flats, flatQuery: flats.join("") };
  } else lastQuery.ref = queryWords;
  return lastQuery;
}

/// A name lowercased, its word offsets in `flatName`, `flatName`, and whether it states a version: once per name.
type NameParts = { text: string; wordOffsets: Uint16Array; flatName: string; numbered: boolean };
const partsKept = new Map<string, NameParts>();
function nameParts(name: string): NameParts {
  let parts = partsKept.get(name);
  if (parts) return parts;
  const nameWords = words(name);
  const wordOffsets = new Uint16Array(nameWords.length);
  let offset = 0;
  for (let i = 0; i < nameWords.length; i += 1) {
    wordOffsets[i] = offset;
    offset += nameWords[i]!.length;
  }
  parts = {
    text: name.toLowerCase(),
    wordOffsets,
    flatName: nameWords.join(""),
    numbered: versionKey(name).version.length > 0,
  };
  if (partsKept.size >= KEYS_KEPT) partsKept.clear();
  partsKept.set(name, parts);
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

/// `rows` with each line's models newest first in the places that line's models had, and with a
/// search's stronger matches (`strength`, 0 strongest) ahead of weaker ones. Rows of one line, one
/// strength and one version keep their order. The same array when nothing moves.
export function newestFirst<T>(
  rows: readonly T[],
  nameOf: (row: T) => string,
  strength?: (row: T) => number,
  fixed?: (row: T) => boolean,
): readonly T[] {
  const len = rows.length;
  if (len < 2) return rows;
  const items: { row: T; index: number; name: string; key: VersionKey; strength: number }[] = [];
  const numbered = new Set<string>();
  let minStrength = Infinity;
  let maxStrength = -Infinity;
  for (let index = 0; index < len; index += 1) {
    const row = rows[index]!;
    const name = nameOf(row);
    const key = versionKey(name);
    const s = strength ? strength(row) : 0;
    if (s < minStrength) minStrength = s;
    if (s > maxStrength) maxStrength = s;
    if (key.version.length > 0) numbered.add(key.line);
    items.push({ row, index, name, key, strength: s });
  }
  // Stronger matches first; the sort is stable, so each strength keeps the list's order.
  if (strength && minStrength < maxStrength) items.sort((a, b) => a.strength - b.strength);
  const lines = new Map<string, number[]>();
  for (let at = 0; at < len; at += 1) {
    const item = items[at]!;
    // The agent's Default is no line's version, and a `fixed` row (one that can't be picked) never
    // takes another's place: each stays in its own.
    if (isDefaultChoiceName(item.name) || fixed?.(item.row)) continue;
    const line = `${item.strength}\u0000${lineOf(item.key, numbered)}`;
    const places = lines.get(line);
    if (places) places.push(at);
    else lines.set(line, [at]);
  }
  const ordered = items.slice();
  for (const places of lines.values()) {
    if (places.length < 2) continue;
    const members: (typeof items)[number][] = [];
    for (let i = 0; i < places.length; i += 1) members.push(items[places[i]!]!);
    members.sort((a, b) => compareVersions(a.key, b.key) || a.index - b.index);
    for (let slot = 0; slot < places.length; slot += 1) ordered[places[slot]!] = members[slot]!;
  }
  let moved = false;
  for (let at = 0; at < len; at += 1) {
    if (ordered[at]!.index !== at) {
      moved = true;
      break;
    }
  }
  if (!moved) return rows;
  const out: T[] = [];
  for (let at = 0; at < len; at += 1) out.push(ordered[at]!.row);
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
  if (rows.length < 2) return rows;
  const out: T[] = [];
  let changed = false;
  for (let start = 0; start < rows.length;) {
    const section = sectionOf(rows[start]!);
    let end = start + 1;
    while (end < rows.length && sectionOf(rows[end]!) === section) end += 1;
    if (start === 0 && end === rows.length) return newestFirst(rows, nameOf, strength);
    const run = rows.slice(start, end);
    const ranked = newestFirst(run, nameOf, strength);
    if (ranked !== run) changed = true;
    for (let i = 0; i < ranked.length; i += 1) out.push(ranked[i]!);
    start = end;
  }
  return changed ? out : rows;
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
