// The compact model menu's search over a catalog of any size (a router's thousands of models): the
// matches of a query (ModelSearchIndex), one section per harness, a model several providers serve
// grouped into one row. Moved out of ModelPicker.tsx so its cost per key is tested on its own.
import { matchStrength, newestFirst, newestFirstRanked, rankTable, readName, type RankTable } from "./modelRank";
import { fitsQuery, modelEffort, settledWords, type ParsedQuery } from "./modelQuery";
import { groupName, groupVariants, providerOf, type ModelGroup } from "./modelVariants";
import type { SearchRow } from "./modelSearch";
import type { HarnessChoice } from "./modelPickerModel";
import type { QuickModel, QuickSearchSection } from "./quickModelMenuModel";

const choiceName = (choice: { name: string }) => choice.name;

export type ModelChoice = {
  id: string;
  name: string;
  family?: string;
  unavailable?: string;
  codexUpdateVersion?: string;
  efforts?: string[];
  effortsDeclared?: boolean;
  /** The catalog's recommended level; a pick with no effort lands it. */
  defaultEffort?: string;
  fast?: boolean;
  /** The catalog release an alias row stands for, named by the curated list. */
  release?: string;
  /** The plan's included model on Cloud: its note ("Included with your plan · zero data retention"); it leads. */
  included?: string;
  /** Compact menu's one row for a model several providers serve: each provider's row. */
  offers?: (ModelChoice & { provider: string })[];
  /** The provider the row lands ("OpenRouter"), for a harness routing to several. */
  provider?: string;
  /** A bracketed note the model's name carried ("New"). */
  tag?: string;
  /** Prime Agent has no ACP model API; its default entry is informational only. */
  defaultChoice?: boolean;
};

/// `choices` as one row per model (modelVariants.ts). A model several providers serve lands the
/// running provider's row (`model`) if available, else the first available; `offers` holds all.
/// Lists with no Provider row (search, Starred) need this, or an unavailable running provider
/// would be the only way in. The name drops the provider; a bracketed note becomes `tag`.
export function groupChoices(choices: readonly ModelChoice[], model: string | undefined): ModelChoice[] {
  return groupVariants(choices, model).map(choiceOfGroup);
}

function choiceOfGroup({ model: grouped, name, tag, offers }: ModelGroup<ModelChoice>): ModelChoice {
  const choice = grouped.unavailable ? (offers.find((offer) => !offer.model.unavailable)?.model ?? grouped) : grouped;
  const provider = offers.find((offer) => offer.model === choice)?.provider;
  return {
    ...choice,
    name,
    ...(tag ? { tag } : {}),
    ...(provider ? { provider } : {}),
    ...(offers.length > 1 ? { offers: offers.map((offer) => ({ ...offer.model, provider: offer.provider })) } : {}),
  };
}

/// What a compact-menu search row reads besides its match (ModelPicker `quickRowReads`).
export type QuickRowReads = {
  harness: string | undefined;
  model: string | undefined;
  harnessFixed: boolean;
  fastText: string;
  signInNoteFor: (entry: HarnessChoice) => string | undefined;
  needsSetup: (entry: HarnessChoice) => boolean;
  /** Each searchable harness's models grouped once, by class (`choiceClasses`). */
  classes: ReadonlyMap<HarnessChoice, ChoiceClasses> | undefined;
};

/// Each model of a list, keyed by the group it is in: a model several providers serve is one row
/// (groupChoices), its providers' rows all keyed by it.
function groupsOf(models: readonly ModelChoice[], running: string | undefined): Map<ModelChoice, ModelChoice> {
  return groupedChoices(models, running).groupOf as Map<ModelChoice, ModelChoice>;
}

/// A harness's models as their groups (groupChoices) and each model's group: the menu's tab lists the groups,
/// and its search's classes (choiceClasses) are those same groups, as a list's groups are its classes' own
/// (cmux#74194: the tab and the classes each grouped a router's thousands of models).
export type GroupedChoices = { groups: readonly ModelChoice[]; groupOf: ReadonlyMap<ModelChoice, ModelChoice> };
export function groupedChoices(models: readonly ModelChoice[], running: string | undefined): GroupedChoices {
  // Every model a group joined, by its ids: two rows of one provider for one model are one offer, and the
  // one left out of `offers` is still the group's (its match was listed as no group: cmux#74194 review).
  const byId = new Map<string, ModelChoice[]>();
  for (const model of models) {
    const listed = byId.get(model.id);
    if (listed) listed.push(model);
    else byId.set(model.id, [model]);
  }
  const variants = groupVariants(models, running);
  const groups = new Array<ModelChoice>(variants.length);
  const groupOf = new Map<ModelChoice, ModelChoice>();
  for (let at = 0; at < variants.length; at++) {
    const group = (groups[at] = choiceOfGroup(variants[at]!));
    for (const id of variants[at]!.ids)
      for (const model of byId.get(id) ?? []) if (!groupOf.has(model)) groupOf.set(model, group);
  }
  return { groups, groupOf };
}

/// A harness's models by the class grouping can join them in (variantClass), in the harness's order,
/// each class grouped once with the running model: a search whose matches hold all of a class (each
/// key of "opus" holds most) reuses its groups instead of grouping every match again. Classes are
/// numbered, so a key counts each class's matches in a typed array (cmux#74194: a Map of string keys and
/// an array per class, made again on each key, took 2 ms of a key over 10,000 router models).
export type ChoiceClasses = {
  /** The list the classes were read from, in its order. */
  models: readonly ModelChoice[];
  /** Each model's class number, by its place in `models`: a search row knows its model's place
   * (SearchRow `at`), so a key reads its matches' classes by place, not by looking each match up
   * (cmux#74194: a Map lookup for each of 10,000 matches on a key, and a Map entry kept per model). */
  classAt: Int32Array;
  /** Each class's size, by number. */
  sizes: Int32Array;
  /** Each model's group within its whole class. */
  wholeGroup: ReadonlyMap<ModelChoice, ModelChoice>;
  /** The same by place in `models`, with each group's number (one a group, below `groupTotal`): a key lists
   * the groups of its matches by place, marking each group's number, with no lookup or set per match. */
  groupAt: readonly ModelChoice[];
  groupNumberAt: Int32Array;
  groupTotal: number;
  /** How many groups each class makes, by number. */
  groupCounts: Int32Array;
  /** No two of the harness's models share an id, so no two of its groups do (searchSectionGroups). */
  uniqueIds: boolean;
  /** The names two or more of the harness's models give a group (modelVariants.ts `groupName`): only a row
   * of one of these can read as another row (a twin), so a drawn row of any other name reads no other. */
  sharedNames: ReadonlySet<string>;
  /** The groups' names by number as one rank table (modelRank.ts `rankTable`), read as the menu opens: a key
   * orders a harness's matches from it (cmux#74194: made on the key that first ordered them, half a
   * millisecond of it). */
  ranks: RankTable;
};

export function choiceClasses(
  models: readonly ModelChoice[],
  running: string | undefined,
  grouped?: GroupedChoices,
): ChoiceClasses {
  // Numbered by class (variantClass): a provider's row by its model key, a bare id by itself, each kind in
  // its own map so no class key string is made per model (cmux#74194).
  const byKey = new Map<string, number>();
  const byId = new Map<string, number>();
  const classAt = new Int32Array(models.length);
  const counts: number[] = [];
  for (let place = 0; place < models.length; place++) {
    const model = models[place]!;
    const { provider, key } = providerOf(model);
    const numbers = provider ? byKey : byId;
    const name = provider ? key : model.id;
    let at = numbers.get(name);
    if (at === undefined) {
      at = counts.length;
      numbers.set(name, at);
      counts.push(0);
    }
    classAt[place] = at;
    counts[at]! += 1;
  }
  const sizes = Int32Array.from(counts);
  const groupCounts = new Int32Array(counts.length);
  const named = new Set<string>();
  const sharedNames = new Set<string>();
  for (const model of models) {
    const name = groupName(model);
    if (named.has(name)) sharedNames.add(name);
    else named.add(name);
  }
  const uniqueIds = new Set(models.map((model) => model.id)).size === models.length;
  if (grouped) {
    // The list's own groups: each is one class's, counted once, in the class of its first model.
    const { groupAt, groupNumberAt, groupTotal } = groupsByPlace(models, grouped.groupOf, (place, group) => {
      groupCounts[classAt[place]!]! += 1;
      readName(group.name);
    });
    const wholeGroup = grouped.groupOf;
    const ranks = groupRanks(models, groupAt, groupNumberAt, groupTotal);
    return {
      models,
      classAt,
      sizes,
      wholeGroup,
      groupAt,
      groupNumberAt,
      groupTotal,
      groupCounts,
      uniqueIds,
      sharedNames,
      ranks,
    };
  }
  // Each class grouped on its own: its members in the list's order.
  const members = counts.map((): ModelChoice[] => []);
  for (let place = 0; place < models.length; place++) members[classAt[place]!]!.push(models[place]!);
  const wholeGroup = new Map<ModelChoice, ModelChoice>();
  members.forEach((list, at) => {
    const groupOf = groupsOf(list, running);
    for (const [model, group] of groupOf) wholeGroup.set(model, group);
    const groups = new Set(groupOf.values());
    groupCounts[at] = groups.size;
    // Their names' rank keys, read now (menu open), not on the key that first orders them.
    for (const group of groups) readName(group.name);
  });
  const { groupAt, groupNumberAt, groupTotal } = groupsByPlace(models, wholeGroup);
  const ranks = groupRanks(models, groupAt, groupNumberAt, groupTotal);
  return {
    models,
    classAt,
    sizes,
    wholeGroup,
    groupAt,
    groupNumberAt,
    groupTotal,
    groupCounts,
    uniqueIds,
    sharedNames,
    ranks,
  };
}

/// The groups' names by number, as one rank table.
function groupRanks(
  models: readonly ModelChoice[],
  groupAt: readonly ModelChoice[],
  groupNumberAt: Int32Array,
  groupTotal: number,
): RankTable {
  const names = new Array<string>(groupTotal);
  for (let place = 0; place < models.length; place++) {
    const number = groupNumberAt[place]!;
    if (names[number] === undefined) names[number] = choiceName(groupAt[place]!);
  }
  return rankTable(names);
}

/// Each place's group (`groupOf` of the model there, else the model) and the group's number, numbered as
/// first met; `first` sees each group once, at its first place.
function groupsByPlace(
  models: readonly ModelChoice[],
  groupOf: ReadonlyMap<ModelChoice, ModelChoice>,
  first?: (place: number, group: ModelChoice) => void,
): { groupAt: ModelChoice[]; groupNumberAt: Int32Array; groupTotal: number } {
  const groupAt = new Array<ModelChoice>(models.length);
  const groupNumberAt = new Int32Array(models.length);
  const numbers = new Map<ModelChoice, number>();
  for (let place = 0; place < models.length; place++) {
    const listed = groupOf.get(models[place]!);
    const group = listed ?? models[place]!;
    let number = numbers.get(group);
    if (number === undefined) {
      numbers.set(group, (number = numbers.size));
      if (listed) first?.(place, listed);
    }
    groupAt[place] = group;
    groupNumberAt[place] = number;
  }
  return { groupAt, groupNumberAt, groupTotal: numbers.size };
}

/// A model's whole-class group's number by the model, for a match whose place is not the classes' list's.
const groupNumberByModel = new WeakMap<ChoiceClasses, Map<ModelChoice, number>>();
function groupNumberOf(known: ChoiceClasses, model: ModelChoice): number {
  let byModel = groupNumberByModel.get(known);
  if (!byModel) {
    byModel = new Map();
    for (let place = 0; place < known.models.length; place++)
      byModel.set(known.models[place]!, known.groupNumberAt[place]!);
    groupNumberByModel.set(known, byModel);
  }
  return byModel.get(model)!;
}

/// Each model's class by the model, for matches whose places are not the classes' list's (a caller that
/// lists the harness's models in another array): made once per classes, only then.
const classByModel = new WeakMap<ChoiceClasses, Map<ModelChoice, number>>();
function classOfModel(known: ChoiceClasses, model: ModelChoice): number {
  let byModel = classByModel.get(known);
  if (!byModel) {
    byModel = new Map();
    for (let place = 0; place < known.models.length; place++) byModel.set(known.models[place]!, known.classAt[place]!);
    classByModel.set(known, byModel);
  }
  return byModel.get(model) ?? -1;
}

/// One harness's matches as its groups: how many (`size`) on each key, and which, each once in the place
/// of its first match, only when the menu reads the harness's rows (cmux#74194: listing every match's
/// group took 1 ms of a key over 10,000 router models, for harnesses the menu never drew).
type MatchGroups = {
  size: number;
  list(): readonly ModelChoice[];
  /** Each listed group's number in the classes (`groupNumberAt`), when every one is a whole class's. */
  numbers(): Int32Array | undefined;
};

/// A class all of whose models matched reads its groups made once; the classes some matched are grouped
/// from those, in one pass as before (a class's groups are its own, variantClass). Without the classes, or
/// when two models share an id, the groups are listed at once, each once across harnesses (`seen`).
function matchGroups(
  run: MatchRun,
  known: ChoiceClasses | undefined,
  running: string | undefined,
  seen: Set<ModelChoice>,
): MatchGroups {
  const { rows, start, end } = run;
  const count = end - start;
  if (!known?.uniqueIds) {
    const matches = new Array<ModelChoice>(count);
    for (let at = 0; at < count; at++) matches[at] = rows[start + at]!.model;
    const listed: ModelChoice[] = [];
    const grouped = groupsOf(matches, running);
    for (const match of matches) {
      const group = grouped.get(match) ?? match;
      if (seen.has(group)) continue;
      seen.add(group);
      listed.push(group);
    }
    return { size: listed.length, list: () => listed, numbers: () => undefined };
  }
  // Each match's class, how many of each class matched, and the classes in the order first matched.
  const classes = new Int32Array(count);
  const hits = new Int32Array(known.sizes.length);
  const touched: number[] = [];
  const { models, classAt, sizes } = known;
  // Whether every match's class matched whole: a match of no class (-1) is grouped with the partial ones.
  let wholeOnly = true;
  for (let at = 0; at < count; at++) {
    const { model: match, at: place } = rows[start + at]!;
    const number = models[place] === match ? classAt[place]! : classOfModel(known, match);
    classes[at] = number;
    if (number < 0) {
      wholeOnly = false;
      continue;
    }
    if (hits[number] === 0) touched.push(number);
    hits[number]! += 1;
  }
  let size = 0;
  for (const number of touched)
    if (hits[number] === sizes[number]) size += known.groupCounts[number]!;
    else wholeOnly = false;
  // The matches of classes some matched (none matched whole), marked in `classes` as -1: read only when a
  // class matched in part (a router's classes are one model each, so its matches hold them whole).
  let partial: ModelChoice[] | undefined;
  for (let at = 0; !wholeOnly && at < count; at++) {
    const number = classes[at]!;
    if (number >= 0 && hits[number] === sizes[number]) continue;
    classes[at] = -1;
    (partial ??= []).push(rows[start + at]!.model);
  }
  // The classes some matched, grouped now: their groups are counted on each key. Fresh objects, as the
  // whole classes' are this harness's own: no other harness lists them.
  const partialGroups = partial ? groupsOf(partial, running) : undefined;
  if (partialGroups) size += new Set(partialGroups.values()).size;
  let listed: ModelChoice[] | undefined;
  // Each listed group's number, when every one is a whole class's.
  let numbers: Int32Array | undefined;
  // Whether the groups are listed in their numbers' order (the classes' list's), as a rank table breaks ties.
  let increasing = true;
  return {
    size,
    numbers() {
      this.list();
      return partial || !increasing ? undefined : numbers;
    },
    list() {
      if (listed) return listed;
      if (!partial) numbers = new Int32Array(Math.min(count, known.groupTotal));
      // A whole class's group by its match's place, marked by its number; a partial class's (fresh) groups
      // in a set of their own.
      const own = new Uint8Array(known.groupTotal);
      const partialOwn = new Set<ModelChoice>();
      const out: ModelChoice[] = [];
      for (let at = 0; at < count; at++) {
        const { model: match, at: place } = rows[start + at]!;
        if (classes[at] === -1) {
          const group = partialGroups!.get(match)!;
          if (partialOwn.has(group)) continue;
          partialOwn.add(group);
          out.push(group);
          continue;
        }
        const byPlace = models[place] === match;
        const number = byPlace ? known.groupNumberAt[place]! : groupNumberOf(known, match);
        if (own[number] === 1) continue;
        own[number] = 1;
        if (numbers) {
          if (out.length > 0 && numbers[out.length - 1]! > number) increasing = false;
          numbers[out.length] = number;
        }
        out.push(byPlace ? known.groupAt[place]! : known.wholeGroup.get(match)!);
      }
      return (listed = out);
    },
  };
}

/// One harness's matches: `rows[start..end)`, the search's own rows where the harness's are together (as a
/// catalog's are), else a list of its own. A key reads them in place: no array of matches and of places
/// made per harness (cmux#74194: 10,000 of each on a key over ten times Lawrence's router lists).
type MatchRun = { rows: readonly { model: ModelChoice; at: number }[]; start: number; end: number };

/// A search row by what it reads, its group and how it matched: a row another key listed the same way
/// is the same object, so a key builds rows only for the matches it lists anew.
const quickRowKept = new WeakMap<QuickRowReads, WeakMap<ModelChoice, Map<string, QuickModel>>>();

/// A query's sections, kept by its matches (the search index gives the same array for the same query) and
/// what the rows read: a deleted letter lists the same sections, and the rows they made, again.
const quickSectionsKept = new WeakMap<readonly unknown[], WeakMap<QuickRowReads, Map<string, QuickSearchSection[]>>>();

/// The compact menu's search for `found` (a search index's matches, in catalog order), one section per
/// harness: a model several providers serve is one row, at its best-ranked provider's; rows name their
/// harness when the menu has a rail, and carry the typed effort and fast mode ("gpt high fast") into the
/// pick. Each harness's stronger matches first, then a line's higher versions (modelRank.ts). Which
/// models a harness lists is read for every match (the menu counts them); their rows are made and
/// ordered only when the menu reads that harness's rows (QuickSearchSection): "o" matches about a
/// thousand of a router's models, and the menu draws a dozen.
export function quickSearchSections(
  found: readonly SearchRow<ModelChoice, HarnessChoice>[],
  typed: ParsedQuery,
  reads: QuickRowReads,
): QuickSearchSection[] {
  // The words the matches were found by: all of them, unless none fit and an effort still being
  // typed waited (ModelSearchIndex.find).
  const words =
    typed.typing && found[0] && !fitsQuery(found[0].model, found[0].entry.name, typed)
      ? settledWords(typed)
      : typed.words;
  const key = `${typed.effort ?? ""}\u0000${typed.fast ? 1 : 0}\u0000${words.join("\u0000")}`;
  let byReads = quickSectionsKept.get(found);
  if (!byReads) quickSectionsKept.set(found, (byReads = new WeakMap()));
  let byKey = byReads.get(reads);
  if (!byKey) byReads.set(reads, (byKey = new Map()));
  const known = byKey.get(key);
  if (known) return known;
  const { harness, model: running, harnessFixed, fastText, signInNoteFor, needsSetup } = reads;
  // Each harness's matches: they come in catalog order, a harness's together, so a match of the same
  // harness as the last one needs no lookup.
  // Each match's place in its harness's list too (SearchRow `at`): its class is read by place.
  const byEntry = new Map<HarnessChoice, MatchRun>();
  let lastEntry: HarnessChoice | undefined;
  let last: MatchRun | undefined;
  for (let at = 0; at < found.length; at++) {
    const row = found[at]!;
    if (row.entry !== lastEntry) {
      lastEntry = row.entry;
      last = byEntry.get(row.entry);
      if (!last) {
        byEntry.set(row.entry, (last = { rows: found, start: at, end: at + 1 }));
        continue;
      }
      // A harness met again: its matches become a list of their own.
      if (last.rows === found) last = { rows: found.slice(last.start, last.end), start: 0, end: last.end - last.start };
      byEntry.set(row.entry, last);
    }
    if (last!.rows === found) last!.end = at + 1;
    else {
      (last!.rows as { model: ModelChoice; at: number }[]).push(row);
      last!.end += 1;
    }
  }
  let kept = quickRowKept.get(reads);
  if (!kept) quickRowKept.set(reads, (kept = new WeakMap()));
  const rowsKept = kept;
  // What a row's hint reads: its provider, the typed effort and Fast, and the harness's sign-in note.
  const hintOf = (model: ModelChoice, effort: string | undefined, setup: string | undefined) =>
    [model.provider, effort, typed.fast ? fastText : undefined, setup].filter(Boolean).join(" · ");
  const searchRow = (entry: HarnessChoice, model: ModelChoice, setup: string | undefined, rank: number) => {
    const effort = modelEffort(model, typed.effort);
    const strength = matchStrength(model.name, words);
    // The harness too: a catalog may give two harnesses one model object.
    const rowKey = `${entry.id}\u0000${strength}\u0000${effort ?? ""}\u0000${typed.fast ? 1 : 0}`;
    let made = rowsKept.get(model);
    // Every model's rows are kept (a WeakMap: a group made for one key goes with it), so a key that lists
    // a model the same way gives the same row, and the menu's row for it does not draw again.
    if (!made) rowsKept.set(model, (made = new Map()));
    const listed = made.get(rowKey);
    if (listed) return listed;
    // The menu heads each harness's matches with its name; one a pick signs in first says so.
    const hint = hintOf(model, effort, setup);
    const row: QuickModel = {
      ...quickRow(entry.id, model),
      ...(!harnessFixed ? { harness: entry.name } : {}),
      ...(hint ? { hint } : {}),
      ...(rank > 0 ? { rank } : {}),
      ...(setup ? { setupNote: setup } : {}),
      ...(effort ? { effort } : {}),
      ...(typed.fast ? { fast: true } : {}),
      match: strength,
    };
    made.set(rowKey, row);
    return row;
  };
  const seen = new Set<ModelChoice>();
  const sections: QuickSearchSection[] = [];
  for (const [entry, run] of byEntry) {
    const known = reads.classes?.get(entry);
    const groups = matchGroups(run, known, entry.ids.includes(harness ?? "") ? running : undefined, seen);
    if (groups.size === 0) continue;
    const setup = signInNoteFor(entry);
    // Harnesses set up here first, then those a pick signs in first.
    const rank = needsSetup(entry) ? 1 : 0;
    // The models in the menu's order (modelRank.ts: stronger matches first, a line's higher versions
    // first), ordered on the first read; a row is made only when read (cmux#74194: making and ordering
    // the rows of a router's 4,000 matches took 3 ms of a key that draws a dozen).
    let ordered: readonly ModelChoice[] | undefined;
    // A harness whose matches are all whole groups orders them from its classes' rank table: a few passes
    // over arrays (cmux#74194: each key read the version key, strength and line of a router's 4,000
    // matches from maps).
    const order = () => {
      if (ordered) return ordered;
      const list = groups.list();
      const numbers = known && groups.numbers();
      return (ordered =
        known && numbers
          ? newestFirstRanked(list, numbers, known.ranks, words)
          : newestFirst(list, choiceName, (model) => matchStrength(model.name, words)));
    };
    const made: (QuickModel | undefined)[] = [];
    // The rows made, by index: a window reads where they are without asking each of thousands (ListWindow).
    const madeAt: number[] = [];
    let madeSorted = true;
    const row = (index: number) => {
      const listed = made[index];
      if (listed) return listed;
      if (madeAt.length > 0 && madeAt[madeAt.length - 1]! > index) madeSorted = false;
      madeAt.push(index);
      return (made[index] = searchRow(entry, order()[index]!, setup, rank));
    };
    let all: readonly QuickModel[] | undefined;
    // Rows that read the same (twinRows: name, harness and hint), told from the models: the harness is
    // the section's, and the hint is read without making the row. Only models that share a name can,
    // so a hint is read only for those (cmux#74194: a hint each for a router's 1,350 matches of "op").
    let twins: Set<ModelChoice> | undefined;
    // Only names two of the harness's models give can repeat (ChoiceClasses `sharedNames`): a router's own
    // names are its ids, each once (cmux#74194: a drawn row's twin read every match's name).
    const shared = known?.sharedNames;
    const twinsOf = () => {
      if (twins) return twins;
      twins = new Set();
      if (shared?.size === 0) return twins;
      const byName = new Map<string, ModelChoice | ModelChoice[]>();
      for (const model of groups.list()) {
        if (shared && !shared.has(model.name)) continue;
        const other = byName.get(model.name);
        if (other === undefined) byName.set(model.name, model);
        else if (Array.isArray(other)) other.push(model);
        else byName.set(model.name, [other, model]);
      }
      for (const named of byName.values()) {
        if (!Array.isArray(named)) continue;
        const first = new Map<string, ModelChoice>();
        for (const model of named) {
          const hint = hintOf(model, modelEffort(model, typed.effort), setup);
          const other = first.get(hint);
          if (other) twins.add(other).add(model);
          else first.set(hint, model);
        }
      }
      return twins;
    };
    sections.push({
      family: entry.id,
      harness: harnessFixed ? entry.id : entry.name,
      ...(rank > 0 ? { rank } : {}),
      ...(setup ? { setupNote: setup } : {}),
      size: groups.size,
      // Read only for a tab of several harnesses (searchSectionGroups): it lists the groups.
      get ids() {
        return groups.list().map((model) => model.id);
      },
      ...(known?.uniqueIds ? { uniqueIds: true } : {}),
      rows: () => (all ??= order().map((_, index) => row(index))),
      row,
      made: (index) => made[index],
      holds: (test) => groups.list().some(test),
      madeIndices: () => {
        if (!madeSorted) {
          madeAt.sort((a, b) => a - b);
          madeSorted = true;
        }
        return madeAt;
      },
      twin: (index) => {
        const model = order()[index]!;
        return (!shared || shared.has(model.name)) && twinsOf().has(model);
      },
    });
  }
  byKey.set(key, sections);
  return sections;
}

/// Every row of a query's sections, made (QuickMenu `search.find`: the compact list menu, a typed command).
const quickRowsKept = new WeakMap<readonly QuickSearchSection[], QuickModel[]>();
export function quickSearchRows(
  found: readonly SearchRow<ModelChoice, HarnessChoice>[],
  typed: ParsedQuery,
  reads: QuickRowReads,
): QuickModel[] {
  const sections = quickSearchSections(found, typed, reads);
  let rows = quickRowsKept.get(sections);
  if (!rows) quickRowsKept.set(sections, (rows = sections.flatMap((section) => section.rows())));
  return rows;
}

/// A model as a row of compact-menu tab `family`, with its providers' rows if several.
export function quickRow(family: string, model: ModelChoice): QuickModel {
  // Each field set only when it holds, in this order (cmux#74194: an empty object made for each field
  // a row lacks was most of what the menu's open made for a router's thousands of rows).
  const row: QuickModel = { id: model.id, name: model.name, family };
  if ((model.efforts?.length ?? 0) > 0 || (model.effortsDeclared !== false && model.efforts !== undefined))
    row.efforts = model.efforts;
  if (model.unavailable || model.defaultChoice) row.disabled = true;
  if (model.defaultEffort) row.defaultEffort = model.defaultEffort;
  if (model.fast) row.canFast = true;
  if (model.tag) row.tag = model.tag;
  if (model.provider) row.provider = model.provider;
  if (model.offers)
    row.offers = model.offers.map((offer) => ({ ...quickRow(family, offer), provider: offer.provider }));
  return row;
}
