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

function isAscii(text: string): boolean {
  for (let i = 0; i < text.length; i += 1) {
    if (text.charCodeAt(i) > 0x7f) return false;
  }
  return true;
}
const KATAKANA = /[ァ-ヶ]/;
const KATAKANA_GLOBAL = /[ァ-ヶ]/g;
const WORD_SEPARATOR = /[\s|:,.!?()'"“”・、。_-]+/u;
const MAX_FOLD_CACHE = 1024;
const MAX_CACHED_FOLD_LENGTH = 64;
const foldCache = new Map<string, string>();

function addFoldedWords(folded: string, out: Set<string>): void {
  if (!folded) return;
  out.add(folded);
  if (!WORD_SEPARATOR.test(folded)) return;
  for (const word of folded.split(WORD_SEPARATOR)) {
    if (word) out.add(word);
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
    const nameEn = fold(this.names.en);
    const nameJa = fold(this.names.ja);
    const all = new Set<string>();
    addFoldedWords(nameEn, all);
    addFoldedWords(nameJa, all);
    for (const code of this.shortcodes) all.add(fold(code));
    const keywords = this.keywords;
    let start = 0;
    while (start < keywords.length) {
      let end = keywords.indexOf("|", start);
      if (end < 0) end = keywords.length;
      if (end > start) {
        addFoldedWords(fold(keywords.slice(start, end)), all);
      }
      start = end + 1;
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
  let result: string;
  if (isAscii(text)) {
    result = text.toLowerCase();
  } else {
    const lower = text.normalize("NFKC").toLowerCase();
    result = KATAKANA.test(lower)
      ? lower.replace(KATAKANA_GLOBAL, (ch) => String.fromCharCode(ch.charCodeAt(0) - 0x60))
      : lower;
  }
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
  const records = raw.rows.map(
    ([emoji, group, version, nameEn, keywordsEn, nameJa, keywordsJa, codes, tones], index) =>
      new EmojiRecord(
        index,
        emoji,
        groups[group]!,
        version,
        { en: nameEn, ja: nameJa },
        `${keywordsEn}|${keywordsJa}`,
        codes ? codes.split("|") : [],
        tones,
      ),
  );
  return { unicode: raw.unicode, groups, records };
}

/** Builds every record's search text now (call when idle, after the first frame). */
export function warmSearch(table: EmojiTable): void {
  for (const record of table.records) void record.searchText;
}

/** The emoji in the chosen tone; the base form when it takes no tone or the tone is 0. */
export function withTone(record: EmojiRecord, tone: SkinTone): string {
  return tone > 0 && record.tones ? record.tones[tone - 1]! : record.emoji;
}
