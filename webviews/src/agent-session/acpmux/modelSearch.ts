import { SearchIndex, type SearchConfig } from "../../search/engine";
import { matchStrength, newestFirstBySection } from "./modelRank";
import { acpmuxPerf } from "./perf";
import type { ParsedQuery, QueryModel } from "./modelQuery";

/** `at`: the row's position in `ModelSearchIndex.rows`. */
export type SearchRow<M, E> = { model: M; entry: E; harness: string; at: number };

/// A query's matches in catalog order (`rows`) and as listed (`ranked`).
type Result<M, E> = { rows: readonly SearchRow<M, E>[]; ranked: readonly SearchRow<M, E>[] };

/// The answers kept for a deleted letter or an effort word typed on: a query's few last steps. The
/// text search (engine.ts) keeps its own and narrows from them.
const HISTORY = 32;

/// "opus-4" also finds an id that ends "4-opus" (Anthropic's older `claude-3-opus` order): the id's
/// last two dash parts the other way round, as a field of its own.
function reversedTail(id: string): string {
  const parts = id.toLowerCase().split("/").at(-1)?.split("-") ?? [];
  return parts.length >= 2 ? `${parts.at(-1)}-${parts.at(-2)}` : "";
}

const MODEL_SEARCH: SearchConfig<SearchRow<QueryModel, unknown>> = {
  key: (row) => `${row.harness}\u0000${row.model.id}`,
  fields: (row) => [row.model.name, row.model.id, row.harness, reversedTail(row.model.id)],
  weights: [1, 0.85, 0.5, 0.8],
};

/// The last index made: the next one (a live catalog update makes every model object again) reuses
/// its prepared fields for every model whose harness, id and name did not change.
let lastText: SearchIndex<SearchRow<QueryModel, unknown>> | undefined;

/// The model picker's search over a catalog of any size (a router's thousands of models), through the
/// shared list search (src/search/engine.ts): a typed key reads only what it must, typing on narrows,
/// and a name's words match fuzzily ("snt" Sonnet, "gpt5" GPT-5, "opsu" Opus). Each harness's
/// matches are then ordered the one way the picker orders them (modelRank.ts: stronger matches first,
/// a line's higher versions first); a match found only by letters in order or a typo comes after every
/// match that holds the typed words. Effort and fast words filter by the model's options.
export class ModelSearchIndex<M extends QueryModel, E> {
  readonly rows: readonly SearchRow<M, E>[];
  private readonly text: SearchIndex<SearchRow<M, E>>;
  /** Recent answers by query, oldest first. */
  private history = new Map<string, Result<M, E>>();

  constructor(entries: readonly E[], models: (entry: E) => readonly M[], harnessName: (entry: E) => string) {
    const rows: SearchRow<M, E>[] = [];
    for (const entry of entries) {
      const harness = harnessName(entry);
      for (const model of models(entry)) rows.push({ model, entry, harness, at: rows.length });
    }
    this.rows = rows;
    const config = MODEL_SEARCH as unknown as SearchConfig<SearchRow<M, E>>;
    this.text = SearchIndex.build(rows, config, lastText as SearchIndex<SearchRow<M, E>> | undefined);
    lastText = this.text as unknown as SearchIndex<SearchRow<QueryModel, unknown>>;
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

  /** The rows `query` finds in catalog order, the same array for the same query: for a list that
   * groups the matches and orders what it shows itself (the compact menu's `quickSearchRows`). */
  matches(query: ParsedQuery): readonly SearchRow<M, E>[] {
    return this.findInOrder(query);
  }

  /** Whether each word of `text` is in the row at `at` (`SearchRow.at`) as typed, not only by letters
   * in order or a typo. */
  holdsWords(at: number, text: string): boolean {
    return this.text.holdsWords(at, text);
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
    const start = performance.now();
    const words = query.words;
    const matched = this.text.filter(words.join(" "), strict);

    const rows =
      query.effort || query.fast
        ? matched.filter(
            (row) =>
              (!query.effort ||
                !row.model.efforts ||
                row.model.efforts.some((effort) => effort.toLowerCase() === query.effort)) &&
              (!query.fast || row.model.fast !== false),
          )
        : matched;
    // The words hold in the row's texts (matchStrength's tiers), or only fuzzily (after all of them).
    const text = words.join(" ");
    const strength = (row: SearchRow<M, E>) =>
      this.text.holdsWords(row.at, text) ? matchStrength(row.model.name, words) : 4;
    const ranked = newestFirstBySection(
      rows,
      (row) => row.entry,
      (row) => row.model.name,
      strength,
    );
    const result = { rows, ranked };
    this.history.set(key, result);
    if (this.history.size > HISTORY) this.history.delete(this.history.keys().next().value!);
    recordFilter(performance.now() - start);
    return result;
  }
}

const queryKey = (query: ParsedQuery) =>
  `${query.effort ?? ""}\u0000${query.fast ? 1 : 0}\u0000${query.words.join("\u0000")}`;

/// Each filter's milliseconds while acpmuxPerf measures (the visible-lists bench reads them).
export const modelFilterTimes: number[] = [];
function recordFilter(ms: number) {
  if (!acpmuxPerf.enabled) return;
  acpmuxPerf.span("modelPicker.filter", ms);
  modelFilterTimes.push(ms);
  if (modelFilterTimes.length > 4096) modelFilterTimes.shift();
}
