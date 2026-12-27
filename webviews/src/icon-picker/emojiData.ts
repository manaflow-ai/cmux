// The bundled emoji table (generated/emoji-data.json, Unicode emoji-test.txt + CLDR annotations,
// Unicode License v3; scripts/icon-picker/gen-emoji-data.mjs) decoded into records. Search text
// is built lazily on first search access, so page load and ordinary typing decode only the rows.

export type EmojiGroupID =
  | "smileys-emotion"
  | "people-body"
  | "animals-nature"
  | "food-drink"
  | "travel-places"
  | "activities"
  | "objects"
  | "symbols"
  | "flags";

export type SkinTone = 0 | 1 | 2 | 3 | 4 | 5;

/** Internal marker exposing raw symbol keywords for zero-alloc bitmask indexing in search.ts. */
export const SYMBOL_RAW_KEYWORDS = Symbol("symbolRawKeywords");

const MAX_FOLD_CACHE = 1024;
const MAX_CACHED_FOLD_LENGTH = 64;
const foldCache = new Map<string, string>();

// Precomputed ASCII lookup tables for whitespace (\s) and word separators ([\s|:,.!?()'"“”・、。_-]).
const ASCII_WHITESPACE = new Uint8Array(128);
ASCII_WHITESPACE[9] = 1; // \t
ASCII_WHITESPACE[10] = 1; // \n
ASCII_WHITESPACE[11] = 1; // \v
ASCII_WHITESPACE[12] = 1; // \f
ASCII_WHITESPACE[13] = 1; // \r
ASCII_WHITESPACE[32] = 1; // space

const ASCII_WORD_SEP = new Uint8Array(ASCII_WHITESPACE);
for (const ch of "|:,.!?()'\"_-") {
  ASCII_WORD_SEP[ch.charCodeAt(0)] = 1;
}

/** Matches ECMAScript `\s` (WhiteSpace + LineTerminator) for any UTF-16 code unit. */
export function isWhitespaceCode(code: number): boolean {
  if (code <= 127) return ASCII_WHITESPACE[code] === 1;
  return (
    code === 0x00a0 ||
    code === 0x1680 ||
    (code >= 0x2000 && code <= 0x200a) ||
    code === 0x2028 ||
    code === 0x2029 ||
    code === 0x202f ||
    code === 0x205f ||
    code === 0x3000 ||
    code === 0xfeff
  );
}

/** Matches `/[\s|:,.!?()'"“”・、。_-]/u` for any UTF-16 code unit. */
function isWordSeparatorCode(code: number): boolean {
  if (code <= 127) return ASCII_WORD_SEP[code] === 1;
  return (
    code === 0x201c ||
    code === 0x201d ||
    code === 0x30fb ||
    code === 0x3001 ||
    code === 0x3002 ||
    isWhitespaceCode(code)
  );
}

/** Converts katakana [ァ-ヶ] (0x30A1..0x30F6) to hiragana without regex/callback overhead. */
function katakanaToHiragana(text: string): string {
  const len = text.length;
  let first = -1;
  for (let i = 0; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (c >= 0x30a1 && c <= 0x30f6) {
      first = i;
      break;
    }
  }
  if (first < 0) return text;
  let out = first > 0 ? text.slice(0, first) : "";
  let chunkStart = first;
  for (let i = first; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (c >= 0x30a1 && c <= 0x30f6) {
      if (i > chunkStart) out += text.slice(chunkStart, i);
      out += String.fromCharCode(c - 0x60);
      chunkStart = i + 1;
    }
  }
  if (chunkStart < len) out += text.slice(chunkStart);
  return out;
}

/**
 * Uncached fold for bulk indexing (avoids thrashing the bounded query foldCache).
 * Skips `normalize("NFKC")` and `toLowerCase()` when every code unit is in the verified
 * NFKC-invariant, case-invariant, ccc=0 set (ASCII, Hiragana, Katakana [ァ-ヶ], CJK Unified
 * Ideographs U+4E00..U+9FFF, and Japanese punctuation 、。々・ー).
 */
export function foldUncached(text: string): string {
  const len = text.length;
  if (len === 0) return "";
  let firstChange = -1;
  for (let i = 0; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (c <= 0x7f) {
      if (c >= 65 && c <= 90 && firstChange < 0) firstChange = i;
    } else if (c >= 0x4e00 && c <= 0x9fff) {
      // CJK Unified Ideographs: strictly NFKC-invariant, case-invariant, ccc=0.
    } else if (c >= 0x3041 && c <= 0x3096) {
      // Standard Hiragana: strictly NFKC-invariant, case-invariant, ccc=0.
    } else if (c >= 0x30a1 && c <= 0x30f6) {
      // Standard Katakana [ァ-ヶ]: strictly NFKC-invariant, maps directly to hiragana (c - 0x60).
      if (firstChange < 0) firstChange = i;
    } else if (c === 0x3001 || c === 0x3002 || c === 0x3005 || c === 0x30fb || c === 0x30fc) {
      // 、 。 々 ・ ー: strictly NFKC-invariant, case-invariant, ccc=0.
    } else {
      return katakanaToHiragana(text.normalize("NFKC").toLowerCase());
    }
  }
  if (firstChange < 0) return text;
  let out = firstChange > 0 ? text.slice(0, firstChange) : "";
  let chunkStart = firstChange;
  for (let i = firstChange; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (c >= 65 && c <= 90) {
      if (i > chunkStart) out += text.slice(chunkStart, i);
      out += String.fromCharCode(c + 32);
      chunkStart = i + 1;
    } else if (c >= 0x30a1 && c <= 0x30f6) {
      if (i > chunkStart) out += text.slice(chunkStart, i);
      out += String.fromCharCode(c - 0x60);
      chunkStart = i + 1;
    }
  }
  if (chunkStart < len) out += text.slice(chunkStart);
  return out;
}

function addFoldedWordsSlice(str: string, start: number, end: number, out: Set<string>): void {
  if (end <= start) return;
  const whole = start === 0 && end === str.length ? str : str.slice(start, end);
  out.add(whole);
  let wordStart = -1;
  let sawSep = false;
  for (let i = start; i < end; i += 1) {
    if (isWordSeparatorCode(str.charCodeAt(i))) {
      sawSep = true;
      if (wordStart >= 0) {
        out.add(str.slice(wordStart, i));
        wordStart = -1;
      }
    } else if (wordStart < 0) {
      wordStart = i;
    }
  }
  if (sawSep && wordStart >= 0) {
    out.add(str.slice(wordStart, end));
  }
}

/**
 * One emoji. The folded search text is built strictly on first access (`nameText` / `searchText`),
 * so decoding the table stays a few milliseconds and never stalls the main thread unless searched.
 */
export class EmojiRecord {
  private text?: { name: string; search: string };

  constructor(
    /** Position in the table: the default order, and the stable id for recents. */
    readonly index: number,
    readonly emoji: string,
    readonly group: EmojiGroupID,
    /** Emoji version times 10 (15.1 -> 151). */
    readonly version: number,
    readonly names: { readonly en: string; readonly ja: string },
    private readonly keywords: string,
    /** GitHub shortcodes without colons, the shown one first ("tada"); may be empty. */
    readonly shortcodes: readonly string[],
    /** The five uniform skin-tone forms, light to dark, when the emoji takes a tone. */
    readonly tones?: readonly string[],
  ) {}

  /** Folded names (search.ts), each prefixed with "\n" so a prefix match is `\n<query>`. */
  get nameText(): string {
    return this.build().name;
  }

  /** Folded names and keywords, every word prefixed with "\n". */
  get searchText(): string {
    return this.build().search;
  }

  private build() {
    if (this.text) return this.text;
    const nameEn = foldUncached(this.names.en);
    const nameJa = foldUncached(this.names.ja);
    const all = new Set<string>();
    addFoldedWordsSlice(nameEn, 0, nameEn.length, all);
    addFoldedWordsSlice(nameJa, 0, nameJa.length, all);
    const codes = this.shortcodes;
    for (let i = 0; i < codes.length; i += 1) {
      all.add(foldUncached(codes[i]!));
    }
    const keywords = this.keywords;
    const kwLen = keywords.length;
    if (kwLen > 0) {
      // ASCII `|` (0x7C) is invariant under NFKC/toLowerCase/kana folding and never composes
      // across segment boundaries, so unless a fullwidth pipe `｜` (0xFF5C) is present we can
      // fold the entire keyword string in one pass instead of calling NFKC per keyword.
      if (keywords.indexOf("\uff5c") < 0) {
        const folded = foldUncached(keywords);
        const fLen = folded.length;
        let start = 0;
        while (start < fLen) {
          let end = folded.indexOf("|", start);
          if (end < 0) end = fLen;
          if (end > start) {
            addFoldedWordsSlice(folded, start, end, all);
          }
          start = end + 1;
        }
      } else {
        let start = 0;
        while (start < kwLen) {
          let end = keywords.indexOf("|", start);
          if (end < 0) end = kwLen;
          if (end > start) {
            const seg = foldUncached(keywords.slice(start, end));
            addFoldedWordsSlice(seg, 0, seg.length, all);
          }
          start = end + 1;
        }
      }
    }
    let search = "";
    for (const token of all) search += `\n${token}`;
    this.text = { name: `\n${nameEn}\n${nameJa}`, search };
    return this.text;
  }
}

export interface EmojiTable {
  readonly unicode: { readonly emoji: string; readonly cldr: string; readonly shortcodes?: string };
  readonly groups: readonly EmojiGroupID[];
  readonly records: readonly EmojiRecord[];
}

type Row = [string, number, number, string, string, string, string, string, string[]?];

export interface RawEmojiTable {
  unicode: { emoji: string; cldr: string; shortcodes?: string };
  groups: string[];
  rows: Row[];
}

/** Case, width and kana folding: NFKC, lower case, katakana to hiragana, no long-vowel mark gaps. */
export function fold(text: string): string {
  if (!text) return "";
  const cacheable = text.length <= MAX_CACHED_FOLD_LENGTH;
  if (cacheable) {
    const hit = foldCache.get(text);
    if (hit !== undefined) {
      foldCache.delete(text);
      foldCache.set(text, hit);
      return hit;
    }
  }
  const result = foldUncached(text);
  if (cacheable) {
    if (foldCache.size >= MAX_FOLD_CACHE) {
      const oldest = foldCache.keys().next().value;
      if (oldest !== undefined) foldCache.delete(oldest);
    }
    foldCache.set(text, result);
  }
  return result;
}

export function decodeEmojiTable(raw: RawEmojiTable): EmojiTable {
  const groups = raw.groups as EmojiGroupID[];
  const rows = raw.rows;
  const count = rows.length;
  const records: EmojiRecord[] = [];
  records.length = count;
  for (let index = 0; index < count; index += 1) {
    const [emoji, group, version, nameEn, keywordsEn, nameJa, keywordsJa, codes, tones] = rows[index]!;
    records[index] = new EmojiRecord(
      index,
      emoji,
      groups[group]!,
      version,
      { en: nameEn, ja: nameJa },
      `${keywordsEn}|${keywordsJa}`,
      codes ? codes.split("|") : [],
      tones,
    );
  }
  return { unicode: raw.unicode, groups, records };
}

/** Builds every record's search text now (call when idle, after the first frame). */
export function warmSearch(table: EmojiTable): void {
  const records = table.records;
  for (let i = 0; i < records.length; i += 1) void records[i]!.searchText;
}

/** The emoji in the chosen tone; the base form when it takes no tone or the tone is 0. */
export function withTone(record: EmojiRecord, tone: SkinTone): string {
  return tone > 0 && record.tones ? record.tones[tone - 1]! : record.emoji;
}
