// The model picker's search over a catalog of any size (a router's thousands of models): each
// model's search keys are made once, when the picker's catalog is indexed, and a typed key filters
// only what it must. A query that narrows an earlier one (typing on) filters that one's matches; a
// query seen a moment ago (a deleted letter) is the same result again. The filter keeps the catalog's
// order, and each harness's matches are then ordered the one way the picker orders them
// (modelRank.ts: stronger matches first, a line's higher versions first), so the first row is the
// same whichever way the result was reached.
import { matchStrength, newestFirstBySection } from "./modelRank";
import { acpmuxPerf } from "./perf";
import {
  fitsKeys,
  harnessKeys,
  narrows,
  queryFlatWords,
  searchKeys,
  type HarnessKeys,
  type ParsedQuery,
  type QueryModel,
  type SearchKeys,
} from "./modelQuery";

/** A model of the index: its harness (`entry`), its place in that harness's list (`at`) and its keys. */
export type SearchRow<M, E> = { model: M; entry: E; at: number; keys: SearchKeys };

/// A query's matches in catalog order (`rows`, what a narrowing query filters) and as listed (`ranked`,
/// ordered when first asked for: the compact menu groups the matches and orders its rows itself).
type Result<M, E> = { query: ParsedQuery; rows: readonly SearchRow<M, E>[]; ranked?: readonly SearchRow<M, E>[] };

/// The results kept for a deleted letter or a narrowing query: a query's few last steps.
const HISTORY = 32;

/// Search keys by what they are made of (harness, id, name): a live catalog update makes every
/// model object again, and the index made for it then makes keys only for the models that changed.
/// Kept by harness name and id, so no key string is made per model (cmux#74194). Bounded; past it, the
/// next index starts it over.
const KEYS_KEPT = 50_000;
/// A model's keys with the name they were made from (`of`): one object a model, kept and read.
type KeptKeys = SearchKeys & { of: string };
type HarnessKept = { keys: HarnessKeys; byId: Map<string, KeptKeys> };
const keysKept = new Map<string, HarnessKept>();
let keptCount = 0;
function keptHarness(harnessName: string): HarnessKept {
  let kept = keysKept.get(harnessName);
  if (!kept) keysKept.set(harnessName, (kept = { keys: harnessKeys(harnessName), byId: new Map() }));
  return kept;
}
function keptKeys(model: QueryModel, harness: HarnessKept): SearchKeys {
  const known = harness.byId.get(model.id);
  if (known?.of === model.name) return known;
  // The keys made for this model, marked with its name: no copy of them (one object a model).
  const keys = searchKeys(model, harness.keys) as KeptKeys;
  keys.of = model.name;
  if (!known) keptCount += 1;
  harness.byId.set(model.id, keys);
  return keys;
}

export class ModelSearchIndex<M extends QueryModel, E> {
  readonly rows: readonly SearchRow<M, E>[];
  /** Recent results by query, oldest first. */
  private history = new Map<string, Result<M, E>>();

  constructor(entries: readonly E[], models: (entry: E) => readonly M[], harnessName: (entry: E) => string) {
    if (keptCount >= KEYS_KEPT) {
      keysKept.clear();
      keptCount = 0;
    }
    const rows: SearchRow<M, E>[] = [];
    for (const entry of entries) {
      const harness = keptHarness(harnessName(entry));
      const list = models(entry);
      for (let at = 0; at < list.length; at++) {
        const model = list[at]!;
        rows.push({ model, entry, at, keys: keptKeys(model, harness) });
      }
    }
    this.rows = rows;
  }

  /** The rows `query` finds, each harness's in the picker's order (modelRank.ts), harnesses in catalog
   * order. The same query gives the same array. When none fits
   * and the query ends with an effort or fast word still being typed ("opus 5.5 m" on the way to
   * "medium"), those words wait, as matchingModels does: the rows the rest of the query finds stay. */
  find(query: ParsedQuery): readonly SearchRow<M, E>[] {
    const result = this.found(query);
    // This query found these rows: every word of it is a model word here (`found` drops an effort
    // still being typed before it asks again).
    const words = result.query.words;
    result.ranked ??= newestFirstBySection(
      result.rows,
      (row) => row.entry,
      (row) => row.model.name,
      (row) => matchStrength(row.model.name, words),
    );
    return result.ranked;
  }

  /** The rows `query` finds in catalog order (`find` without the order), the same array for the same
   * query: for a list that groups the matches and orders what it shows itself. */
  matches(query: ParsedQuery): readonly SearchRow<M, E>[] {
    return this.found(query).rows;
  }

  private found(query: ParsedQuery): Result<M, E> {
    const result = this.findExact(query);
    if (result.rows.length > 0 || !query.typing) return result;
    const { typing, ...rest } = query;
    return this.findExact({ ...rest, words: query.words.slice(0, query.words.length - typing.length) });
  }

  private findExact(query: ParsedQuery): Result<M, E> {
    const key = queryKey(query);
    const kept = this.history.get(key);
    if (kept) {
      this.history.delete(key);
      this.history.set(key, kept);
      return kept;
    }
    const start = performance.now();
    // The fewest rows an earlier query found that hold every match of this one.
    let from = this.rows;
    for (const result of this.history.values())
      if (result.rows.length < from.length && narrows(result.query, query)) from = result.rows;
    const flatWords = queryFlatWords(query);
    const rows = from.filter((row) => fitsKeys(row.keys, row.model, query, flatWords));
    const result: Result<M, E> = { query, rows };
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
