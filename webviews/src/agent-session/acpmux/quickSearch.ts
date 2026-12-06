// The compact model menu's search over a catalog of any size (a router's thousands of models): the
// matches of a query (ModelSearchIndex), one section per harness, a model several providers serve
// grouped into one row. Moved out of ModelPicker.tsx so its cost per key is tested on its own.
import { matchStrength, newestFirst, readName } from "./modelRank";
import { fitsQuery, modelEffort, settledWords, type ParsedQuery } from "./modelQuery";
import { groupName, groupVariants, variantClass } from "./modelVariants";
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
  return groupVariants(choices, model).map(({ model: grouped, name, tag, offers }): ModelChoice => {
    const choice = grouped.unavailable ? (offers.find((offer) => !offer.model.unavailable)?.model ?? grouped) : grouped;
    const provider = offers.find((offer) => offer.model === choice)?.provider;
    return {
      ...choice,
      name,
      ...(tag ? { tag } : {}),
      ...(provider ? { provider } : {}),
      ...(offers.length > 1 ? { offers: offers.map((offer) => ({ ...offer.model, provider: offer.provider })) } : {}),
    };
  });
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
  return membersOf(models, groupChoices(models, running));
}

function membersOf(models: readonly ModelChoice[], groups: readonly ModelChoice[]): Map<ModelChoice, ModelChoice> {
  const byId = new Map(models.map((model) => [model.id, model]));
  const groupOf = new Map<ModelChoice, ModelChoice>();
  for (const group of groups) for (const member of group.offers ?? [group]) groupOf.set(byId.get(member.id)!, group);
  return groupOf;
}

/// A harness's models as their groups (groupChoices) and each model's group: the menu's tab lists the groups,
/// and its search's classes (choiceClasses) are those same groups, as a list's groups are its classes' own
/// (cmux#74194: the tab and the classes each grouped a router's thousands of models).
export type GroupedChoices = { groups: readonly ModelChoice[]; groupOf: ReadonlyMap<ModelChoice, ModelChoice> };
export function groupedChoices(models: readonly ModelChoice[], running: string | undefined): GroupedChoices {
  const groups = groupChoices(models, running);
  return { groups, groupOf: membersOf(models, groups) };
}

/// A harness's models by the class grouping can join them in (variantClass), in the harness's order,
/// each class grouped once with the running model: a search whose matches hold all of a class (each
/// key of "opus" holds most) reuses its groups instead of grouping every match again. Classes are
/// numbered, so a key counts each class's matches in a typed array (cmux#74194: a Map of string keys and
/// an array per class, made again on each key, took 2 ms of a key over 10,000 router models).
export type ChoiceClasses = {
  /** Each model's class number. */
  classOf: ReadonlyMap<ModelChoice, number>;
  /** Each class's size, by number. */
  sizes: Int32Array;
  /** Each model's group within its whole class. */
  wholeGroup: ReadonlyMap<ModelChoice, ModelChoice>;
  /** How many groups each class makes, by number. */
  groupCounts: Int32Array;
  /** No two of the harness's models share an id, so no two of its groups do (searchSectionGroups). */
  uniqueIds: boolean;
  /** The names two or more of the harness's models give a group (modelVariants.ts `groupName`): only a row
   * of one of these can read as another row (a twin), so a drawn row of any other name reads no other. */
  sharedNames: ReadonlySet<string>;
};

export function choiceClasses(
  models: readonly ModelChoice[],
  running: string | undefined,
  grouped?: GroupedChoices,
): ChoiceClasses {
  const numbers = new Map<string, number>();
  const classOf = new Map<ModelChoice, number>();
  const counts: number[] = [];
  for (const model of models) {
    const key = variantClass(model);
    let at = numbers.get(key);
    if (at === undefined) {
      at = counts.length;
      numbers.set(key, at);
      counts.push(0);
    }
    classOf.set(model, at);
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
  if (grouped) {
    // The list's own groups: each is one class's, counted once, in the class of its first model.
    const counted = new Set<ModelChoice>();
    for (const model of models) {
      const group = grouped.groupOf.get(model);
      if (!group || counted.has(group)) continue;
      counted.add(group);
      groupCounts[classOf.get(model)!]! += 1;
      readName(group.name);
    }
    const uniqueIds = new Set(models.map((model) => model.id)).size === models.length;
    return { classOf, sizes, wholeGroup: grouped.groupOf, groupCounts, uniqueIds, sharedNames };
  }
  // Each class grouped on its own: its members in the list's order.
  const members = counts.map((): ModelChoice[] => []);
  for (const model of models) members[classOf.get(model)!]!.push(model);
  const wholeGroup = new Map<ModelChoice, ModelChoice>();
  members.forEach((list, at) => {
    const groupOf = groupsOf(list, running);
    for (const [model, group] of groupOf) wholeGroup.set(model, group);
    const groups = new Set(groupOf.values());
    groupCounts[at] = groups.size;
    // Their names' rank keys, read now (menu open), not on the key that first orders them.
    for (const group of groups) readName(group.name);
  });
  const uniqueIds = new Set(models.map((model) => model.id)).size === models.length;
  return { classOf, sizes, wholeGroup, groupCounts, uniqueIds, sharedNames };
}

/// One harness's matches as its groups: how many (`size`) on each key, and which, each once in the place
/// of its first match, only when the menu reads the harness's rows (cmux#74194: listing every match's
/// group took 1 ms of a key over 10,000 router models, for harnesses the menu never drew).
type MatchGroups = { size: number; list(): readonly ModelChoice[] };

/// A class all of whose models matched reads its groups made once; the classes some matched are grouped
/// from those, in one pass as before (a class's groups are its own, variantClass). Without the classes, or
/// when two models share an id, the groups are listed at once, each once across harnesses (`seen`).
function matchGroups(
  matches: readonly ModelChoice[],
  known: ChoiceClasses | undefined,
  running: string | undefined,
  seen: Set<ModelChoice>,
): MatchGroups {
  if (!known?.uniqueIds) {
    const listed: ModelChoice[] = [];
    const grouped = groupsOf(matches, running);
    for (const match of matches) {
      const group = grouped.get(match) ?? match;
      if (seen.has(group)) continue;
      seen.add(group);
      listed.push(group);
    }
    return { size: listed.length, list: () => listed };
  }
  // Each match's class, how many of each class matched, and the classes in the order first matched.
  const classes = new Int32Array(matches.length);
  const hits = new Int32Array(known.sizes.length);
  const touched: number[] = [];
  matches.forEach((match, at) => {
    const number = known.classOf.get(match) ?? -1;
    classes[at] = number;
    if (number < 0) return;
    if (hits[number] === 0) touched.push(number);
    hits[number]! += 1;
  });
  const whole = (at: number) => classes[at]! >= 0 && hits[classes[at]!] === known.sizes[classes[at]!];
  let size = 0;
  for (const number of touched) if (hits[number] === known.sizes[number]) size += known.groupCounts[number]!;
  let partial: ModelChoice[] | undefined;
  matches.forEach((match, at) => {
    if (!whole(at)) (partial ??= []).push(match);
  });
  // The classes some matched, grouped now: their groups are counted on each key. Fresh objects, as the
  // whole classes' are this harness's own: no other harness lists them.
  const partialGroups = partial ? groupsOf(partial, running) : undefined;
  if (partialGroups) size += new Set(partialGroups.values()).size;
  let listed: ModelChoice[] | undefined;
  return {
    size,
    list() {
      if (listed) return listed;
      const own = new Set<ModelChoice>();
      listed = [];
      matches.forEach((match, at) => {
        const group = whole(at) ? known.wholeGroup.get(match)! : partialGroups!.get(match)!;
        if (own.has(group)) return;
        own.add(group);
        listed!.push(group);
      });
      return listed;
    },
  };
}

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
  const byEntry = new Map<HarnessChoice, ModelChoice[]>();
  let lastEntry: HarnessChoice | undefined;
  let lastMatches: ModelChoice[] = [];
  for (const { model, entry } of found) {
    if (entry !== lastEntry) {
      lastEntry = entry;
      const matches = byEntry.get(entry);
      if (matches) lastMatches = matches;
      else byEntry.set(entry, (lastMatches = []));
    }
    lastMatches.push(model);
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
  for (const [entry, matches] of byEntry) {
    const known = reads.classes?.get(entry);
    const groups = matchGroups(matches, known, entry.ids.includes(harness ?? "") ? running : undefined, seen);
    if (groups.size === 0) continue;
    const setup = signInNoteFor(entry);
    // Harnesses set up here first, then those a pick signs in first.
    const rank = needsSetup(entry) ? 1 : 0;
    // The models in the menu's order (modelRank.ts: stronger matches first, a line's higher versions
    // first), ordered on the first read; a row is made only when read (cmux#74194: making and ordering
    // the rows of a router's 4,000 matches took 3 ms of a key that draws a dozen).
    let ordered: readonly ModelChoice[] | undefined;
    const order = () =>
      (ordered ??= newestFirst(groups.list(), choiceName, (model) => matchStrength(model.name, words)));
    const made: (QuickModel | undefined)[] = [];
    const row = (index: number) => (made[index] ??= searchRow(entry, order()[index]!, setup, rank));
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
  return {
    id: model.id,
    name: model.name,
    family,
    ...((model.efforts?.length ?? 0) > 0 || (model.effortsDeclared !== false && model.efforts !== undefined)
      ? { efforts: model.efforts }
      : {}),
    ...(model.unavailable || model.defaultChoice ? { disabled: true } : {}),
    ...(model.defaultEffort ? { defaultEffort: model.defaultEffort } : {}),
    ...(model.fast ? { canFast: true } : {}),
    ...(model.tag ? { tag: model.tag } : {}),
    ...(model.provider ? { provider: model.provider } : {}),
    ...(model.offers
      ? {
          offers: model.offers.map((offer) => ({
            ...quickRow(family, offer),
            provider: offer.provider,
          })),
        }
      : {}),
  };
}
