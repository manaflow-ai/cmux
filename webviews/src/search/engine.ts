// The webviews' one list search (CMUX-2092, Lawrence 2026-12-04: "redo search from first principles,
// such that it is still fuzzy and good, and it is extremely performant ... reuse super performant
// search code everywhere across our app"). A list's search is cheap per key when the work that does
// not depend on the key is done once, so the parts are split by when they run:
//
//   - once per item, when the list is indexed: each field folded (find/fold.ts, the fold every find
//     uses) and stored in flat parallel arrays (zero per-field object allocations), with a 32-bit
//     mask of the letters and digits it holds and a 32-bit mask of word-start letters. Letters-and-
//     digits-only forms ("Opus 5.5" -> "opus55") and word-offset tables are computed lazily / in
//     reusable scratch buffers only when a flat or fuzzy match needs them. An index made again for a
//     changed list reuses every unchanged item directly (`SearchIndex.build` `previous`).
//   - once per query: its words, each word's mask and letters-and-digits form.
//   - per item per key: a mask test first (one AND: an item missing a letter of a word is out
//     without reading its text), then the match tiers below on the few items left.
//   - typing on narrows: a query whose every word starts a word of a query searched a moment ago
//     only reads that query's matches (every tier keeps that rule, see `narrows`), reuses scores
//     of unchanged words from that earlier answer, and a query seen a moment ago (a deleted letter)
//     is the same answer again.
//   - the order is made only when asked (`search`; `filter` keeps the list's order), by a stable
//     O(M) counting/radix sort over quantized score keys (falling back to native sort for tiny lists
//     or lists past 2^22 items).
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
  /** The bit of `flat`'s first letter (0: none). */
  first: number;
  /** First UTF-16 unit of `text` for fast FIELD_START / EXACT upper-bound checks. */
  firstCode: number;
  /** Whether `text` begins with an alphanumeric code point (a word start is only possible then). */
  textStartsAlnum: boolean;
  /** Exact upper bound on `fuzzyScore(word, field, *)` for field pruning. */
  maxFuzzy: number;
};
type Query = { key: string; words: Word[]; phrase: string };

const HISTORY = 32;

// Field flags stored packed in `Uint8Array`.
const FLAG_ASCII = 1;
const FLAG_HAS_NON_ALNUM = 2;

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

// Precomputed ASCII lookup tables for branch-free classification during field prep and word-start checks.
// ASCII_KIND: 0 = non-alnum, 1 = digit, 2 = lowercase letter, 3 = uppercase letter.
const ASCII_KIND = new Uint8Array(128);
// ASCII_BIT: 32-bit mask for ASCII alnum (both cases mapped to the same letter bit), 0 for non-alnum.
const ASCII_BIT = new Uint32Array(128);
for (let c = 48; c <= 57; c += 1) {
  ASCII_KIND[c] = 1;
  ASCII_BIT[c] = (1 << (26 + ((c - 48) % 5))) >>> 0;
}
for (let c = 97; c <= 122; c += 1) {
  ASCII_KIND[c] = 2;
  ASCII_BIT[c] = (1 << (c - 97)) >>> 0;
}
for (let c = 65; c <= 90; c += 1) {
  ASCII_KIND[c] = 3;
  ASCII_BIT[c] = (1 << (c - 65)) >>> 0;
}

/** Whether the code point is a letter or digit (any script). ASCII without a regex. */
const ALNUM = /[\p{L}\p{N}]/u;
function isAlnum(code: number): boolean {
  if (code < 128) return ASCII_KIND[code] !== 0;
  return ALNUM.test(String.fromCodePoint(code));
}

/** The bit a letter or digit sets in a mask: a-z one each, digits share 5, every other letter bit 31.
 * Only letters and digits set bits, in items and in queries alike, so a mask test never drops an item
 * a word could match (a word with no letters or digits has no bits, and only its text test applies). */
function bit(code: number): number {
  if (code < 128) return ASCII_BIT[code]!;
  return (1 << 31) >>> 0;
}

/** `text`'s letters and digits alone, and their mask; code point by code point, so a letter past
 * U+FFFF (two UTF-16 units) is one letter, as in `prepareFieldInto`. */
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

/** Extracts letters and digits only from an already-folded string. Called lazily only when a flat
 * match actually hits or a fuzzy tier runs. */
function buildFlat(folded: string, ascii: boolean): string {
  const length = folded.length;
  let flat = "";
  let runStart = -1;
  if (ascii) {
    for (let at = 0; at < length; at += 1) {
      if (ASCII_KIND[folded.charCodeAt(at)] !== 0) {
        if (runStart < 0) runStart = at;
      } else if (runStart >= 0) {
        flat += folded.slice(runStart, at);
        runStart = -1;
      }
    }
    if (runStart >= 0) flat = runStart === 0 && flat === "" ? folded : flat + folded.slice(runStart);
    return flat;
  }
  for (let at = 0; at < length;) {
    const unit = folded.charCodeAt(at);
    const surrogate = unit >= 0xd800 && unit <= 0xdfff;
    const code = surrogate ? folded.codePointAt(at)! : unit;
    const size = code > 0xffff ? 2 : 1;
    if (isAlnum(code)) {
      if (runStart < 0) runStart = at;
    } else if (runStart >= 0) {
      flat += folded.slice(runStart, at);
      runStart = -1;
    }
    at += size;
  }
  if (runStart >= 0) flat = runStart === 0 && flat === "" ? folded : flat + folded.slice(runStart);
  return flat;
}

// Reusable return slots for `prepareFieldParts` (synchronous, non-reentrant) so building 400k fields
// allocates zero wrapper objects.
let prepFolded = "";
let prepFlat: string | undefined;
let prepMask = 0;
let prepStartMask = 0;
let prepFlags = 0;

/** Prepares one field into module-level `prep*` slots without allocating any wrapper or `flat` string
 * when non-alnum separators are present (`flat` is built lazily only on demand). */
function prepareFieldParts(text: string): void {
  const length = text.length;
  let mask = 0;
  let startMask = 0;
  let hasUpper = false;
  let hasNonAlnum = false;
  let prevAlnum = false;
  let prevDigit = false;
  let prevUpper = false;
  let ascii = true;
  for (let at = 0; at < length; at += 1) {
    const code = text.charCodeAt(at);
    if (code >= 128) {
      ascii = false;
      break;
    }
    const kind = ASCII_KIND[code]!;
    if (kind !== 0) {
      const digit = kind === 1;
      const upper = kind === 3;
      if (upper) hasUpper = true;
      const b = ASCII_BIT[code]!;
      if (!prevAlnum || digit !== prevDigit || (upper && !prevUpper)) startMask |= b;
      mask |= b;
      prevAlnum = true;
      prevDigit = digit;
      prevUpper = upper;
    } else {
      hasNonAlnum = true;
      prevAlnum = false;
      prevUpper = false;
    }
  }
  if (ascii) {
    // Pure ASCII (< 128) never contains U+0130 (`İ`), so `toLowerCase()` matches `foldFind` exactly.
    const folded = hasUpper ? text.toLowerCase() : text;
    prepFolded = folded;
    prepFlat = hasNonAlnum ? undefined : folded;
    prepMask = mask >>> 0;
    prepStartMask = startMask >>> 0;
    prepFlags = FLAG_ASCII | (hasNonAlnum ? FLAG_HAS_NON_ALNUM : 0);
    return;
  }
  const folded = foldFind(text);
  const foldedLen = folded.length;
  mask = 0;
  startMask = 0;
  hasNonAlnum = false;
  prevAlnum = false;
  prevDigit = false;
  prevUpper = false;
  for (let at = 0; at < foldedLen;) {
    const unit = folded.charCodeAt(at);
    const surrogate = unit >= 0xd800 && unit <= 0xdfff;
    const code = surrogate ? folded.codePointAt(at)! : unit;
    const size = code > 0xffff ? 2 : 1;
    const alnum = isAlnum(code);
    // Changed by folding: an upper-case letter in the original (compared by code point, so a letter
    // past U+FFFF counts too; folding keeps every offset, find/fold.ts).
    const upper = (size === 2 ? text.codePointAt(at) : text.charCodeAt(at)) !== code;
    if (alnum) {
      const digit = code >= 48 && code <= 57;
      // A word starts after a non-letter, at a letter-digit change ("gpt5": "5"), and at a case
      // change in the original ("camelCase": "C").
      if (!prevAlnum || digit !== prevDigit || (upper && !prevUpper)) startMask |= bit(code);
      mask |= bit(code);
      prevDigit = digit;
    } else {
      hasNonAlnum = true;
    }
    prevAlnum = alnum;
    prevUpper = upper;
    at += size;
  }
  prepFolded = folded;
  prepFlat = hasNonAlnum ? undefined : folded;
  prepMask = mask >>> 0;
  prepStartMask = startMask >>> 0;
  prepFlags = hasNonAlnum ? FLAG_HAS_NON_ALNUM : 0;
}

/** Checks whether `flatWord` (pure ASCII alnum) occurs in `folded` ignoring non-alnum characters,
 * without allocating `flat`. Returns true only when `buildFlat(folded, true).includes(flatWord)`. */
function hasFlatMatchInFoldedAscii(folded: string, flatWord: string): boolean {
  const wLen = flatWord.length;
  const fLen = folded.length;
  const c0 = flatWord[0]!;
  for (let start = folded.indexOf(c0); start >= 0; start = folded.indexOf(c0, start + 1)) {
    let wi = 1;
    let fi = start + 1;
    while (wi < wLen && fi < fLen) {
      const code = folded.charCodeAt(fi);
      if (ASCII_KIND[code] === 0) {
        fi += 1;
        continue;
      }
      if (code !== flatWord.charCodeAt(wi)) break;
      wi += 1;
      fi += 1;
    }
    if (wi === wLen) return true;
  }
  return false;
}

/** O(1) word-start check at folded offset `at` without building `FieldDetail`. */
function isWordStartAt(raw: string, folded: string, ascii: boolean, at: number): boolean {
  if (ascii) {
    const unit = folded.charCodeAt(at);
    const kind = ASCII_KIND[unit]!;
    if (kind === 0) return false;
    if (at === 0) return true;
    const prevUnit = folded.charCodeAt(at - 1);
    const prevKind = ASCII_KIND[prevUnit]!;
    if (prevKind === 0) return true;
    if ((kind === 1) !== (prevKind === 1)) return true;
    return raw.charCodeAt(at) !== unit && raw.charCodeAt(at - 1) === prevUnit;
  }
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

// Reusable module-level scratch buffers for word-boundary and flat-offset tables. Synchronous and
// non-reentrant: avoids allocating 3 TypedArrays per field on the heap during fuzzy/flat passes.
let detailStarts = new Uint8Array(256);
let detailFlatAt = new Uint32Array(256);
let detailWordOf = new Uint32Array(256);
let detailOwner: unknown;
let detailSlot = -2;

/** Populates `detailStarts`, `detailFlatAt`, and `detailWordOf` for one field without heap allocation. */
function fillFieldDetail(owner: unknown, slot: number, raw: string, folded: string, ascii: boolean): void {
  if (owner !== undefined && detailOwner === owner && detailSlot === slot) return;
  const length = folded.length;
  if (length > detailStarts.length) {
    const size = Math.max(length, detailStarts.length * 2);
    detailStarts = new Uint8Array(size);
    detailFlatAt = new Uint32Array(size);
    detailWordOf = new Uint32Array(size);
  }
  const starts = detailStarts;
  const flatAt = detailFlatAt;
  const wordOf = detailWordOf;
  let word = -1;
  let next = 0;
  let prevAlnum = false;
  let prevDigit = false;
  let prevUpper = false;
  if (ascii) {
    for (let at = 0; at < length; at += 1) {
      const kind = ASCII_KIND[raw.charCodeAt(at)]!;
      if (kind !== 0) {
        const digit = kind === 1;
        const upper = kind === 3;
        if (!prevAlnum || digit !== prevDigit || (upper && !prevUpper)) {
          starts[at] = 1;
          word += 1;
        } else {
          starts[at] = 0;
        }
        wordOf[next] = word;
        flatAt[next++] = at;
        prevAlnum = true;
        prevDigit = digit;
        prevUpper = upper;
      } else {
        starts[at] = 0;
        prevAlnum = false;
        prevUpper = false;
      }
    }
  } else {
    for (let at = 0; at < length;) {
      const unit = folded.charCodeAt(at);
      const surrogate = unit >= 0xd800 && unit <= 0xdfff;
      const code = surrogate ? folded.codePointAt(at)! : unit;
      const size = code > 0xffff ? 2 : 1;
      const alnum = isAlnum(code);
      const upper = (size === 2 ? raw.codePointAt(at) : raw.charCodeAt(at)) !== code;
      if (alnum) {
        const digit = code >= 48 && code <= 57;
        if (!prevAlnum || digit !== prevDigit || (upper && !prevUpper)) {
          starts[at] = 1;
          word += 1;
        } else {
          starts[at] = 0;
        }
        wordOf[next] = word;
        flatAt[next++] = at;
        if (size === 2) {
          starts[at + 1] = 0;
          wordOf[next] = word;
          flatAt[next++] = at + 1;
        }
        prevDigit = digit;
      } else {
        starts[at] = 0;
        if (size === 2) starts[at + 1] = 0;
      }
      prevAlnum = alnum;
      prevUpper = upper;
      at += size;
    }
  }
  detailOwner = owner;
  detailSlot = slot;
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
    const firstCodePoint = part.codePointAt(0)!;
    const maxFuzzy = Math.min(IN_ORDER + 6 * Math.max(0, flat.length - 1), FLAT_INSIDE - 1);
    words.push({
      text: part,
      flat,
      mask,
      first: flat === "" ? 0 : bit(flat.codePointAt(0)!),
      firstCode: part.charCodeAt(0),
      textStartsAlnum: isAlnum(firstCodePoint),
      maxFuzzy,
    });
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
  flatAt: Uint32Array,
  starts: Uint8Array,
  wordOf: Uint32Array,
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
 * populating scratch word tables so fields that cannot hold `word`'s letters in order exit immediately. */
function inOrderScore(
  word: string,
  owner: unknown,
  slot: number,
  raw: string,
  folded: string,
  flat: string,
  ascii: boolean,
  path: boolean,
): number {
  const length = flat.length;
  const wordLen = word.length;
  if (wordLen === 0 || wordLen > length) {
    if (path) runFrom = -1;
    return 0;
  }
  const firstLetter = word[0]!;
  const pos = flat.indexOf(firstLetter);
  if (pos < 0 || pos + wordLen > length) {
    if (path) runFrom = -1;
    return 0;
  }
  // Necessary condition checked before populating scratch tables: every letter must appear in order.
  let scan = pos;
  for (let k = 1; k < wordLen; k += 1) {
    scan = flat.indexOf(word[k]!, scan + 1);
    if (scan < 0) {
      if (path) runFrom = -1;
      return 0;
    }
  }
  fillFieldDetail(owner, slot, raw, folded, ascii);
  const starts = detailStarts;
  const flatAt = detailFlatAt;
  const wordOf = detailWordOf;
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
        if (gain > bestAfter) {
          bestAfter = gain;
          if (gain === 6) break;
        }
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
  // Fast non-DP path for 3-unit BMP words when path reconstruction is not requested.
  if (wordLen === 3 && !path) {
    const c1 = word[1]!;
    const c2 = word[2]!;
    if ((c1 < "\udc00" || c1 > "\udfff") && (c2 < "\udc00" || c2 > "\udfff")) {
      let best = 0;
      for (let start = first; start >= 0 && start + 3 <= length; start = flat.indexOf(firstLetter, start + 1)) {
        if (!starts[flatAt[start]!]) continue;
        const wordAt0 = wordOf[start];
        let bestAfter0 = NO_RUN;
        let sameWordTried1 = false;
        for (let mid = flat.indexOf(c1, start + 1); mid >= 0 && mid + 2 <= length; mid = flat.indexOf(c1, mid + 1)) {
          const start1 = starts[flatAt[mid]!] === 1;
          const same1 = wordOf[mid] === wordAt0;
          if (same1 && !start1) {
            if (sameWordTried1) continue;
            sameWordTried1 = true;
          } else if (!start1) continue;
          const wordAt1 = wordOf[mid];
          let bestAfter1 = NO_RUN;
          let sameWordTried2 = false;
          for (let end = flat.indexOf(c2, mid + 1); end >= 0; end = flat.indexOf(c2, end + 1)) {
            const start2 = starts[flatAt[end]!] === 1;
            const same2 = wordOf[end] === wordAt1;
            if (same2 && !start2) {
              if (sameWordTried2) continue;
              sameWordTried2 = true;
            } else if (!start2) continue;
            const gain2 = end === mid + 1 ? 6 : start2 ? 4 : -Math.min(end - mid, 8);
            if (gain2 > bestAfter1) {
              bestAfter1 = gain2;
              if (gain2 === 6) break;
            }
          }
          if (bestAfter1 === NO_RUN) continue;
          const gain1 = mid === start + 1 ? 6 : start1 ? 4 : -Math.min(mid - start, 8);
          if (gain1 + bestAfter1 > bestAfter0) {
            bestAfter0 = gain1 + bestAfter1;
            if (bestAfter0 === 12) break;
          }
        }
        if (bestAfter0 === NO_RUN) continue;
        const score = Math.min(
          Math.max(IN_ORDER + bestAfter0 - Math.min(flatAt[start]!, 60) / 6, IN_ORDER - 99),
          FLAT_INSIDE - 1,
        );
        if (score > best) best = score;
      }
      return best;
    }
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

/** `inOrder`'s score and (when `path`) the `flat` offsets of its best run. */
function inOrderRun(
  word: string,
  raw: string,
  folded: string,
  flat: string,
  ascii: boolean,
  path: boolean,
): { score: number; run: number[] } {
  const score = inOrderScore(word, undefined, -1, raw, folded, flat, ascii, path);
  const run: number[] = [];
  if (path && runFrom >= 0) {
    const length = flat.length;
    const last = word.length - 1;
    for (let index = 0, at = runFrom; at >= 0 && index <= last; index += 1) {
      run.push(at);
      at = index < last ? runNext[index * length + at]! : -1;
    }
  }
  return { score, run };
}

/** Checks whether `word` (letters and digits only) appears in order in `folded` (a necessary
 * condition for `inOrderScore` that rejects non-matching fields before allocating `flat`). */
function hasInOrderInFolded(word: string, folded: string): boolean {
  const wordLen = word.length;
  if (wordLen === 0 || wordLen > folded.length) return false;
  let scan = folded.indexOf(word[0]!);
  if (scan < 0) return false;
  for (let k = 1; k < wordLen; k += 1) {
    scan = folded.indexOf(word[k]!, scan + 1);
    if (scan < 0) return false;
  }
  return true;
}

/** One edit from a word-start in pure ASCII `folded` without allocating `flat` or detail tables. */
function typoInFoldedAscii(word: string, raw: string, folded: string): number {
  const firstChar = word[0]!;
  const wordLen = word.length;
  const fLen = folded.length;
  for (let start = folded.indexOf(firstChar); start >= 0; start = folded.indexOf(firstChar, start + 1)) {
    if (!isWordStartAt(raw, folded, true, start)) continue;
    let wi = 1;
    let fi = start + 1;
    while (wi < wordLen && fi < fLen) {
      const code = folded.charCodeAt(fi);
      if (ASCII_KIND[code] === 0) {
        fi += 1;
        continue;
      }
      if (code !== word.charCodeAt(wi)) break;
      wi += 1;
      fi += 1;
    }
    if (wi === wordLen) return TYPO - Math.min(start, 60) / 6;
    // Advance fi to the next alnum char (or fLen).
    while (fi < fLen && ASCII_KIND[folded.charCodeAt(fi)] === 0) fi += 1;
    const aCode = word.charCodeAt(wi);
    const bCode = fi < fLen ? folded.charCodeAt(fi) : -1;
    const aIsLetter = aCode < 48 || aCode > 57;
    const bIsLetter = bCode < 48 || bCode > 57;
    // Substitution, missing letter in word, extra letter in word, or adjacent transposition.
    if (aIsLetter && bIsLetter && bCode >= 0 && restMatchFoldedAscii(word, folded, wi + 1, fi + 1)) {
      return TYPO - Math.min(start, 60) / 6;
    }
    if (bIsLetter && bCode >= 0 && restMatchFoldedAscii(word, folded, wi, fi + 1)) {
      return TYPO - Math.min(start, 60) / 6;
    }
    if (aIsLetter && restMatchFoldedAscii(word, folded, wi + 1, fi)) {
      return TYPO - Math.min(start, 60) / 6;
    }
    if (wi + 1 < wordLen && aIsLetter && bCode >= 0) {
      const aNext = word.charCodeAt(wi + 1);
      if ((aNext < 48 || aNext > 57) && aNext === bCode) {
        let fi2 = fi + 1;
        while (fi2 < fLen && ASCII_KIND[folded.charCodeAt(fi2)] === 0) fi2 += 1;
        if (fi2 < fLen && folded.charCodeAt(fi2) === aCode && restMatchFoldedAscii(word, folded, wi + 2, fi2 + 1)) {
          return TYPO - Math.min(start, 60) / 6;
        }
      }
    }
  }
  return 0;
}

function restMatchFoldedAscii(word: string, folded: string, wi: number, fi: number): boolean {
  const wordLen = word.length;
  const fLen = folded.length;
  while (wi < wordLen && fi < fLen) {
    const code = folded.charCodeAt(fi);
    if (ASCII_KIND[code] === 0) {
      fi += 1;
      continue;
    }
    if (code !== word.charCodeAt(wi)) return false;
    wi += 1;
    fi += 1;
  }
  return wi === wordLen;
}

/** One edit (a letter wrong, missing, extra, or two swapped) from the start of a word of `flat`.
 * Checks `withinOneEdit` at positions matching `word[0]` before populating word-start tables so
 * non-matching fields reject in a few character comparisons with zero table setup. */
function typo(
  word: string,
  owner: unknown,
  slot: number,
  raw: string,
  folded: string,
  flat: string,
  ascii: boolean,
): number {
  const firstChar = word[0]!;
  for (let start = flat.indexOf(firstChar); start >= 0; start = flat.indexOf(firstChar, start + 1)) {
    if (!withinOneEdit(word, flat, start)) continue;
    fillFieldDetail(owner, slot, raw, folded, ascii);
    const foldedAt = detailFlatAt[start]!;
    if (detailStarts[foldedAt]) return TYPO - Math.min(foldedAt, 60) / 6;
  }
  return 0;
}

/** Whether `word` is one edit from a prefix of `text` at `from`. */
function withinOneEdit(word: string, text: string, from: number): boolean {
  const wordLen = word.length;
  const textLen = text.length;
  let i = 0;
  let j = from;
  while (i < wordLen && j < textLen && word[i] === text[j]) {
    i += 1;
    j += 1;
  }
  if (i === wordLen) return true;
  if (i === 0) return false;
  // A digit is never the edit: "astra7" is not a typo of "astra 6.2", nor "gpt5" of "gpt4".
  const a = word[i];
  const b = text[j];
  const aIsLetter = a === undefined || a < "0" || a > "9";
  const bIsLetter = b === undefined || b < "0" || b > "9";
  // Substitution, a missing letter in the word, an extra letter in the word, two letters swapped.
  if (aIsLetter && bIsLetter && restMatch(word, text, i + 1, j + 1)) return true;
  if (bIsLetter && restMatch(word, text, i, j + 1)) return true;
  if (aIsLetter && restMatch(word, text, i + 1, j)) return true;
  if (
    i + 1 < wordLen &&
    aIsLetter &&
    (word[i + 1]! < "0" || word[i + 1]! > "9") &&
    a === text[j + 1] &&
    word[i + 1] === b &&
    restMatch(word, text, i + 2, j + 2)
  ) {
    return true;
  }
  return false;
}

function restMatch(word: string, text: string, wi: number, tj: number): boolean {
  const wordLen = word.length;
  const textLen = text.length;
  while (wi < wordLen && tj < textLen && word[wi] === text[tj]) {
    wi += 1;
    tj += 1;
  }
  return wi === wordLen;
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
  /** Sum of `scoreOfWord` across `query.words` (excluding phrase bonus and caller boost), reused by
   * later narrowed multi-word queries so unchanged words are never re-scored. */
  wordScores?: Float64Array;
  /** Unchanged prefix words carried from an earlier answer when the last word is still being edited. */
  prefixWords?: readonly Word[];
  prefixScores?: Float64Array;
  prefixHeld?: Uint8Array;
  hits?: readonly SearchHit<T>[];
};

// Sort keys (`ranked`): a score kept to 1/1024 between -2^20 and 2^20 (far past any real score; a
// boost step under 1/1024 is a tie) and a position below 2^22 (4 million items; a longer list sorts
// with a comparator).
const SCORE_STEPS = 1024;
const SCORE_SPAN = 2 ** 31;
const HALF_SCORE_SPAN = SCORE_SPAN / 2;
const MAX_SCORE_STEP = HALF_SCORE_SPAN - 1;
const POSITIONS = 2 ** 22;
const RADIX_BITS = 11;
const RADIX_SIZE = 1 << RADIX_BITS;
const RADIX_MASK = RADIX_SIZE - 1;
const RADIX_TWO_PASS_LIMIT = 1 << (RADIX_BITS * 2);
const EMPTY_HITS: readonly SearchHit<never>[] = [];

// Reusable scratch buffers for `SearchIndex.pass` and `SearchIndex.ranked` (synchronous,
// non-reentrant), avoiding per-keystroke TypedArray allocations.
let scratchRows = new Uint32Array(256);
let scratchHeld = new Uint8Array(256);
let scratchScores = new Float64Array(256);
let scratchWordScores = new Float64Array(256);
let scratchPrefixScores = new Float64Array(256);
let scratchPrefixHeld = new Uint8Array(256);
let scratchSortKeysA = new Uint32Array(256);
let scratchSortKeysB = new Uint32Array(256);
let scratchSortOrderA = new Uint32Array(256);
let scratchSortOrderB = new Uint32Array(256);
const radixCounts = new Uint32Array(RADIX_SIZE);

function ensurePassScratch(count: number, needScores: boolean, needPrefix: boolean): void {
  if (count > scratchRows.length) {
    const size = Math.max(count, scratchRows.length * 2);
    scratchRows = new Uint32Array(size);
    scratchHeld = new Uint8Array(size);
  }
  if (needScores && count > scratchScores.length) {
    const size = Math.max(count, scratchScores.length * 2);
    scratchScores = new Float64Array(size);
    scratchWordScores = new Float64Array(size);
  }
  if (needPrefix && count > scratchPrefixScores.length) {
    const size = Math.max(count, scratchPrefixScores.length * 2);
    scratchPrefixScores = new Float64Array(size);
    scratchPrefixHeld = new Uint8Array(size);
  }
}

function ensureSortScratch(count: number, needPingPong: boolean): void {
  if (count > scratchSortKeysA.length) {
    const size = Math.max(count, scratchSortKeysA.length * 2);
    scratchSortKeysA = new Uint32Array(size);
  }
  if (needPingPong && count > scratchSortKeysB.length) {
    const size = Math.max(count, scratchSortKeysB.length * 2);
    scratchSortKeysB = new Uint32Array(size);
    scratchSortOrderA = new Uint32Array(size);
    scratchSortOrderB = new Uint32Array(size);
  }
}

function growUint32(src: Uint32Array, minLen: number): Uint32Array {
  const next = new Uint32Array(Math.max(minLen, src.length * 2 || 16));
  next.set(src);
  return next;
}

function growUint8(src: Uint8Array, minLen: number): Uint8Array {
  const next = new Uint8Array(Math.max(minLen, src.length * 2 || 16));
  next.set(src);
  return next;
}

/** A list prepared for search. Immutable: a changed list is a new index (`build` with `previous`). */
export class SearchIndex<T> {
  readonly items: readonly T[];
  private readonly keys: string[];
  // Structure-of-Arrays field storage: eliminates 100k Field[] + 400k Field objects at N=100k.
  // When every item has the same number of fields (`fieldStride >= 0`), item `i`'s fields live at
  // `[i * fieldStride, (i + 1) * fieldStride)`; otherwise `fieldOffsets` stores the boundaries.
  private readonly fieldStride: number;
  private readonly fieldOffsets: Uint32Array | undefined;
  private readonly fieldRaws: string[];
  private readonly fieldFoldeds: string[];
  private fieldFlats: (string | undefined)[] | undefined;
  private readonly fieldMasks: Uint32Array;
  private readonly fieldStartMasks: Uint32Array;
  private readonly fieldFlags: Uint8Array;
  private readonly masks: Uint32Array;
  /** The letters that start a word of the item: both fuzzy tiers start at a word's start. */
  private readonly startMasks: Uint32Array;
  /** Union of every item's letter mask for O(1) instant rejection of absent letters. */
  private readonly allMasks: number;
  private readonly boosts: Float64Array | undefined;
  private readonly weights: Float64Array;
  private readonly typos: boolean;
  /** Built lazily only when a `previous` rebuild encounters a reordered/inserted/deleted key. */
  private byKeyMap: Map<string, number> | undefined;
  /** Recent answers by query (and pass), oldest first. */
  private history = new Map<string, Answer<T>>();

  private constructor(items: readonly T[], config: SearchConfig<T>, previous?: SearchIndex<T>) {
    const count = items.length;
    this.items = items;
    this.typos = config.typos ?? true;
    const keys = new Array<string>(count);
    const masks = new Uint32Array(count);
    const startMasks = new Uint32Array(count);
    this.keys = keys;
    this.masks = masks;
    this.startMasks = startMasks;

    let widest = 0;
    let allMasks = 0;
    let uniformStride = -1;
    let offsets: Uint32Array | undefined;
    let fieldRaws: string[] = [];
    let fieldFoldeds: string[] = [];
    let fieldMasks = new Uint32Array(0);
    let fieldStartMasks = new Uint32Array(0);
    let fieldFlags = new Uint8Array(0);
    let fieldWrite = 0;

    const prevKeys = previous?.keys;
    const prevCount = prevKeys?.length ?? 0;
    const prevStride = previous?.fieldStride ?? -1;
    const prevOffsets = previous?.fieldOffsets;
    const prevRaws = previous?.fieldRaws;
    const prevFoldeds = previous?.fieldFoldeds;
    const prevFieldMasks = previous?.fieldMasks;
    const prevFieldStartMasks = previous?.fieldStartMasks;
    const prevFieldFlags = previous?.fieldFlags;
    const prevMasks = previous?.masks;
    const prevStartMasks = previous?.startMasks;
    let prevByKey: Map<string, number> | undefined;

    for (let index = 0; index < count; index += 1) {
      const item = items[index]!;
      const key = config.key(item);
      keys[index] = key;
      const texts = config.fields(item);
      const len = texts.length;

      if (index === 0) {
        uniformStride = len;
        const cap = count * len;
        fieldRaws = new Array<string>(cap);
        fieldFoldeds = new Array<string>(cap);
        fieldMasks = new Uint32Array(cap);
        fieldStartMasks = new Uint32Array(cap);
        fieldFlags = new Uint8Array(cap);
      } else if (uniformStride >= 0 && len !== uniformStride) {
        // Transition from uniform stride to variable offsets.
        offsets = new Uint32Array(count + 1);
        for (let j = 0; j <= index; j += 1) offsets[j] = j * uniformStride;
        uniformStride = -1;
      }

      if (offsets !== undefined) offsets[index] = fieldWrite;
      const needed = fieldWrite + len;
      if (needed > fieldMasks.length) {
        fieldMasks = growUint32(fieldMasks, needed);
        fieldStartMasks = growUint32(fieldStartMasks, needed);
        fieldFlags = growUint8(fieldFlags, needed);
      }

      let reusedIndex = -1;
      let reusedStart = 0;
      if (previous !== undefined) {
        if (index < prevCount && prevKeys![index] === key) {
          // Same key at the same index: reuse when raw fields match; if fields changed, re-prepare
          // directly without building `prevByKey` (a 100k Map) just to discover the same key.
          const pStart = prevStride >= 0 ? index * prevStride : prevOffsets![index]!;
          const pLen = prevStride >= 0 ? prevStride : prevOffsets![index + 1]! - pStart;
          if (pLen === len && sameRawSlice(prevRaws!, pStart, texts, len)) {
            reusedIndex = index;
            reusedStart = pStart;
          }
        } else {
          // Reordered, inserted, or deleted key: lazily index `previous` by key.
          prevByKey ??= previous.ensureByKey();
          const byKeyHit = prevByKey.get(key);
          if (byKeyHit !== undefined) {
            const pStart = prevStride >= 0 ? byKeyHit * prevStride : prevOffsets![byKeyHit]!;
            const pLen = prevStride >= 0 ? prevStride : prevOffsets![byKeyHit + 1]! - pStart;
            if (pLen === len && sameRawSlice(prevRaws!, pStart, texts, len)) {
              reusedIndex = byKeyHit;
              reusedStart = pStart;
            }
          }
        }
      }

      if (reusedIndex >= 0) {
        for (let f = 0; f < len; f += 1) {
          const dst = fieldWrite + f;
          const src = reusedStart + f;
          fieldRaws[dst] = prevRaws![src]!;
          fieldFoldeds[dst] = prevFoldeds![src]!;
          fieldMasks[dst] = prevFieldMasks![src]!;
          fieldStartMasks[dst] = prevFieldStartMasks![src]!;
          fieldFlags[dst] = prevFieldFlags![src]!;
        }
        const m = prevMasks![reusedIndex]!;
        masks[index] = m;
        startMasks[index] = prevStartMasks![reusedIndex]!;
        allMasks |= m;
      } else {
        let mask = 0;
        let startMask = 0;
        for (let f = 0; f < len; f += 1) {
          const raw = texts[f]!;
          prepareFieldParts(raw);
          const dst = fieldWrite + f;
          fieldRaws[dst] = raw;
          fieldFoldeds[dst] = prepFolded;
          fieldMasks[dst] = prepMask;
          fieldStartMasks[dst] = prepStartMask;
          fieldFlags[dst] = prepFlags;
          mask |= prepMask;
          startMask |= prepStartMask;
        }
        const uMask = mask >>> 0;
        masks[index] = uMask;
        startMasks[index] = startMask >>> 0;
        allMasks |= uMask;
      }
      fieldWrite = needed;
      if (len > widest) widest = len;
    }

    if (offsets !== undefined) offsets[count] = fieldWrite;
    this.fieldStride = count === 0 ? 0 : uniformStride;
    this.fieldOffsets = offsets;
    this.fieldRaws = fieldRaws;
    this.fieldFoldeds = fieldFoldeds;
    this.fieldMasks = fieldMasks;
    this.fieldStartMasks = fieldStartMasks;
    this.fieldFlags = fieldFlags;
    this.allMasks = allMasks >>> 0;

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

  private ensureByKey(): Map<string, number> {
    if (this.byKeyMap) return this.byKeyMap;
    const map = new Map<string, number>();
    const keys = this.keys;
    for (let index = 0; index < keys.length; index += 1) map.set(keys[index]!, index);
    this.byKeyMap = map;
    return map;
  }

  private getFlat(slot: number): string {
    const flags = this.fieldFlags[slot]!;
    if ((flags & FLAG_HAS_NON_ALNUM) === 0) return this.fieldFoldeds[slot]!;
    let flats = this.fieldFlats;
    if (flats === undefined) {
      flats = new Array<string | undefined>(this.fieldFoldeds.length);
      this.fieldFlats = flats;
    }
    let flat = flats[slot];
    if (flat === undefined) {
      flat = buildFlat(this.fieldFoldeds[slot]!, (flags & FLAG_ASCII) !== 0);
      flats[slot] = flat;
    }
    return flat;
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
    const out = new Array<T>(rows.length);
    for (let at = 0; at < rows.length; at += 1) out[at] = this.items[rows[at]!]!;
    return out;
  }

  /** Like `filter`, also returning per-match `held` flags (1 when every query word matched as typed,
   * 0 when any word fell back to fuzzy; `undefined` for an empty query where all items hold). */
  filterWithHolds(text: string, strict = false): { items: readonly T[]; held: Uint8Array | undefined } {
    const query = this.parsed(text);
    if (query.words.length === 0) return { items: this.items, held: undefined };
    const { rows, held } = strict ? this.pass(query, false, false) : this.answer(query, false);
    const out = new Array<T>(rows.length);
    for (let at = 0; at < rows.length; at += 1) out[at] = this.items[rows[at]!]!;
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
    if (index < 0 || index >= this.items.length) return false;
    const stride = this.fieldStride;
    const base = stride >= 0 ? index * stride : this.fieldOffsets![index]!;
    const fieldCount = stride >= 0 ? stride : this.fieldOffsets![index + 1]! - base;
    const words = this.parsed(text).words;
    const fieldMasks = this.fieldMasks;
    const fieldFoldeds = this.fieldFoldeds;
    const fieldFlags = this.fieldFlags;
    for (let w = 0; w < words.length; w += 1) {
      const word = words[w]!;
      const wordMask = word.mask;
      const wordText = word.text;
      const wordFlat = word.flat;
      let matched = false;
      for (let f = 0; f < fieldCount; f += 1) {
        const slot = base + f;
        if ((fieldMasks[slot]! & wordMask) >>> 0 !== wordMask) continue;
        const folded = fieldFoldeds[slot]!;
        if (folded.includes(wordText)) {
          matched = true;
          break;
        }
        if (wordFlat !== "" && this.fieldHasFlat(slot, folded, fieldFlags[slot]!, wordText, wordFlat)) {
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

  private cacheAnswer(key: string, answer: Answer<T>): Answer<T> {
    this.history.set(key, answer);
    if (this.history.size > HISTORY) this.history.delete(this.history.keys().next().value!);
    return answer;
  }

  private reusablePrefixOf(
    result: Answer<T>,
    query: Query,
  ): { words: readonly Word[]; scores: Float64Array; held: Uint8Array } | undefined {
    const prevWordScores =
      result.wordScores ?? (result.query.words.length === 1 && !this.boosts ? result.scores : undefined);
    if (prevWordScores && allWordsPresent(result.query.words, query.words)) {
      return { words: result.query.words, scores: prevWordScores, held: result.held };
    }
    if (
      result.prefixWords &&
      result.prefixScores &&
      result.prefixHeld &&
      allWordsPresent(result.prefixWords, query.words)
    ) {
      return { words: result.prefixWords, scores: result.prefixScores, held: result.prefixHeld };
    }
    return undefined;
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
    // Strict: every letter of every word. Typo pass: every letter of each word too short for a typo
    // (those match only as in the strict pass), so a typo pass is not a test of every row.
    let queryMask = 0;
    for (let w = 0; w < query.words.length; w += 1) {
      const word = query.words[w]!;
      if (!typos || word.flat.length < TYPO_MIN) queryMask |= word.mask;
    }
    queryMask >>>= 0;
    // O(1) instant rejection when a required letter appears nowhere in the entire index.
    if ((this.allMasks & queryMask) >>> 0 !== queryMask) {
      return this.cacheAnswer(key, {
        query,
        typos,
        rows: new Uint32Array(0),
        held: new Uint8Array(0),
        allHeld: true,
        ...(needScores && { scores: new Float64Array(0), hits: EMPTY_HITS }),
      });
    }
    // The fewest rows an earlier answer of the same pass holds every match of this one in. On a row-
    // count tie (e.g. "sn" and "snt" both matching 45k rows), prefer the newer answer with reusable
    // word scores so multi-word typing ("snt p" -> "snt pr" -> "snt pro") skips re-scoring "snt".
    let fromAnswer: Answer<T> | undefined;
    let bestReuse: { words: readonly Word[]; scores: Float64Array; held: Uint8Array } | undefined;
    for (const result of this.history.values()) {
      if (result.typos !== typos || !narrows(result.query, query, typos)) continue;
      const reuse = needScores ? this.reusablePrefixOf(result, query) : undefined;
      if (
        !fromAnswer ||
        result.rows.length < fromAnswer.rows.length ||
        (result.rows.length === fromAnswer.rows.length &&
          (reuse !== undefined
            ? bestReuse === undefined || reuse.words.length >= bestReuse.words.length
            : bestReuse === undefined))
      ) {
        fromAnswer = result;
        bestReuse = reuse;
      }
    }
    const from = fromAnswer?.rows;
    const fromHeld = fromAnswer?.held;
    const count = from ? from.length : this.items.length;

    let reuseWords: readonly Word[] | undefined;
    let reuseScores: Float64Array | undefined;
    let reuseHeld: Uint8Array | undefined;
    let deltaWords: readonly Word[] = query.words;
    if (bestReuse !== undefined) {
      reuseWords = bestReuse.words;
      reuseScores = bestReuse.scores;
      reuseHeld = bestReuse.held;
      const changed: Word[] = [];
      for (let w = 0; w < query.words.length; w += 1) {
        const word = query.words[w]!;
        if (!hasWordText(reuseWords, word.text)) changed.push(word);
      }
      deltaWords = changed;
    }

    const savePrefix = needScores && reuseWords !== undefined;
    ensurePassScratch(count, needScores, savePrefix);
    const rows = scratchRows;
    const scores = needScores ? scratchScores : undefined;
    const wordScores = needScores ? scratchWordScores : undefined;
    const held = scratchHeld;
    const prefixScoresOut = savePrefix ? scratchPrefixScores : undefined;
    const prefixHeldOut = savePrefix ? scratchPrefixHeld : undefined;
    let found = 0;
    let allHeld = true;
    const masks = this.masks;
    const boosts = this.boosts;

    if (needScores) {
      const phrase = query.phrase;
      const singleWordTypo = typos && query.words.length === 1;
      if (singleWordTypo) {
        // Strict pass just proved zero items match via typed or in-order tiers; only typo() can match.
        const word = query.words[0]!;
        const startMasks = this.startMasks;
        const wordFirst = word.first;
        const wordMask = word.mask;
        for (let at = 0; at < count; at += 1) {
          const index = from ? from[at]! : at;
          if ((startMasks[index]! & wordFirst) === 0) continue;
          const missing = (wordMask & ~masks[index]!) >>> 0;
          if (missing !== 0 && (missing & (missing - 1)) !== 0) continue;
          const score = this.scoreSingleTypo(index, word);
          if (score <= 0) continue;
          rows[found] = index;
          wordScores![found] = score;
          scores![found] = boosts ? score + boosts[index]! : score;
          held[found] = 0;
          allHeld = false;
          found += 1;
        }
      } else if (reuseWords !== undefined && reuseScores !== undefined && reuseHeld !== undefined) {
        for (let at = 0; at < count; at += 1) {
          const index = from![at]!;
          if ((masks[index]! & queryMask) >>> 0 !== queryMask) continue;
          let deltaSum = 0;
          let deltaHeld = true;
          if (deltaWords.length > 0) {
            deltaSum = this.scoreWords(index, deltaWords, typos);
            if (deltaSum <= 0) continue;
            deltaHeld = this.lastHeld;
          }
          const baseSum = reuseScores[at]!;
          const totalWords = baseSum + deltaSum;
          const total =
            phrase !== "" && this.hasPhrase(index, phrase, queryMask) ? totalWords + PHRASE_BONUS : totalWords;
          rows[found] = index;
          wordScores![found] = totalWords;
          scores![found] = boosts ? total + boosts[index]! : total;
          const baseH = reuseHeld[at]!;
          const rowHeld = baseH === 1 && deltaHeld ? 1 : 0;
          held[found] = rowHeld;
          if (rowHeld === 0) allHeld = false;
          prefixScoresOut![found] = baseSum;
          prefixHeldOut![found] = baseH;
          found += 1;
        }
      } else {
        for (let at = 0; at < count; at += 1) {
          const index = from ? from[at]! : at;
          if ((masks[index]! & queryMask) >>> 0 !== queryMask) continue;
          const totalWords = this.scoreWords(index, query.words, typos);
          if (totalWords <= 0) continue;
          const total =
            phrase !== "" && this.hasPhrase(index, phrase, queryMask) ? totalWords + PHRASE_BONUS : totalWords;
          rows[found] = index;
          wordScores![found] = totalWords;
          scores![found] = boosts ? total + boosts[index]! : total;
          const rowHeld = this.lastHeld ? 1 : 0;
          held[found] = rowHeld;
          if (rowHeld === 0) allHeld = false;
          found += 1;
        }
      }
    } else {
      // Unscored match-only path (`filter`, `filterWithHolds`): stop on the first field that holds
      // each word, skip phrase checks, and when narrowing from an earlier answer whose row held all
      // earlier words as typed, skip re-checking words unchanged from that earlier query.
      let filterDeltaWords: readonly Word[] = query.words;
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
        filterDeltaWords = changed;
        if (filterDeltaWords.length === 0 && fromAnswer.allHeld) {
          return this.cacheAnswer(key, {
            query,
            typos,
            rows: fromAnswer.rows,
            held: fromAnswer.held,
            allHeld: true,
          });
        }
      }
      if (typos && query.words.length === 1) {
        const word = query.words[0]!;
        const startMasks = this.startMasks;
        const wordFirst = word.first;
        const wordMask = word.mask;
        for (let at = 0; at < count; at += 1) {
          const index = from ? from[at]! : at;
          if ((startMasks[index]! & wordFirst) === 0) continue;
          const missing = (wordMask & ~masks[index]!) >>> 0;
          if (missing !== 0 && (missing & (missing - 1)) !== 0) continue;
          if (this.scoreSingleTypo(index, word) <= 0) continue;
          rows[found] = index;
          held[found] = 0;
          allHeld = false;
          found += 1;
        }
      } else {
        for (let at = 0; at < count; at += 1) {
          const index = from ? from[at]! : at;
          if ((masks[index]! & queryMask) >>> 0 !== queryMask) continue;
          const wordsToCheck = fromHeld && fromHeld[at] === 1 ? filterDeltaWords : query.words;
          if (!this.matchesWords(index, wordsToCheck, typos)) continue;
          rows[found] = index;
          const rowHeld = this.lastHeld ? 1 : 0;
          held[found] = rowHeld;
          if (rowHeld === 0) allHeld = false;
          found += 1;
        }
      }
    }

    const answer: Answer<T> = {
      query,
      typos,
      rows: rows.slice(0, found),
      held: held.slice(0, found),
      allHeld,
      ...(scores && {
        scores: scores.slice(0, found),
        // Avoid duplicating `scores` for 1-word queries when there is no caller boost.
        ...((query.words.length > 1 || boosts !== undefined) && { wordScores: wordScores!.slice(0, found) }),
      }),
      ...(savePrefix && {
        prefixWords: reuseWords,
        prefixScores: prefixScoresOut!.slice(0, found),
        prefixHeld: prefixHeldOut!.slice(0, found),
      }),
    };
    return this.cacheAnswer(key, answer);
  }

  /** Lazily fills `answer.scores` when `search()` is called after a `filter()` pass cached it. */
  private fillScores(answer: Answer<T>): Float64Array {
    if (answer.scores) return answer.scores;
    const { rows, query, typos } = answer;
    const len = rows.length;
    const scores = new Float64Array(len);
    const needWordScores = query.words.length > 1 || this.boosts !== undefined;
    const wordScores = needWordScores ? new Float64Array(len) : undefined;
    const boosts = this.boosts;
    const phrase = query.phrase;
    let queryMask = 0;
    for (let w = 0; w < query.words.length; w += 1) {
      const word = query.words[w]!;
      if (!typos || word.flat.length < TYPO_MIN) queryMask |= word.mask;
    }
    queryMask >>>= 0;
    for (let at = 0; at < len; at += 1) {
      const index = rows[at]!;
      const totalWords = this.scoreWords(index, query.words, typos);
      if (wordScores) wordScores[at] = totalWords;
      const score = phrase !== "" && this.hasPhrase(index, phrase, queryMask) ? totalWords + PHRASE_BONUS : totalWords;
      scores[at] = boosts ? score + boosts[index]! : score;
    }
    answer.scores = scores;
    if (wordScores) answer.wordScores = wordScores;
    return scores;
  }

  /** `answer`'s hits best first, made once. Uses a stable O(M) counting/radix sort over quantized
   * score keys (preserving original list order on ties) and pre-sized output arrays. */
  private ranked(answer: Answer<T>): readonly SearchHit<T>[] {
    if (answer.hits) return answer.hits;
    const rows = answer.rows;
    const len = rows.length;
    if (len === 0) {
      answer.hits = EMPTY_HITS;
      return EMPTY_HITS;
    }
    const scores = this.fillScores(answer);
    const items = this.items;
    if (len === 1) {
      const index = rows[0]!;
      const hits: SearchHit<T>[] = [{ item: items[index]!, index, score: scores[0]! }];
      answer.hits = hits;
      return hits;
    }
    const hits = new Array<SearchHit<T>>(len);
    if (items.length < POSITIONS) {
      if (len <= 64) {
        const keys = new Float64Array(len);
        for (let at = 0; at < len; at += 1) {
          const steps = Math.min(Math.max(Math.round(scores[at]! * SCORE_STEPS), -HALF_SCORE_SPAN), MAX_SCORE_STEP);
          keys[at] = (MAX_SCORE_STEP - steps) * POSITIONS + at;
        }
        keys.sort();
        for (let at = 0; at < len; at += 1) {
          const slot = keys[at]! % POSITIONS;
          const index = rows[slot]!;
          hits[at] = { item: items[index]!, index, score: scores[slot]! };
        }
      } else {
        ensureSortScratch(len, false);
        const keysA = scratchSortKeysA;
        let minKey = 0xffffffff;
        let maxKey = 0;
        let prevKey = 0;
        let alreadySorted = true;
        for (let at = 0; at < len; at += 1) {
          let steps = Math.round(scores[at]! * SCORE_STEPS);
          if (steps < -HALF_SCORE_SPAN) steps = -HALF_SCORE_SPAN;
          else if (steps > MAX_SCORE_STEP) steps = MAX_SCORE_STEP;
          const k = (MAX_SCORE_STEP - steps) >>> 0;
          keysA[at] = k;
          if (k < minKey) minKey = k;
          if (k > maxKey) maxKey = k;
          if (at > 0 && k < prevKey) alreadySorted = false;
          prevKey = k;
        }
        if (alreadySorted) {
          for (let at = 0; at < len; at += 1) {
            const index = rows[at]!;
            hits[at] = { item: items[index]!, index, score: scores[at]! };
          }
        } else {
          const span = maxKey - minKey;
          if (span < RADIX_SIZE) {
            // 1-pass stable counting sort directly into `hits`.
            radixCounts.fill(0, 0, span + 1);
            for (let at = 0; at < len; at += 1) radixCounts[keysA[at]! - minKey]! += 1;
            let sum = 0;
            for (let b = 0; b <= span; b += 1) {
              const c = radixCounts[b]!;
              radixCounts[b] = sum;
              sum += c;
            }
            for (let at = 0; at < len; at += 1) {
              const bucket = keysA[at]! - minKey;
              const outAt = radixCounts[bucket]!;
              radixCounts[bucket] = outAt + 1;
              const index = rows[at]!;
              hits[outAt] = { item: items[index]!, index, score: scores[at]! };
            }
          } else if (span < RADIX_TWO_PASS_LIMIT) {
            // 2-pass 11-bit LSD radix sort (covers score spans up to 4,096.0).
            ensureSortScratch(len, true);
            const keysB = scratchSortKeysB;
            const orderB = scratchSortOrderB;
            radixCounts.fill(0);
            for (let at = 0; at < len; at += 1) radixCounts[(keysA[at]! - minKey) & RADIX_MASK]! += 1;
            let sum = 0;
            for (let b = 0; b < RADIX_SIZE; b += 1) {
              const c = radixCounts[b]!;
              radixCounts[b] = sum;
              sum += c;
            }
            for (let at = 0; at < len; at += 1) {
              const rel = (keysA[at]! - minKey) >>> 0;
              const bucket = rel & RADIX_MASK;
              const outAt = radixCounts[bucket]!;
              radixCounts[bucket] = outAt + 1;
              keysB[outAt] = rel;
              orderB[outAt] = at;
            }
            const maxHi = span >>> RADIX_BITS;
            radixCounts.fill(0, 0, maxHi + 1);
            for (let at = 0; at < len; at += 1) radixCounts[keysB[at]! >>> RADIX_BITS]! += 1;
            sum = 0;
            for (let b = 0; b <= maxHi; b += 1) {
              const c = radixCounts[b]!;
              radixCounts[b] = sum;
              sum += c;
            }
            for (let at = 0; at < len; at += 1) {
              const bucket = keysB[at]! >>> RADIX_BITS;
              const outAt = radixCounts[bucket]!;
              radixCounts[bucket] = outAt + 1;
              const slot = orderB[at]!;
              const index = rows[slot]!;
              hits[outAt] = { item: items[index]!, index, score: scores[slot]! };
            }
          } else {
            // 3-pass 11-bit LSD radix sort (covers the entire 31-bit quantized score range).
            ensureSortScratch(len, true);
            const keysB = scratchSortKeysB;
            const orderA = scratchSortOrderA;
            const orderB = scratchSortOrderB;
            radixCounts.fill(0);
            for (let at = 0; at < len; at += 1) radixCounts[(keysA[at]! - minKey) & RADIX_MASK]! += 1;
            let sum = 0;
            for (let b = 0; b < RADIX_SIZE; b += 1) {
              const c = radixCounts[b]!;
              radixCounts[b] = sum;
              sum += c;
            }
            for (let at = 0; at < len; at += 1) {
              const rel = (keysA[at]! - minKey) >>> 0;
              const bucket = rel & RADIX_MASK;
              const outAt = radixCounts[bucket]!;
              radixCounts[bucket] = outAt + 1;
              keysB[outAt] = rel;
              orderB[outAt] = at;
            }
            radixCounts.fill(0);
            for (let at = 0; at < len; at += 1) radixCounts[(keysB[at]! >>> RADIX_BITS) & RADIX_MASK]! += 1;
            sum = 0;
            for (let b = 0; b < RADIX_SIZE; b += 1) {
              const c = radixCounts[b]!;
              radixCounts[b] = sum;
              sum += c;
            }
            for (let at = 0; at < len; at += 1) {
              const rel = keysB[at]!;
              const bucket = (rel >>> RADIX_BITS) & RADIX_MASK;
              const outAt = radixCounts[bucket]!;
              radixCounts[bucket] = outAt + 1;
              keysA[outAt] = rel;
              orderA[outAt] = orderB[at]!;
            }
            const shift2 = RADIX_BITS * 2;
            const maxTop = span >>> shift2;
            radixCounts.fill(0, 0, maxTop + 1);
            for (let at = 0; at < len; at += 1) radixCounts[keysA[at]! >>> shift2]! += 1;
            sum = 0;
            for (let b = 0; b <= maxTop; b += 1) {
              const c = radixCounts[b]!;
              radixCounts[b] = sum;
              sum += c;
            }
            for (let at = 0; at < len; at += 1) {
              const bucket = keysA[at]! >>> shift2;
              const outAt = radixCounts[bucket]!;
              radixCounts[bucket] = outAt + 1;
              const slot = orderA[at]!;
              const index = rows[slot]!;
              hits[outAt] = { item: items[index]!, index, score: scores[slot]! };
            }
          }
        }
      }
    } else {
      const order = new Uint32Array(len);
      for (let at = 0; at < len; at += 1) order[at] = at;
      order.sort((a, b) => scores[b]! - scores[a]! || rows[a]! - rows[b]!);
      for (let at = 0; at < len; at += 1) {
        const slot = order[at]!;
        const index = rows[slot]!;
        hits[at] = { item: items[index]!, index, score: scores[slot]! };
      }
    }
    answer.hits = hits;
    return hits;
  }

  private lastHeld = true;

  /** Checks whether `flatWord` matches in `slot`'s letters-and-digits form, avoiding `flat` string
   * allocation on the common ASCII non-matching path. */
  private fieldHasFlat(slot: number, folded: string, flags: number, wordText: string, flatWord: string): boolean {
    if ((flags & FLAG_HAS_NON_ALNUM) === 0) {
      return flatWord !== wordText && folded.includes(flatWord);
    }
    if (flatWord.length === 1) {
      return flatWord !== wordText && folded.includes(flatWord);
    }
    const cached = this.fieldFlats?.[slot];
    if (cached !== undefined) return cached.includes(flatWord);
    if ((flags & FLAG_ASCII) !== 0) return hasFlatMatchInFoldedAscii(folded, flatWord);
    return this.getFlat(slot).includes(flatWord);
  }

  /** Scores `word` as typed in field `slot` (exact down to flat-inside), or 0. */
  private typedScoreSlot(word: Word, slot: number): number {
    const folded = this.fieldFoldeds[slot]!;
    const text = word.text;
    let at = folded.indexOf(text);
    if (at === 0)
      return folded.length === text.length ? EXACT : FIELD_START - Math.min(folded.length - text.length, 50) / 10;
    const flags = this.fieldFlags[slot]!;
    const ascii = (flags & FLAG_ASCII) !== 0;
    if (at > 0) {
      if (word.textStartsAlnum && (this.fieldStartMasks[slot]! & word.first) !== 0) {
        const raw = this.fieldRaws[slot]!;
        for (let from = at; from >= 0; from = folded.indexOf(text, from + 1))
          if (isWordStartAt(raw, folded, ascii, from)) return WORD_START - Math.min(from, 60) / 6;
      }
      return INSIDE - Math.min(at, 60) / 6;
    }
    const flatWord = word.flat;
    if (flatWord === "") return 0;
    const hasNonAlnum = (flags & FLAG_HAS_NON_ALNUM) !== 0;
    // 1-char `flatWord` (e.g. "5." -> "5") or fields with no separators match at identical offsets in
    // `folded` directly, avoiding `buildFlat` and `fillFieldDetail`.
    if (!hasNonAlnum || flatWord.length === 1) {
      if (flatWord === text) return 0;
      at = folded.indexOf(flatWord);
      if (at < 0) return 0;
      const raw = this.fieldRaws[slot]!;
      if ((this.fieldStartMasks[slot]! & word.first) !== 0) {
        for (let from = at; from >= 0; from = folded.indexOf(flatWord, from + 1))
          if (isWordStartAt(raw, folded, ascii, from)) return FLAT_START - Math.min(from, 60) / 6;
      }
      return FLAT_INSIDE - Math.min(at, 60) / 6;
    }
    let flat = this.fieldFlats?.[slot];
    if (flat === undefined) {
      if (ascii && !hasFlatMatchInFoldedAscii(folded, flatWord)) return 0;
      flat = this.getFlat(slot);
    }
    at = flat.indexOf(flatWord);
    if (at >= 0) {
      fillFieldDetail(this, slot, this.fieldRaws[slot]!, folded, ascii);
      const starts = detailStarts;
      const flatAt = detailFlatAt;
      if ((this.fieldStartMasks[slot]! & word.first) !== 0) {
        for (let from = at; from >= 0; from = flat.indexOf(flatWord, from + 1))
          if (starts[flatAt[from]!]) return FLAT_START - Math.min(flatAt[from]!, 60) / 6;
      }
      return FLAT_INSIDE - Math.min(flatAt[at]!, 60) / 6;
    }
    return 0;
  }

  /** Scores `word` fuzzily (in-order or typo) in field `slot`. Caller checks `(startMask & word.first) !== 0`. */
  private fuzzyScoreSlot(word: Word, slot: number, typos: boolean): number {
    const fieldMask = this.fieldMasks[slot]!;
    const raw = this.fieldRaws[slot]!;
    const folded = this.fieldFoldeds[slot]!;
    const ascii = (this.fieldFlags[slot]! & FLAG_ASCII) !== 0;
    if ((fieldMask & word.mask) >>> 0 === word.mask && hasInOrderInFolded(word.flat, folded)) {
      const flat = this.getFlat(slot);
      const ordered = inOrderScore(word.flat, this, slot, raw, folded, flat, ascii, false);
      if (ordered > 0) return ordered;
    }
    if (!typos || word.flat.length < TYPO_MIN) return 0;
    const missing = (word.mask & ~fieldMask) >>> 0;
    if (missing !== 0 && (missing & (missing - 1)) !== 0) return 0;
    if (ascii) return typoInFoldedAscii(word.flat, raw, folded);
    const flat = this.getFlat(slot);
    return typo(word.flat, this, slot, raw, folded, flat, false);
  }

  /** Boolean match check for `filter`/`filterWithHolds`: stops on the first matching field per word
   * and records whether every checked word matched as typed in `this.lastHeld`. */
  private matchesWords(index: number, words: readonly Word[], typos: boolean): boolean {
    const stride = this.fieldStride;
    const base = stride >= 0 ? index * stride : this.fieldOffsets![index]!;
    const fieldCount = stride >= 0 ? stride : this.fieldOffsets![index + 1]! - base;
    const mask = this.masks[index]!;
    const startMask = this.startMasks[index]!;
    const fieldMasks = this.fieldMasks;
    const fieldStartMasks = this.fieldStartMasks;
    const fieldFoldeds = this.fieldFoldeds;
    const fieldFlags = this.fieldFlags;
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
        const slot = base + at;
        if ((fieldMasks[slot]! & wordMask) >>> 0 !== wordMask) continue;
        const folded = fieldFoldeds[slot]!;
        if (
          folded.includes(text) ||
          (flatWord !== "" && this.fieldHasFlat(slot, folded, fieldFlags[slot]!, text, flatWord))
        ) {
          matched = true;
          break;
        }
      }
      if (!matched) {
        allTyped = false;
        if (word.first !== 0 && (startMask & word.first) !== 0) {
          for (let at = 0; at < fieldCount; at += 1) {
            const slot = base + at;
            if ((fieldStartMasks[slot]! & word.first) === 0) continue;
            if (!typos && (fieldMasks[slot]! & wordMask) >>> 0 !== wordMask) continue;
            if (this.fuzzyScoreSlot(word, slot, typos) > 0) {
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

  /** Fast path for single-word typo pass where the strict pass already proved typed/inOrder are 0. */
  private scoreSingleTypo(index: number, word: Word): number {
    const stride = this.fieldStride;
    const base = stride >= 0 ? index * stride : this.fieldOffsets![index]!;
    const fieldCount = stride >= 0 ? stride : this.fieldOffsets![index + 1]! - base;
    const weights = this.weights;
    const fieldMasks = this.fieldMasks;
    const fieldStartMasks = this.fieldStartMasks;
    const fieldRaws = this.fieldRaws;
    const fieldFoldeds = this.fieldFoldeds;
    const fieldFlags = this.fieldFlags;
    const wordMask = word.mask;
    const wordFirst = word.first;
    const wordFlat = word.flat;
    let best = 0;
    for (let at = 0; at < fieldCount; at += 1) {
      const slot = base + at;
      if ((fieldStartMasks[slot]! & wordFirst) === 0) continue;
      const weight = weights[at]!;
      if (best >= TYPO * weight) continue;
      const missing = (wordMask & ~fieldMasks[slot]!) >>> 0;
      if (missing !== 0 && (missing & (missing - 1)) !== 0) continue;
      const ascii = (fieldFlags[slot]! & FLAG_ASCII) !== 0;
      const raw = fieldRaws[slot]!;
      const folded = fieldFoldeds[slot]!;
      const score =
        (ascii
          ? typoInFoldedAscii(wordFlat, raw, folded)
          : typo(wordFlat, this, slot, raw, folded, this.getFlat(slot), false)) * weight;
      if (score > best) best = score;
    }
    return best;
  }

  private hasPhrase(index: number, phrase: string, queryMask: number): boolean {
    const stride = this.fieldStride;
    const base = stride >= 0 ? index * stride : this.fieldOffsets![index]!;
    const fieldCount = stride >= 0 ? stride : this.fieldOffsets![index + 1]! - base;
    const fieldMasks = this.fieldMasks;
    const fieldFoldeds = this.fieldFoldeds;
    for (let at = 0; at < fieldCount; at += 1) {
      const slot = base + at;
      if ((fieldMasks[slot]! & queryMask) >>> 0 !== queryMask) continue;
      if (fieldFoldeds[slot]!.includes(phrase)) return true;
    }
    return false;
  }

  /** Sum of best per-word scores for `words` on item `index` (excluding phrase bonus and boost). */
  private scoreWords(index: number, words: readonly Word[], typos: boolean): number {
    const stride = this.fieldStride;
    const base = stride >= 0 ? index * stride : this.fieldOffsets![index]!;
    const fieldCount = stride >= 0 ? stride : this.fieldOffsets![index + 1]! - base;
    const mask = this.masks[index]!;
    const startMask = this.startMasks[index]!;
    const weights = this.weights;
    const fieldMasks = this.fieldMasks;
    const fieldStartMasks = this.fieldStartMasks;
    const fieldFoldeds = this.fieldFoldeds;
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
      const wordFirst = word.first;
      const wordFirstCode = word.firstCode;
      const wordTextLen = word.text.length;
      const wordTextStartsAlnum = word.textStartsAlnum;
      let best = 0;
      for (let at = 0; at < fieldCount; at += 1) {
        const slot = base + at;
        if ((fieldMasks[slot]! & wordMask) >>> 0 !== wordMask) continue;
        const weight = weights[at]!;
        const folded = fieldFoldeds[slot]!;
        // Exact upper bound on `typedScoreSlot(word, slot)` before touching strings.
        const maxTyped =
          folded.charCodeAt(0) === wordFirstCode
            ? folded.length === wordTextLen
              ? EXACT
              : FIELD_START
            : wordTextStartsAlnum && (fieldStartMasks[slot]! & wordFirst) !== 0
              ? WORD_START
              : INSIDE;
        if (best >= maxTyped * weight) continue;
        const score = this.typedScoreSlot(word, slot) * weight;
        if (score > best) best = score;
      }
      // The fuzzy tiers only for a word no field holds as typed (the match set is the same: a word
      // found as typed matches anyway), and only when a word of the item starts with its first letter.
      if (best === 0) {
        allTyped = false;
        if (wordFirst !== 0 && (startMask & wordFirst) !== 0) {
          const maxFuzzy = word.maxFuzzy;
          for (let at = 0; at < fieldCount; at += 1) {
            const slot = base + at;
            if ((fieldStartMasks[slot]! & wordFirst) === 0) continue;
            const weight = weights[at]!;
            if (best >= maxFuzzy * weight) continue;
            if (!typos && (fieldMasks[slot]! & wordMask) >>> 0 !== wordMask) continue;
            const score = this.fuzzyScoreSlot(word, slot, typos) * weight;
            if (score > best) best = score;
          }
        }
      }
      if (best <= 0) return 0;
      total += best;
    }
    this.lastHeld = allTyped;
    return total;
  }

  private scoreOf(index: number, query: Query, typos: boolean): number {
    const total = this.scoreWords(index, query.words, typos);
    if (total <= 0) return 0;
    if (query.phrase !== "") {
      let queryMask = 0;
      for (let w = 0; w < query.words.length; w += 1) {
        const word = query.words[w]!;
        if (!typos || word.flat.length < TYPO_MIN) queryMask |= word.mask;
      }
      if (this.hasPhrase(index, query.phrase, queryMask >>> 0)) return total + PHRASE_BONUS;
    }
    return total;
  }
}

function sameRawSlice(prevRaws: readonly string[], start: number, texts: readonly string[], len: number): boolean {
  for (let f = 0; f < len; f += 1) {
    if (prevRaws[start + f] !== texts[f]) return false;
  }
  return true;
}

function hasWordText(words: readonly Word[], text: string): boolean {
  for (let i = 0; i < words.length; i += 1) {
    if (words[i]!.text === text) return true;
  }
  return false;
}

function allWordsPresent(subset: readonly Word[], superset: readonly Word[]): boolean {
  for (let i = 0; i < subset.length; i += 1) {
    if (!hasWordText(superset, subset[i]!.text)) return false;
  }
  return true;
}

/** Where `text`'s words match in `field` (folded offsets, [start, end) ranges, merged, in order),
 * for drawing the matched letters of a shown row. The same tiers as the search. */
export function matchRanges(field: string, text: string): [number, number][] {
  prepareFieldParts(field);
  const folded = prepFolded;
  const ascii = (prepFlags & FLAG_ASCII) !== 0;
  const flat = prepFlat ?? buildFlat(folded, ascii);
  fillFieldDetail(undefined, -1, field, folded, ascii);
  const starts = detailStarts;
  const flatAt = detailFlatAt;
  const ranges: [number, number][] = [];
  for (const word of parse(text).words) {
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
    for (const runAt of inOrderRun(word.flat, field, folded, flat, ascii, true).run)
      ranges.push([flatAt[runAt]!, flatAt[runAt]! + 1]);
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
