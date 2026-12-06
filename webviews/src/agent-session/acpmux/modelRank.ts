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

import { isDefaultName } from "./defaultChoice";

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

const WORDS = /[\p{L}\p{N}]+/gu;
const words = (text: string) => text.toLowerCase().match(WORDS) ?? [];

/// Keys by name: a catalog lists one name many times (each provider, each search), and a router's
/// thousands of names are read on every key. Bounded; past it, the next read starts over.
const KEYS_KEPT = 50_000;
const keysKept = new Map<string, VersionKey>();

/// What many names share, held once: a line, a version's numbers, a name's word lengths. A router's
/// thousands of names hold a few dozen of each, and an array or string apiece was most of what the menu
/// kept for them (cmux#74194: the page's first full collection fell on a key). Each is found by what it
/// is, with no key made for it: a string of each name made only to look it up was garbage the menu's open
/// made by the thousand. Bounded with the keys.
const linesKept = new Map<string, string>();
const versionsKept = new Map<string, readonly number[]>();
const lengthsKept = new Map<number, (readonly number[])[]>();
let lengthsCount = 0;
function sharedLine(line: string): string {
  const kept = linesKept.get(line);
  if (kept !== undefined) return kept;
  if (linesKept.size >= KEYS_KEPT) linesKept.clear();
  linesKept.set(line, line);
  return line;
}
function sharedVersion(version: string): readonly number[] {
  let kept = versionsKept.get(version);
  if (kept === undefined) {
    if (versionsKept.size >= KEYS_KEPT) versionsKept.clear();
    versionsKept.set(version, (kept = version ? version.split(".").map(Number) : []));
  }
  return kept;
}
/// The lengths of `words`, as an array shared by every name of those lengths.
function sharedLengths(words: readonly string[]): readonly number[] {
  let hash = words.length;
  for (const word of words) hash = (Math.imul(hash, 31) + word.length) | 0;
  let bucket = lengthsKept.get(hash);
  if (bucket)
    for (const lengths of bucket)
      if (lengths.length === words.length && lengths.every((length, at) => length === words[at]!.length))
        return lengths;
  if (lengthsCount >= KEYS_KEPT) {
    lengthsKept.clear();
    lengthsCount = 0;
    bucket = undefined;
  }
  const lengths = words.map((word) => word.length);
  if (bucket) bucket.push(lengths);
  else lengthsKept.set(hash, [lengths]);
  lengthsCount += 1;
  return lengths;
}

/// A name's line (VersionKey `line`) from its text without a date: its words lowercased, a word with a digit
/// cut to the letters before it ("R1" is "r", "70B" none), joined by spaces. Read in place for ASCII text,
/// the words made only as they join; other text by its Unicode classes.
function lineOfText(text: string): string {
  const lower = text.toLowerCase();
  let line = "";
  for (let at = 0; at < lower.length;) {
    let code = lower.charCodeAt(at);
    if (code >= 128) return unicodeLine(lower);
    if (!asciiLetter(code) && !asciiDigit(code)) {
      at += 1;
      continue;
    }
    const start = at;
    let digit = false;
    for (; at < lower.length; at++) {
      code = lower.charCodeAt(at);
      if (code >= 128) return unicodeLine(lower);
      if (asciiDigit(code)) digit = true;
      else if (!asciiLetter(code)) break;
    }
    // A word with a digit keeps the letters before its first digit, when it starts with letters.
    let end = at;
    if (digit) {
      let first = start;
      while (first < at && asciiLetter(lower.charCodeAt(first))) first += 1;
      if (first === start) continue;
      end = first;
    }
    const part = lower.slice(start, end);
    line = line === "" ? part : `${line} ${part}`;
  }
  return line;
}
const asciiLetter = (code: number) => (code >= 97 && code <= 122) || (code >= 65 && code <= 90);
const asciiDigit = (code: number) => code >= 48 && code <= 57;
function unicodeLine(lower: string): string {
  return (lower.match(/[\p{L}\p{N}]+/gu) ?? [])
    .map((word) => (/\d/u.test(word) ? (/^\p{L}+(?=\d)/u.exec(word)?.[0] ?? "") : word))
    .filter(Boolean)
    .join(" ");
}

/// The line, version and date a model's name states. The part after " · " is a detail
/// ("Opus 5.5 · 1M context"), never the version.
export function versionKey(name: string): VersionKey {
  let key = keysKept.get(name);
  if (key) return key;
  const cut = name.indexOf(" · ");
  const head = cut < 0 ? name : name.slice(0, cut);
  const dated = DATE.exec(head);
  const date = dated ? Number(dated[1]) * 10_000 + Number(dated[2]) * 100 + Number(dated[3] ?? 0) : 0;
  const undated = dated ? head.slice(0, dated.index) + " " + head.slice(dated.index + dated[0].length) : head;
  const found = VERSION.exec(undated);
  // A word with digits is the version or a size, except its letters before them: "R1" and "V3"
  // are the lines "r" and "v", so DeepSeek R1 and DeepSeek V3 stay apart.
  key = { line: sharedLine(lineOfText(undated)), version: sharedVersion(found?.[0] ?? ""), date };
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
  return strengthOf(nameParts(name), queryWords);
}

/// `matchStrength` of a name's parts, read already.
function strengthOf(parts: NameParts, queryWords: readonly string[]): number {
  if (queryWords.length === 0) return 0;
  const { flats, flatQuery } = compiled(queryWords);
  // A name with no version that the query spells names its line ("fable"), not one model: its
  // numbered models stay ahead of it.
  if (flatQuery !== "" && flatQuery === parts.flatName && parts.numbered) return 0;
  // Read for each of a router's thousands of matches as a key orders them: plain loops, no function made
  // per name (cmux#74194).
  let every = true;
  for (let index = 0; index < queryWords.length; index++)
    if (!startsWord(parts, queryWords[index]!, flats[index]!)) {
      every = false;
      break;
    }
  if (every) return 1;
  for (let index = 0; index < queryWords.length; index++) {
    const word = queryWords[index]!;
    if (!parts.text.includes(word) && !parts.flatName.includes(flats[index]! || "\u0000")) return 3;
  }
  return 2;
}

/// Whether `word` (its letters and digits `flat`) starts a word of the name, or its letters and digits start
/// a run of the name's words ("opus55" starts "Opus 5.5"). Read in place: a router's names hold "op" inside
/// a word ("copy") by the thousand (cmux#74194).
function startsWord(parts: NameParts, word: string, flat: string): boolean {
  if (flat === "") return false;
  const { text, wordLengths, flatName } = parts;
  for (let at = text.indexOf(word); at >= 0; at = text.indexOf(word, at + 1))
    if (at === 0 || !letterOrDigit(text, at - 1)) return true;
  let at = 0;
  for (let index = 0; index < wordLengths.length; index++) {
    if (flatName.startsWith(flat, at)) return true;
    at += wordLengths[index]!;
  }
  return false;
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
export type NameParts = { text: string; wordLengths: readonly number[]; flatName: string; numbered: boolean };
const partsKept = new Map<string, NameParts>();
function nameParts(name: string): NameParts {
  let parts = partsKept.get(name);
  if (parts) return parts;
  const text = name.toLowerCase();
  const nameWords = text.match(WORDS) ?? [];
  parts = {
    text,
    wordLengths: sharedLengths(nameWords),
    flatName: nameWords.length === 1 ? nameWords[0]! : nameWords.join(""),
    numbered: versionKey(name).version.length > 0,
  };
  if (partsKept.size >= KEYS_KEPT) partsKept.clear();
  partsKept.set(name, parts);
  return parts;
}

/// The line a model belongs to: its own, or for a name with no version that ends in alias words
/// the numbered line those words follow ("Claude Fable Latest" joins "claude fable").
function lineOf(key: VersionKey, numbered: () => ReadonlySet<string>): string {
  if (key.version.length > 0) return key.line;
  const parts = key.line.split(" ");
  while (parts.length > 1 && ALIAS_WORDS.has(parts.at(-1)!)) {
    parts.pop();
    const line = parts.join(" ");
    if (numbered().has(line)) return line;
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
  // The agent's Default, by name: each name read once.
  const defaults = new Uint8Array(count);
  let small = true;
  for (let index = 0; index < count; index++) {
    const row = rows[index]!;
    const name = nameOf(row);
    keys[index] = versionKey(name);
    if (isDefaultName(name)) defaults[index] = 1;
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
  // The lines with a numbered model, read only when a row with no version ends in an alias word.
  let numberedLines: Set<string> | undefined;
  const numbered = () => {
    if (numberedLines) return numberedLines;
    numberedLines = new Set<string>();
    for (const key of keys) if (key.version.length > 0) numberedLines.add(key.line);
    return numberedLines;
  };
  // Each line's places, by strength then line.
  const lines = new Map<number, Map<string, number[]>>();
  for (let at = 0; at < count; at++) {
    const index = order[at]!;
    const row = rows[index]!;
    // The agent's Default is no line's version, and a `fixed` row (one that can't be picked) never
    // takes another's place: each stays in its own.
    if (defaults[index] === 1 || fixed?.(row)) continue;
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

/// A list's names read once for the order of any of its rows (`newestFirstRanked`): each name's line as a
/// number, whether it states a version, whether it is the agent's Default (it keeps its place), its words
/// (for a match's strength), and every name in version order (`compareVersions`, then place). A search
/// orders a router's thousands of matches on each key: read from here, that is a few passes over arrays,
/// with no lookup by name or line (cmux#74194: each key read every match's version key, strength and line
/// from maps, 1 ms of a key over 10,000 models).
export type RankTable = {
  readonly size: number;
  readonly lineCount: number;
  readonly lineOf: Int32Array;
  readonly numbered: Uint8Array;
  readonly stays: Uint8Array;
  readonly parts: readonly NameParts[];
  readonly byVersion: Int32Array;
  /// A name with no version whose line ends in alias words ("Claude Fable Latest"): the lines of the
  /// table it joins when a row of them has a version, in the order `lineOf` tries them.
  readonly aliases: ReadonlyMap<number, Int32Array>;
  /// 1 where `aliases` holds the name: read for each row, so the map is read only for those.
  readonly aliased: Uint8Array;
};

export function rankTable(names: readonly string[]): RankTable {
  const size = names.length;
  const lineOf = new Int32Array(size);
  const numbered = new Uint8Array(size);
  const stays = new Uint8Array(size);
  const parts = new Array<NameParts>(size);
  const keys = new Array<VersionKey>(size);
  const lineIds = new Map<string, number>();
  // Each version and date once (a router's thousands of names state a few dozen), ordered once.
  const pairs = new Map<readonly number[], Map<number, number>>();
  const pairOf = new Int32Array(size);
  const firstOfPair: number[] = [];
  for (let at = 0; at < size; at++) {
    const name = names[at]!;
    const key = versionKey(name);
    keys[at] = key;
    let line = lineIds.get(key.line);
    if (line === undefined) lineIds.set(key.line, (line = lineIds.size));
    lineOf[at] = line;
    if (key.version.length > 0) numbered[at] = 1;
    if (isDefaultName(name)) stays[at] = 1;
    parts[at] = nameParts(name);
    let byDate = pairs.get(key.version);
    if (!byDate) pairs.set(key.version, (byDate = new Map()));
    let pair = byDate.get(key.date);
    if (pair === undefined) {
      byDate.set(key.date, (pair = firstOfPair.length));
      firstOfPair.push(at);
    }
    pairOf[at] = pair;
  }
  const sorted = firstOfPair
    .map((_, pair) => pair)
    .sort((a, b) => compareVersions(keys[firstOfPair[a]!]!, keys[firstOfPair[b]!]!));
  // Versions and dates `compareVersions` ties (two arrays of one version, as a cleared cache makes) share a rank.
  const rankOfPair = new Int32Array(firstOfPair.length);
  let ranks = 0;
  for (let at = 0; at < sorted.length; at++) {
    if (at > 0 && compareVersions(keys[firstOfPair[sorted[at - 1]!]!]!, keys[firstOfPair[sorted[at]!]!]!) !== 0)
      ranks += 1;
    rankOfPair[sorted[at]!] = ranks;
  }
  // Every name by its version's rank, each rank's names in their places.
  const starts = new Int32Array(ranks + 2);
  for (let at = 0; at < size; at++) starts[rankOfPair[pairOf[at]!]! + 1]! += 1;
  for (let rank = 1; rank <= ranks + 1; rank++) starts[rank]! += starts[rank - 1]!;
  const byVersion = new Int32Array(size);
  for (let at = 0; at < size; at++) byVersion[starts[rankOfPair[pairOf[at]!]!]!++] = at;
  const aliases = new Map<number, Int32Array>();
  const aliased = new Uint8Array(size);
  for (let at = 0; at < size; at++) {
    if (numbered[at] === 1) continue;
    const words = keys[at]!.line.split(" ");
    const joins: number[] = [];
    while (words.length > 1 && ALIAS_WORDS.has(words.at(-1)!)) {
      words.pop();
      const line = lineIds.get(words.join(" "));
      if (line !== undefined) joins.push(line);
    }
    if (joins.length === 0) continue;
    aliases.set(at, Int32Array.from(joins));
    aliased[at] = 1;
  }
  return { size, lineCount: lineIds.size, lineOf, numbered, stays, parts, byVersion, aliases, aliased };
}

/// `newestFirst` of rows named in `table` (`ids`: each row's place in it, increasing) by their strength as
/// matches of `queryWords`: the same order, read from the table's arrays.
export function newestFirstRanked<T>(
  rows: readonly T[],
  ids: ArrayLike<number>,
  table: RankTable,
  queryWords: readonly string[],
): readonly T[] {
  const count = rows.length;
  if (count < 2) return rows;
  const { lineOf, stays, lineCount } = table;
  const strengths = new Uint8Array(count);
  let weakest = 0;
  for (let at = 0; at < count; at++) {
    const strength = strengthOf(table.parts[ids[at]!]!, queryWords);
    strengths[at] = strength;
    if (strength > weakest) weakest = strength;
  }
  // Stronger matches first, each strength in the list's order.
  const firsts = new Int32Array(weakest + 2);
  for (let at = 0; at < count; at++) firsts[strengths[at]! + 1]! += 1;
  for (let strength = 1; strength <= weakest + 1; strength++) firsts[strength]! += firsts[strength - 1]!;
  const order = new Int32Array(count);
  for (let at = 0; at < count; at++) order[firsts[strengths[at]!]!++] = at;
  // Each row's line: a name with no version ending in alias words joins the first line it names that a
  // row with a version holds (`lineOf`).
  const line = new Int32Array(count);
  let held: Uint8Array | undefined;
  for (let at = 0; at < count; at++) {
    const id = ids[at]!;
    line[at] = lineOf[id]!;
    if (table.aliased[id] !== 1) continue;
    const joins = table.aliases.get(id)!;
    if (!held) {
      held = new Uint8Array(lineCount);
      for (let other = 0; other < count; other++) if (table.numbered[ids[other]!] === 1) held[lineOf[ids[other]!]!] = 1;
    }
    for (const join of joins)
      if (held[join] === 1) {
        line[at] = join;
        break;
      }
  }
  // Each strength's lines, as buckets; each bucket's rows newest first (the table's version order, then
  // the list's), filled in that order.
  const bucketStarts = new Int32Array((weakest + 1) * lineCount + 1);
  const rowOf = new Int32Array(table.size).fill(-1);
  for (let at = 0; at < count; at++) {
    const id = ids[at]!;
    rowOf[id] = at;
    if (stays[id] !== 1) bucketStarts[strengths[at]! * lineCount + line[at]! + 1]! += 1;
  }
  for (let bucket = 1; bucket < bucketStarts.length; bucket++) bucketStarts[bucket]! += bucketStarts[bucket - 1]!;
  const fill = bucketStarts.slice();
  const members = new Int32Array(count);
  for (let at = 0; at < table.size; at++) {
    const id = table.byVersion[at]!;
    const row = rowOf[id]!;
    if (row < 0 || stays[id] === 1) continue;
    members[fill[strengths[row]! * lineCount + line[row]!]!++] = row;
  }
  // Each place of a line's rows, at one strength, takes that line's next newest row; the Default keeps its own.
  let moved = false;
  const ordered = new Int32Array(count);
  for (let at = 0; at < count; at++) {
    const row = order[at]!;
    const placed = stays[ids[row]!] === 1 ? row : members[bucketStarts[strengths[row]! * lineCount + line[row]!]!++]!;
    ordered[at] = placed;
    if (placed !== at) moved = true;
  }
  if (!moved) return rows;
  const out = new Array<T>(count);
  for (let at = 0; at < count; at++) out[at] = rows[ordered[at]!]!;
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
  // A router's tab without a menu shows hundreds and folds thousands (cmux#74194). Each shown row looked
  // through every folded row, reading its name each time, and then an object, a name and a line key kept
  // for each row: the garbage outlived the young generation's collections as the menu opened, so the page's
  // first full collection fell on a key of the search. Each row is read a few times, into arrays by slot.
  const isFixed = options.fixed;
  const fixed = isFixed ? (row: T) => isFixed(row) : undefined;
  const top = [...newestFirst(shown, nameOf, undefined, fixed)];
  // The folded rows in slots that keep their places: a row that leaves is a hole, so each line's
  // slots stay where they are.
  const slots: (T | undefined)[] = [...newestFirst(more, nameOf, undefined, fixed)];
  // Each folded slot's version key, when it can take a shown row's place (not fixed, with a version); by
  // line and detail, the slots that can, in slot order.
  const slotKeys = new Array<VersionKey | undefined>(slots.length);
  const byLine = new Map<string, number[]>();
  for (let slot = 0; slot < slots.length; slot++) {
    const row = slots[slot]!;
    const name = nameOf(row);
    const key = versionKey(name);
    if (key.version.length === 0 || isFixed?.(row)) continue;
    slotKeys[slot] = key;
    const line = lineKey(key, name);
    const list = byLine.get(line);
    if (list) list.push(slot);
    else byLine.set(line, [slot]);
  }
  let moved = false;
  for (let at = 0; at < top.length; at += 1) {
    const row = top[at]!;
    const name = nameOf(row);
    const key = versionKey(name);
    if (key.version.length === 0 || isFixed?.(row)) continue;
    const line = byLine.get(lineKey(key, name));
    if (!line) continue;
    // The biggest version above this row's; at one version, the first slot.
    let best = -1;
    let bestKey: VersionKey | undefined;
    for (const slot of line) {
      const other = slotKeys[slot];
      if (other === undefined || slots[slot] === undefined) continue;
      if (!biggerVersion(other.version, key.version)) continue;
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
    } else {
      // The row that left takes the slot, with its own key: a later shown row of its line may take it.
      slots[best] = row;
      slotKeys[best] = key;
    }
  }
  const rest = slots.filter((row): row is T => row !== undefined);
  return { shown: top, more: moved ? [...newestFirst(rest, nameOf, undefined, fixed)] : rest };
}

/// The line a row trades places in (newestFirstInPlaces): its version key's line and its name's detail, the
/// part after " · " ("1M context"). The line alone when the detail is empty: a line holds no NUL, so the two
/// never meet.
function lineKey(key: VersionKey, name: string): string {
  const cut = name.indexOf(" · ");
  if (cut < 0) return key.line;
  const end = name.indexOf(" · ", cut + 3);
  const detail = name.slice(cut + 3, end < 0 ? undefined : end);
  return detail === "" ? key.line : `${key.line}\u0000${detail}`;
}

/// Whether version `a` is strictly bigger than `b`, number by number (5.10 above 5.9, 5.1 above 5).
function biggerVersion(a: readonly number[], b: readonly number[]): boolean {
  for (let index = 0; index < Math.max(a.length, b.length); index += 1) {
    const difference = (a[index] ?? -1) - (b[index] ?? -1);
    if (difference !== 0) return difference > 0;
  }
  return false;
}
