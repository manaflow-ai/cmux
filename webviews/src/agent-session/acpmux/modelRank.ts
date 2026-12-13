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
//
// Across the lines of one brand (the words before the version: "Gemini", "GPT", "Opus"), the newest
// generation comes first, then the tier within the generation, in the catalog's tier order
// (web/data/model-catalog/model-order.json: a flagship or codename, then Pro, Flash, Flash Lite),
// then a Preview or experimental model after the stable one of its tier (Leo 2026-12-08: "the
// ordering of the gemini models on main is awkward"; Antigravity's menu listed Gemini 4 Neon,
// Gemini 3.1 Pro Preview, Gemini 3.8 Flash, Gemini 3.5 Flash Lite, then Gemini 4 Hydrogen). One
// rule for every harness: models of one generation and tier keep the menu's order, so GPT-6.2 Astra
// still stays after GPT-6.1 Sol, and other brands keep their places.

import modelOrder from "../../../../web/data/model-catalog/model-order.json";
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
  /// The version's numbers ("5.10" is [5, 10]); none for a name without one.
  version: number[];
  /// The snapshot date as yyyymmdd (a month alone is day 0); 0 for none.
  date: number;
  /// The brand: the words before the version ("gemini" of "Gemini 3.8 Flash", "gpt" of "GPT-6.2
  /// Sol"); "" for a name without a version or with nothing before it.
  brand: string;
  /// The catalog tier the words after the version start with (`TIERS`, 1 first); 0 for a flagship
  /// or codename ("Gemini 4 Neon") and for a tier the catalog does not name.
  tier: number;
  /// A Preview or experimental release ("Gemini 3.1 Pro Preview").
  prerelease: boolean;
};

const words = (text: string) => text.toLowerCase().match(/[\p{L}\p{N}]+/gu) ?? [];

/// The catalog's tiers within a generation, first to last, each as its words ("flash lite").
const TIERS: readonly string[][] = modelOrder.tiers.map((tier) => words(tier));
/// Words that mark a release before its stable one ("Gemini 3.1 Pro Preview").
const PRERELEASE_WORDS: ReadonlySet<string> = new Set(modelOrder.prerelease);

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
  const after = found ? words(undated.slice(found.index + found[0].length)) : [];
  key = {
    // A word with digits is the version or a size, except its letters before them: "R1" and "V3"
    // are the lines "r" and "v", so DeepSeek R1 and DeepSeek V3 stay apart.
    line: words(undated)
      .map((word) => (/\d/u.test(word) ? (/^\p{L}+(?=\d)/u.exec(word)?.[0] ?? "") : word))
      .filter(Boolean)
      .join(" "),
    version: found ? found[0].split(".").map(Number) : [],
    date,
    brand: found ? words(undated.slice(0, found.index)).join(" ") : "",
    tier: tierOf(after),
    prerelease: after.some((word) => PRERELEASE_WORDS.has(word)),
  };
  if (keysKept.size >= KEYS_KEPT) keysKept.clear();
  keysKept.set(name, key);
  return key;
}

/// The longest catalog tier that `after` (the words after the version) starts with, 1 first; 0 for none.
function tierOf(after: readonly string[]): number {
  let best = 0;
  let length = 0;
  TIERS.forEach((tier, index) => {
    if (tier.length > length && tier.every((word, at) => after[at] === word)) {
      best = index + 1;
      length = tier.length;
    }
  });
  return best;
}

/// Negative when `a` comes first within one brand: the newer generation (the version's first
/// number), then the catalog's tier, then a stable release before a Preview. 0 for models of one
/// generation, tier and stage, which keep the list's order.
export function compareGenerations(a: VersionKey, b: VersionKey): number {
  return (b.version[0] ?? -1) - (a.version[0] ?? -1) || a.tier - b.tier || Number(a.prerelease) - Number(b.prerelease);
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
  const { text, nameWords, flatName, numbered } = nameParts(name);
  const { flats, flatQuery } = compiled(queryWords);
  // A name with no version that the query spells names its line ("fable"), not one model: its
  // numbered models stay ahead of it.
  if (flatQuery !== "" && flatQuery === flatName && numbered) return 0;
  const starts = (word: string, index: number) => {
    const flat = flats[index]!;
    if (flat === "") return false;
    for (let at = text.indexOf(word); at >= 0; at = text.indexOf(word, at + 1))
      if (at === 0 || !/[\p{L}\p{N}]/u.test(text[at - 1]!)) return true;
    // "opus55" starts "Opus 5.5": the word's letters and digits start a run of the name's words.
    let tail = flatName;
    for (const part of nameWords) {
      if (tail.startsWith(flat)) return true;
      tail = tail.slice(part.length);
    }
    return false;
  };
  if (queryWords.every(starts)) return 1;
  const inside = (word: string, index: number) => text.includes(word) || flatName.includes(flats[index]! || "\u0000");
  return queryWords.every(inside) ? 2 : 3;
}

/// A query's words with only their letters and digits, and those joined: once per query, not per name.
let lastQuery: { key: string; flats: string[]; flatQuery: string } | undefined;
function compiled(queryWords: readonly string[]): { flats: string[]; flatQuery: string } {
  const key = queryWords.join("\u0000");
  if (lastQuery?.key !== key) {
    const flats = queryWords.map((word) => words(word).join(""));
    lastQuery = { key, flats, flatQuery: flats.join("") };
  }
  return lastQuery;
}

/// A name lowercased, its words, those joined, and whether it states a version: once per name.
type NameParts = { text: string; nameWords: string[]; flatName: string; numbered: boolean };
const partsKept = new Map<string, NameParts>();
function nameParts(name: string): NameParts {
  let parts = partsKept.get(name);
  if (parts) return parts;
  const nameWords = words(name);
  parts = {
    text: name.toLowerCase(),
    nameWords,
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
  if (rows.length < 2) return rows;
  const items = rows.map((row, index) => ({
    row,
    index,
    key: versionKey(nameOf(row)),
    strength: strength?.(row) ?? 0,
  }));
  // Stronger matches first; the sort is stable, so each strength keeps the list's order.
  if (strength) items.sort((a, b) => a.strength - b.strength);
  const numbered = new Set(items.filter((item) => item.key.version.length > 0).map((item) => item.key.line));
  const lines = new Map<string, number[]>();
  items.forEach((item, at) => {
    // The agent's Default is no line's version, and a `fixed` row (one that can't be picked) never
    // takes another's place: each stays in its own.
    if (isDefaultChoice({ id: "", name: nameOf(item.row) }) || fixed?.(item.row)) return;
    const line = `${item.strength}\u0000${lineOf(item.key, numbered)}`;
    const places = lines.get(line);
    if (places) places.push(at);
    else lines.set(line, [at]);
  });
  const ordered = [...items];
  for (const places of lines.values()) {
    if (places.length < 2) continue;
    const members = places.map((at) => items[at]!).sort((a, b) => compareVersions(a.key, b.key) || a.index - b.index);
    places.forEach((at, slot) => (ordered[at] = members[slot]!));
  }
  // Then each brand's numbered models, in the places they hold: newest generation first, then tier,
  // then stable before Preview; one generation, tier and stage keeps the order the lines gave it.
  const brands = new Map<string, number[]>();
  ordered.forEach((item, at) => {
    if (item.key.brand !== "gemini" || item.key.version.length === 0) return;
    if (isDefaultChoice({ id: "", name: nameOf(item.row) }) || fixed?.(item.row)) return;
    const brand = `${item.strength}\u0000${item.key.brand}`;
    const places = brands.get(brand);
    if (places) places.push(at);
    else brands.set(brand, [at]);
  });
  for (const places of brands.values()) {
    if (places.length < 2) continue;
    const members = places
      .map((at, slot) => ({ item: ordered[at]!, slot }))
      .sort((a, b) => compareGenerations(a.item.key, b.item.key) || a.slot - b.slot);
    places.forEach((at, slot) => (ordered[at] = members[slot]!.item));
  }
  return ordered.every((item, at) => item.index === at) ? rows : ordered.map((item) => item.row);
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
  const fixed = (row: T) => options.fixed?.(row) ?? false;
  const top = [...newestFirst(shown, nameOf, undefined, fixed)];
  let rest = [...newestFirst(more, nameOf, undefined, fixed)];
  const detail = (row: T) => nameOf(row).split(" · ")[1] ?? "";
  let moved = false;
  for (let at = 0; at < top.length; at += 1) {
    const row = top[at]!;
    const key = versionKey(nameOf(row));
    if (fixed(row) || key.version.length === 0) continue;
    let best = -1;
    rest.forEach((candidate, index) => {
      const other = versionKey(nameOf(candidate));
      if (fixed(candidate) || other.line !== key.line || detail(candidate) !== detail(row)) return;
      if (!biggerVersion(other.version, key.version)) return;
      if (best < 0 || compareVersions(other, versionKey(nameOf(rest[best]!))) < 0) best = index;
    });
    if (best < 0) continue;
    top[at] = rest[best]!;
    moved = true;
    if (options.keep?.(row)) {
      rest.splice(best, 1);
      top.splice(at + 1, 0, row);
      at += 1;
    } else rest[best] = row;
  }
  if (moved) {
    top.splice(0, top.length, ...newestFirst(top, nameOf, undefined, fixed));
    rest = [...newestFirst(rest, nameOf, undefined, fixed)];
  }
  return { shown: top, more: rest };
}

/// Whether version `a` is strictly bigger than `b`, number by number (5.10 above 5.9, 5.1 above 5).
function biggerVersion(a: readonly number[], b: readonly number[]): boolean {
  for (let index = 0; index < Math.max(a.length, b.length); index += 1) {
    const difference = (a[index] ?? -1) - (b[index] ?? -1);
    if (difference !== 0) return difference > 0;
  }
  return false;
}
