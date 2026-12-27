// Shared character-level common prefix/suffix line trimming and bounded context extraction for
// line-diff engines (`agent-session/acpmux/diff.ts` and `pages/artifacts/lineDiff.ts`).
// Uses exponential-galloping + binary-search substring equality (`===`, SIMD `memcmp` in JSC/V8)
// to locate the differing region before splitting any lines, avoiding `.split("\n")` and diff-node
// allocations for unchanged prefix/suffix regions of large files.

export const EMPTY_STRINGS: readonly string[] = [];

export type TrimmedLineSpans = {
  /** True when both inputs normalize to identical lines (no diff). */
  identical: boolean;
  /** Source string holding the common prefix (`aRaw` or `bRaw`). */
  prefixSrc: string;
  /** Exclusive char end of the common prefix without trailing `\n`; -1 when no prefix lines. */
  prefixEndChar: number;
  /** Number of lines in the common prefix (computed when `countPrefixLines` is true). */
  prefixLineCount: number;
  /** Whether `a` has remaining middle lines (distinguishes 0 lines from 1 empty line `""`). */
  aHasMid: boolean;
  aMidStart: number;
  aMidEnd: number;
  /** Whether `b` has remaining middle lines. */
  bHasMid: boolean;
  bMidStart: number;
  bMidEnd: number;
  /** Inclusive char start of the common suffix in `aRaw` (up to `aEnd`); -1 when no suffix lines. */
  suffixStartChar: number;
  /** Normalized exclusive char end of `aRaw` (single trailing `\n` stripped). */
  aEnd: number;
  /** Whether `aRaw` / `bRaw` lacked a trailing `\n`. */
  aNoNl: boolean;
  bNoNl: boolean;
};

/**
 * Longest common character prefix of `a[0..limit)` and `b[0..limit)`.
 * Gallops in exponentially growing L1-friendly chunks (`slice === slice`, SIMD `memcmp`) and
 * binary-searches only the single chunk containing the first differing byte.
 */
function commonPrefixChars(a: string, b: string, limit: number): number {
  if (limit === 0 || a.charCodeAt(0) !== b.charCodeAt(0)) return 0;
  let pos = 1;
  let step = 64;
  while (pos < limit) {
    const next = pos + step < limit ? pos + step : limit;
    if (a.slice(pos, next) === b.slice(pos, next)) {
      pos = next;
      if (step < 16_384) step <<= 1;
    } else {
      let lo = pos;
      let hi = next;
      while (hi - lo > 64) {
        const mid = (lo + hi) >>> 1;
        if (a.slice(lo, mid) === b.slice(lo, mid)) lo = mid;
        else hi = mid;
      }
      while (lo < hi && a.charCodeAt(lo) === b.charCodeAt(lo)) lo += 1;
      return lo;
    }
  }
  return limit;
}

/** Longest common character suffix of `a[aEnd-limit..aEnd)` and `b[bEnd-limit..bEnd)`. */
function commonSuffixChars(a: string, aEnd: number, b: string, bEnd: number, limit: number): number {
  if (limit === 0 || a.charCodeAt(aEnd - 1) !== b.charCodeAt(bEnd - 1)) return 0;
  let matched = 1;
  let step = 64;
  while (matched < limit) {
    const next = matched + step < limit ? matched + step : limit;
    if (a.slice(aEnd - next, aEnd - matched) === b.slice(bEnd - next, bEnd - matched)) {
      matched = next;
      if (step < 16_384) step <<= 1;
    } else {
      let lo = matched;
      let hi = next;
      while (hi - lo > 64) {
        const mid = (lo + hi) >>> 1;
        if (a.slice(aEnd - mid, aEnd - lo) === b.slice(bEnd - mid, bEnd - lo)) lo = mid;
        else hi = mid;
      }
      while (lo < hi && a.charCodeAt(aEnd - 1 - lo) === b.charCodeAt(bEnd - 1 - lo)) lo += 1;
      return lo;
    }
  }
  return limit;
}

export function countNewlines(text: string, from: number, to: number): number {
  let count = 0;
  let pos = text.indexOf("\n", from);
  while (pos >= 0 && pos < to) {
    count += 1;
    pos = text.indexOf("\n", pos + 1);
  }
  return count;
}

export function extractLastLines(text: string, endChar: number, maxLines: number): readonly string[] {
  if (maxLines <= 0) return EMPTY_STRINGS;
  if (!Number.isFinite(maxLines)) return text.slice(0, endChar).split("\n");
  let found = 0;
  let start = 0;
  let searchFrom = endChar - 1;
  while (found < maxLines && searchFrom >= 0) {
    const nl = text.lastIndexOf("\n", searchFrom);
    if (nl < 0) {
      start = 0;
      break;
    }
    found += 1;
    if (found === maxLines) {
      start = nl + 1;
      break;
    }
    searchFrom = nl - 1;
  }
  return text.slice(start, endChar).split("\n");
}

export function extractFirstLines(
  text: string,
  startChar: number,
  endChar: number,
  maxLines: number,
): { lines: readonly string[]; reachedEnd: boolean } {
  if (maxLines <= 0) return { lines: EMPTY_STRINGS, reachedEnd: false };
  if (!Number.isFinite(maxLines)) {
    return { lines: text.slice(startChar, endChar).split("\n"), reachedEnd: true };
  }
  let found = 0;
  let stop = endChar;
  let searchFrom = startChar;
  let reachedEnd = true;
  while (found < maxLines && searchFrom < endChar) {
    const nl = text.indexOf("\n", searchFrom);
    if (nl < 0 || nl >= endChar) {
      stop = endChar;
      reachedEnd = true;
      break;
    }
    found += 1;
    if (found === maxLines) {
      stop = nl;
      reachedEnd = false;
      break;
    }
    searchFrom = nl + 1;
  }
  return { lines: text.slice(startChar, stop).split("\n"), reachedEnd };
}

/**
 * Trims maximal identical whole-line prefix and suffix spans from two non-empty LF strings
 * without splitting unchanged regions. When `respectNoNewline` is true, a trailing line lacking
 * `\n` only matches another trailing line lacking `\n`.
 */
export function trimCommonLineSpans(
  aRaw: string,
  bRaw: string,
  respectNoNewline: boolean,
  countPrefixLines: boolean,
): TrimmedLineSpans {
  const aEndsNl = aRaw.charCodeAt(aRaw.length - 1) === 10;
  const bEndsNl = bRaw.charCodeAt(bRaw.length - 1) === 10;
  const aNoNl = !aEndsNl;
  const bNoNl = !bEndsNl;
  const aEnd = aEndsNl ? aRaw.length - 1 : aRaw.length;
  const bEnd = bEndsNl ? bRaw.length - 1 : bRaw.length;

  const minEnd = aEnd < bEnd ? aEnd : bEnd;
  const p = commonPrefixChars(aRaw, bRaw, minEnd);

  let prefixSrc = aRaw;
  let prefixEndChar = -1;
  let prefixLineCount = 0;
  let aHasMid = true;
  let aMidStart = 0;
  let aMidEnd = aEnd;
  let bHasMid = true;
  let bMidStart = 0;
  let bMidEnd = bEnd;

  if (p === aEnd && p === bEnd) {
    if (!respectNoNewline || aNoNl === bNoNl) {
      return {
        identical: true,
        prefixSrc,
        prefixEndChar,
        prefixLineCount,
        aHasMid: false,
        aMidStart: 0,
        aMidEnd: 0,
        bHasMid: false,
        bMidStart: 0,
        bMidEnd: 0,
        suffixStartChar: -1,
        aEnd,
        aNoNl,
        bNoNl,
      };
    }
    const lineStart = p > 0 ? aRaw.lastIndexOf("\n", p - 1) + 1 : 0;
    if (lineStart > 0) {
      prefixEndChar = lineStart - 1;
      if (countPrefixLines) prefixLineCount = countNewlines(aRaw, 0, lineStart);
    }
    aMidStart = lineStart;
    bMidStart = lineStart;
  } else if (p === aEnd && bRaw.charCodeAt(p) === 10 && (!respectNoNewline || !aNoNl)) {
    prefixEndChar = aEnd;
    if (countPrefixLines) prefixLineCount = countNewlines(aRaw, 0, aEnd) + 1;
    aHasMid = false;
    bMidStart = p + 1;
  } else if (p === bEnd && aRaw.charCodeAt(p) === 10 && (!respectNoNewline || !bNoNl)) {
    prefixSrc = bRaw;
    prefixEndChar = bEnd;
    if (countPrefixLines) prefixLineCount = countNewlines(bRaw, 0, bEnd) + 1;
    bHasMid = false;
    aMidStart = p + 1;
  } else {
    const lineStart = p > 0 ? aRaw.lastIndexOf("\n", p - 1) + 1 : 0;
    if (lineStart > 0) {
      prefixEndChar = lineStart - 1;
      if (countPrefixLines) prefixLineCount = countNewlines(aRaw, 0, lineStart);
    }
    aMidStart = lineStart;
    bMidStart = lineStart;
  }

  let suffixStartChar = -1;
  if (aHasMid && bHasMid && (!respectNoNewline || aNoNl === bNoNl)) {
    const aRem = aMidEnd - aMidStart;
    const bRem = bMidEnd - bMidStart;
    const minRem = aRem < bRem ? aRem : bRem;
    const s = commonSuffixChars(aRaw, aMidEnd, bRaw, bMidEnd, minRem);

    if (s === aRem && bRem > aRem && bRaw.charCodeAt(bMidEnd - s - 1) === 10) {
      suffixStartChar = aMidStart;
      aHasMid = false;
      bMidEnd = bMidEnd - s - 1;
    } else if (s === bRem && aRem > bRem && aRaw.charCodeAt(aMidEnd - s - 1) === 10) {
      suffixStartChar = aMidEnd - s;
      bHasMid = false;
      aMidEnd = aMidEnd - s - 1;
    } else if (s > 0) {
      const aAt = aMidEnd - s;
      const bAt = bMidEnd - s;
      if (aAt > aMidStart && aRaw.charCodeAt(aAt - 1) === 10 && bAt > bMidStart && bRaw.charCodeAt(bAt - 1) === 10) {
        suffixStartChar = aAt;
        aMidEnd = aAt - 1;
        bMidEnd = bAt - 1;
      } else {
        const nl = aRaw.indexOf("\n", aAt);
        if (nl >= 0 && nl < aMidEnd) {
          const keepSuffixChars = aMidEnd - (nl + 1);
          suffixStartChar = nl + 1;
          aMidEnd = nl;
          bMidEnd = bMidEnd - keepSuffixChars - 1;
        }
      }
    }
  }

  return {
    identical: false,
    prefixSrc,
    prefixEndChar,
    prefixLineCount,
    aHasMid,
    aMidStart,
    aMidEnd,
    bHasMid,
    bMidStart,
    bMidEnd,
    suffixStartChar,
    aEnd,
    aNoNl,
    bNoNl,
  };
}
