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

function allocArray<T>(length: number): T[] {
  const arr: T[] = [];
  arr.length = length;
  return arr;
}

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

type NameParts = { text: string; wordOffsets: Uint16Array; flatName: string; numbered: boolean };

type NameMeta = {
  readonly key: VersionKey;
  readonly v0: number;
  readonly v1: number;
  readonly vLen: number;
  /// Non-null only for unversioned names ending in one or more `ALIAS_WORDS`.
  readonly aliasLines: readonly string[] | null;
  readonly isDefault: boolean;
  parts: NameParts | undefined;
};

const words = (text: string) => text.toLowerCase().match(/[\p{L}\p{N}]+/gu) ?? [];

/// Keys and derived ranking metadata by name: a catalog lists one name many times (each provider,
/// each search), and a router's thousands of names are read on every key. Bounded; past it, the
/// next read starts over.
const KEYS_KEPT = 50_000;
const metaKept = new Map<string, NameMeta>();

let scratchOffsets = new Uint16Array(64);

function buildAliasLines(line: string, versionLen: number): string[] | null {
  if (versionLen > 0 || line.length === 0) return null;
  let aliasLines: string[] | null = null;
  let cur = line;
  while (true) {
    const sp = cur.lastIndexOf(" ");
    if (sp <= 0) break;
    const lastWord = cur.slice(sp + 1);
    if (!ALIAS_WORDS.has(lastWord)) break;
    cur = cur.slice(0, sp);
    if (aliasLines === null) aliasLines = [cur];
    else aliasLines.push(cur);
  }
  return aliasLines;
}

function computeVersionKey(name: string): VersionKey {
  const sep = name.indexOf(" · ");
  const head = sep >= 0 ? name.slice(0, sep) : name;
  const hLen = head.length;
  let hasNonAscii = false;
  let hasDateCandidate = false;
  for (let i = 0; i < hLen; i += 1) {
    const c = head.charCodeAt(i);
    if (c >= 128) {
      hasNonAscii = true;
      break;
    }
    if (
      !hasDateCandidate &&
      i + 5 < hLen &&
      (c === 49 || c === 50) &&
      (i === 0 || head.charCodeAt(i - 1) < 48 || head.charCodeAt(i - 1) > 57)
    ) {
      const c1 = head.charCodeAt(i + 1);
      if ((c === 49 && c1 === 57) || (c === 50 && c1 === 48)) {
        const c2 = head.charCodeAt(i + 2);
        const c3 = head.charCodeAt(i + 3);
        if (c2 >= 48 && c2 <= 57 && c3 >= 48 && c3 <= 57) hasDateCandidate = true;
      }
    }
  }

  if (hasNonAscii) {
    const dated = DATE.exec(head);
    const date = dated ? Number(dated[1]) * 10_000 + Number(dated[2]) * 100 + Number(dated[3] ?? 0) : 0;
    const undated = dated ? head.slice(0, dated.index) + " " + head.slice(dated.index + dated[0].length) : head;
    const found = VERSION.exec(undated);
    return {
      // A word with digits is the version or a size, except its letters before them: "R1" and "V3"
      // are the lines "r" and "v", so DeepSeek R1 and DeepSeek V3 stay apart.
      line: words(undated)
        .map((word) => (/\d/u.test(word) ? (/^\p{L}+(?=\d)/u.exec(word)?.[0] ?? "") : word))
        .filter(Boolean)
        .join(" "),
      version: found ? found[0].split(".").map(Number) : [],
      date,
    };
  }

  let date = 0;
  let undated = head;
  if (hasDateCandidate) {
    const dated = DATE.exec(head);
    if (dated) {
      date = Number(dated[1]) * 10_000 + Number(dated[2]) * 100 + Number(dated[3] ?? 0);
      undated = head.slice(0, dated.index) + " " + head.slice(dated.index + dated[0].length);
    }
  }

  const uLen = undated.length;
  // Single-pass ASCII equivalent of VERSION = /\d+(?:\.\d+)*(?![A-Za-z0-9])/
  let version: number[] = [];
  for (let i = 0; i < uLen;) {
    const c = undated.charCodeAt(i);
    if (c >= 48 && c <= 57) {
      let j = i;
      const parts: number[] = [];
      while (true) {
        const dStart = j;
        let num = 0;
        while (j < uLen) {
          const dc = undated.charCodeAt(j);
          if (dc < 48 || dc > 57) break;
          num = num * 10 + (dc - 48);
          j += 1;
        }
        parts.push(j - dStart > 15 ? Number(undated.slice(dStart, j)) : num);
        if (j + 1 < uLen && undated.charCodeAt(j) === 46) {
          const afterDot = undated.charCodeAt(j + 1);
          if (afterDot >= 48 && afterDot <= 57) {
            j += 1;
            continue;
          }
        }
        break;
      }
      const nextC = j < uLen ? undated.charCodeAt(j) : 0;
      const followedByLetter = (nextC >= 65 && nextC <= 90) || (nextC >= 97 && nextC <= 122);
      if (followedByLetter) {
        if (parts.length > 1) {
          parts.pop();
          version = parts;
          break;
        }
        i = j;
      } else {
        version = parts;
        break;
      }
    } else {
      i += 1;
    }
  }

  // Single-pass ASCII extraction of `line` without regexes or intermediate word arrays.
  let line = "";
  for (let i = 0; i < uLen;) {
    const c = undated.charCodeAt(i);
    const isLower = c >= 97 && c <= 122;
    const isUpper = c >= 65 && c <= 90;
    const isDigit = c >= 48 && c <= 57;
    if (!isLower && !isUpper && !isDigit) {
      i += 1;
      continue;
    }
    const start = i;
    let firstDigit = isDigit ? i : -1;
    let hasUpper = isUpper;
    i += 1;
    while (i < uLen) {
      const ch = undated.charCodeAt(i);
      if (ch >= 97 && ch <= 122) {
        i += 1;
      } else if (ch >= 65 && ch <= 90) {
        hasUpper = true;
        i += 1;
      } else if (ch >= 48 && ch <= 57) {
        if (firstDigit < 0) firstDigit = i;
        i += 1;
      } else {
        break;
      }
    }
    const emitEnd = firstDigit < 0 ? i : firstDigit;
    if (emitEnd > start) {
      let token = undated.slice(start, emitEnd);
      if (hasUpper) token = token.toLowerCase();
      line = line.length === 0 ? token : `${line} ${token}`;
    }
  }

  return { line, version, date };
}

function nameMeta(name: string): NameMeta {
  let meta = metaKept.get(name);
  if (meta) metaKept.delete(name);
  else {
    const key = computeVersionKey(name);
    const vLen = key.version.length;
    meta = {
      key,
      v0: vLen > 0 ? key.version[0]! : -1,
      v1: vLen > 1 ? key.version[1]! : -1,
      vLen,
      aliasLines: buildAliasLines(key.line, vLen),
      isDefault: isDefaultChoiceName(name),
      parts: undefined,
    };
    if (metaKept.size >= KEYS_KEPT) metaKept.delete(metaKept.keys().next().value!);
  }
  metaKept.set(name, meta);
  return meta;
}

/// The line, version and date a model's name states. The part after " · " is a detail
/// ("Opus 5.5 · 1M context"), never the version.
export const versionKey = (name: string): VersionKey => nameMeta(name).key;

function compareMeta(a: NameMeta, b: NameMeta): number {
  if (a.v0 !== b.v0) return b.v0 - a.v0;
  if (a.v1 !== b.v1) return b.v1 - a.v1;
  if (a.vLen > 2 || b.vLen > 2) {
    const maxLen = a.vLen > b.vLen ? a.vLen : b.vLen;
    for (let index = 2; index < maxLen; index += 1) {
      const difference = (b.key.version[index] ?? -1) - (a.key.version[index] ?? -1);
      if (difference !== 0) return difference;
    }
  }
  return b.key.date - a.key.date;
}

/// Negative when `a` comes first: the higher version (a missing number counts lowest, so 5.1 is
/// above 5), a version above none, then the newer date, a date above none.
export function compareVersions(a: VersionKey, b: VersionKey): number {
  const aLen = a.version.length;
  const bLen = b.version.length;
  if ((aLen === 0) !== (bLen === 0)) return bLen - aLen;
  const maxLen = aLen > bLen ? aLen : bLen;
  for (let index = 0; index < maxLen; index += 1) {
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

function buildNameParts(name: string, numbered: boolean): NameParts {
  const len = name.length;
  let hasUpper = false;
  let hasNonAscii = false;
  let flatName = "";
  let wordCount = 0;
  let inWord = false;
  let runStart = -1;
  for (let i = 0; i < len; i += 1) {
    const c = name.charCodeAt(i);
    if (c >= 128) {
      hasNonAscii = true;
      break;
    }
    const isLowerOrDigit = (c >= 97 && c <= 122) || (c >= 48 && c <= 57);
    const isUpper = c >= 65 && c <= 90;
    if (isLowerOrDigit || isUpper) {
      if (!inWord) {
        if (wordCount >= scratchOffsets.length) {
          const grown = new Uint16Array(scratchOffsets.length * 2);
          grown.set(scratchOffsets);
          scratchOffsets = grown;
        }
        scratchOffsets[wordCount] = flatName.length + (runStart >= 0 ? i - runStart : 0);
        wordCount += 1;
        inWord = true;
      }
      if (isUpper) {
        hasUpper = true;
        if (runStart >= 0) {
          flatName += name.slice(runStart, i);
          runStart = -1;
        }
        flatName += String.fromCharCode(c | 32);
      } else if (runStart < 0) {
        runStart = i;
      }
    } else {
      if (runStart >= 0) {
        flatName += name.slice(runStart, i);
        runStart = -1;
      }
      inWord = false;
    }
  }
  if (!hasNonAscii) {
    if (runStart >= 0) flatName += name.slice(runStart);
    return {
      text: hasUpper ? name.toLowerCase() : name,
      wordOffsets: scratchOffsets.slice(0, wordCount),
      flatName,
      numbered,
    };
  }
  const nameWords = words(name);
  const wordOffsets = new Uint16Array(nameWords.length);
  let offset = 0;
  for (let i = 0; i < nameWords.length; i += 1) {
    wordOffsets[i] = offset;
    offset += nameWords[i]!.length;
  }
  return {
    text: name.toLowerCase(),
    wordOffsets,
    flatName: nameWords.join(""),
    numbered,
  };
}

function flatWordOf(word: string): string {
  const len = word.length;
  let out = "";
  let runStart = -1;
  let dirty = false;
  for (let i = 0; i < len; i += 1) {
    const c = word.charCodeAt(i);
    if (c >= 128) return words(word).join("");
    if ((c >= 97 && c <= 122) || (c >= 48 && c <= 57)) {
      if (runStart < 0) runStart = i;
    } else if (c >= 65 && c <= 90) {
      if (runStart >= 0) {
        out += word.slice(runStart, i);
        runStart = -1;
      }
      out += String.fromCharCode(c | 32);
      dirty = true;
    } else {
      if (runStart >= 0) {
        out += word.slice(runStart, i);
        runStart = -1;
      }
      dirty = true;
    }
  }
  if (!dirty) return word;
  return runStart >= 0 ? out + word.slice(runStart) : out;
}

/// A query's words with only their letters and digits, and those joined: once per query, not per name.
let lastQuery: { ref?: readonly string[]; key: string; flats: string[]; flatQuery: string } | undefined;
function compiled(queryWords: readonly string[]): { flats: string[]; flatQuery: string } {
  if (lastQuery?.ref === queryWords) return lastQuery;
  const key = queryWords.length === 1 ? queryWords[0]! : queryWords.join("\u0000");
  if (lastQuery?.key !== key) {
    const flats = allocArray<string>(queryWords.length);
    for (let i = 0; i < queryWords.length; i += 1) flats[i] = flatWordOf(queryWords[i]!);
    lastQuery = { ref: queryWords, key, flats, flatQuery: flats.length === 1 ? flats[0]! : flats.join("") };
  } else lastQuery.ref = queryWords;
  return lastQuery;
}

/// How well a query's model words match a name, strongest 0: the whole name of a numbered model
/// (letters and digits, "fable 5" is "Fable 5"), every word starting a word of the name, every word inside the name,
/// else 3 (it matched the id or the harness name).
export function matchStrength(name: string, queryWords: readonly string[]): number {
  const count = queryWords.length;
  if (count === 0) return 0;
  const meta = nameMeta(name);
  let parts = meta.parts;
  if (parts === undefined) {
    parts = buildNameParts(name, meta.vLen > 0);
    meta.parts = parts;
  }
  const { text, wordOffsets, flatName, numbered } = parts;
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
    if (!started) {
      if (word.length === 1 && word === flat) {
        allStart = false;
        if (firstAt < 0) {
          allInside = false;
          break;
        }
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
      const flatAt = flatName.indexOf(flat);
      if (flatAt >= 0 && (firstAt < 0 || word.length > 1)) {
        // "opus55" starts "Opus 5.5": the word's letters and digits start a run of the name's words.
        const maxOff = flatName.length - flat.length;
        for (let w = 0; w < wordOffsets.length; w += 1) {
          const off = wordOffsets[w]!;
          if (off < flatAt) continue;
          if (off > maxOff) break;
          if (off === flatAt || flatName.startsWith(flat, off)) {
            started = true;
            break;
          }
        }
      }
      if (!started) {
        allStart = false;
        if (firstAt < 0 && flatAt < 0) {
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
  }
  if (allStart) return 1;
  return allInside ? 2 : 3;
}

/// The line a model belongs to: its own, or for a name with no version that ends in alias words
/// the numbered line those words follow ("Claude Fable Latest" joins "claude fable").
function lineOfMeta(meta: NameMeta, numbered: ReadonlySet<string> | undefined): string {
  const aliases = meta.aliasLines;
  if (aliases === null || numbered === undefined) return meta.key.line;
  for (let i = 0; i < aliases.length; i += 1) {
    const candidate = aliases[i]!;
    if (numbered.has(candidate)) return candidate;
  }
  return meta.key.line;
}

const SMALL_STRENGTH_BUCKETS = 8;

function rankRange<T>(
  rows: readonly T[],
  start: number,
  end: number,
  nameOf: (row: T) => string,
  strength?: (row: T) => number,
  fixed?: (row: T) => boolean,
): Int32Array | undefined {
  const len = end - start;
  if (len < 2) return undefined;
  const metas = allocArray<NameMeta>(len);
  let hasAlias = false;
  let minStrength = Infinity;
  let maxStrength = -Infinity;
  let smallIntStrength = true;
  let strengths: number[] | undefined;

  if (strength) {
    strengths = allocArray<number>(len);
    for (let i = 0; i < len; i += 1) {
      const row = rows[start + i]!;
      const meta = nameMeta(nameOf(row));
      metas[i] = meta;
      if (meta.aliasLines !== null) hasAlias = true;
      const s = strength(row);
      strengths[i] = s;
      if (s < minStrength) minStrength = s;
      if (s > maxStrength) maxStrength = s;
      if (smallIntStrength && (s < 0 || s >= SMALL_STRENGTH_BUCKETS || (s | 0) !== s)) smallIntStrength = false;
    }
  } else {
    for (let i = 0; i < len; i += 1) {
      const meta = nameMeta(nameOf(rows[start + i]!));
      metas[i] = meta;
      if (meta.aliasLines !== null) hasAlias = true;
    }
  }

  const order = new Int32Array(len);
  let runBounds: number[] | undefined;
  if (strengths !== undefined && minStrength < maxStrength) {
    if (smallIntStrength) {
      // O(N) stable counting partition for integer strength tiers (0..4 in ModelSearchIndex).
      const counts = new Int32Array(SMALL_STRENGTH_BUCKETS);
      for (let i = 0; i < len; i += 1) counts[strengths[i]!] += 1;
      const offsets = new Int32Array(SMALL_STRENGTH_BUCKETS);
      runBounds = [];
      let sum = 0;
      for (let b = 0; b < SMALL_STRENGTH_BUCKETS; b += 1) {
        const c = counts[b]!;
        offsets[b] = sum;
        if (c > 0) runBounds.push(sum, sum + c);
        sum += c;
      }
      for (let i = 0; i < len; i += 1) {
        const b = strengths[i]!;
        order[offsets[b]!] = i;
        offsets[b] += 1;
      }
    } else {
      const idx = allocArray<number>(len);
      for (let i = 0; i < len; i += 1) idx[i] = i;
      idx.sort((a, b) => strengths[a]! - strengths[b]! || a - b);
      runBounds = [];
      let rStart = 0;
      let prevS = strengths[idx[0]!]!;
      order[0] = idx[0]!;
      for (let i = 1; i < len; i += 1) {
        const orig = idx[i]!;
        order[i] = orig;
        const s = strengths[orig]!;
        if (s !== prevS) {
          runBounds.push(rStart, i);
          rStart = i;
          prevS = s;
        }
      }
      runBounds.push(rStart, len);
    }
  } else {
    for (let i = 0; i < len; i += 1) order[i] = i;
  }

  let numbered: Set<string> | undefined;
  if (hasAlias) {
    numbered = new Set<string>();
    for (let i = 0; i < len; i += 1) {
      const meta = metas[i]!;
      if (meta.vLen > 0) numbered.add(meta.key.line);
    }
  }

  const firstAt = new Map<string, number>();
  const multi = new Map<string, number[]>();
  const sortRun = (rStart: number, rEnd: number) => {
    if (rEnd - rStart < 2) return;
    firstAt.clear();
    multi.clear();
    for (let at = rStart; at < rEnd; at += 1) {
      const orig = order[at]!;
      const meta = metas[orig]!;
      // The agent's Default is no line's version, and a `fixed` row (one that can't be picked) never
      // takes another's place: each stays in its own.
      if (meta.isDefault || (fixed !== undefined && fixed(rows[start + orig]!))) continue;
      const line = lineOfMeta(meta, numbered);
      const prev = firstAt.get(line);
      if (prev === undefined) {
        firstAt.set(line, at);
      } else {
        let places = multi.get(line);
        if (places === undefined) {
          places = [prev, at];
          multi.set(line, places);
        } else {
          places.push(at);
        }
      }
    }
    if (multi.size === 0) return;
    for (const places of multi.values()) {
      const count = places.length;
      let sorted = true;
      let prevOrig = order[places[0]!]!;
      let prevMeta = metas[prevOrig]!;
      for (let i = 1; i < count; i += 1) {
        const curOrig = order[places[i]!]!;
        const curMeta = metas[curOrig]!;
        const cmp = compareMeta(prevMeta, curMeta) || prevOrig - curOrig;
        if (cmp > 0) {
          sorted = false;
          break;
        }
        prevOrig = curOrig;
        prevMeta = curMeta;
      }
      if (sorted) continue;
      const members = allocArray<number>(count);
      for (let i = 0; i < count; i += 1) members[i] = order[places[i]!]!;
      members.sort((a, b) => compareMeta(metas[a]!, metas[b]!) || a - b);
      for (let slot = 0; slot < count; slot += 1) order[places[slot]!] = members[slot]!;
    }
  };

  if (runBounds !== undefined) {
    for (let r = 0; r < runBounds.length; r += 2) sortRun(runBounds[r]!, runBounds[r + 1]!);
  } else {
    sortRun(0, len);
  }

  for (let at = 0; at < len; at += 1) {
    if (order[at] !== at) return order;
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
  const len = rows.length;
  const order = rankRange(rows, 0, len, nameOf, strength, fixed);
  if (order === undefined) return rows;
  const out = allocArray<T>(len);
  for (let at = 0; at < len; at += 1) out[at] = rows[order[at]!]!;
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
    const order = rankRange(rows, start, end, nameOf, strength);
    if (order !== undefined) {
      if (out === undefined) {
        out = allocArray<T>(len);
        for (let i = 0; i < start; i += 1) out[i] = rows[i]!;
      }
      const runLen = end - start;
      for (let i = 0; i < runLen; i += 1) out[start + i] = rows[start + order[i]!]!;
    } else if (out !== undefined) {
      for (let i = start; i < end; i += 1) out[i] = rows[i]!;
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

  type RestEntry = { row: T; meta: NameMeta; removed: boolean };
  const restEntries: RestEntry[] = [];
  const buckets = new Map<string, number[]>();
  for (let index = 0; index < rest.length; index += 1) {
    const candidate = rest[index]!;
    const name = nameOf(candidate);
    const meta = nameMeta(name);
    restEntries.push({ row: candidate, meta, removed: false });
    if (fixed(candidate) || meta.vLen === 0) continue;
    const bucketKey = `${meta.key.line}\u0000${detailOf(name)}`;
    const bucket = buckets.get(bucketKey);
    if (bucket) bucket.push(index);
    else buckets.set(bucketKey, [index]);
  }

  const outTop: T[] = [];
  let moved = false;
  for (let at = 0; at < top.length; at += 1) {
    const row = top[at]!;
    const name = nameOf(row);
    const meta = nameMeta(name);
    if (fixed(row) || meta.vLen === 0) {
      outTop.push(row);
      continue;
    }
    const bucket = buckets.get(`${meta.key.line}\u0000${detailOf(name)}`);
    let best = -1;
    let bestMeta: NameMeta | undefined;
    if (bucket) {
      for (let i = 0; i < bucket.length; i += 1) {
        const index = bucket[i]!;
        const entry = restEntries[index]!;
        if (entry.removed) continue;
        if (!biggerVersion(entry.meta.key.version, meta.key.version)) continue;
        if (best < 0 || compareMeta(entry.meta, bestMeta!) < 0) {
          best = index;
          bestMeta = entry.meta;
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
      chosen.meta = meta;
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
  const maxLen = a.length > b.length ? a.length : b.length;
  for (let index = 0; index < maxLen; index += 1) {
    const difference = (a[index] ?? -1) - (b[index] ?? -1);
    if (difference !== 0) return difference > 0;
  }
  return false;
}
