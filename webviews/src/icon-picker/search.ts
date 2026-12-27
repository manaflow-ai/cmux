// Ranked search over picker items (emoji and symbols share it). Every query token must match;
// a token scores by where it matches: the whole name, a name prefix, a word prefix in the name,
// a keyword prefix, or (two characters or more, needed for Japanese, which has no spaces)
// anywhere in the text. Ties keep recents first, then the table order.
import { fold, foldUncached, isWhitespaceCode, SYMBOL_RAW_KEYWORDS } from "./emojiData";

export interface Searchable {
  readonly index: number;
  /** "\n"-prefixed folded names. */
  readonly nameText: string;
  /** "\n"-prefixed folded names, words and keywords. */
  readonly searchText: string;
}

interface DirectSymbolItem extends Searchable {
  readonly name: string;
  readonly [SYMBOL_RAW_KEYWORDS]: string;
}

const ASCII_WORD = new Uint8Array(128);
for (let c = 48; c <= 57; c += 1) ASCII_WORD[c] = 1; // 0-9
for (let c = 65; c <= 90; c += 1) ASCII_WORD[c] = 1; // A-Z
for (let c = 97; c <= 122; c += 1) ASCII_WORD[c] = 1; // a-z

const UNICODE_WORD_RE = /[\p{L}\p{N}]/u;

/** Splits folded query on `/[\s:,]+/u` without regex or intermediate filter arrays. */
export function queryTokens(query: string): string[] {
  const folded = fold(query);
  const len = folded.length;
  if (len === 0) return [];
  const out: string[] = [];
  let start = -1;
  for (let i = 0; i < len; i += 1) {
    const c = folded.charCodeAt(i);
    if (c === 58 || c === 44 || isWhitespaceCode(c)) {
      if (start >= 0) {
        out.push(folded.slice(start, i));
        start = -1;
      }
    } else if (start < 0) {
      start = i;
    }
  }
  if (start >= 0) {
    out.push(start === 0 ? folded : folded.slice(start));
  }
  return out;
}

function allowSubstringMatch(token: string): boolean {
  if (token.length >= 2) return true;
  if (token.length === 0) return true;
  const c = token.charCodeAt(0);
  // Matches `!/[a-z0-9]/.test(token)` for 1-character folded tokens.
  return !((c >= 97 && c <= 122) || (c >= 48 && c <= 57));
}

/**
 * Best tier of `token` inside `text` ("\n"-separated folded entries):
 * - `> 0`: best matching word-boundary tier (`t0..t4`)
 * - `0`: `token` occurs in `text` only mid-word
 * - `-1`: `token` does not occur in `text`
 */
function bestTier(
  text: string,
  token: string,
  tokenLen: number,
  t0: number,
  t1: number,
  t2: number,
  t3: number,
  t4: number,
): number {
  let at = text.indexOf(token);
  if (at < 0) return -1;
  let best = 0;
  const textLen = text.length;
  do {
    const beforeIdx = at - 1;
    let entryStart = false;
    let wordStartOk = true;
    if (beforeIdx >= 0) {
      const bc = text.charCodeAt(beforeIdx);
      if (bc === 10) {
        entryStart = true;
      } else if (bc <= 127 ? ASCII_WORD[bc] === 1 : UNICODE_WORD_RE.test(text[beforeIdx]!)) {
        wordStartOk = false;
      }
    }
    if (wordStartOk) {
      const afterIdx = at + tokenLen;
      let entryEnd = false;
      let wordEnd = true;
      if (afterIdx >= textLen) {
        entryEnd = true;
      } else {
        const ac = text.charCodeAt(afterIdx);
        if (ac === 10) {
          entryEnd = true;
        } else if (ac <= 127 ? ASCII_WORD[ac] === 1 : UNICODE_WORD_RE.test(text[afterIdx]!)) {
          wordEnd = false;
        }
      }
      if (entryStart && entryEnd) return t0;
      const tier = wordEnd ? (entryStart ? t1 : t2) : entryStart ? t3 : t4;
      if (tier > best) best = tier;
    }
    at = text.indexOf(token, at + 1);
  } while (at >= 0);
  return best;
}

function tokenScore(item: Searchable, token: string, tokenLen: number, allowSub: boolean): number {
  const name = bestTier(item.nameText, token, tokenLen, 100, 90, 80, 75, 70);
  if (name > 0) return name;
  const keyword = bestTier(item.searchText, token, tokenLen, 50, 48, 46, 44, 40);
  if (keyword > 0) return keyword;
  return allowSub && keyword === 0 ? 10 : 0;
}

// Bit layout (all stored in signed Int32Array so `(mask & req) === req` is exact across all 32 bits):
//   lo: bits 0..25 = 'a'..'z', bits 26..31 = '0'..'5'
//   hi: bits 0..3  = '6'..'9', bit 4 = '.', bit 5 = '-', bit 6 = '_', bit 7 = '/', bit 31 = any non-ASCII
//   nonAscii: 32-bit bloom hash of code units > 127
const NON_ASCII_FLAG = 1 << 31;

interface CachedMatches {
  readonly tokens: readonly string[];
  readonly allowSub: readonly boolean[];
  readonly indices: Int32Array;
}

interface SearchIndex {
  readonly length: number;
  readonly first: Searchable | undefined;
  readonly last: Searchable | undefined;
  readonly charLo: Int32Array;
  readonly charHi: Int32Array;
  readonly wordLo: Int32Array;
  readonly wordHi: Int32Array;
  readonly nonAscii: Int32Array;
  readonly history: CachedMatches[];
}

const INDEX_MIN_ITEMS = 32;
const MAX_HISTORY = 4;
const indexCache = new WeakMap<readonly Searchable[], SearchIndex>();

function addTextToMasks(
  text: string,
  cLo: number,
  cHi: number,
  wLo: number,
  wHi: number,
  nonAscii: number,
  out: Int32Array,
): void {
  const len = text.length;
  let prevWord = false;
  for (let i = 0; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (c <= 127) {
      if (c >= 97 && c <= 122) {
        const bit = 1 << (c - 97);
        cLo |= bit;
        if (!prevWord) wLo |= bit;
        prevWord = true;
      } else if (c >= 48 && c <= 57) {
        if (c <= 53) {
          const bit = 1 << (26 + (c - 48));
          cLo |= bit;
          if (!prevWord) wLo |= bit;
        } else {
          const bit = 1 << (c - 54);
          cHi |= bit;
          if (!prevWord) wHi |= bit;
        }
        prevWord = true;
      } else if (c >= 65 && c <= 90) {
        prevWord = true;
      } else {
        if (c === 46) cHi |= 1 << 4; // .
        else if (c === 45) cHi |= 1 << 5; // -
        else if (c === 95) cHi |= 1 << 6; // _
        else if (c === 47) cHi |= 1 << 7; // /
        prevWord = false;
      }
    } else {
      cHi |= NON_ASCII_FLAG;
      nonAscii |= 1 << ((Math.imul(c, 2654435761) >>> 27) & 31);
      prevWord = UNICODE_WORD_RE.test(text[i]!);
    }
  }
  out[0] = cLo;
  out[1] = cHi;
  out[2] = wLo;
  out[3] = wHi;
  out[4] = nonAscii;
}

const MASK_SCRATCH = new Int32Array(5);

function buildSearchIndex(items: readonly Searchable[]): SearchIndex {
  const n = items.length;
  const charLo = new Int32Array(n);
  const charHi = new Int32Array(n);
  const wordLo = new Int32Array(n);
  const wordHi = new Int32Array(n);
  const nonAscii = new Int32Array(n);
  const scratch = MASK_SCRATCH;

  for (let i = 0; i < n; i += 1) {
    const item = items[i]!;
    if (SYMBOL_RAW_KEYWORDS in item) {
      // Zero-string-allocation indexing for SymbolRecord: `name` and folded `rawKeywords`
      // contain the exact same tracked characters and word-start positions as `nameText` and
      // `searchText`, avoiding materializing ~17,000 strings for non-matching symbols.
      const sym = item as DirectSymbolItem;
      addTextToMasks(sym.name, 0, 0, 0, 0, 0, scratch);
      const rawKw = sym[SYMBOL_RAW_KEYWORDS];
      if (rawKw.length > 0) {
        addTextToMasks(foldUncached(rawKw), scratch[0]!, scratch[1]!, scratch[2]!, scratch[3]!, scratch[4]!, scratch);
      }
    } else {
      addTextToMasks(item.nameText, 0, 0, 0, 0, 0, scratch);
      addTextToMasks(item.searchText, scratch[0]!, scratch[1]!, scratch[2]!, scratch[3]!, scratch[4]!, scratch);
    }
    charLo[i] = scratch[0]!;
    charHi[i] = scratch[1]!;
    wordLo[i] = scratch[2]!;
    wordHi[i] = scratch[3]!;
    nonAscii[i] = scratch[4]!;
  }

  return {
    length: n,
    first: items[0],
    last: items[n - 1],
    charLo,
    charHi,
    wordLo,
    wordHi,
    nonAscii,
    history: [],
  };
}

function getSearchIndex(items: readonly Searchable[]): SearchIndex {
  const cached = indexCache.get(items);
  if (
    cached &&
    cached.length === items.length &&
    cached.first === items[0] &&
    cached.last === items[items.length - 1]
  ) {
    return cached;
  }
  const built = buildSearchIndex(items);
  indexCache.set(items, built);
  return built;
}

/**
 * Sound monotonic narrowing predicate: returns true iff every item matching `nextTokens` is
 * guaranteed to have matched `prevTokens`. A 1-char ASCII token (`allowSub = false`) only
 * narrows when kept verbatim (extending "p" -> "pe" enables mid-word matches and may widen).
 */
function canNarrowFrom(
  prevTokens: readonly string[],
  prevAllowSub: readonly boolean[],
  nextTokens: readonly string[],
): boolean {
  for (let p = 0; p < prevTokens.length; p += 1) {
    const pt = prevTokens[p]!;
    const pSub = prevAllowSub[p]!;
    let covered = false;
    for (let q = 0; q < nextTokens.length; q += 1) {
      const nt = nextTokens[q]!;
      if (nt === pt || (pSub && nt.startsWith(pt))) {
        covered = true;
        break;
      }
    }
    if (!covered) return false;
  }
  return true;
}

function findBestNarrowCandidates(
  history: readonly CachedMatches[],
  tokens: readonly string[],
): Int32Array | null {
  let best: Int32Array | null = null;
  for (let i = history.length - 1; i >= 0; i -= 1) {
    const entry = history[i]!;
    if (canNarrowFrom(entry.tokens, entry.allowSub, tokens)) {
      if (best === null || entry.indices.length < best.length) {
        best = entry.indices;
        if (best.length === 0) break;
      }
    }
  }
  return best;
}

function computeQueryMasks(tokens: readonly string[], allowSub: readonly boolean[], out: Int32Array): void {
  let reqCharLo = 0;
  let reqCharHi = 0;
  let reqWordLo = 0;
  let reqWordHi = 0;
  let reqNonAscii = 0;

  for (let t = 0; t < tokens.length; t += 1) {
    const tok = tokens[t]!;
    const len = tok.length;
    for (let i = 0; i < len; i += 1) {
      const c = tok.charCodeAt(i);
      if (c <= 127) {
        if (c >= 97 && c <= 122) reqCharLo |= 1 << (c - 97);
        else if (c >= 48 && c <= 53) reqCharLo |= 1 << (26 + (c - 48));
        else if (c >= 54 && c <= 57) reqCharHi |= 1 << (c - 54);
        else if (c === 46) reqCharHi |= 1 << 4;
        else if (c === 45) reqCharHi |= 1 << 5;
        else if (c === 95) reqCharHi |= 1 << 6;
        else if (c === 47) reqCharHi |= 1 << 7;
      } else {
        reqCharHi |= NON_ASCII_FLAG;
        reqNonAscii |= 1 << ((Math.imul(c, 2654435761) >>> 27) & 31);
      }
    }
    if (!allowSub[t] && len === 1) {
      const c = tok.charCodeAt(0);
      if (c >= 97 && c <= 122) reqWordLo |= 1 << (c - 97);
      else if (c >= 48 && c <= 53) reqWordLo |= 1 << (26 + (c - 48));
      else if (c >= 54 && c <= 57) reqWordHi |= 1 << (c - 54);
    }
  }

  out[0] = reqCharLo;
  out[1] = reqCharHi;
  out[2] = reqWordLo;
  out[3] = reqWordHi;
  out[4] = reqNonAscii;
}

const EMPTY_BOOST: ReadonlyMap<number, number> = new Map();

/**
 * The items matching every token, best first. `boost` (recents) breaks ties and adds a small
 * bonus so a frequent emoji outranks an equally good match; `limit` caps the result.
 */
export function search<T extends Searchable>(
  items: readonly T[],
  query: string,
  boost: ReadonlyMap<number, number> = EMPTY_BOOST,
  limit = Infinity,
): T[] {
  if (limit <= 0) return [];
  const tokens = queryTokens(query);
  if (tokens.length === 0) return items.slice(0, limit);

  const tokenCount = tokens.length;
  const allowSub = new Array<boolean>(tokenCount);
  const tokenLens = new Array<number>(tokenCount);
  for (let t = 0; t < tokenCount; t += 1) {
    const tok = tokens[t]!;
    allowSub[t] = allowSubstringMatch(tok);
    tokenLens[t] = tok.length;
  }

  const hasBoost = boost.size > 0;
  const scored: { item: T; score: number }[] = [];

  if (items.length < INDEX_MIN_ITEMS) {
    // Direct scan for tiny arrays: avoids index setup and stays safe under in-place test mutations.
    outer: for (let i = 0; i < items.length; i += 1) {
      const item = items[i]!;
      let score = 0;
      for (let t = 0; t < tokenCount; t += 1) {
        const s = tokenScore(item, tokens[t]!, tokenLens[t]!, allowSub[t]!);
        if (s === 0) continue outer;
        score += s;
      }
      const b = hasBoost ? (boost.get(item.index) ?? 0) : 0;
      scored.push({ item, score: (score + b) * 1000 - Math.min(999, item.nameText.length) });
    }
  } else {
    const index = getSearchIndex(items);
    const req = MASK_SCRATCH;
    computeQueryMasks(tokens, allowSub, req);
    const reqCharLo = req[0]!;
    const reqCharHi = req[1]!;
    const reqWordLo = req[2]!;
    const reqWordHi = req[3]!;
    const reqNonAscii = req[4]!;
    const { charLo, charHi, wordLo, wordHi, nonAscii } = index;

    const narrowed = findBestNarrowCandidates(index.history, tokens);
    const matchedIndices: number[] = [];

    if (narrowed !== null) {
      outerNarrow: for (let k = 0; k < narrowed.length; k += 1) {
        const i = narrowed[k]!;
        if (
          (charLo[i]! & reqCharLo) !== reqCharLo ||
          (charHi[i]! & reqCharHi) !== reqCharHi ||
          (wordLo[i]! & reqWordLo) !== reqWordLo ||
          (wordHi[i]! & reqWordHi) !== reqWordHi ||
          (nonAscii[i]! & reqNonAscii) !== reqNonAscii
        ) {
          continue;
        }
        const item = items[i]!;
        let score = 0;
        for (let t = 0; t < tokenCount; t += 1) {
          const s = tokenScore(item, tokens[t]!, tokenLens[t]!, allowSub[t]!);
          if (s === 0) continue outerNarrow;
          score += s;
        }
        matchedIndices.push(i);
        const b = hasBoost ? (boost.get(item.index) ?? 0) : 0;
        scored.push({ item, score: (score + b) * 1000 - Math.min(999, item.nameText.length) });
      }
    } else {
      const n = items.length;
      outerFull: for (let i = 0; i < n; i += 1) {
        if (
          (charLo[i]! & reqCharLo) !== reqCharLo ||
          (charHi[i]! & reqCharHi) !== reqCharHi ||
          (wordLo[i]! & reqWordLo) !== reqWordLo ||
          (wordHi[i]! & reqWordHi) !== reqWordHi ||
          (nonAscii[i]! & reqNonAscii) !== reqNonAscii
        ) {
          continue;
        }
        const item = items[i]!;
        let score = 0;
        for (let t = 0; t < tokenCount; t += 1) {
          const s = tokenScore(item, tokens[t]!, tokenLens[t]!, allowSub[t]!);
          if (s === 0) continue outerFull;
          score += s;
        }
        matchedIndices.push(i);
        const b = hasBoost ? (boost.get(item.index) ?? 0) : 0;
        scored.push({ item, score: (score + b) * 1000 - Math.min(999, item.nameText.length) });
      }
    }

    const history = index.history;
    const matchArray = Int32Array.from(matchedIndices);
    if (history.length >= MAX_HISTORY) history.shift();
    history.push({ tokens, allowSub, indices: matchArray });
  }

  if (scored.length > 1) {
    scored.sort((a, b) => b.score - a.score || a.item.index - b.item.index);
  }
  const outLen = Math.min(scored.length, limit);
  const out = new Array<T>(outLen);
  for (let i = 0; i < outLen; i += 1) {
    out[i] = scored[i]!.item;
  }
  return out;
}
