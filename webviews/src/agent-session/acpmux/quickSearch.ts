// The compact model menu's search over a catalog of any size (a router's thousands of models): the
// matches of a query (ModelSearchIndex), one section per harness, a model several providers serve
// grouped into one row. Moved out of ModelPicker.tsx so its cost per key is tested on its own.
import { matchStrength, newestFirst } from "./modelRank";
import { fitsQuery, modelEffort, settledWords, type ParsedQuery } from "./modelQuery";
import { groupVariants, variantClass } from "./modelVariants";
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
  const byId = new Map(models.map((model) => [model.id, model]));
  const groupOf = new Map<ModelChoice, ModelChoice>();
  for (const group of groupChoices(models, running))
    for (const member of group.offers ?? [group]) groupOf.set(byId.get(member.id)!, group);
  return groupOf;
}

/// A harness's models by the class grouping can join them in (variantClass), in the harness's order,
/// each class grouped once with the running model: a search whose matches hold all of a class (each
/// key of "opus" holds most) reuses its groups instead of grouping every match again.
export type ChoiceClasses = {
  classOf: ReadonlyMap<ModelChoice, string>;
  classes: ReadonlyMap<string, { members: readonly ModelChoice[]; groupOf: ReadonlyMap<ModelChoice, ModelChoice> }>;
};

export function choiceClasses(models: readonly ModelChoice[], running: string | undefined): ChoiceClasses {
  const classOf = new Map<ModelChoice, string>();
  const members = new Map<string, ModelChoice[]>();
  for (const model of models) {
    const key = variantClass(model);
    classOf.set(model, key);
    const list = members.get(key);
    if (list) list.push(model);
    else members.set(key, [model]);
  }
  const classes = new Map<
    string,
    { members: readonly ModelChoice[]; groupOf: ReadonlyMap<ModelChoice, ModelChoice> }
  >();
  for (const [key, list] of members) {
    classes.set(key, { members: list, groupOf: groupsOf(list, running) });
  }
  return { classOf, classes };
}

/// The group of each of one harness's matches (in the harness's order): a class all of whose models
/// matched reads its groups made once; the classes some matched are grouped from those, in one pass as
/// before (a class's groups are its own, variantClass).
function matchGroups(
  matches: readonly ModelChoice[],
  known: ChoiceClasses | undefined,
  running: string | undefined,
  groupOf: Map<ModelChoice, ModelChoice>,
) {
  if (!known) {
    for (const [model, group] of groupsOf(matches, running)) groupOf.set(model, group);
    return;
  }
  const buckets = new Map<string, ModelChoice[]>();
  for (const match of matches) {
    const key = known.classOf.get(match) ?? variantClass(match);
    const bucket = buckets.get(key);
    if (bucket) bucket.push(match);
    else buckets.set(key, [match]);
  }
  const partial = new Set<string>();
  for (const [key, bucket] of buckets) {
    const whole = known.classes.get(key);
    if (whole && whole.members.length === bucket.length && bucket.every((model, at) => model === whole.members[at]))
      for (const model of bucket) groupOf.set(model, whole.groupOf.get(model)!);
    else partial.add(key);
  }
  if (partial.size === 0) return;
  const rest = matches.filter((match) => partial.has(known.classOf.get(match) ?? variantClass(match)));
  for (const [model, group] of groupsOf(rest, running)) groupOf.set(model, group);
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
  // One pass: each harness's matches, then their groups.
  const byEntry = new Map<HarnessChoice, ModelChoice[]>();
  for (const { model, entry } of found) {
    const matches = byEntry.get(entry);
    if (matches) matches.push(model);
    else byEntry.set(entry, [model]);
  }
  const groupOf = new Map<ModelChoice, ModelChoice>();
  for (const [entry, matches] of byEntry)
    matchGroups(matches, reads.classes?.get(entry), entry.ids.includes(harness ?? "") ? running : undefined, groupOf);
  let kept = quickRowKept.get(reads);
  if (!kept) quickRowKept.set(reads, (kept = new WeakMap()));
  const rowsKept = kept;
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
    const hint = [model.provider, effort, typed.fast ? fastText : undefined, setup].filter(Boolean).join(" · ");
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
    const models: ModelChoice[] = [];
    for (const match of matches) {
      const model = groupOf.get(match) ?? match;
      if (seen.has(model)) continue;
      seen.add(model);
      models.push(model);
    }
    if (models.length === 0) continue;
    const setup = signInNoteFor(entry);
    // Harnesses set up here first, then those a pick signs in first.
    const rank = needsSetup(entry) ? 1 : 0;
    let made: readonly QuickModel[] | undefined;
    sections.push({
      family: entry.id,
      harness: harnessFixed ? entry.id : entry.name,
      ...(rank > 0 ? { rank } : {}),
      ...(setup ? { setupNote: setup } : {}),
      ids: models.map((model) => model.id),
      rows: () => {
        if (!made)
          made = newestFirst(
            models.map((model) => searchRow(entry, model, setup, rank)),
            choiceName,
            (row) => row.match ?? 0,
          );
        return made;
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
