// The webviews' one list search (CMUX-2092, Lawrence 2026-12-04: "redo search from first principles,
// such that it is still fuzzy and good, and it is extremely performant ... reuse super performant
// search code everywhere across our app"). A list's search is cheap per key when the work that does
// not depend on the key is done once, so the parts are split by when they run:
//
//   - once per item, when the list is indexed: each field folded (find/fold.ts, the fold every find
//     uses), its letters and digits alone ("Opus 5.5" -> "opus55"), where its words start, and a
//     32-bit mask of the letters and digits it holds. An index made again for a changed list reuses
//     the work for every item whose key and fields did not change (`SearchIndex.build` `previous`).
//   - once per query: its words, each word's mask and letters-and-digits form.
//   - per item per key: a mask test first (one AND: an item missing a letter of a word is out
//     without reading its text), then the match tiers below on the few items left.
//   - typing on narrows: a query whose every word starts a word of a query searched a moment ago
//     only reads that query's matches (every tier keeps that rule, see `narrows`), and a query seen a
//     moment ago (a deleted letter) is the same answer again.
//   - the order is made only when asked (`search`; `filter` keeps the list's order), by one native
//     numeric sort of score and position packed in one number, not a comparator per pair.
//
// A word of the query matches a field by the first tier that fits, strongest first: the whole field,
// the field's start, a word's start, inside a word, the same in letters and digits alone ("gpt5" in
// "GPT-5", "opus55" in "Opus 5.5"), letters in order starting at a word's start, each next letter in
// the same word or at a later word's start ("snt" in "Sonnet", "gpm" in "GPT Mini"), and, only when those find nothing, one typo at a word's start for a word of
// 4 or more ("opsu" for "opus"): a near miss is a fallback, never noise among real matches, and the
// cheap mask test stays on for every query that has a match. The two fuzzy tiers are read only for a
// word no field holds as typed, and only in an item where a word starts with its first letter (a
// second mask), so a key costs native string searches for almost every item. Every word must match
// some field (in any order). The item's score adds its words' scores,
// each weighted by the field it matched in; a phrase typed as the field says it ranks higher; ties
// keep the list's order. Callers add their own order on top (`boost`, recents, versions).
import { foldFind } from "../find/fold";

/** One list's search configuration. */
export type SearchConfig<T> = {
  /** A stable identity per item (an id). An index made again reuses an item's work when its key and
   * fields are the same. */
  key(item: T): string;
  /** The texts an item is found by, strongest first (a name, then an id, then a group's name). */
  fields(item: T): readonly string[];
  /** Each field's weight, by position; a missing one is the last one given, else 1. */
  weights?: readonly number[];
  /** Added to a matched item's score: recents, pins, use counts. Read once per index. */
  boost?(item: T): number;
  /** Off: no typo tier (lists of ids and paths, where a near miss is noise). */
  typos?: boolean;
};

/** A match: the item, its position in the list, its score (higher first). */
export type SearchHit<T> = { readonly item: T; readonly index: number; readonly score: number };

/** A query's words as the matcher reads them. */
type Word = {
  text: string;
  flat: string;
  mask: number;
  /** The bit of `flat`'s first letter (0: none). */ first: number;
};
type Query = { key: string; words: Word[]; phrase: string };

/** Word-boundary and flat-offset tables for a field, built lazily only when a flat or fuzzy match needs them. */
type FieldDetail = {
  /** 1 where a word starts in `folded`. */
  starts: Uint8Array;
  /** `folded` offset of each `flat` character. */
  flatAt: Uint16Array | Uint32Array;
  /** The word (counted from 0) each `flat` character is in. */
  wordOf: Uint16Array | Uint32Array;
};

/** One field, prepared once. */
type Field = {
  /** Original raw text: used for exact rebuild reuse and lazy detail construction. */
  raw: string;
  folded: string;
  /** Letters and digits only. */
  flat: string;
  /** 32-bit mask of letters and digits in this field. */
  mask: number;
  /** 32-bit mask of letters and digits that start a word in this field. */
  startMask: number;
  detail?: FieldDetail;
};

const HISTORY = 32;
/** A posting list this close to the current scan costs more to set up than it saves. */
const CANDIDATE_MAX_FRACTION = 0.75;

// Tier scores. A weaker tier never outranks a stronger one in the same field.
const EXACT = 1000;
const FIELD_START = 900;
const WORD_START = 800;
const INSIDE = 600;
const FLAT_START = 560;
const FLAT_INSIDE = 500;
const IN_ORDER = 300;
const TYPO = 150;
const PHRASE_BONUS = 120;
/** The shortest word (letters and digits) the typo tier reads. */
const TYPO_MIN = 4;

/** Whether the code point is a letter or digit (any script). ASCII without a regex. */
const ALNUM = /[\p{L}\p{N}]/u;
function isAlnum(code: number): boolean {
  if (code < 128) return (code >= 97 && code <= 122) || (code >= 65 && code <= 90) || (code >= 48 && code <= 57);
  return ALNUM.test(String.fromCodePoint(code));
}

/** The bit a letter or digit sets in a mask: a-z one each, digits share 5, every other letter bit 31.
 * Only letters and digits set bits, in items and in queries alike, so a mask test never drops an item
 * a word could match (a word with no letters or digits has no bits, and only its text test applies). */
function bit(code: number): number {
  if (code >= 97 && code <= 122) return 1 << (code - 97);
  if (code >= 48 && code <= 57) return 1 << (26 + ((code - 48) % 5));
  return code > 127 ? 1 << 31 : 0;
}

/** `text`'s letters and digits alone, and their mask; code point by code point, so a letter past
 * U+FFFF (two UTF-16 units) is one letter, as in `prepareField`. */
function flatOf(text: string): { flat: string; mask: number } {
  let flat = "";
  let mask = 0;
  for (let at = 0; at < text.length;) {
    const code = text.codePointAt(at)!;
    const size = code > 0xffff ? 2 : 1;
    if (isAlnum(code)) {
      flat += size === 2 ? text.slice(at, at + 2) : text[at];
      mask |= bit(code);
    }
    at += size;
  }
  return { flat, mask: mask >>> 0 };
}

/** A field, its mask (the letters and digits it holds), and the mask of the letters that start its words.
 * Allocates no TypedArrays during index build; `fieldDetail` builds word-offset tables on demand. */
function prepareField(text: string): { field: Field; mask: number; startMask: number } {
  const folded = foldFind(text);
  const length = folded.length;
  let flat = "";
  let runStart = -1;
  let mask = 0;
  let startMask = 0;
  let previousAlnum = false;
  let previousDigit = false;
  let previousUpper = false;
  for (let at = 0; at < length;) {
    const unit = folded.charCodeAt(at);
    const surrogate = unit >= 0xd800 && unit <= 0xdfff;
    const code = surrogate ? folded.codePointAt(at)! : unit;
    const size = code > 0xffff ? 2 : 1;
    const alnum = isAlnum(code);
    // Changed by folding: an upper-case letter in the original (compared by code point, so a letter
    // past U+FFFF counts too; folding keeps every offset, find/fold.ts).
    const upper = (size === 2 ? text.codePointAt(at) : text.charCodeAt(at)) !== code;
    if (alnum) {
      if (runStart < 0) runStart = at;
      const digit = code >= 48 && code <= 57;
      // A word starts after a non-letter, at a letter-digit change ("gpt5": "5"), and at a case
      // change in the original ("camelCase": "C").
      if (!previousAlnum || digit !== previousDigit || (upper && !previousUpper)) startMask |= bit(code);
      mask |= bit(code);
      previousDigit = digit;
    } else if (runStart >= 0) {
      flat += folded.slice(runStart, at);
      runStart = -1;
    }
    previousAlnum = alnum;
    previousUpper = upper;
    at += size;
  }
  if (runStart >= 0) flat = runStart === 0 && flat === "" ? folded : flat + folded.slice(runStart);
  const uMask = mask >>> 0;
  const uStartMask = startMask >>> 0;
  return {
    field: { raw: text, folded, flat, mask: uMask, startMask: uStartMask },
    mask: uMask,
    startMask: uStartMask,
  };
}

/** O(1) word-start check at folded offset `at` without building `FieldDetail`. */
function isWordStartAt(raw: string, folded: string, at: number): boolean {
  const unit = folded.charCodeAt(at);
  if (unit >= 0xdc00 && unit <= 0xdfff) return false;
  const code = unit >= 0xd800 && unit <= 0xdbff ? folded.codePointAt(at)! : unit;
  if (!isAlnum(code)) return false;
  if (at === 0) return true;
  const prevUnit = folded.charCodeAt(at - 1);
  const prevAt = prevUnit >= 0xdc00 && prevUnit <= 0xdfff && at >= 2 ? at - 2 : at - 1;
  const prevCode = prevAt < at - 1 ? folded.codePointAt(prevAt)! : prevUnit;
  if (!isAlnum(prevCode)) return true;
  const digit = code >= 48 && code <= 57;
  const prevDigit = prevCode >= 48 && prevCode <= 57;
  if (digit !== prevDigit) return true;
  const upper = (code > 0xffff ? raw.codePointAt(at) : raw.charCodeAt(at)) !== code;
  if (!upper) return false;
  const prevUpper = (prevCode > 0xffff ? raw.codePointAt(prevAt) : raw.charCodeAt(prevAt)) !== prevCode;
  return !prevUpper;
}

/** Builds and caches `starts`, `flatAt`, and `wordOf` for `field` on first flat or fuzzy need. */
function fieldDetail(field: Field): FieldDetail {
  if (field.detail) return field.detail;
  const { raw, folded, flat } = field;
  const length = folded.length;
  const flatLen = flat.length;
  const starts = new Uint8Array(length);
  const flatAt = length > 0xffff ? new Uint32Array(flatLen) : new Uint16Array(flatLen);
  const wordOf = length > 0xffff ? new Uint32Array(flatLen) : new Uint16Array(flatLen);
  let word = -1;
  let next = 0;
  let previousAlnum = false;
  let previousDigit = false;
  let previousUpper = false;
  for (let at = 0; at < length;) {
    const unit = folded.charCodeAt(at);
    const surrogate = unit >= 0xd800 && unit <= 0xdfff;
    const code = surrogate ? folded.codePointAt(at)! : unit;
    const size = code > 0xffff ? 2 : 1;
    const alnum = isAlnum(code);
    const upper = (size === 2 ? raw.codePointAt(at) : raw.charCodeAt(at)) !== code;
    if (alnum) {
      const digit = code >= 48 && code <= 57;
      if (!previousAlnum || digit !== previousDigit || (upper && !previousUpper)) {
        starts[at] = 1;
        word += 1;
      }
      wordOf[next] = word;
      flatAt[next++] = at;
      if (size === 2) {
        wordOf[next] = word;
        flatAt[next++] = at + 1;
      }
      previousDigit = digit;
    }
    previousAlnum = alnum;
    previousUpper = upper;
    at += size;
  }
  const detail: FieldDetail = { starts, flatAt, wordOf };
  field.detail = detail;
  return detail;
}

const PARSE_CACHE_MAX = 64;
const parseCache = new Map<string, Query>();

function parse(text: string): Query {
  const cached = parseCache.get(text);
  if (cached) return cached;
  const folded = foldFind(text).trim();
  const seen = new Set<string>();
  const words: Word[] = [];
  for (const part of folded.split(/\s+/)) {
    if (part === "" || seen.has(part)) continue;
    seen.add(part);
    const { flat, mask } = flatOf(part);
    words.push({ text: part, flat, mask, first: flat === "" ? 0 : bit(flat.codePointAt(0)!) });
  }
  // Longer words first: they reject sooner.
  if (words.length > 1) words.sort((a, b) => b.text.length - a.text.length);
  const phrase = words.length > 1 ? folded.replace(/\s+/g, " ") : "";
  // The phrase is in the key: "opus 5" and "5 opus" have the same words and rank apart.
  let key: string;
  if (words.length === 0) key = "\u0001";
  else if (words.length === 1) key = `${words[0]!.text}\u0001`;
  else {
    let joined = words[0]!.text;
    for (let i = 1; i < words.length; i += 1) joined += ` ${words[i]!.text}`;
    key = `${joined}\u0001${phrase}`;
  }
  const query: Query = { key, words, phrase };
  if (parseCache.size >= PARSE_CACHE_MAX) parseCache.delete(parseCache.keys().next().value!);
  parseCache.set(text, query);
  return query;
}

/** Whether every match of `next` is a match of `previous`: each earlier word starts a word typed now.
 * Every tier is closed under prefixes (a word's prefix matches wherever the word does), except where
 * the typo tier starts: a word of 4 or more may match by a typo its 3-letter prefix does not. So a
 * typo pass narrows only from another typo pass (`typos`), with that rule. */
function narrows(previous: Query, next: Query, typos: boolean): boolean {
  const prevWords = previous.words;
  const nextWords = next.words;
  for (let p = 0; p < prevWords.length; p += 1) {
    const word = prevWords[p]!;
    let ok = false;
    for (let n = 0; n < nextWords.length; n += 1) {
      const typed = nextWords[n]!;
      if (
        typed.text.startsWith(word.text) &&
        typed.flat.startsWith(word.flat) &&
        // A word with no letters or digits matches only as typed; one typed on may match by its letters.
        (word.flat !== "" || typed.text === word.text) &&
        (!typos || typed.flat.length < TYPO_MIN || word.flat.length >= TYPO_MIN)
      ) {
        ok = true;
        break;
      }
    }
    if (!ok) return false;
  }
  return true;
}

/** The score of `word` as typed in `field` (the whole field down to letters and digits inside a
 * word), or 0. Native string searches only: run on every field before any fuzzy tier. */
function typedScore(word: Word, field: Field): number {
  const folded = field.folded;
  const text = word.text;
  let at = folded.indexOf(text);
  if (at === 0)
    return folded.length === text.length ? EXACT : FIELD_START - Math.min(folded.length - text.length, 50) / 10;
  if (at > 0) {
    const raw = field.raw;
    const starts = field.detail?.starts;
    for (let from = at; from >= 0; from = folded.indexOf(text, from + 1))
      if (starts ? starts[from] : isWordStartAt(raw, folded, from)) return WORD_START - Math.min(from, 60) / 6;
    return INSIDE - Math.min(at, 60) / 6;
  }
  const flatWord = word.flat;
  if (flatWord !== "" && (flatWord !== text || field.flat !== folded)) {
    at = field.flat.indexOf(flatWord);
    if (at >= 0) {
      const { starts, flatAt } = fieldDetail(field);
      for (let from = at; from >= 0; from = field.flat.indexOf(flatWord, from + 1))
        if (starts[flatAt[from]!]) return FLAT_START - Math.min(flatAt[from]!, 60) / 6;
      return FLAT_INSIDE - Math.min(flatAt[at]!, 60) / 6;
    }
  }
  return 0;
}

/** The score of `word` in `field` by letters in order or (the typo pass) one typo, or 0. Read only
 * when no field holds the word as typed. Caller checks `(field.startMask & word.first) !== 0`. */
function fuzzyScore(word: Word, field: Field, typos: boolean): number {
  if ((field.mask & word.mask) >>> 0 === word.mask) {
    const ordered = inOrder(word.flat, field);
    if (ordered > 0) return ordered;
  }
  // The typo pass (only when the strict one found nothing). At most one bit of `word.mask` may be missing.
  if (!typos || word.flat.length < TYPO_MIN) return 0;
  const missing = (word.mask & ~field.mask) >>> 0;
  if (missing !== 0 && (missing & (missing - 1)) !== 0) return 0;
  return typo(word.flat, field);
}

/** Letters in order from a word's start, in `flat`, as a person abbreviates: the next letter is
 * later in the same word ("snt" Sonnet) or starts a later word ("gpm" GPT Mini), never the middle of
 * a word the run did not enter at its start ("opu" is not in "OpenRouter"). A letter right after the
 * one before scores higher, then one at a word's start; a gap inside a word costs. Prefix-closed (a
 * prefix of a matching word matches), so typing on can narrow. The best run, not the first. */
function inOrder(word: string, field: Field): number {
  return inOrderScore(word, field, false);
}

// Scratch for `inOrderScore`, grown as needed: one slot per (letter of the word, letter of the field).
let runBest = new Float64Array(256);
let runNext = new Int32Array(256);
let runSeen = new Uint32Array(256);
let runStamp = 0;
let runFrom = -1;
const NO_RUN = -1e9;

/** The best score `word`'s letters after `index` add from `at` (NO_RUN: they don't fit). Module-level
 * to avoid a closure allocation per `inOrderScore` call. */
function inOrderRest(
  word: string,
  flat: string,
  flatAt: Uint16Array | Uint32Array,
  starts: Uint8Array,
  wordOf: Uint16Array | Uint32Array,
  length: number,
  last: number,
  index: number,
  at: number,
): number {
  if (index === last) return 0;
  const slot = index * length + at;
  if (runSeen[slot] === runStamp) return runBest[slot]!;
  const letter = word[index + 1]!;
  // The second half of a letter past U+FFFF follows its first half, never another letter's.
  const half = letter >= "\udc00" && letter <= "\udfff";
  let best = NO_RUN;
  let choice = -1;
  let sameWordTried = false;
  const wordAt = wordOf[at];
  for (let next = flat.indexOf(letter, at + 1); next >= 0; next = flat.indexOf(letter, next + 1)) {
    if (half && next !== at + 1) break;
    const start = starts[flatAt[next]!] === 1;
    const same = wordOf[next] === wordAt;
    // Later in the same word: only the first (a later one leaves less room and a longer gap).
    if (same && !start) {
      if (sameWordTried) continue;
      sameWordTried = true;
    } else if (!start) continue;
    const after = inOrderRest(word, flat, flatAt, starts, wordOf, length, last, index + 1, next);
    if (after === NO_RUN) continue;
    const gain = next === at + 1 ? 6 : start ? 4 : -Math.min(next - at, 8);
    if (gain + after > best) {
      best = gain + after;
      choice = next;
    }
  }
  runSeen[slot] = runStamp;
  runBest[slot] = best;
  runNext[slot] = choice;
  return best;
}

/** `inOrder`'s score (and `runFrom` when `path` is true), with a fast greedy feasibility check before
 * lazily building `FieldDetail` so fields that cannot hold `word`'s letters in order exit immediately. */
function inOrderScore(word: string, field: Field, path: boolean): number {
  const flat = field.flat;
  const length = flat.length;
  const wordLen = word.length;
  if (wordLen === 0 || wordLen > length) {
    if (path) runFrom = -1;
    return 0;
  }
  const firstLetter = word[0]!;
  let pos = flat.indexOf(firstLetter);
  if (pos < 0 || pos + wordLen > length) {
    if (path) runFrom = -1;
    return 0;
  }
  // Necessary condition checked before building `FieldDetail`: every letter must appear in order.
  let scan = pos;
  for (let k = 1; k < wordLen; k += 1) {
    scan = flat.indexOf(word[k]!, scan + 1);
    if (scan < 0) {
      if (path) runFrom = -1;
      return 0;
    }
  }
  const { starts, flatAt, wordOf } = fieldDetail(field);
  let first = pos;
  while (first >= 0 && !starts[flatAt[first]!]) first = flat.indexOf(firstLetter, first + 1);
  if (first < 0 || first + wordLen > length) {
    if (path) runFrom = -1;
    return 0;
  }
  // Re-verify feasibility from the first word-start when earlier non-start occurrences were skipped.
  if (first > pos) {
    scan = first;
    for (let k = 1; k < wordLen; k += 1) {
      scan = flat.indexOf(word[k]!, scan + 1);
      if (scan < 0) {
        if (path) runFrom = -1;
        return 0;
      }
    }
  }
  // Fast non-DP path for 2-unit words when path reconstruction is not requested.
  if (wordLen === 2 && !path) {
    const second = word[1]!;
    const half = second >= "\udc00" && second <= "\udfff";
    let best = 0;
    for (let start = first; start >= 0 && start + 2 <= length; start = flat.indexOf(firstLetter, start + 1)) {
      if (!starts[flatAt[start]!]) continue;
      let bestAfter = NO_RUN;
      let sameWordTried = false;
      const wordAt = wordOf[start];
      for (let next = flat.indexOf(second, start + 1); next >= 0; next = flat.indexOf(second, next + 1)) {
        if (half && next !== start + 1) break;
        const isStart = starts[flatAt[next]!] === 1;
        const same = wordOf[next] === wordAt;
        if (same && !isStart) {
          if (sameWordTried) continue;
          sameWordTried = true;
        } else if (!isStart) continue;
        const gain = next === start + 1 ? 6 : isStart ? 4 : -Math.min(next - start, 8);
        if (gain > bestAfter) bestAfter = gain;
      }
      if (bestAfter === NO_RUN) continue;
      const score = Math.min(
        Math.max(IN_ORDER + bestAfter - Math.min(flatAt[start]!, 60) / 6, IN_ORDER - 99),
        FLAT_INSIDE - 1,
      );
      if (score > best) best = score;
    }
    return best;
  }
  const last = wordLen - 1;
  const slots = wordLen * length;
  if (slots > runBest.length) {
    const size = Math.max(slots, runBest.length * 2);
    runBest = new Float64Array(size);
    runNext = new Int32Array(size);
    runSeen = new Uint32Array(size);
  }
  runStamp = (runStamp + 1) >>> 0;
  if (runStamp === 0) {
    runSeen.fill(0);
    runStamp = 1;
  }
  let best = 0;
  let from = -1;
  for (let start = first; start >= 0 && start + wordLen <= length; start = flat.indexOf(firstLetter, start + 1)) {
    if (!starts[flatAt[start]!]) continue;
    const after = inOrderRest(word, flat, flatAt, starts, wordOf, length, last, 0, start);
    if (after === NO_RUN) continue;
    // Any match scores in [IN_ORDER - 99, FLAT_INSIDE - 1]: a gap never makes a match no match (that
    // would break narrowing), and no run of letters in order outranks letters found together.
    const score = Math.min(
      Math.max(IN_ORDER + after - Math.min(flatAt[start]!, 60) / 6, IN_ORDER - 99),
      FLAT_INSIDE - 1,
    );
    if (score > best) {
      best = score;
      from = start;
    }
  }
  if (path) runFrom = from;
  return best;
}

/** `inOrder`'s score and (when `path`) the `flat` offsets of its best run. Each (letter of the word,
 * letter of the field) pair is solved once, so a field's cost is bounded by its letters times the
 * word's, whatever its words. */
function inOrderRun(word: string, field: Field, path: boolean): { score: number; run: number[] } {
  const score = inOrderScore(word, field, path);
  const run: number[] = [];
  if (path && runFrom >= 0) {
    const length = field.flat.length;
    const last = word.length - 1;
    for (let index = 0, at = runFrom; at >= 0 && index <= last; index += 1) {
      run.push(at);
      at = index < last ? runNext[index * length + at]! : -1;
    }
  }
  return { score, run };
}

/** One edit (a letter wrong, missing, extra, or two swapped) from the start of a word of `flat`. */
function typo(word: string, field: Field): number {
  const flat = field.flat;
  const { flatAt, starts } = fieldDetail(field);
  for (let start = 0; start < flat.length; start += 1) {
    if (!starts[flatAt[start]!]) continue;
    if (withinOneEdit(word, flat, start)) return TYPO - Math.min(flatAt[start]!, 60) / 6;
  }
  return 0;
}

/** Whether `word` is one edit from a prefix of `text` at `from`. */
function withinOneEdit(word: string, text: string, from: number): boolean {
  let i = 0;
  let j = from;
  while (i < word.length && j < text.length && word[i] === text[j]) {
    i += 1;
    j += 1;
  }
  if (i === word.length) return true;
  // Substitution, a missing letter in the word, an extra letter in the word, two letters swapped.
  const rest = (wi: number, tj: number) => {
    while (wi < word.length && tj < text.length && word[wi] === text[tj]) {
      wi += 1;
      tj += 1;
    }
    return wi === word.length;
  };
  if (i === 0) return false;
  // A digit is never the edit: "astra7" is not a typo of "astra 6.2", nor "gpt5" of "gpt4".
  const letter = (char: string | undefined) => char === undefined || char < "0" || char > "9";
  const a = word[i];
  const b = text[j];
  return (
    (letter(a) && letter(b) && rest(i + 1, j + 1)) ||
    (letter(b) && rest(i, j + 1)) ||
    (letter(a) && rest(i + 1, j)) ||
    (i + 1 < word.length &&
      letter(a) &&
      letter(word[i + 1]) &&
      word[i] === text[j + 1] &&
      word[i + 1] === text[j] &&
      rest(i + 2, j + 2))
  );
}

/** One query's answer: the matching item positions in list order, whether every word matched as typed
 * (`held`, 1 = typed, 0 = fuzzy), their scores (computed lazily on `search`), and (once asked) the
 * hits best first. `typos`: found by the typo pass (the strict one found nothing). */
type Answer<T> = {
  query: Query;
  typos: boolean;
  rows: Uint32Array;
  held: Uint8Array;
  allHeld: boolean;
  scores?: Float64Array;
  hits?: readonly SearchHit<T>[];
};

// Sort keys (`ranked`): a score kept to 1/1024 between -2^20 and 2^20 (far past any real score; a
// boost step under 1/1024 is a tie) and a position below 2^22 (4 million items; a longer list sorts
// with a comparator) in one double, below 2^53.
const SCORE_STEPS = 1024;
const SCORE_SPAN = 2 ** 31;
const POSITIONS = 2 ** 22;

// Reusable scratch buffers for `SearchIndex.pass` (synchronous, non-reentrant), avoiding per-keystroke
// zero-filled TypedArray allocations of size `count` (1.3 MB/key at 100k items).
let scratchRows = new Uint32Array(256);
let scratchHeld = new Uint8Array(256);
let scratchScores = new Float64Array(256);

function ensurePassScratch(count: number, needScores: boolean): void {
  if (count > scratchRows.length) {
    const size = Math.max(count, scratchRows.length * 2);
    scratchRows = new Uint32Array(size);
    scratchHeld = new Uint8Array(size);
  }
  if (needScores && count > scratchScores.length) {
    scratchScores = new Float64Array(Math.max(count, scratchScores.length * 2));
  }
}

/** A list prepared for search. Immutable: a changed list is a new index (`build` with `previous`). */
export class SearchIndex<T> {
  readonly items: readonly T[];
  private readonly fields: Field[][];
  private readonly masks: Uint32Array;
  /** The letters that start a word of the item: both fuzzy tiers start at a word's start. */
  private readonly startMasks: Uint32Array;
  /** Rows containing each letter/digit bit, built lazily on first query without history and reused across unchanged rebuilds. */
  private rowsByBitCache: readonly Uint32Array[] | undefined;
  private readonly boosts: Float64Array | undefined;
  private readonly weights: Float64Array;
  private readonly typos: boolean;
  private readonly byKey: Map<string, number>;
  /** Recent answers by query (and pass), oldest first. */
  private history = new Map<string, Answer<T>>();

  private constructor(items: readonly T[], config: SearchConfig<T>, previous?: SearchIndex<T>) {
    const count = items.length;
    this.items = items;
    this.typos = config.typos ?? true;
    // Filled in index order below, so the arrays stay packed.
    this.fields = [];
    this.masks = new Uint32Array(count);
    this.startMasks = new Uint32Array(count);
    let widest = 0;
    const prevByKey = previous?.byKey;
    const prevFieldsAll = previous?.fields;
    const prevMasks = previous?.masks;
    const prevStartMasks = previous?.startMasks;
    let allSameOrder = previous !== undefined && previous.items.length === count;
    let byKey: Map<string, number> | undefined = allSameOrder ? undefined : new Map();
    for (let index = 0; index < count; index += 1) {
      const item = items[index]!;
      const key = config.key(item);
      const texts = config.fields(item);
      const len = texts.length;
      const reused = prevByKey?.get(key);
      let same = false;
      if (reused !== undefined) {
        const prevFields = prevFieldsAll![reused]!;
        if (prevFields.length === len) {
          same = true;
          for (let f = 0; f < len; f += 1) {
            if (prevFields[f]!.raw !== texts[f]) {
              same = false;
              break;
            }
          }
        }
      }
      if (same) {
        this.fields.push(prevFieldsAll![reused!]!);
        this.masks[index] = prevMasks![reused!]!;
        this.startMasks[index] = prevStartMasks![reused!]!;
      } else {
        let mask = 0;
        let startMask = 0;
        const fields: Field[] = [];
        for (let f = 0; f < len; f += 1) {
          const made = prepareField(texts[f]!);
          mask |= made.mask;
          startMask |= made.startMask;
          fields.push(made.field);
        }
        this.fields.push(fields);
        this.masks[index] = mask >>> 0;
        this.startMasks[index] = startMask >>> 0;
      }
      if (allSameOrder && (!same || reused !== index)) {
        allSameOrder = false;
        byKey = new Map();
        for (let prev = 0; prev < index; prev += 1) byKey.set(config.key(items[prev]!), prev);
      }
      if (byKey) byKey.set(key, index);
      if (len > widest) widest = len;
    }
    this.byKey = allSameOrder ? previous!.byKey : byKey!;
    if (allSameOrder && previous!.rowsByBitCache) this.rowsByBitCache = previous!.rowsByBitCache;
    const given = config.weights ?? [];
    this.weights = new Float64Array(widest);
    for (let at = 0; at < widest; at += 1) this.weights[at] = given[at] ?? given[given.length - 1] ?? 1;
    if (config.boost) {
      this.boosts = new Float64Array(count);
      for (let index = 0; index < count; index += 1) {
        const boost = config.boost(items[index]!);
        // A boost that is not a number (NaN, Infinity) would break the order: none.
        this.boosts[index] = Number.isFinite(boost) ? boost : 0;
      }
    }
  }

  /** Builds the 32-bit posting lists lazily on first query that needs them. */
  private rowsByBit(): readonly Uint32Array[] {
    if (this.rowsByBitCache) return this.rowsByBitCache;
    const masks = this.masks;
    const count = masks.length;
    const counts = new Uint32Array(32);
    for (let index = 0; index < count; index += 1) {
      let bits = masks[index]!;
      while (bits !== 0) {
        counts[31 - Math.clz32(bits & -bits)]! += 1;
        bits = (bits & (bits - 1)) >>> 0;
      }
    }
    const lists: Uint32Array[] = [];
    for (let b = 0; b < 32; b += 1) lists.push(new Uint32Array(counts[b]!));
    const offsets = new Uint32Array(32);
    for (let index = 0; index < count; index += 1) {
      let bits = masks[index]!;
      while (bits !== 0) {
        const bitIndex = 31 - Math.clz32(bits & -bits);
        lists[bitIndex]![offsets[bitIndex]!++] = index;
        bits = (bits & (bits - 1)) >>> 0;
      }
    }
    this.rowsByBitCache = lists;
    return lists;
  }

  /** The index of `items`. `previous`, an index of an earlier version of the list, lends the work of
   * every item whose key and fields did not change. */
  static build<T>(items: readonly T[], config: SearchConfig<T>, previous?: SearchIndex<T>): SearchIndex<T> {
    return new SearchIndex(items, config, previous);
  }

  /** The items `text` finds, best first; ties keep the list's order. An empty query finds every item
   * in list order. The same query gives the same array. */
  search(text: string): readonly SearchHit<T>[] {
    const query = this.parsed(text);
    if (query.words.length === 0) return this.everything();
    return this.ranked(this.answer(query));
  }

  /** The matching items in list order (no ranking): for a caller that orders them itself.
   * `strict`: no typo pass, for a caller that tries a shorter query before a typo (a word still
   * being typed that it may drop). */
  filter(text: string, strict = false): readonly T[] {
    const query = this.parsed(text);
    if (query.words.length === 0) return this.items;
    const { rows } = strict ? this.pass(query, false, false) : this.answer(query, false);
    const out: T[] = [];
    for (let at = 0; at < rows.length; at += 1) out.push(this.items[rows[at]!]!);
    return out;
  }

  /** Like `filter`, also returning per-match `held` flags (1 when every query word matched as typed,
   * 0 when any word fell back to fuzzy; `undefined` for an empty query where all items hold). */
  filterWithHolds(text: string, strict = false): { items: readonly T[]; held: Uint8Array | undefined } {
    const query = this.parsed(text);
    if (query.words.length === 0) return { items: this.items, held: undefined };
    const { rows, held } = strict ? this.pass(query, false, false) : this.answer(query, false);
    const out: T[] = [];
    for (let at = 0; at < rows.length; at += 1) out.push(this.items[rows[at]!]!);
    return { items: out, held };
  }

  /** The score `text` gives the item at `index` (0: no match), for a caller that ranks its own rows. */
  score(index: number, text: string): number {
    const query = this.parsed(text);
    if (index < 0 || index >= this.items.length || query.words.length === 0) return 0;
    // The pass `search` uses for this query: typos only when the strict pass found nothing.
    return this.scoreOf(index, query, this.answer(query).typos);
  }

  /** Whether each word of `text` is in the item at `index` as typed, or in its letters and digits
   * alone: not only by letters in order or a typo. For a caller that lists those matches last. */
  holdsWords(index: number, text: string): boolean {
    const fields = this.fields[index];
    if (!fields) return false;
    const words = this.parsed(text).words;
    for (let w = 0; w < words.length; w += 1) {
      const word = words[w]!;
      let matched = false;
      for (let f = 0; f < fields.length; f += 1) {
        const field = fields[f]!;
        if ((field.mask & word.mask) >>> 0 !== word.mask) continue;
        if (field.folded.includes(word.text) || (word.flat !== "" && field.flat.includes(word.flat))) {
          matched = true;
          break;
        }
      }
      if (!matched) return false;
    }
    return true;
  }

  /** The last query parsed: a list asks for the same text many times (its rows, then each row). */
  private lastParsed: { text: string; query: Query } | undefined;
  private parsed(text: string): Query {
    if (this.lastParsed?.text !== text) this.lastParsed = { text, query: parse(text) };
    return this.lastParsed.query;
  }

  private all: readonly SearchHit<T>[] | undefined;
  private everything(): readonly SearchHit<T>[] {
    this.all ??= this.items.map((item, index) => ({ item, index, score: this.boosts?.[index] ?? 0 }));
    return this.all;
  }

  /** The strict pass's answer, or the typo pass's when the strict one found nothing. */
  private answer(query: Query, needScores = true): Answer<T> {
    const strict = this.pass(query, false, needScores);
    if (strict.rows.length > 0 || !this.typos || !query.words.some((word) => word.flat.length >= TYPO_MIN))
      return strict;
    return this.pass(query, true, needScores);
  }

  private pass(query: Query, typos: boolean, needScores = true): Answer<T> {
    const key = typos ? `~${query.key}` : query.key;
    const kept = this.history.get(key);
    if (kept) {
      this.history.delete(key);
      this.history.set(key, kept);
      if (needScores && !kept.scores) this.fillScores(kept);
      return kept;
    }
    // The strict pass's mask is also a cheap candidate index. Seed a first query from the rarest
    // letter it needs, then score only those rows. This keeps a large catalog from paying a full
    // scan for the first key, while preserving the mask test below for the remaining letters.
    let queryMask = 0;
    for (const word of query.words) if (!typos || word.flat.length < TYPO_MIN) queryMask |= word.mask;
    queryMask >>>= 0;
    // The fewest rows an earlier answer of the same pass holds every match of this one in.
    let fromAnswer: Answer<T> | undefined;
    for (const result of this.history.values())
      if (
        result.typos === typos &&
        (!fromAnswer || result.rows.length < fromAnswer.rows.length) &&
        narrows(result.query, query, typos)
      )
        fromAnswer = result;
    let from: Uint32Array | undefined = fromAnswer?.rows;
    // Parallel to `from`: the earlier answer's rows that held its words as typed.
    let fromHeld: Uint8Array | undefined = fromAnswer?.held;
    let rarest: Uint32Array | undefined;
    if (queryMask !== 0) {
      const byBit = this.rowsByBit();
      for (let bitIndex = 0; bitIndex < 32; bitIndex += 1) {
        if ((queryMask & (1 << bitIndex)) === 0) continue;
        const candidates = byBit[bitIndex]!;
        if (!rarest || candidates.length < rarest.length) rarest = candidates;
      }
    }
    const scan = from?.length ?? this.items.length;
    if (rarest && rarest.length < scan * CANDIDATE_MAX_FRACTION) {
      if (!from) from = rarest;
      else {
        // Both lists are in item order. Intersecting the smaller posting list avoids rescoring
        // rows retained by a broad prefix query while keeping the narrowing result sorted.
        const intersection = new Uint32Array(Math.min(from.length, rarest.length));
        const heldIntersection = fromHeld ? new Uint8Array(intersection.length) : undefined;
        let left = 0;
        let right = 0;
        let found = 0;
        while (left < from.length && right < rarest.length) {
          const a = from[left]!;
          const b = rarest[right]!;
          if (a === b) {
            if (heldIntersection) heldIntersection[found] = fromHeld![left]!;
            intersection[found++] = a;
            left += 1;
            right += 1;
          } else if (a < b) left += 1;
          else right += 1;
        }
        from = intersection.slice(0, found);
        fromHeld = heldIntersection?.slice(0, found);
      }
    }
    const count = from ? from.length : this.items.length;
    ensurePassScratch(count, needScores);
    const rows = scratchRows;
    const scores = needScores ? scratchScores : undefined;
    const held = scratchHeld;
    let found = 0;
    let allHeld = true;
    // Strict: every letter of every word. Typo pass: every letter of each word too short for a typo
    // (those match only as in the strict pass), so a typo pass is not a test of every row.
    const masks = this.masks;
    const boosts = this.boosts;
    if (needScores) {
      for (let at = 0; at < count; at += 1) {
        const index = from ? from[at]! : at;
        // One AND. The typo pass allows a typo word one missing letter, tested per word in `scoreOf`.
        if ((masks[index]! & queryMask) >>> 0 !== queryMask) continue;
        const score = this.scoreOf(index, query, typos);
        if (score <= 0) continue;
        rows[found] = index;
        scores![found] = boosts ? score + boosts[index]! : score;
        const rowHeld = this.lastHeld ? 1 : 0;
        held[found] = rowHeld;
        if (rowHeld === 0) allHeld = false;
        found += 1;
      }
    } else {
      // Unscored match-only path (`filter`, `filterWithHolds`): stop on the first field that holds
      // each word, skip phrase checks, and when narrowing from an earlier answer whose row held all
      // earlier words as typed, skip re-checking words unchanged from that earlier query (or whose
      // non-empty `flat` matches an earlier held word's `flat`: `folded.includes(s)` implies
      // `flat.includes(flatOf(s))`, so `field.flat.includes(word.flat)` is already guaranteed).
      let deltaWords: readonly Word[] = query.words;
      if (fromAnswer) {
        const prevWords = fromAnswer.query.words;
        const changed: Word[] = [];
        for (let w = 0; w < query.words.length; w += 1) {
          const word = query.words[w]!;
          let same = false;
          for (let p = 0; p < prevWords.length; p += 1) {
            const prev = prevWords[p]!;
            if (prev.text === word.text || (word.flat !== "" && prev.flat === word.flat)) {
              same = true;
              break;
            }
          }
          if (!same) changed.push(word);
        }
        deltaWords = changed;
        if (deltaWords.length === 0 && fromAnswer.allHeld) {
          const answer: Answer<T> = {
            query,
            typos,
            rows: fromAnswer.rows,
            held: fromAnswer.held,
            allHeld: true,
          };
          this.history.set(key, answer);
          if (this.history.size > HISTORY) this.history.delete(this.history.keys().next().value!);
          return answer;
        }
      }
      for (let at = 0; at < count; at += 1) {
        const index = from ? from[at]! : at;
        if ((masks[index]! & queryMask) >>> 0 !== queryMask) continue;
        const wordsToCheck = fromHeld && fromHeld[at] === 1 ? deltaWords : query.words;
        if (!this.matchesWords(index, wordsToCheck, typos)) continue;
        rows[found] = index;
        const rowHeld = this.lastHeld ? 1 : 0;
        held[found] = rowHeld;
        if (rowHeld === 0) allHeld = false;
        found += 1;
      }
    }
    const answer: Answer<T> = {
      query,
      typos,
      rows: rows.slice(0, found),
      held: held.slice(0, found),
      allHeld,
      ...(scores && { scores: scores.slice(0, found) }),
    };
    this.history.set(key, answer);
    if (this.history.size > HISTORY) this.history.delete(this.history.keys().next().value!);
    return answer;
  }

  /** Lazily fills `answer.scores` when `search()` is called after a `filter()` pass cached it. */
  private fillScores(answer: Answer<T>): Float64Array {
    if (answer.scores) return answer.scores;
    const { rows, query, typos } = answer;
    const scores = new Float64Array(rows.length);
    const boosts = this.boosts;
    for (let at = 0; at < rows.length; at += 1) {
      const index = rows[at]!;
      const score = this.scoreOf(index, query, typos);
      scores[at] = boosts ? score + boosts[index]! : score;
    }
    answer.scores = scores;
    return scores;
  }

  /** `answer`'s hits best first, made once. */
  private ranked(answer: Answer<T>): readonly SearchHit<T>[] {
    if (answer.hits) return answer.hits;
    const rows = answer.rows;
    const scores = this.fillScores(answer);
    const order = new Uint32Array(rows.length);
    if (this.items.length < POSITIONS) {
      // Score and slot in one double; one native numeric sort. Higher score first is a smaller key;
      // the slot (the key's low part) breaks ties, and as rows are in list order, a lower slot is
      // earlier in the list.
      const keys = new Float64Array(rows.length);
      for (let at = 0; at < rows.length; at += 1) {
        const steps = Math.min(Math.max(Math.round(scores[at]! * SCORE_STEPS), -SCORE_SPAN / 2), SCORE_SPAN / 2 - 1);
        keys[at] = (SCORE_SPAN / 2 - 1 - steps) * POSITIONS + at;
      }
      keys.sort();
      for (let at = 0; at < keys.length; at += 1) order[at] = keys[at]! % POSITIONS;
    } else {
      for (let at = 0; at < rows.length; at += 1) order[at] = at;
      order.sort((a, b) => scores[b]! - scores[a]! || rows[a]! - rows[b]!);
    }
    const hits: SearchHit<T>[] = [];
    for (let at = 0; at < order.length; at += 1) {
      const slot = order[at]!;
      const index = rows[slot]!;
      hits.push({ item: this.items[index]!, index, score: scores[slot]! });
    }
    answer.hits = hits;
    return hits;
  }

  private lastHeld = true;

  /** Boolean match check for `filter`/`filterWithHolds`: stops on the first matching field per word
   * and records whether every checked word matched as typed in `this.lastHeld`. */
  private matchesWords(index: number, words: readonly Word[], typos: boolean): boolean {
    const fields = this.fields[index]!;
    const mask = this.masks[index]!;
    const startMask = this.startMasks[index]!;
    const fieldCount = fields.length;
    let allTyped = true;
    for (let w = 0; w < words.length; w += 1) {
      const word = words[w]!;
      const wordMask = word.mask;
      if (typos) {
        const missing = (wordMask & ~mask) >>> 0;
        if (missing !== 0 && (missing & (missing - 1)) !== 0) return false;
      }
      let matched = false;
      const text = word.text;
      const flatWord = word.flat;
      for (let at = 0; at < fieldCount; at += 1) {
        const field = fields[at]!;
        if ((field.mask & wordMask) >>> 0 !== wordMask) continue;
        if (
          field.folded.includes(text) ||
          (flatWord !== "" && (flatWord !== text || field.flat !== field.folded) && field.flat.includes(flatWord))
        ) {
          matched = true;
          break;
        }
      }
      if (!matched) {
        allTyped = false;
        if (word.first !== 0 && (startMask & word.first) !== 0) {
          for (let at = 0; at < fieldCount; at += 1) {
            const field = fields[at]!;
            if ((field.startMask & word.first) === 0) continue;
            if (!typos && (field.mask & wordMask) >>> 0 !== wordMask) continue;
            if (fuzzyScore(word, field, typos) > 0) {
              matched = true;
              break;
            }
          }
        }
      }
      if (!matched) return false;
    }
    this.lastHeld = allTyped;
    return true;
  }

  private scoreOf(index: number, query: Query, typos: boolean): number {
    const fields = this.fields[index]!;
    const mask = this.masks[index]!;
    const startMask = this.startMasks[index]!;
    const weights = this.weights;
    const words = query.words;
    const fieldCount = fields.length;
    let total = 0;
    let allTyped = true;
    for (let w = 0; w < words.length; w += 1) {
      const word = words[w]!;
      const wordMask = word.mask;
      if (typos) {
        // One letter of the word the item lacks is the most a typo allows.
        const missing = (wordMask & ~mask) >>> 0;
        if (missing !== 0 && (missing & (missing - 1)) !== 0) return 0;
      }
      let best = 0;
      for (let at = 0; at < fieldCount; at += 1) {
        const field = fields[at]!;
        if ((field.mask & wordMask) >>> 0 !== wordMask) continue;
        const weight = weights[at]!;
        // A field can't beat the best so far when its weight caps it below.
        if (best >= EXACT * weight) continue;
        const score = typedScore(word, field) * weight;
        if (score > best) best = score;
      }
      // The fuzzy tiers only for a word no field holds as typed (the match set is the same: a word
      // found as typed matches anyway), and only when a word of the item starts with its first letter.
      if (best === 0) {
        allTyped = false;
        if (word.first !== 0 && (startMask & word.first) !== 0) {
          for (let at = 0; at < fieldCount; at += 1) {
            const field = fields[at]!;
            if ((field.startMask & word.first) === 0) continue;
            if (!typos && (field.mask & wordMask) >>> 0 !== wordMask) continue;
            const score = fuzzyScore(word, field, typos) * weights[at]!;
            if (score > best) best = score;
          }
        }
      }
      if (best <= 0) return 0;
      total += best;
    }
    if (query.phrase !== "")
      for (let at = 0; at < fieldCount; at += 1)
        if (fields[at]!.folded.includes(query.phrase)) {
          total += PHRASE_BONUS;
          break;
        }
    this.lastHeld = allTyped;
    return total;
  }
}

/** Where `text`'s words match in `field` (folded offsets, [start, end) ranges, merged, in order),
 * for drawing the matched letters of a shown row. The same tiers as the search. */
export function matchRanges(field: string, text: string): [number, number][] {
  const prepared = prepareField(field).field;
  const { starts, flatAt } = fieldDetail(prepared);
  const ranges: [number, number][] = [];
  for (const word of parse(text).words) {
    const { folded, flat } = prepared;
    let at = -1;
    for (let from = folded.indexOf(word.text); from >= 0; from = folded.indexOf(word.text, from + 1)) {
      if (at < 0) at = from;
      if (starts[from]) {
        at = from;
        break;
      }
    }
    if (at >= 0) {
      ranges.push([at, at + word.text.length]);
      continue;
    }
    if (word.flat === "") continue;
    const flatStart = flat.indexOf(word.flat);
    if (flatStart >= 0) {
      for (let index = 0; index < word.flat.length; index += 1) {
        const offset = flatAt[flatStart + index]!;
        ranges.push([offset, offset + 1]);
      }
      continue;
    }
    // Letters in order, the run the score read.
    for (const at of inOrderRun(word.flat, prepared, true).run) ranges.push([flatAt[at]!, flatAt[at]! + 1]);
  }
  ranges.sort((a, b) => a[0] - b[0]);
  const merged: [number, number][] = [];
  for (const range of ranges) {
    const last = merged[merged.length - 1];
    if (last && range[0] <= last[1]) last[1] = Math.max(last[1], range[1]);
    else merged.push([range[0], range[1]]);
  }
  return merged;
}
