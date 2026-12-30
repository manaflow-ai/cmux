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
  if (token.length >= 2 || token.length === 0) return true;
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

/**
 * Same semantics as `bestTier` for a single `\n`-wrapped entry (`"\n" + entry`), avoiding
 * materializing `SymbolRecord.nameText` (`"\n" + spaced + "\n" + name`).
 */
function bestTierSingleEntry(
  entry: string,
  token: string,
  tokenLen: number,
  t0: number,
  t1: number,
  t2: number,
  t3: number,
  t4: number,
): number {
  let at = entry.indexOf(token);
  if (at < 0) return -1;
  let best = 0;
  const textLen = entry.length;
  do {
    let entryStart = false;
    let wordStartOk = true;
    if (at === 0) {
      entryStart = true;
    } else {
      const bc = entry.charCodeAt(at - 1);
      if (bc === 10) {
        entryStart = true;
      } else if (bc <= 127 ? ASCII_WORD[bc] === 1 : UNICODE_WORD_RE.test(entry[at - 1]!)) {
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
        const ac = entry.charCodeAt(afterIdx);
        if (ac === 10) {
          entryEnd = true;
        } else if (ac <= 127 ? ASCII_WORD[ac] === 1 : UNICODE_WORD_RE.test(entry[afterIdx]!)) {
          wordEnd = false;
        }
      }
      if (entryStart && entryEnd) return t0;
      const tier = wordEnd ? (entryStart ? t1 : t2) : entryStart ? t3 : t4;
      if (tier === t1 && at === 0 && entry.indexOf("\n") < 0) return t1;
      if (tier > best) best = tier;
    }
    at = entry.indexOf(token, at + 1);
  } while (at >= 0);
  return best;
}

/**
 * Same semantics as `bestTier` for whitespace-delimited keyword entries (each word becomes a
 * `\n`-delimited entry in `SymbolRecord.searchText`), avoiding materializing `searchText`.
 */
function bestTierWhitespaceEntries(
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
    let entryStart = false;
    let wordStartOk = true;
    if (at === 0) {
      entryStart = true;
    } else {
      const bc = text.charCodeAt(at - 1);
      if (isWhitespaceCode(bc)) {
        entryStart = true;
      } else if (bc <= 127 ? ASCII_WORD[bc] === 1 : UNICODE_WORD_RE.test(text[at - 1]!)) {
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
        if (isWhitespaceCode(ac)) {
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

function tokenScoreSymbol(name: string, foldedKw: string, token: string, tokenLen: number, allowSub: boolean): number {
  const nameTier = bestTierSingleEntry(name, token, tokenLen, 100, 90, 80, 75, 70);
  if (nameTier > 0) return nameTier;
  if (foldedKw.length === 0) return allowSub && nameTier === 0 ? 10 : 0;
  const kwTier = bestTierWhitespaceEntries(foldedKw, token, tokenLen, 50, 48, 46, 44, 40);
  if (kwTier > 0) return kwTier;
  return allowSub && (kwTier === 0 || nameTier === 0) ? 10 : 0;
}

// Bit layout (all stored in signed Int32Array so `(mask & req) === req` is exact across all 32 bits):
//   charLo/wordLo: bits 0..25 = 'a'..'z', bits 26..31 = '0'..'5'
//   charHi/wordHi: bits 0..3  = '6'..'9', bit 4 = '.', bit 5 = '-', bit 6 = '_', bit 7 = '/', bit 31 = any non-ASCII
//   nonAscii: 32-bit bloom hash of code units > 127
//   bigramLo/bigramHi: 64-bit bloom hash of adjacent non-whitespace code-unit pairs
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
  readonly isIndexOrdered: boolean;
  readonly isAllSymbols: boolean;
  readonly foldedSymbolKeywords: readonly string[] | null;
  readonly charLo: Int32Array;
  readonly charHi: Int32Array;
  readonly wordLo: Int32Array;
  readonly wordHi: Int32Array;
  readonly nonAscii: Int32Array;
  readonly bigramLo: Int32Array;
  readonly bigramHi: Int32Array;
  readonly history: (CachedMatches | undefined)[];
  historyHead: number;
  historyCount: number;
}

const INDEX_MIN_ITEMS = 32;
const MAX_HISTORY = 4;
const indexCache = new WeakMap<readonly Searchable[], SearchIndex>();
const MASK_SCRATCH = new Int32Array(7);

function addTextToMasks(
  text: string,
  cLo: number,
  cHi: number,
  wLo: number,
  wHi: number,
  nonAscii: number,
  bLo: number,
  bHi: number,
  out: Int32Array,
): void {
  const len = text.length;
  let prevWord = false;
  let prevChar = -1;
  for (let i = 0; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (c <= 127) {
      if (c >= 97 && c <= 122) {
        const bit = 1 << (c - 97);
        cLo |= bit;
        if (!prevWord) wLo |= bit;
        prevWord = true;
        if (prevChar >= 0) {
          const h = Math.imul((prevChar << 8) ^ c, 2654435761) >>> 26;
          if (h < 32) bLo |= 1 << h;
          else bHi |= 1 << (h - 32);
        }
        prevChar = c;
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
        if (prevChar >= 0) {
          const h = Math.imul((prevChar << 8) ^ c, 2654435761) >>> 26;
          if (h < 32) bLo |= 1 << h;
          else bHi |= 1 << (h - 32);
        }
        prevChar = c;
      } else if (c >= 65 && c <= 90) {
        prevWord = true;
        if (prevChar >= 0) {
          const h = Math.imul((prevChar << 8) ^ c, 2654435761) >>> 26;
          if (h < 32) bLo |= 1 << h;
          else bHi |= 1 << (h - 32);
        }
        prevChar = c;
      } else {
        if (c === 46) cHi |= 1 << 4;
        else if (c === 45) cHi |= 1 << 5;
        else if (c === 95) cHi |= 1 << 6;
        else if (c === 47) cHi |= 1 << 7;
        prevWord = false;
        if (isWhitespaceCode(c)) {
          prevChar = -1;
        } else {
          if (prevChar >= 0) {
            const h = Math.imul((prevChar << 8) ^ c, 2654435761) >>> 26;
            if (h < 32) bLo |= 1 << h;
            else bHi |= 1 << (h - 32);
          }
          prevChar = c;
        }
      }
    } else {
      cHi |= NON_ASCII_FLAG;
      nonAscii |= 1 << ((Math.imul(c, 2654435761) >>> 27) & 31);
      prevWord = UNICODE_WORD_RE.test(text[i]!);
      if (isWhitespaceCode(c)) {
        prevChar = -1;
      } else {
        if (prevChar >= 0) {
          const h = Math.imul((prevChar << 8) ^ c, 2654435761) >>> 26;
          if (h < 32) bLo |= 1 << h;
          else bHi |= 1 << (h - 32);
        }
        prevChar = c;
      }
    }
  }
  out[0] = cLo;
  out[1] = cHi;
  out[2] = wLo;
  out[3] = wHi;
  out[4] = nonAscii;
  out[5] = bLo;
  out[6] = bHi;
}

function buildSearchIndex(items: readonly Searchable[]): SearchIndex {
  const n = items.length;
  const charLo = new Int32Array(n);
  const charHi = new Int32Array(n);
  const wordLo = new Int32Array(n);
  const wordHi = new Int32Array(n);
  const nonAscii = new Int32Array(n);
  const bigramLo = new Int32Array(n);
  const bigramHi = new Int32Array(n);
  const scratch = MASK_SCRATCH;

  let isIndexOrdered = true;
  let prevItemIndex = -Infinity;
  let isAllSymbols = true;
  for (let i = 0; i < n; i += 1) {
    const item = items[i]!;
    if (item.index <= prevItemIndex) isIndexOrdered = false;
    prevItemIndex = item.index;
    if (!(SYMBOL_RAW_KEYWORDS in item)) isAllSymbols = false;
  }

  const foldedSymbolKeywords: string[] | null = isAllSymbols ? [] : null;
  if (foldedSymbolKeywords) foldedSymbolKeywords.length = n;

  for (let i = 0; i < n; i += 1) {
    const item = items[i]!;
    if (isAllSymbols) {
      const sym = item as DirectSymbolItem;
      addTextToMasks(sym.name, 0, 0, 0, 0, 0, 0, 0, scratch);
      const rawKw = sym[SYMBOL_RAW_KEYWORDS];
      if (rawKw.length > 0) {
        const foldedKw = foldUncached(rawKw);
        foldedSymbolKeywords![i] = foldedKw;
        addTextToMasks(
          foldedKw,
          scratch[0]!,
          scratch[1]!,
          scratch[2]!,
          scratch[3]!,
          scratch[4]!,
          scratch[5]!,
          scratch[6]!,
          scratch,
        );
      } else {
        foldedSymbolKeywords![i] = "";
      }
    } else if (SYMBOL_RAW_KEYWORDS in item) {
      const sym = item as DirectSymbolItem;
      addTextToMasks(sym.name, 0, 0, 0, 0, 0, 0, 0, scratch);
      const rawKw = sym[SYMBOL_RAW_KEYWORDS];
      if (rawKw.length > 0) {
        addTextToMasks(
          foldUncached(rawKw),
          scratch[0]!,
          scratch[1]!,
          scratch[2]!,
          scratch[3]!,
          scratch[4]!,
          scratch[5]!,
          scratch[6]!,
          scratch,
        );
      }
    } else {
      addTextToMasks(item.nameText, 0, 0, 0, 0, 0, 0, 0, scratch);
      addTextToMasks(
        item.searchText,
        scratch[0]!,
        scratch[1]!,
        scratch[2]!,
        scratch[3]!,
        scratch[4]!,
        scratch[5]!,
        scratch[6]!,
        scratch,
      );
    }
    charLo[i] = scratch[0]!;
    charHi[i] = scratch[1]!;
    wordLo[i] = scratch[2]!;
    wordHi[i] = scratch[3]!;
    nonAscii[i] = scratch[4]!;
    bigramLo[i] = scratch[5]!;
    bigramHi[i] = scratch[6]!;
  }

  return {
    length: n,
    first: items[0],
    last: items[n - 1],
    isIndexOrdered,
    isAllSymbols,
    foldedSymbolKeywords,
    charLo,
    charHi,
    wordLo,
    wordHi,
    nonAscii,
    bigramLo,
    bigramHi,
    history: [],
    historyHead: 0,
    historyCount: 0,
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
  history: readonly (CachedMatches | undefined)[],
  head: number,
  count: number,
  tokens: readonly string[],
): Int32Array | null {
  let best: Int32Array | null = null;
  for (let offset = 1; offset <= count; offset += 1) {
    const entry = history[(head - offset + MAX_HISTORY) % MAX_HISTORY]!;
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
  let reqBigramLo = 0;
  let reqBigramHi = 0;

  for (let t = 0; t < tokens.length; t += 1) {
    const tok = tokens[t]!;
    const len = tok.length;
    let prevChar = -1;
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
      if (prevChar >= 0) {
        const h = Math.imul((prevChar << 8) ^ c, 2654435761) >>> 26;
        if (h < 32) reqBigramLo |= 1 << h;
        else reqBigramHi |= 1 << (h - 32);
      }
      prevChar = c;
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
  out[5] = reqBigramLo;
  out[6] = reqBigramHi;
}

// Reusable scratch buffers for zero-object O(M) 2-pass counting sort (lenKey ASC, primary DESC).
let scratchCap = 256;
let matchIdxBuf = new Int32Array(scratchCap);
let matchPriBuf = new Int32Array(scratchCap);
let matchLenBuf = new Int32Array(scratchCap);
let tmpIdxBuf = new Int32Array(scratchCap);
let tmpPriBuf = new Int32Array(scratchCap);
const lenCounts = new Int32Array(1000);
let priCounts = new Int32Array(256);

function ensureScratch(needed: number): void {
  if (needed <= scratchCap) return;
  let next = scratchCap;
  while (next < needed) next <<= 1;
  const nIdx = new Int32Array(next);
  nIdx.set(matchIdxBuf);
  matchIdxBuf = nIdx;
  const nPri = new Int32Array(next);
  nPri.set(matchPriBuf);
  matchPriBuf = nPri;
  const nLen = new Int32Array(next);
  nLen.set(matchLenBuf);
  matchLenBuf = nLen;
  tmpIdxBuf = new Int32Array(next);
  tmpPriBuf = new Int32Array(next);
  scratchCap = next;
}

/**
 * Stable O(M) 2-pass counting sort ordering `(primary DESC, lenKey ASC, input-order ASC)`.
 * Since `0 <= lenKey <= 999`, this is exact for `(primary * 1000 - lenKey) DESC, index ASC`
 * whenever items are collected in ascending `item.index` order.
 */
function orderLinear<T extends Searchable>(
  items: readonly T[],
  count: number,
  minPri: number,
  maxPri: number,
  minLen: number,
  maxLen: number,
  limit: number,
): T[] {
  const outLen = Math.min(count, limit);
  const out: T[] = [];
  out.length = outLen;
  if (count === 0) return out;
  if (count === 1 || (minPri === maxPri && minLen === maxLen)) {
    for (let i = 0; i < outLen; i += 1) out[i] = items[matchIdxBuf[i]!]!;
    return out;
  }

  let srcIdx = matchIdxBuf;
  let srcPri = matchPriBuf;
  let dstIdx = tmpIdxBuf;
  let dstPri = tmpPriBuf;

  // Pass 1: stable counting sort by lenKey ascending (only when lengths vary).
  if (minLen < maxLen) {
    lenCounts.fill(0, minLen, maxLen + 1);
    for (let i = 0; i < count; i += 1) lenCounts[matchLenBuf[i]!]! += 1;
    let offset = 0;
    for (let k = minLen; k <= maxLen; k += 1) {
      const c = lenCounts[k]!;
      lenCounts[k] = offset;
      offset += c;
    }
    for (let i = 0; i < count; i += 1) {
      const k = matchLenBuf[i]!;
      const pos = lenCounts[k]!;
      lenCounts[k] = pos + 1;
      dstIdx[pos] = srcIdx[i]!;
      dstPri[pos] = srcPri[i]!;
    }
    const sI = srcIdx;
    srcIdx = dstIdx;
    dstIdx = sI;
    const sP = srcPri;
    srcPri = dstPri;
    dstPri = sP;
  }

  // Pass 2: stable counting sort by primary score descending (only when primaries vary).
  if (minPri < maxPri) {
    const priRange = maxPri - minPri + 1;
    if (priRange > priCounts.length) priCounts = new Int32Array(priRange);
    else priCounts.fill(0, 0, priRange);
    for (let i = 0; i < count; i += 1) priCounts[maxPri - srcPri[i]!]! += 1;
    let offset = 0;
    for (let k = 0; k < priRange; k += 1) {
      const c = priCounts[k]!;
      priCounts[k] = offset;
      offset += c;
    }
    for (let i = 0; i < count; i += 1) {
      const bucket = maxPri - srcPri[i]!;
      const pos = priCounts[bucket]!;
      priCounts[bucket] = pos + 1;
      dstIdx[pos] = srcIdx[i]!;
    }
    srcIdx = dstIdx;
  }

  for (let i = 0; i < outLen; i += 1) out[i] = items[srcIdx[i]!]!;
  return out;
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
  const allowSub: boolean[] = [];
  allowSub.length = tokenCount;
  const tokenLens: number[] = [];
  tokenLens.length = tokenCount;
  for (let t = 0; t < tokenCount; t += 1) {
    const tok = tokens[t]!;
    allowSub[t] = allowSubstringMatch(tok);
    tokenLens[t] = tok.length;
  }

  const hasBoost = boost.size > 0;

  if (items.length < INDEX_MIN_ITEMS) {
    // Direct scan for tiny arrays: avoids index setup and stays safe under in-place test mutations.
    const scored: { item: T; score: number }[] = [];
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
    if (scored.length > 1) scored.sort((a, b) => b.score - a.score || a.item.index - b.item.index);
    const outLen = Math.min(scored.length, limit);
    const out: T[] = [];
    out.length = outLen;
    for (let i = 0; i < outLen; i += 1) out[i] = scored[i]!.item;
    return out;
  }

  const index = getSearchIndex(items);
  const req = MASK_SCRATCH;
  computeQueryMasks(tokens, allowSub, req);
  const reqCharLo = req[0]!;
  const reqCharHi = req[1]!;
  const reqWordLo = req[2]!;
  const reqWordHi = req[3]!;
  const reqNonAscii = req[4]!;
  const reqBigramLo = req[5]!;
  const reqBigramHi = req[6]!;
  const { charLo, charHi, wordLo, wordHi, nonAscii, bigramLo, bigramHi, isAllSymbols, foldedSymbolKeywords } = index;

  const narrowed = findBestNarrowCandidates(index.history, index.historyHead, index.historyCount, tokens);
  const candCount = narrowed !== null ? narrowed.length : items.length;

  let matchCount = 0;
  let minPri = 0x7fffffff;
  let maxPri = -0x7fffffff;
  let minLen = 999;
  let maxLen = 0;
  let hasFractionalPri = false;
  const tok0 = tokens[0]!;
  const len0 = tokenLens[0]!;
  const sub0 = allowSub[0]!;

  if (isAllSymbols) {
    const syms = items as unknown as readonly DirectSymbolItem[];
    const kwList = foldedSymbolKeywords!;
    for (let k = 0; k < candCount; k += 1) {
      const i = narrowed !== null ? narrowed[k]! : k;
      if (
        (charLo[i]! & reqCharLo) !== reqCharLo ||
        (charHi[i]! & reqCharHi) !== reqCharHi ||
        (wordLo[i]! & reqWordLo) !== reqWordLo ||
        (wordHi[i]! & reqWordHi) !== reqWordHi ||
        (nonAscii[i]! & reqNonAscii) !== reqNonAscii ||
        (bigramLo[i]! & reqBigramLo) !== reqBigramLo ||
        (bigramHi[i]! & reqBigramHi) !== reqBigramHi
      ) {
        continue;
      }
      const sym = syms[i]!;
      const name = sym.name;
      const kw = kwList[i]!;
      let score = 0;
      if (tokenCount === 1) {
        score = tokenScoreSymbol(name, kw, tok0, len0, sub0);
        if (score === 0) continue;
      } else {
        let matched = true;
        for (let t = 0; t < tokenCount; t += 1) {
          const s = tokenScoreSymbol(name, kw, tokens[t]!, tokenLens[t]!, allowSub[t]!);
          if (s === 0) {
            matched = false;
            break;
          }
          score += s;
        }
        if (!matched) continue;
      }
      const b = hasBoost ? (boost.get(sym.index) ?? 0) : 0;
      const pri = score + b;
      if (hasBoost && (pri | 0) !== pri) hasFractionalPri = true;
      const nl = name.length * 2 + 2;
      const lenKey = nl < 999 ? nl : 999;
      if (matchCount >= scratchCap) ensureScratch(matchCount + 1);
      matchIdxBuf[matchCount] = i;
      matchPriBuf[matchCount] = pri | 0;
      matchLenBuf[matchCount] = lenKey;
      matchCount += 1;
      if (pri < minPri) minPri = pri;
      if (pri > maxPri) maxPri = pri;
      if (lenKey < minLen) minLen = lenKey;
      if (lenKey > maxLen) maxLen = lenKey;
    }
  } else {
    for (let k = 0; k < candCount; k += 1) {
      const i = narrowed !== null ? narrowed[k]! : k;
      if (
        (charLo[i]! & reqCharLo) !== reqCharLo ||
        (charHi[i]! & reqCharHi) !== reqCharHi ||
        (wordLo[i]! & reqWordLo) !== reqWordLo ||
        (wordHi[i]! & reqWordHi) !== reqWordHi ||
        (nonAscii[i]! & reqNonAscii) !== reqNonAscii ||
        (bigramLo[i]! & reqBigramLo) !== reqBigramLo ||
        (bigramHi[i]! & reqBigramHi) !== reqBigramHi
      ) {
        continue;
      }
      const item = items[i]!;
      let score = 0;
      if (tokenCount === 1) {
        score = tokenScore(item, tok0, len0, sub0);
        if (score === 0) continue;
      } else {
        let matched = true;
        for (let t = 0; t < tokenCount; t += 1) {
          const s = tokenScore(item, tokens[t]!, tokenLens[t]!, allowSub[t]!);
          if (s === 0) {
            matched = false;
            break;
          }
          score += s;
        }
        if (!matched) continue;
      }
      const b = hasBoost ? (boost.get(item.index) ?? 0) : 0;
      const pri = score + b;
      if (hasBoost && (pri | 0) !== pri) hasFractionalPri = true;
      const nl = item.nameText.length;
      const lenKey = nl < 999 ? nl : 999;
      if (matchCount >= scratchCap) ensureScratch(matchCount + 1);
      matchIdxBuf[matchCount] = i;
      matchPriBuf[matchCount] = pri | 0;
      matchLenBuf[matchCount] = lenKey;
      matchCount += 1;
      if (pri < minPri) minPri = pri;
      if (pri > maxPri) maxPri = pri;
      if (lenKey < minLen) minLen = lenKey;
      if (lenKey > maxLen) maxLen = lenKey;
    }
  }

  const history = index.history;
  const matchArray = matchIdxBuf.slice(0, matchCount);
  history[index.historyHead] = { tokens, allowSub, indices: matchArray };
  index.historyHead = (index.historyHead + 1) % MAX_HISTORY;
  if (index.historyCount < MAX_HISTORY) index.historyCount += 1;

  if (matchCount === 0) return [];
  if (index.isIndexOrdered && !hasFractionalPri && maxPri - minPri <= 4096) {
    return orderLinear(items, matchCount, minPri, maxPri, minLen, maxLen, limit);
  }

  // Fallback comparator sort for non-ordered custom item indices or fractional boosts.
  const scored: { item: T; score: number }[] = [];
  scored.length = matchCount;
  for (let m = 0; m < matchCount; m += 1) {
    const item = items[matchIdxBuf[m]!]!;
    const b = hasBoost ? (boost.get(item.index) ?? 0) : 0;
    let base = 0;
    if (hasFractionalPri) {
      for (let t = 0; t < tokenCount; t += 1) base += tokenScore(item, tokens[t]!, tokenLens[t]!, allowSub[t]!);
      base += b;
    } else {
      base = matchPriBuf[m]!;
    }
    scored[m] = { item, score: base * 1000 - matchLenBuf[m]! };
  }
  if (scored.length > 1) scored.sort((a, b) => b.score - a.score || a.item.index - b.item.index);
  const outLen = Math.min(scored.length, limit);
  const out: T[] = [];
  out.length = outLen;
  for (let i = 0; i < outLen; i += 1) out[i] = scored[i]!.item;
  return out;
}
