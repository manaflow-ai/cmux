// SF Symbol names as searchable picker items. The host sends the catalog the running OS ships
// (CoreGlyphs: names in the system order, search keywords, categories) with the first session;
// the page never bundles symbol images (the host renders each visible cell through
// `symbolImageURL`). Words come from the dotted name ("person.crop.circle" matches "person",
// "crop" and "circle") and from the system's keywords ("star" matches "favorite").
import { foldUncached, isWhitespaceCode, SYMBOL_RAW_KEYWORDS } from "./emojiData";
import type { Searchable } from "./search";

export interface SymbolItem extends Searchable {
  readonly name: string;
}

/** One system category (CoreGlyphs categories.plist): its key, its SF Symbol, its members. */
export interface SymbolCategory {
  readonly key: string;
  readonly icon: string;
  /** Indices into `SymbolCatalog.names`. */
  readonly members: readonly number[];
}

/** The host's SF Symbol catalog: names in the system's order, keywords and categories. */
export interface SymbolCatalog {
  readonly names: readonly string[];
  /** Aligned with `names`: space-separated search keywords ("" for none). */
  readonly keywords?: readonly string[];
  readonly categories?: readonly SymbolCategory[];
}

/** Categories that are not sections: "all" is the whole list; "draw" and "variable" are animation features. */
export const HIDDEN_SYMBOL_CATEGORIES: ReadonlySet<string> = new Set(["all", "draw", "variable"]);
/** The system category whose members have a multicolor variant. */
export const MULTICOLOR_CATEGORY = "multicolor";

function appendFoldedKeywordLines(base: string, rawKeywords: string): string {
  if (!rawKeywords) return base;
  const folded = foldUncached(rawKeywords);
  const len = folded.length;
  let out = base;
  let wordStart = -1;
  for (let i = 0; i < len; i += 1) {
    if (isWhitespaceCode(folded.charCodeAt(i))) {
      if (wordStart >= 0) {
        out += `\n${folded.slice(wordStart, i)}`;
        wordStart = -1;
      }
    } else if (wordStart < 0) {
      wordStart = i;
    }
  }
  if (wordStart >= 0) {
    out += `\n${wordStart === 0 ? folded : folded.slice(wordStart)}`;
  }
  return out;
}

/**
 * Lazy symbol searchable item: `nameText` and `searchText` materialize only on first access,
 * matching `EmojiRecord` so loading an 8,500-symbol catalog does not allocate ~17,000 strings.
 */
export class SymbolRecord implements SymbolItem {
  private _nameText?: string;
  private _searchText?: string;

  constructor(
    readonly index: number,
    readonly name: string,
    private readonly rawKeywords: string,
  ) {
    this[SYMBOL_RAW_KEYWORDS] = rawKeywords;
  }

  readonly [SYMBOL_RAW_KEYWORDS]: string;

  get nameText(): string {
    if (this._nameText === undefined) {
      const name = this.name;
      const spaced = name.indexOf(".") >= 0 ? name.replaceAll(".", " ") : name;
      this._nameText = `\n${spaced}\n${name}`;
    }
    return this._nameText;
  }

  get searchText(): string {
    if (this._searchText === undefined) {
      const name = this.name;
      const lined = name.indexOf(".") >= 0 ? name.replaceAll(".", "\n") : name;
      this._searchText = appendFoldedKeywordLines(`\n${lined}\n${name}`, this.rawKeywords);
    }
    return this._searchText;
  }
}

/** The searchable items, one per name; `keywords` (aligned with `names`) join the search text. */
export function symbolItems(names: readonly string[], keywords: readonly string[] = []): SymbolItem[] {
  const count = names.length;
  const out: SymbolItem[] = [];
  out.length = count;
  const hasKeywords = keywords.length > 0;
  for (let index = 0; index < count; index += 1) {
    out[index] = new SymbolRecord(index, names[index]!, hasKeywords ? (keywords[index] ?? "") : "");
  }
  return out;
}

/** A bare name list (tests, gallery mocks) as a catalog with no keywords or categories. */
export function asCatalog(symbols: SymbolCatalog | readonly string[]): SymbolCatalog {
  return "names" in symbols ? symbols : { names: symbols };
}

/** How the Symbols tab draws symbols (remembered with the prefs). */
export type SymbolMode = "monochrome" | "hierarchical" | "multicolor";
export const SYMBOL_MODES: readonly SymbolMode[] = ["monochrome", "hierarchical", "multicolor"];

/** The mode a symbol is drawn in under `mode`: multicolor needs a symbol that has colors. */
export function symbolRendering(mode: SymbolMode, multicolor: boolean): SymbolMode {
  return mode === "multicolor" && !multicolor ? "monochrome" : mode;
}

export function isSymbolMode(value: unknown): value is SymbolMode {
  return typeof value === "string" && (SYMBOL_MODES as readonly string[]).includes(value);
}
