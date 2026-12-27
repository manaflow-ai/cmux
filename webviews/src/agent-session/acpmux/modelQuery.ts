// The model picker's typed query (Lawrence 2026-10-08: "type like 'gpt medium fast' and it needs to
// update the other things too"). A query is words: a word that names a reasoning effort sets the
// effort (its short forms too: "med", "hi", "extra high"), a word that names a mode sets it
// ("ultracode": Claude Code's Ultracode), "fast" turns fast mode on, and the rest match a model by its
// name, its id, its other names or its harness name, punctuation and spaces aside. Typing searches
// every harness at once; a pick lands the model with the effort, mode and fast mode the query named.
//
// The words that are not model names (an effort's or a mode's other spellings, a model's other names)
// come with the model catalog (`searchWords`, web/services/model-catalog/types.ts), so the server can
// add one without an app or page release (user report 2026-12-06: "make sure we can update the model
// catalog remotely too"). The table below is the fallback a catalog without them (an older server, the
// bundled copy) leaves; a catalog's words add to it.

import { nearestLevel } from "./composerPickerModel";

/// The efforts a word may name, in the order the agents list them. A catalog's own effort ids
/// join these (`effortWords`), so a harness with other names still matches.
const KNOWN_EFFORTS = ["minimal", "low", "medium", "high", "xhigh", "max"];
/// Words that turn fast mode on.
const FAST_WORDS = new Set(["fast", "fastmode"]);

/// The catalog's `searchWords`: each effort's and mode's other spellings, and each model's other names,
/// by model id (a router's "google/gemini-4-neon" also reads the words of "gemini-4-neon").
export type SearchWords = {
  efforts?: Readonly<Record<string, readonly string[]>>;
  modes?: Readonly<Record<string, readonly string[]>>;
  models?: Readonly<Record<string, readonly string[]>>;
};

/// The modes a query can name, and the effort each rides: Claude Code's Ultracode is offered where the
/// model runs Extra High (composerPickerModel.ts `effortTakes`). A catalog's words for any other mode
/// are ignored: the app would not know how to land it.
export const MODE_EFFORT: Readonly<Record<string, string>> = { ultracode: "xhigh" };

/// Short and spelled-out forms of an effort (Lucas 2026-11-11: "allow for 'med' and 'medium'"), and a
/// mode's own name. A form counts only when the catalog has its effort. No prefix guessing: "mini"
/// stays a model word (GPT-5 mini), never "minimal"; "ultra" stays a model word (and an effort some
/// agents list), never Ultracode.
export const BUILT_IN_SEARCH_WORDS: SearchWords = {
  efforts: {
    medium: ["med", "mid"],
    low: ["lo"],
    high: ["hi"],
    xhigh: ["xh", "x-high", "extrahigh", "extra-high"],
    max: ["maximum"],
  },
  modes: { ultracode: ["ultracode", "uc"] },
};

/// The words a query reads besides model words: each effort spelling to its effort, each mode spelling
/// to its mode. Made once per catalog (`queryWords`).
export type QueryWords = {
  readonly efforts: ReadonlyMap<string, string>;
  readonly modes: ReadonlyMap<string, string>;
};

/// A spelling a catalog may add: one lowercase word, as a person types it.
const SPELLING = /^[\p{L}\p{N}][\p{L}\p{N}.+-]{0,31}$/u;

function addSpellings(into: Map<string, string>, table: SearchWords["efforts"], keep: (id: string) => boolean) {
  if (!table || typeof table !== "object") return;
  for (const [id, words] of Object.entries(table)) {
    if (!keep(id) || !Array.isArray(words)) continue;
    for (const word of words) {
      if (typeof word !== "string") continue;
      const spelling = word.toLowerCase();
      // A built-in spelling keeps its meaning: a catalog adds words, never moves one.
      if (SPELLING.test(spelling) && !into.has(spelling)) into.set(spelling, id.toLowerCase());
    }
  }
}

/// The built-in words, then `catalog`'s (the delivered catalog's `searchWords`) added to them.
export function queryWords(catalog?: SearchWords): QueryWords {
  const efforts = new Map<string, string>();
  const modes = new Map<string, string>();
  for (const words of [BUILT_IN_SEARCH_WORDS, catalog]) {
    addSpellings(efforts, words?.efforts, () => true);
    addSpellings(modes, words?.modes, (id) => Object.hasOwn(MODE_EFFORT, id.toLowerCase()));
  }
  // A word is one thing: a mode spelling that also names an effort stays the effort.
  for (const word of efforts.keys()) modes.delete(word);
  return { efforts, modes };
}

export const DEFAULT_QUERY_WORDS = queryWords();

/// Each model's other names from `catalog` (`searchWords.models`), by model id, lowercased.
export function modelWordTable(catalog?: SearchWords): ReadonlyMap<string, readonly string[]> {
  const table = new Map<string, string[]>();
  const models = catalog?.models;
  if (!models || typeof models !== "object") return table;
  for (const id in models) {
    if (!Object.hasOwn(models, id)) continue;
    const words = models[id];
    if (!Array.isArray(words) || words.length === 0) continue;
    let list: string[] | undefined;
    for (let i = 0; i < words.length; i += 1) {
      const word = words[i];
      if (typeof word !== "string" || word.trim() === "") continue;
      if (list === undefined) {
        const key = id.toLowerCase();
        list = table.get(key);
        if (!list) {
          list = [];
          table.set(key, list);
        }
      }
      list.push(word);
    }
  }
  return table;
}

/// The other names `table` gives a model: by its id, its release, or its id's last part (a router's
/// "google/gemini-4-neon" is "gemini-4-neon").
export function modelWords(
  table: ReadonlyMap<string, readonly string[]>,
  model: { id: string; release?: string },
): readonly string[] {
  if (table.size === 0) return NO_WORDS;
  const id = model.id.toLowerCase();
  const slash = id.lastIndexOf("/");
  const bare = slash >= 0 ? id.slice(slash + 1) : id;
  const release = model.release?.toLowerCase();
  const rawId = table.get(id);
  const byId = rawId && rawId.length > 0 ? rawId : undefined;
  const rawBare = bare !== id ? table.get(bare) : undefined;
  const byBare = rawBare && rawBare.length > 0 ? rawBare : undefined;
  const rawRelease = release && release !== id ? table.get(release) : undefined;
  const byRelease = rawRelease && rawRelease.length > 0 ? rawRelease : undefined;
  const count = (byId ? 1 : 0) + (byBare ? 1 : 0) + (byRelease ? 1 : 0);
  if (count === 0) return NO_WORDS;
  if (count === 1) return byId ?? byBare ?? byRelease!;
  const found: string[] = [];
  if (byId) for (let i = 0; i < byId.length; i += 1) found.push(byId[i]!);
  if (byBare) for (let i = 0; i < byBare.length; i += 1) found.push(byBare[i]!);
  if (byRelease) for (let i = 0; i < byRelease.length; i += 1) found.push(byRelease[i]!);
  return found.length > 0 ? found : NO_WORDS;
}
const NO_WORDS: readonly string[] = [];
const COMPACT_RE = /[^\p{L}\p{N}]+/gu;
const WHITESPACE_RE = /\s+/;
const TRAILING_SPACE_RE = /\s$/;

/// A word or name with only its letters and digits ("Opus 5.5" and "claude-opus-5-5" read "opus55").
function compact(text: string): string {
  const len = text.length;
  let out = "";
  let runStart = -1;
  let dirty = false;
  for (let i = 0; i < len; i += 1) {
    const code = text.charCodeAt(i);
    if (code >= 128) return text.toLowerCase().replace(COMPACT_RE, "");
    if ((code >= 97 && code <= 122) || (code >= 48 && code <= 57)) {
      if (runStart < 0) runStart = i;
    } else if (code >= 65 && code <= 90) {
      if (runStart >= 0) {
        out += text.slice(runStart, i);
        runStart = -1;
      }
      out += String.fromCharCode(code | 32);
      dirty = true;
    } else {
      if (runStart >= 0) {
        out += text.slice(runStart, i);
        runStart = -1;
      }
      dirty = true;
    }
  }
  if (!dirty) return text;
  return runStart >= 0 ? out + text.slice(runStart) : out;
}

export type ParsedQuery = {
  /// The words a model must match (name, id or harness name), lowercased.
  words: string[];
  /// The effort the query named, lowercased.
  effort?: string;
  /// The mode the query named ("ultracode", MODE_EFFORT): it lands in place of the effort, on a model
  /// that runs the effort it rides.
  mode?: string;
  /// The query turned fast mode on.
  fast?: true;
  /// The words at the end still being typed that can become an effort or "fast" ("m", "me" and
  /// "medi" of "medium", "extra hig"). They are also in `words`; ``matchingModels`` drops them
  /// when, as typed, they match no model.
  typing?: string[];
};

/// Every effort word the catalog knows, plus the common ones.
export function effortWords(models: Iterable<{ efforts?: string[] }>): Set<string> {
  const words = new Set(KNOWN_EFFORTS);
  for (const model of models) for (const effort of model.efforts ?? []) words.add(effort.toLowerCase());
  return words;
}

export function parseQuery(
  query: string,
  efforts: ReadonlySet<string>,
  words: QueryWords = DEFAULT_QUERY_WORDS,
): ParsedQuery {
  const parsed: ParsedQuery = { words: [] };
  const trimmed = query.trim();
  if (!trimmed) return parsed;
  const typed = trimmed.toLowerCase().split(WHITESPACE_RE);
  const open = !TRAILING_SPACE_RE.test(query);
  for (let index = 0; index < typed.length; index += 1) {
    const word = typed[index]!;
    // "extra high" and "x high" are one effort in two words, also as "extra hi", and while "high" is still being typed.
    const next = typed[index + 1];
    const last = index + 1 === typed.length - 1 && open;
    const pair =
      (word === "extra" || word === "x") &&
      efforts.has("xhigh") &&
      next !== undefined &&
      (next === "high" || words.efforts.get(next) === "high" || (last && "high".startsWith(next)))
        ? "xhigh"
        : undefined;
    const spelled = efforts.has(word) ? word : words.efforts.get(word);
    const effort = pair ?? (spelled && efforts.has(spelled) ? spelled : undefined);
    const mode = words.modes.get(word);
    if (FAST_WORDS.has(word)) parsed.fast = true;
    else if (effort && parsed.effort === undefined) {
      parsed.effort = effort;
      if (pair) index += 1;
    } else if (mode && efforts.has(MODE_EFFORT[mode]!) && parsed.mode === undefined) parsed.mode = mode;
    else parsed.words.push(word);
  }
  // Only words the query kept as model words, after at least one other: a query of a half-typed
  // word alone searches as typed.
  if (open && parsed.words.length > 1) {
    const typing = typingWords(typed, efforts, words);
    if (typing && parsed.words.length > typing.length) {
      const base = parsed.words.length - typing.length;
      let tailMatches = true;
      for (let i = 0; i < typing.length; i += 1) {
        if (parsed.words[base + i] !== typing[i]) {
          tailMatches = false;
          break;
        }
      }
      if (tailMatches) parsed.typing = typing;
    }
  }
  return parsed;
}

/// The words a still-open query ends with (no space after them) that are the start of an effort,
/// mode or fast word the catalog knows: the last word, or "extra" and the start of "high".
function typingWords(
  words: readonly string[],
  efforts: ReadonlySet<string>,
  vocabulary: QueryWords,
): string[] | undefined {
  const len = words.length;
  if (len === 0) return undefined;
  const last = words[len - 1]!;
  const prev = len >= 2 ? words[len - 2] : undefined;
  if ((prev === "extra" || prev === "x") && efforts.has("xhigh") && "high".startsWith(last)) return [prev, last];
  for (const form of FAST_WORDS) if (form !== last && form.startsWith(last)) return [last];
  for (const form of efforts) if (form !== last && form.startsWith(last)) return [last];
  for (const [spelling, effort] of vocabulary.efforts) {
    if (efforts.has(effort) && spelling !== last && spelling.startsWith(last)) return [last];
  }
  for (const [spelling, mode] of vocabulary.modes) {
    if (efforts.has(MODE_EFFORT[mode]!) && spelling !== last && spelling.startsWith(last)) return [last];
  }
  return undefined;
}

/// The models a query finds: those that fit it. When none fits and the query ends with an effort
/// or fast word still being typed, those words wait: the models the rest of the query finds stay
/// listed, so the list does not empty out and come back while "medium" is typed.
///
/// - Parameter fits: whether one model fits a query (``fitsQuery`` with the model's harness name).
export function matchingModels<Model>(
  models: readonly Model[],
  query: ParsedQuery,
  fits: (model: Model, query: ParsedQuery) => boolean,
): Model[] {
  const found = models.filter((model) => fits(model, query));
  if (found.length > 0 || !query.typing) return found;
  const words = query.words.slice(0, query.words.length - query.typing.length);
  const { typing: _typing, ...rest } = query;
  const fallbackQuery: ParsedQuery = { ...rest, words };
  return models.filter((model) => fits(model, fallbackQuery));
}

export type QueryModel = { id: string; name: string; efforts?: string[]; fast?: boolean };

/// What a query matches a model against: its name, id and harness name, lowercased (`text`) and
/// with only their letters and digits (`flat`). A search index (modelSearch.ts) makes these once per
/// catalog, so a typed key reads them rather than making them again for every model.
export type SearchKeys = { text: string; flat: string };

export function searchKeys(model: QueryModel, harnessName: string): SearchKeys {
  return {
    text: `${model.name} ${model.id} ${harnessName}`.toLowerCase(),
    flat: `${compact(model.name)} ${compact(model.id)} ${compact(harnessName)}`,
  };
}

/// The model words a match's strength is read from (modelRank.ts `matchStrength`): the query's words
/// less those at its end still being typed toward an effort or "fast", which no name need hold.
export function settledWords(query: ParsedQuery): string[] {
  return query.typing ? query.words.slice(0, query.words.length - query.typing.length) : query.words;
}

/// A query's words compacted, once per query rather than once per model.
export function queryFlatWords(query: ParsedQuery): string[] {
  return query.words.map(compact);
}

/// A family followed by a version ("astra-6.2"), which also names the id that ends "6.2-astra".
const FAMILY_VERSION = /^([a-z]+)-(\d+(?:\.\d+)*)$/;

/// `fitsQuery` on a model's `keys`, with the query's `flatWords` (queryFlatWords). This and
/// `fitsQuery`/`matchingModels` keep the older filter (a named level or Fast drops a model that lacks it)
/// as the reference the search tests compare with; the picker's search (modelSearch.ts) orders by them
/// instead (`levelFit`).
export function fitsKeys(
  keys: SearchKeys,
  model: QueryModel,
  query: ParsedQuery,
  flatWords: readonly string[],
): boolean {
  // A word matches as typed, or with spaces, dots and dashes ignored on both sides ("opus55", "gpt5.5", "4-5").
  for (let index = 0; index < query.words.length; index += 1) {
    const word = query.words[index]!;
    const flatWord = flatWords[index]!;
    if (keys.text.includes(word) || (flatWord !== "" && keys.flat.includes(flatWord))) continue;
    // A family followed by a version ("astra-6.2") also names "gpt-6.2-astra".
    const reversed = FAMILY_VERSION.exec(word);
    if (!reversed) return false;
    if (model.id.toLowerCase().split("/").at(-1)?.split("-").slice(-2).join("-") !== `${reversed[2]}-${reversed[1]}`)
      return false;
  }
  if (query.effort && model.efforts && !model.efforts.some((effort) => effort.toLowerCase() === query.effort))
    return false;
  if (query.fast && model.fast === false) return false;
  return true;
}

let lastFlatWords: { ref?: readonly string[]; flats: readonly string[] } | undefined;

function cachedFlatWords(words: readonly string[]): readonly string[] {
  if (lastFlatWords?.ref === words) return lastFlatWords.flats;
  const flats = words.map(compact);
  lastFlatWords = { ref: words, flats };
  return flats;
}

function isPureLowerAscii(text: string): boolean {
  for (let i = 0; i < text.length; i += 1) {
    const c = text.charCodeAt(i);
    if (c >= 128 || (c >= 65 && c <= 90)) return false;
  }
  return true;
}

/// ASCII case-insensitive substring check without allocating `haystack.toLowerCase()`; falls back
/// to `.toLowerCase().includes()` if either string contains non-ASCII or `needle` has uppercase.
function containsLower(haystack: string, needle: string): boolean {
  const nLen = needle.length;
  if (nLen === 0) return true;
  const hLen = haystack.length;
  if (hLen < nLen) return false;
  if (!isPureLowerAscii(needle)) return haystack.toLowerCase().includes(needle);
  if (nLen === 1) {
    const nc = needle.charCodeAt(0);
    const isLetter = nc >= 97 && nc <= 122;
    for (let i = 0; i < hLen; i += 1) {
      const hc = haystack.charCodeAt(i);
      if (hc >= 128) return haystack.toLowerCase().includes(needle);
      if (hc === nc || (isLetter && (hc | 32) === nc)) return true;
    }
    return false;
  }
  const n0 = needle.charCodeAt(0);
  const n0Letter = n0 >= 97 && n0 <= 122;
  const limit = hLen - nLen;
  for (let i = 0; i <= limit; i += 1) {
    const hc = haystack.charCodeAt(i);
    if (hc >= 128) return haystack.toLowerCase().includes(needle);
    if (hc === n0 || (n0Letter && (hc | 32) === n0)) {
      let matched = true;
      for (let j = 1; j < nLen; j += 1) {
        const c = haystack.charCodeAt(i + j);
        if (c >= 128) return haystack.toLowerCase().includes(needle);
        const nj = needle.charCodeAt(j);
        if (c !== nj && !(nj >= 97 && nj <= 122 && (c | 32) === nj)) {
          matched = false;
          break;
        }
      }
      if (matched) return true;
    }
  }
  for (let i = limit + 1; i < hLen; i += 1) {
    if (haystack.charCodeAt(i) >= 128) return haystack.toLowerCase().includes(needle);
  }
  return false;
}

function hasEffort(efforts: readonly string[], wanted: string): boolean {
  for (let i = 0; i < efforts.length; i += 1) {
    if (efforts[i]!.toLowerCase() === wanted) return true;
  }
  return false;
}

function matchesReversedFamilyVersion(modelId: string, word: string): boolean {
  const reversed = FAMILY_VERSION.exec(word);
  if (!reversed) return false;
  const lower = modelId.toLowerCase();
  const slash = lower.lastIndexOf("/");
  const base = slash >= 0 ? lower.slice(slash + 1) : lower;
  const lastDash = base.lastIndexOf("-");
  if (lastDash < 0) return false;
  const prevDash = base.lastIndexOf("-", lastDash - 1);
  const tail2 = prevDash < 0 ? base : base.slice(prevDash + 1);
  return tail2 === `${reversed[2]}-${reversed[1]}`;
}

/// Whether `model` of `harnessName` fits the query: every word in its name, id or harness name;
/// the named effort among its efforts and fast mode among its options, when the catalog lists them.
export function fitsQuery(model: QueryModel, harnessName: string, query: ParsedQuery): boolean {
  if (query.fast && model.fast === false) return false;
  if (query.effort && model.efforts && !hasEffort(model.efforts, query.effort)) return false;
  const words = query.words;
  const count = words.length;
  if (count === 0) return true;
  let flatWords: readonly string[] | undefined;
  let flatName: string | undefined;
  let flatId: string | undefined;
  let flatHarness: string | undefined;
  for (let index = 0; index < count; index += 1) {
    const word = words[index]!;
    if (word.includes(" ")) {
      return fitsKeys(searchKeys(model, harnessName), model, query, flatWords ?? cachedFlatWords(words));
    }
    if (containsLower(model.name, word) || containsLower(model.id, word) || containsLower(harnessName, word)) continue;
    flatWords ??= cachedFlatWords(words);
    const flatWord = flatWords[index]!;
    if (flatWord !== "") {
      flatName ??= compact(model.name);
      if (flatName.includes(flatWord)) continue;
      flatId ??= compact(model.id);
      if (flatId.includes(flatWord)) continue;
      flatHarness ??= compact(harnessName);
      if (flatHarness.includes(flatWord)) continue;
    }
    if (!matchesReversedFamilyVersion(model.id, word)) return false;
  }
  return true;
}

/// The effort id as the model lists it (its case), for the pick.
export function modelEffort(model: QueryModel, effort: string | undefined): string | undefined {
  if (!effort) return undefined;
  return model.efforts?.find((value) => value.toLowerCase() === effort) ?? effort;
}

/// How a row stands to the effort, mode and Fast a query named: `fits` when its catalog lists them
/// (or the query named none), `unknown` when its catalog lists no efforts (a router's model: the agent
/// may still run it), `lacks` when its catalog lists efforts without it or says it has no Fast.
export type LevelFit = "fits" | "unknown" | "lacks";

export function levelFit(model: QueryModel, query: ParsedQuery, offersMode: boolean): LevelFit {
  let fit: LevelFit = "fits";
  const wanted = query.mode ? MODE_EFFORT[query.mode] : query.effort;
  if (wanted) {
    const listed = model.efforts ?? [];
    if (query.mode && !offersMode) fit = "lacks";
    else if (listed.length === 0) fit = "unknown";
    else if (!listed.some((effort) => effort.toLowerCase() === wanted)) fit = "lacks";
  }
  if (query.fast && model.fast === false) fit = "lacks";
  return fit;
}

/// The effort a pick of `model` lands for `query`: the mode where the model's harness offers it on a
/// model that runs its effort (or whose catalog has not listed efforts yet); the named effort as the
/// model lists it; a model whose catalog lists efforts without the named one lands its nearest (default
/// for now: "opus 4.5 max" lists Opus 4.5 at High, its nearest, rather than nothing); a model that lists
/// none lands the named one, which the chat settles once the agent reports its levels (ComposerPickers'
/// pending combo).
export function landedEffort(
  model: QueryModel & { defaultEffort?: string },
  query: ParsedQuery,
  offersMode: boolean,
): string | undefined {
  const wanted = query.mode ? MODE_EFFORT[query.mode] : query.effort;
  if (!wanted) return undefined;
  const listed = model.efforts ?? [];
  const has = listed.find((effort) => effort.toLowerCase() === wanted);
  if (query.mode && offersMode && (listed.length === 0 || has)) return query.mode;
  if (listed.length === 0 || has) return modelEffort(model, wanted);
  const recommended = model.defaultEffort?.toLowerCase();
  const nearest = nearestLevel(
    wanted,
    listed.map((effort) => {
      const id = effort.toLowerCase();
      return { id, name: id, ...(id === recommended ? { recommended: true } : {}) };
    }),
  );
  return modelEffort(model, nearest);
}

/// Whether the query landed Fast on `model`: it named Fast and the model does not say it has none.
export function landedFast(model: QueryModel, query: ParsedQuery): true | undefined {
  return query.fast && model.fast !== false ? true : undefined;
}
