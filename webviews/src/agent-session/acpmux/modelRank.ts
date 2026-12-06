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

import { isDefaultChoice } from "./defaultChoice";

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
  /// The version's numbers ("5.10" is [5, 10]); none for a name without one. Shared by every name of
  /// one version (`shared`): never changed.
  version: readonly number[];
  /// The snapshot date as yyyymmdd (a month alone is day 0); 0 for none.
  date: number;
};

const words = (text: string) => text.toLowerCase().match(/[\p{L}\p{N}]+/gu) ?? [];

/// Keys by name: a catalog lists one name many times (each provider, each search), and a router's
/// thousands of names are read on every key. Bounded; past it, the next read starts over.
const KEYS_KEPT = 50_000;
const keysKept = new Map<string, VersionKey>();

/// What many names share, held once: a version's numbers, a line, a name's word lengths. A router's
/// thousands of names hold a few dozen of each, and an array or string apiece was most of what the menu
/// kept for them (cmux#74194: the page's first full collection fell on a key). Bounded with the keys.
const sharedKept = new Map<string, readonly number[] | string>();
function shared<T extends readonly number[] | string>(key: string, make: () => T): T {
  let value = sharedKept.get(key) as T | undefined;
  if (value === undefined) {
    if (sharedKept.size >= KEYS_KEPT) sharedKept.clear();
    sharedKept.set(key, (value = make()));
  }
  return value;
}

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
  // A word with digits is the version or a size, except its letters before them: "R1" and "V3"
  // are the lines "r" and "v", so DeepSeek R1 and DeepSeek V3 stay apart.
  const line = words(undated)
    .map((word) => (/\d/u.test(word) ? (/^\p{L}+(?=\d)/u.exec(word)?.[0] ?? "") : word))
    .filter(Boolean)
    .join(" ");
  const version = found?.[0] ?? "";
  key = {
    line: shared(`l${line}`, () => line),
    version: shared(`v${version}`, () => (version ? version.split(".").map(Number) : [])),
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

/// How well a query's model words match a name, strongest 0: the whole name of a numbered model
/// (letters and digits, "fable 5" is "Fable 5"), every word starting a word of the name, every word inside the name,
/// else 3 (it matched the id or the harness name).
export function matchStrength(name: string, queryWords: readonly string[]): number {
  if (queryWords.length === 0) return 0;
  const { text, wordLengths, flatName, numbered } = nameParts(name);
  const { flats, flatQuery } = compiled(queryWords);
  // A name with no version that the query spells names its line ("fable"), not one model: its
  // numbered models stay ahead of it.
  if (flatQuery !== "" && flatQuery === flatName && numbered) return 0;
  const starts = (word: string, index: number) => {
    const flat = flats[index]!;
    if (flat === "") return false;
    for (let at = text.indexOf(word); at >= 0; at = text.indexOf(word, at + 1))
      if (at === 0 || !letterOrDigit(text, at - 1)) return true;
    // "opus55" starts "Opus 5.5": the word's letters and digits start a run of the name's words. Read in
    // place: a router's names hold "op" inside a word ("copy") by the thousand (cmux#74194).
    let at = 0;
    for (const length of wordLengths) {
      if (flatName.startsWith(flat, at)) return true;
      at += length;
    }
    return false;
  };
  if (queryWords.every(starts)) return 1;
  const inside = (word: string, index: number) => text.includes(word) || flatName.includes(flats[index]! || "\u0000");
  return queryWords.every(inside) ? 2 : 3;
}

/// A query's words with only their letters and digits, and those joined: once per query, not per name.
let lastQuery: { words: readonly string[]; key: string; flats: string[]; flatQuery: string } | undefined;
function compiled(queryWords: readonly string[]): { flats: string[]; flatQuery: string } {
  // The same words array, as each name of one query asks: no join per name.
  if (lastQuery?.words === queryWords) return lastQuery;
  const key = queryWords.join("\u0000");
  if (lastQuery?.key !== key) {
    const flats = queryWords.map((word) => words(word).join(""));
    lastQuery = { words: queryWords, key, flats, flatQuery: flats.join("") };
  } else lastQuery = { ...lastQuery, words: queryWords };
  return lastQuery;
}

/// Whether the character at `at` is a letter or a digit: ASCII by its code, the rest by Unicode class.
function letterOrDigit(text: string, at: number): boolean {
  const code = text.charCodeAt(at);
  if (code < 128) return (code >= 48 && code <= 57) || (code >= 97 && code <= 122) || (code >= 65 && code <= 90);
  return /[\p{L}\p{N}]/u.test(text[at]!);
}

/// A name lowercased (`text`) and with only its letters and digits (`flatName`), as kept for its rank: what a
/// search matches the name against too (modelQuery.ts `searchKeys`), so each is held once per name.
export function nameForms(name: string): Readonly<{ text: string; flatName: string }> {
  return nameParts(name);
}

/// Reads a name's rank keys (its version key and its words) into the caches: a catalog's names when it is
/// indexed, so the first key that orders a router's thousands of matches reads them, not parses them
/// (cmux#74194: parsing 1,350 names took most of 2.5 ms of one key).
export function readName(name: string): void {
  nameParts(name);
}

/// A name lowercased, its words' lengths, the words joined, and whether it states a version: once per name,
/// not per key. A router's thousands of names are kept, so each keeps few objects: no typed array (an array
/// buffer each made the collector's pause longer) and no string per word, as `flatName` holds their
/// letters (cmux#74194).
type NameParts = { text: string; wordLengths: readonly number[]; flatName: string; numbered: boolean };
const partsKept = new Map<string, NameParts>();
function nameParts(name: string): NameParts {
  let parts = partsKept.get(name);
  if (parts) return parts;
  const nameWords = words(name);
  const text = name.toLowerCase();
  const lengths = nameWords.map((word) => word.length);
  parts = {
    text,
    wordLengths: shared(`w${lengths.join(",")}`, () => lengths),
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
  const count = rows.length;
  if (count < 2) return rows;
  // Each row's key and strength by its index, read once (cmux#74194: a router's thousands of matches are
  // ordered on a key, so no object or string is made per row).
  const keys = new Array<VersionKey>(count);
  const strengths = new Array<number>(count);
  let small = true;
  for (let index = 0; index < count; index++) {
    const row = rows[index]!;
    keys[index] = versionKey(nameOf(row));
    const value = strength?.(row) ?? 0;
    strengths[index] = value;
    if (!(Number.isInteger(value) && value >= 0 && value < 16)) small = false;
  }
  // Stronger matches first; each strength keeps the list's order (a stable sort: counted when the
  // strengths are small whole numbers, as matchStrength's are).
  let order: number[];
  if (!strength) order = Array.from({ length: count }, (_, index) => index);
  else if (small) {
    const starts = new Array<number>(17).fill(0);
    for (const value of strengths) starts[value + 1]! += 1;
    for (let value = 1; value <= 16; value++) starts[value]! += starts[value - 1]!;
    order = new Array<number>(count);
    for (let index = 0; index < count; index++) order[starts[strengths[index]!]!++] = index;
  } else
    order = Array.from({ length: count }, (_, index) => index).sort((a, b) => strengths[a]! - strengths[b]! || a - b);
  const numbered = new Set<string>();
  for (const key of keys) if (key.version.length > 0) numbered.add(key.line);
  // Each line's places, by strength then line.
  const lines = new Map<number, Map<string, number[]>>();
  for (let at = 0; at < count; at++) {
    const index = order[at]!;
    const row = rows[index]!;
    // The agent's Default is no line's version, and a `fixed` row (one that can't be picked) never
    // takes another's place: each stays in its own.
    if (isDefaultChoice({ id: "", name: nameOf(row) }) || fixed?.(row)) continue;
    let byLine = lines.get(strengths[index]!);
    if (!byLine) lines.set(strengths[index]!, (byLine = new Map()));
    const line = lineOf(keys[index]!, numbered);
    const places = byLine.get(line);
    if (places) places.push(at);
    else byLine.set(line, [at]);
  }
  const ordered = [...order];
  for (const byLine of lines.values())
    for (const places of byLine.values()) {
      if (places.length < 2) continue;
      const members = places.map((at) => order[at]!).sort((a, b) => compareVersions(keys[a]!, keys[b]!) || a - b);
      places.forEach((at, slot) => (ordered[at] = members[slot]!));
    }
  return ordered.every((index, at) => index === at) ? rows : ordered.map((index) => rows[index]!);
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
    const run = rows.slice(start, end);
    const ranked = newestFirst(run, nameOf, strength);
    if (ranked !== run) changed = true;
    out.push(...ranked);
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
  // Each row's key, detail and whether it is fixed, read once (cmux#74194: each shown row looked
  // through every folded row, reading its name each time; a router's tab without a menu shows hundreds
  // and folds thousands, and the garbage of those millions of reads filled the page's heap as the menu
  // opened, so its first full collection fell on a key).
  type Facts = { key: VersionKey; detail: string; fixed: boolean };
  const names = new Map<T, string>();
  const named = (row: T) => {
    let name = names.get(row);
    if (name === undefined) names.set(row, (name = nameOf(row)));
    return name;
  };
  const known = new Map<T, Facts>();
  const factsOf = (row: T): Facts => {
    let facts = known.get(row);
    if (!facts) {
      const name = named(row);
      // The part after " · " is a detail ("1M context"): a row takes only the place of one with the same.
      const cut = name.indexOf(" · ");
      const detail = cut < 0 ? "" : name.slice(cut + 3).split(" · ")[0]!;
      known.set(row, (facts = { key: versionKey(name), detail, fixed: options.fixed?.(row) ?? false }));
    }
    return facts;
  };
  const fixed = (row: T) => factsOf(row).fixed;
  const top = [...newestFirst(shown, named, undefined, fixed)];
  // The folded rows in slots that keep their places: a row that leaves is a hole, so each line's
  // slots stay where they are.
  const slots: (T | undefined)[] = [...newestFirst(more, named, undefined, fixed)];
  // Each line's folded slots that can take a shown row's place (not fixed, with a version), by line and
  // detail, in slot order.
  const byLine = new Map<string, number[]>();
  const lineOf = (facts: Facts) => `${facts.key.line}\u0000${facts.detail}`;
  slots.forEach((row, slot) => {
    const facts = factsOf(row!);
    if (facts.fixed || facts.key.version.length === 0) return;
    const line = lineOf(facts);
    const list = byLine.get(line);
    if (list) list.push(slot);
    else byLine.set(line, [slot]);
  });
  let moved = false;
  for (let at = 0; at < top.length; at += 1) {
    const row = top[at]!;
    const facts = factsOf(row);
    if (facts.fixed || facts.key.version.length === 0) continue;
    const line = byLine.get(lineOf(facts));
    if (!line) continue;
    // The biggest version above this row's; at one version, the first slot.
    let best = -1;
    let bestKey: VersionKey | undefined;
    for (const slot of line) {
      const candidate = slots[slot];
      if (candidate === undefined) continue;
      const other = factsOf(candidate).key;
      if (!biggerVersion(other.version, facts.key.version)) continue;
      if (best < 0 || compareVersions(other, bestKey!) < 0) {
        best = slot;
        bestKey = other;
      }
    }
    if (best < 0) continue;
    top[at] = slots[best]!;
    moved = true;
    if (options.keep?.(row)) {
      // The running model stays shown, right after the row that took its place.
      slots[best] = undefined;
      top.splice(at + 1, 0, row);
      at += 1;
    } else slots[best] = row;
  }
  const rest = slots.filter((row): row is T => row !== undefined);
  return { shown: top, more: moved ? [...newestFirst(rest, named, undefined, fixed)] : rest };
}

/// Whether version `a` is strictly bigger than `b`, number by number (5.10 above 5.9, 5.1 above 5).
function biggerVersion(a: readonly number[], b: readonly number[]): boolean {
  for (let index = 0; index < Math.max(a.length, b.length); index += 1) {
    const difference = (a[index] ?? -1) - (b[index] ?? -1);
    if (difference !== 0) return difference > 0;
  }
  return false;
}
