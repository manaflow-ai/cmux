import { SearchIndex, type SearchConfig } from "../../search/engine";
import { matchStrength, newestFirstBySection } from "./modelRank";
import { acpmuxPerf } from "./perf";
import { levelFit, type LevelFit, type ParsedQuery, type QueryModel } from "./modelQuery";

function allocArray<T>(length: number): T[] {
  const arr: T[] = [];
  arr.length = length;
  return arr;
}

/** `at`: the row's position in `ModelSearchIndex.rows`. `words`: the model's other names (the
 * catalog's `searchWords.models` and aliases). `modes`: the modes its harness offers (Ultracode). */
export type SearchRow<M, E> = {
  model: M;
  entry: E;
  harness: string;
  at: number;
  words: string;
  modes: readonly string[];
};

/** What an index reads beyond names: a model's other names, the modes its harness offers, and whether
 * the harness is the chat's own (`own`). */
export type SearchOptions<M, E> = {
  words?: (model: M) => readonly string[];
  modes?: (entry: E) => readonly string[];
  own?: (entry: E) => boolean;
};

/// A query's matches in catalog order (`rows`) and as listed (`ranked`).
type Result<M, E> = { rows: readonly SearchRow<M, E>[]; ranked: readonly SearchRow<M, E>[] };

type CachedResult = { rows: Uint32Array; ranked: Uint32Array };
type CatalogCache = {
  readonly count: number;
  readonly owner: ((entry: unknown) => boolean) | undefined;
  readonly entryAt: Int32Array;
  readonly ids: readonly string[];
  readonly names: readonly string[];
  readonly harnesses: readonly string[];
  readonly words: readonly string[];
  readonly modes: readonly string[];
  readonly efforts: readonly string[];
  readonly fast: Int8Array;
  readonly own: Uint8Array;
  readonly text: SearchIndex<SearchRow<QueryModel, unknown>>;
  readonly results: Map<string, CachedResult>;
};

/// The answers kept for a deleted letter or an effort word typed on: a query's few last steps. The
/// text search (engine.ts) keeps its own and narrows from them.
const HISTORY = 32;

const DEFAULT_OWN = () => false;

function toLowerAsciiFast(text: string): string {
  for (let i = 0; i < text.length; i += 1) {
    const c = text.charCodeAt(i);
    if ((c >= 65 && c <= 90) || c >= 128) return text.toLowerCase();
  }
  return text;
}

/// "opus-4" also finds an id that ends "4-opus" (Anthropic's older `claude-3-opus` order): the id's
/// last two dash parts the other way round, as a field of its own.
function reversedTail(id: string): string {
  const slash = id.lastIndexOf("/");
  const start = slash + 1;
  const lastDash = id.lastIndexOf("-");
  if (lastDash < start) return "";
  const prevDash = id.lastIndexOf("-", lastDash - 1);
  const tail = toLowerAsciiFast(id.slice(lastDash + 1));
  const prev = toLowerAsciiFast(id.slice(prevDash < start ? start : prevDash + 1, lastDash));
  return `${tail}-${prev}`;
}

const MODEL_SEARCH: SearchConfig<SearchRow<QueryModel, unknown>> = {
  key: (row) => `${row.harness}\u0000${row.model.id}`,
  fields: (row) => [row.model.name, row.model.id, row.harness, reversedTail(row.model.id), row.words],
  weights: [1, 0.85, 0.5, 0.8, 0.9],
};

/// The last index made: the next one (a live catalog update makes every model object again) reuses
/// its prepared fields and query rankings when every input they read did not change.
let lastText: SearchIndex<SearchRow<QueryModel, unknown>> | undefined;
let lastCatalog: CatalogCache | undefined;

function sameJoined(joined: string, parts: readonly string[] | undefined): boolean {
  if (parts === undefined || parts.length === 0) return joined.length === 0;
  if (parts.length === 1) return joined === parts[0];
  let pos = 0;
  for (let i = 0; i < parts.length; i += 1) {
    const part = parts[i]!;
    if (i > 0) {
      if (pos >= joined.length || joined.charCodeAt(pos) !== 0) return false;
      pos += 1;
    }
    if (!joined.startsWith(part, pos)) return false;
    pos += part.length;
  }
  return pos === joined.length;
}

/// The model picker's search over a catalog of any size (a router's thousands of models), through the
/// shared list search (src/search/engine.ts): a typed key reads only what it must, typing on narrows,
/// and a name's words match fuzzily ("snt" Sonnet, "gpt5" GPT-5, "opsu" Opus). Each harness's
/// matches are then ordered the one way the picker orders them (modelRank.ts: stronger matches first,
/// a line's higher versions first); a match found only by letters in order or a typo comes after every
/// match that holds the typed words.
///
/// Effort, mode and fast words order the harnesses, they never empty the list (user report 2026-12-06:
/// "'neon xhigh' and 'opus ultracode' fail to match the proper ones"): a harness the query names
/// ("copilot neon") leads, then a harness whose catalog lists what the query named for a match ahead of
/// one whose catalog lists no efforts (a router that serves the model), and that ahead of one whose
/// model lacks it (it lands its nearest level, `landedEffort`). Harnesses keep catalog order within a
/// tier, so the chat's own and the person's harnesses keep their place ahead of long router lists.
export class ModelSearchIndex<M extends QueryModel, E> {
  readonly rows: readonly SearchRow<M, E>[];
  private readonly text: SearchIndex<SearchRow<M, E>>;
  private readonly reusedText: boolean;
  private readonly cachedResults: Map<string, CachedResult>;
  private readonly own: (entry: E) => boolean;
  /** Whether a query's words name a harness, by harness name and words (one answer per query). */
  private named: { ref?: readonly string[]; words: string; byHarness: Map<string, boolean> } = {
    words: "",
    byHarness: new Map<string, boolean>(),
  };
  /** Recent answers by query, oldest first. */
  private history = new Map<string, Result<M, E>>();

  constructor(
    entries: readonly E[],
    models: (entry: E) => readonly M[],
    harnessName: (entry: E) => string,
    options: SearchOptions<M, E> = {},
  ) {
    this.own = options.own ?? DEFAULT_OWN;
    const owner = options.own as ((entry: unknown) => boolean) | undefined;
    const wordsFn = options.words;
    const modesFn = options.modes;
    const prev = lastCatalog;
    let sameAsPrev = prev !== undefined && prev.owner === owner;
    const prevCount = prev?.count ?? 0;

    const entryCount = entries.length;
    const entryModesKeys = allocArray<string>(entryCount);
    const entryOwns = new Uint8Array(entryCount);
    const rows: SearchRow<M, E>[] = [];
    const entryAtByRow: number[] = [];

    for (let entryAt = 0; entryAt < entryCount; entryAt += 1) {
      const entry = entries[entryAt]!;
      const harness = harnessName(entry);
      const modes = modesFn ? modesFn(entry) : NO_MODES;
      const modesKey = modes.length === 0 ? "" : modes.length === 1 ? modes[0]! : modes.join("\u0000");
      const ownVal = this.own(entry) ? 1 : 0;
      entryModesKeys[entryAt] = modesKey;
      entryOwns[entryAt] = ownVal;

      const list = models(entry);
      for (let m = 0; m < list.length; m += 1) {
        const model = list[m]!;
        let rowWords = "";
        if (wordsFn !== undefined) {
          const w = wordsFn(model);
          if (w.length === 1) rowWords = w[0]!;
          else if (w.length > 1) rowWords = w.join(" ");
        }
        const rowAt = rows.length;
        rows.push({ model, entry, harness, at: rowAt, words: rowWords, modes });
        entryAtByRow.push(entryAt);
        if (sameAsPrev) {
          const fastCode = model.fast === true ? 1 : model.fast === false ? 0 : -1;
          if (
            rowAt >= prevCount ||
            prev!.entryAt[rowAt] !== entryAt ||
            prev!.ids[rowAt] !== model.id ||
            prev!.names[rowAt] !== model.name ||
            prev!.harnesses[rowAt] !== harness ||
            prev!.words[rowAt] !== rowWords ||
            prev!.modes[rowAt] !== modesKey ||
            prev!.fast[rowAt] !== fastCode ||
            prev!.own[rowAt] !== ownVal ||
            !sameJoined(prev!.efforts[rowAt]!, model.efforts)
          ) {
            sameAsPrev = false;
          }
        }
      }
    }

    this.rows = rows;
    const reusable = sameAsPrev && rows.length === prevCount;
    if (reusable) {
      this.cachedResults = prev!.results;
      this.text = prev!.text as unknown as SearchIndex<SearchRow<M, E>>;
      this.reusedText = true;
      return;
    }

    const total = rows.length;
    const entryAt = new Int32Array(total);
    const ids = allocArray<string>(total);
    const names = allocArray<string>(total);
    const harnesses = allocArray<string>(total);
    const words = allocArray<string>(total);
    const modes = allocArray<string>(total);
    const efforts = allocArray<string>(total);
    const fast = new Int8Array(total);
    const own = new Uint8Array(total);
    for (let i = 0; i < total; i += 1) {
      const row = rows[i]!;
      const ea = entryAtByRow[i]!;
      const model = row.model;
      entryAt[i] = ea;
      ids[i] = model.id;
      names[i] = model.name;
      harnesses[i] = row.harness;
      words[i] = row.words;
      modes[i] = entryModesKeys[ea]!;
      const modelEfforts = model.efforts;
      efforts[i] =
        modelEfforts === undefined || modelEfforts.length === 0
          ? ""
          : modelEfforts.length === 1
            ? modelEfforts[0]!
            : modelEfforts.join("\u0000");
      fast[i] = model.fast === true ? 1 : model.fast === false ? 0 : -1;
      own[i] = entryOwns[ea]!;
    }

    const config = MODEL_SEARCH as unknown as SearchConfig<SearchRow<M, E>>;
    this.text = SearchIndex.build(rows, config, lastText as SearchIndex<SearchRow<M, E>> | undefined);
    this.reusedText = false;
    this.cachedResults = new Map();
    const sharedText = this.text as unknown as SearchIndex<SearchRow<QueryModel, unknown>>;
    lastText = sharedText;
    lastCatalog = {
      count: total,
      owner,
      entryAt,
      ids,
      names,
      harnesses,
      words,
      modes,
      efforts,
      fast,
      own,
      text: sharedText,
      results: this.cachedResults,
    };
  }

  /** The rows `query` finds, each harness's in the picker's order (modelRank.ts), harnesses in catalog
   * order. The same query gives the same array. When none fits and the query ends with an effort or
   * fast word still being typed ("opus 5.5 m" on the way to "medium"), those words wait, as
   * matchingModels does: the rows the rest of the query finds stay. */
  find(query: ParsedQuery): readonly SearchRow<M, E>[] {
    return this.findWaiting(query).ranked;
  }

  /** The rows `query` finds in catalog order (the order `matchingModels` keeps), with `find`'s wait
   * for an effort or fast word still being typed. */
  findInOrder(query: ParsedQuery): readonly SearchRow<M, E>[] {
    return this.findWaiting(query).rows;
  }

  /** Whether each word of `text` is in the row at `at` (`SearchRow.at`) as typed, not only by letters
   * in order or a typo. */
  holdsWords(at: number, text: string): boolean {
    return this.text.holdsWords(at, text);
  }

  /** How the row at `at` stands to the effort, mode and Fast `query` named (modelQuery.ts `levelFit`). */
  fit(at: number, query: ParsedQuery): LevelFit {
    const row = this.rows[at]!;
    return levelFit(row.model, query, query.mode !== undefined && row.modes.includes(query.mode));
  }

  /** Where the row at `at` places its harness among a search's harnesses (`searchTier`). */
  tier(at: number, query: ParsedQuery): number {
    const row = this.rows[at]!;
    if (this.named.ref !== query.words) {
      const words = query.words.join("\u0000");
      if (this.named.words !== words) this.named = { ref: query.words, words, byHarness: new Map() };
      else this.named.ref = query.words;
    }
    let named = this.named.byHarness.get(row.harness);
    if (named === undefined) this.named.byHarness.set(row.harness, (named = namesHarness(row.harness, query.words)));
    return searchTier(named, this.fit(at, query), this.own(row.entry));
  }

  /** Whether the row at `at` offers the mode `query` named. */
  offersMode(at: number, query: ParsedQuery): boolean {
    return query.mode !== undefined && this.rows[at]!.modes.includes(query.mode);
  }

  /** Whether `query` found nothing and its effort or fast words still being typed waited (the rows
   * `find` gives are those the rest of the query finds). */
  waited(query: ParsedQuery): boolean {
    return query.typing !== undefined && query.typing.length > 0 && this.findExact(query, true).rows.length === 0;
  }

  private findWaiting(query: ParsedQuery): Result<M, E> {
    if (!query.typing || query.typing.length === 0) return this.findExact(query, false);
    // A word still being typed waits before any typo is tried: "sonnet me" on the way to "medium"
    // keeps Sonnet's rows, not a near miss of "sonnet" that holds "me".
    const result = this.findExact(query, true);
    if (result.rows.length > 0) return result;
    const { typing, ...rest } = query;
    return this.findExact({ ...rest, words: query.words.slice(0, query.words.length - typing.length) }, false);
  }

  /** `strict`: no typo pass. */
  private findExact(query: ParsedQuery, strict: boolean): Result<M, E> {
    const key = `${strict ? 1 : 0}\u0000${queryKey(query)}`;
    const kept = this.history.get(key);
    if (kept) {
      this.history.delete(key);
      this.history.set(key, kept);
      return kept;
    }
    const cached = this.cachedResults.get(key);
    if (cached) {
      const result = { rows: rowsAt(this.rows, cached.rows), ranked: rowsAt(this.rows, cached.ranked) };
      this.history.set(key, result);
      return result;
    }
    const start = performance.now();
    const words = query.words;
    const text = words.length === 0 ? "" : words.length === 1 ? words[0]! : words.join(" ");
    let matched: readonly SearchRow<M, E>[];
    let held: Uint8Array | undefined;
    if (text.length === 0) {
      matched = this.rows;
      held = undefined;
    } else {
      const filtered = this.text.filterWithHolds(text, strict);
      held = filtered.held;
      if (this.reusedText) {
        const rawItems = filtered.items;
        const mapped = allocArray<SearchRow<M, E>>(rawItems.length);
        for (let i = 0; i < rawItems.length; i += 1) mapped[i] = this.rows[rawItems[i]!.at]!;
        matched = mapped;
      } else {
        matched = filtered.items;
      }
    }

    // Each harness's tier (lower first), from its best match: a harness the query names, then what
    // its catalog lists for the effort, mode and Fast the query named.
    // Read from the rows that hold the typed words; a harness matched only by letters in order or a
    // typo ("neon" in "Nemotron") takes its place from those, after every harness that holds them.
    const tierOf = new Map<E, number>();
    let fuzzyRows: Set<number> | undefined;
    const hasLevel = query.effort !== undefined || query.mode !== undefined || query.fast === true;
    if (this.named.ref !== words) {
      const wordsKey = words.length === 1 ? words[0]! : words.join("\u0000");
      if (this.named.words !== wordsKey) this.named = { ref: words, words: wordsKey, byHarness: new Map() };
      else this.named.ref = words;
    }
    if (!hasLevel) {
      const baseTier = new Map<E, number>();
      let lastEntry: E | undefined;
      let lastBase = 0;
      let lastBest = Infinity;
      for (let i = 0; i < matched.length; i += 1) {
        const row = matched[i]!;
        const holds = held === undefined || held[i] === 1;
        if (!holds) (fuzzyRows ??= new Set()).add(row.at);
        const entry = row.entry;
        let base: number;
        if (entry === lastEntry) {
          base = lastBase;
        } else {
          const seenBase = baseTier.get(entry);
          if (seenBase !== undefined) {
            base = seenBase;
            lastBest = tierOf.get(entry) ?? Infinity;
          } else {
            let named = this.named.byHarness.get(row.harness);
            if (named === undefined) this.named.byHarness.set(row.harness, (named = namesHarness(row.harness, words)));
            base = searchTier(named, "fits", this.own(entry));
            baseTier.set(entry, base);
            lastBest = Infinity;
          }
          lastEntry = entry;
          lastBase = base;
        }
        const tier = base + (holds ? 0 : FUZZY_TIER);
        if (tier < lastBest) {
          lastBest = tier;
          tierOf.set(entry, tier);
        }
      }
    } else {
      let lastEntry: E | undefined;
      let lastNamed = false;
      let lastOwn = false;
      let lastOffersMode = false;
      let lastBest = Infinity;
      const wantedMode = query.mode;
      for (let i = 0; i < matched.length; i += 1) {
        const row = matched[i]!;
        const holds = held === undefined || held[i] === 1;
        if (!holds) (fuzzyRows ??= new Set()).add(row.at);
        const entry = row.entry;
        if (entry !== lastEntry) {
          let named = this.named.byHarness.get(row.harness);
          if (named === undefined) this.named.byHarness.set(row.harness, (named = namesHarness(row.harness, words)));
          lastEntry = entry;
          lastNamed = named;
          lastOwn = this.own(entry);
          lastOffersMode = wantedMode !== undefined && row.modes.includes(wantedMode);
          lastBest = tierOf.get(entry) ?? Infinity;
        }
        const tier =
          searchTier(lastNamed, levelFit(row.model, query, lastOffersMode), lastOwn) + (holds ? 0 : FUZZY_TIER);
        if (tier < lastBest) {
          lastBest = tier;
          tierOf.set(entry, tier);
        }
      }
    }
    let firstTier: number | undefined;
    let multiTier = false;
    for (const tier of tierOf.values()) {
      if (firstTier === undefined) firstTier = tier;
      else if (tier !== firstTier) {
        multiTier = true;
        break;
      }
    }
    // One stable sort by harness tier (a harness's rows stay together, catalog order within a tier).
    const rows = multiTier ? [...matched].sort((a, b) => tierOf.get(a.entry)! - tierOf.get(b.entry)!) : matched;
    // The words hold in the row's texts (matchStrength's tiers), or only fuzzily (after all of them).
    const strength = fuzzyRows
      ? (row: SearchRow<M, E>) => (fuzzyRows.has(row.at) ? 4 : matchStrength(row.model.name, words))
      : (row: SearchRow<M, E>) => matchStrength(row.model.name, words);
    const ranked = newestFirstBySection(
      rows,
      (row) => row.entry,
      (row) => row.model.name,
      strength,
    );
    const result = { rows, ranked };
    this.history.set(key, result);
    this.cachedResults.set(key, { rows: indicesOf(rows), ranked: indicesOf(ranked) });
    if (this.cachedResults.size > HISTORY) this.cachedResults.delete(this.cachedResults.keys().next().value!);
    if (this.history.size > HISTORY) this.history.delete(this.history.keys().next().value!);
    recordFilter(performance.now() - start);
    return result;
  }
}

function indicesOf<M, E>(rows: readonly SearchRow<M, E>[]): Uint32Array {
  const indices = new Uint32Array(rows.length);
  for (let index = 0; index < rows.length; index += 1) indices[index] = rows[index]!.at;
  return indices;
}

function rowsAt<M, E>(rows: readonly SearchRow<M, E>[], indices: Uint32Array): readonly SearchRow<M, E>[] {
  const len = indices.length;
  const out = allocArray<SearchRow<M, E>>(len);
  for (let i = 0; i < len; i += 1) out[i] = rows[indices[i]!]!;
  return out;
}

const queryKey = (query: ParsedQuery) =>
  `${query.effort ?? ""}\u0000${query.mode ?? ""}\u0000${query.fast ? 1 : 0}\u0000${query.words.join("\u0000")}`;

const NO_MODES: readonly string[] = [];

/// A match's place among the harnesses (lower first): a harness the query names, then how its catalog
/// stands to the level, mode and Fast the query named: it lists them, then the chat's own harness (it
/// lands a level the model lacks at its nearest one: "opus 4.5 max" on a Claude Code chat lands Claude
/// Code's Opus 4.5 at High, not a router's), then a harness that lists no levels, then one that lacks
/// them. A harness's place is its best match's.
export function searchTier(harnessNamed: boolean, fit: LevelFit, own = false): number {
  return (harnessNamed ? 0 : 4) + (fit === "fits" ? 0 : own ? 1 : fit === "unknown" ? 2 : 3);
}
/// Added to the tier of a match found only by letters in order or a typo.
export const FUZZY_TIER = 8;

const HARNESS_PARTS_CAP = 1024;
const harnessPartsCache = new Map<string, readonly string[]>();
const UNICODE_WORDS_RE = /[\p{L}\p{N}]+/gu;

function harnessParts(name: string): readonly string[] {
  const hit = harnessPartsCache.get(name);
  if (hit) {
    harnessPartsCache.delete(name);
    harnessPartsCache.set(name, hit);
    return hit;
  }
  const len = name.length;
  let hasNonAscii = false;
  const list: string[] = [];
  for (let i = 0; i < len;) {
    const c = name.charCodeAt(i);
    if (c >= 128) {
      hasNonAscii = true;
      break;
    }
    if (!((c >= 97 && c <= 122) || (c >= 65 && c <= 90) || (c >= 48 && c <= 57))) {
      i += 1;
      continue;
    }
    const start = i;
    let hasUpper = c >= 65 && c <= 90;
    i += 1;
    while (i < len) {
      const ch = name.charCodeAt(i);
      if (ch >= 128) {
        hasNonAscii = true;
        break;
      }
      if ((ch >= 97 && ch <= 122) || (ch >= 48 && ch <= 57)) i += 1;
      else if (ch >= 65 && ch <= 90) {
        hasUpper = true;
        i += 1;
      } else break;
    }
    if (hasNonAscii) break;
    const token = name.slice(start, i);
    list.push(hasUpper ? token.toLowerCase() : token);
  }
  const parts = hasNonAscii ? (name.toLowerCase().match(UNICODE_WORDS_RE) ?? []) : list;
  if (harnessPartsCache.size >= HARNESS_PARTS_CAP) harnessPartsCache.delete(harnessPartsCache.keys().next().value!);
  harnessPartsCache.set(name, parts);
  return parts;
}

/// Whether a query word names harness `name` (a word of the name starts with it: "copilot" names
/// GitHub Copilot, "pi" names Pi but not Copilot). Two letters at least: one names too much.
export function namesHarness(name: string, words: readonly string[]): boolean {
  if (words.length === 0) return false;
  const parts = harnessParts(name);
  if (parts.length === 0) return false;
  for (let w = 0; w < words.length; w += 1) {
    const word = words[w]!;
    if (word.length < 2) continue;
    for (let p = 0; p < parts.length; p += 1) {
      if (parts[p]!.startsWith(word)) return true;
    }
  }
  return false;
}

/// Each filter's milliseconds while acpmuxPerf measures (the visible-lists bench reads them).
export const modelFilterTimes: number[] = [];
function recordFilter(ms: number) {
  if (!acpmuxPerf.enabled) return;
  acpmuxPerf.span("modelPicker.filter", ms);
  modelFilterTimes.push(ms);
  if (modelFilterTimes.length > 4096) modelFilterTimes.shift();
}
