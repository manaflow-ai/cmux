// The model picker's order (cx-jqkx): the agent's default, then each family's newest models, then
// every older version, newest first. The picker shows the first two sections and folds the older
// versions under one More models row, so a new release is always in view.
import { isDefaultChoice } from "./defaultChoice";
import { classify } from "./modelTaxonomy";
import { olderInMenu } from "./relevantModels";

/** `family` is the catalog's ("Opus", "Sol"); without one the name and id decide it. */
export type SectionModel = { id: string; name: string; family?: string };

/** A model a curated list can name: by its id, or by the catalog release an alias row stands for. */
export type CuratedModel = { id: string; name: string; release?: string; family?: string };

/** The version a model's name states before any " · " detail ("Opus 5.5 · 1M context" is [5, 5]);
 *  none for "Opus", "Opus · 1M context" or "Opus plan". */
const VERSION_RE = /\d+(?:\.\d+)*/;
const EMPTY_VERSION: number[] = [];

function versionOf(model: SectionModel): number[] {
  const sep = model.name.indexOf(" · ");
  const head = sep >= 0 ? model.name.slice(0, sep) : model.name;
  const match = VERSION_RE.exec(head);
  if (!match) return EMPTY_VERSION;
  const raw = match[0];
  if (!raw.includes(".")) return [Number(raw)];
  const parts = raw.split(".");
  const nums: number[] = [];
  for (let i = 0; i < parts.length; i += 1) nums.push(Number(parts[i]));
  return nums;
}

function compare(a: number[], b: number[]): number {
  for (let index = 0; index < Math.max(a.length, b.length); index += 1) {
    const difference = (a[index] ?? -1) - (b[index] ?? -1);
    if (difference !== 0) return difference;
  }
  return 0;
}

/**
 * Splits a harness's models into `latest` (the defaults, then every model of its family's newest
 * version or with no version, in list order) and `older` (the rest, newest first, then list order).
 */
export function modelSections<T extends SectionModel>(
  models: readonly T[],
  harnessName: string,
): { latest: T[]; older: T[] } {
  const seen = new Set<string>();
  const entries: { model: T; order: number; family: string; version: number[]; isDefault: boolean }[] = [];
  const newest = new Map<string, number[]>();
  for (let i = 0; i < models.length; i += 1) {
    const model = models[i]!;
    if (seen.has(model.id)) continue;
    seen.add(model.id);
    const family = (model.family ?? classify(model, harnessName).family).toLowerCase();
    const version = versionOf(model);
    const isDefault = isDefaultChoice(model);
    entries.push({ model, order: entries.length, family, version, isDefault });
    if (!isDefault && version.length > 0) {
      const best = newest.get(family);
      if (!best || compare(version, best) > 0) newest.set(family, version);
    }
  }
  const latest: T[] = [];
  const latestRest: T[] = [];
  const olderEntries: (typeof entries)[number][] = [];
  for (let i = 0; i < entries.length; i += 1) {
    const entry = entries[i]!;
    if (entry.isDefault) {
      latest.push(entry.model);
    } else if (entry.version.length === 0 || compare(entry.version, newest.get(entry.family) ?? EMPTY_VERSION) === 0) {
      latestRest.push(entry.model);
    } else {
      olderEntries.push(entry);
    }
  }
  for (let i = 0; i < latestRest.length; i += 1) latest.push(latestRest[i]!);
  olderEntries.sort((a, b) => compare(b.version, a.version) || a.order - b.order);
  const older: T[] = [];
  for (let i = 0; i < olderEntries.length; i += 1) older.push(olderEntries[i]!.model);
  return { latest, older };
}

/// With a curated list (topModels/): its models first, in its order, each followed by its variants
/// ("Fable 5.1 · 1M context"), less the older versions of a line it also lists at a newer one
/// (`olderInMenu`), and every other model under More models, newest family first, then
/// older ones. Without one, or when the harness offers none of it, the catalog's newest family stays
/// first. The composer's model picker and Retry's model menu both order models this way.
export function curatedSections<T extends CuratedModel>(
  sections: { latest: T[]; older: T[] },
  top: readonly string[] | undefined,
): { latest: T[]; older: T[] } {
  if (!top) return sections;
  const all = [...sections.latest, ...sections.older];
  if (all.length === 0 || top.length === 0) return sections;

  const byIdOrRelease = new Map<string, T>();
  const byBracketPrefix = new Map<string, number[]>();
  const byDotPrefix = new Map<string, number[]>();
  for (let i = 0; i < all.length; i += 1) {
    const choice = all[i]!;
    if (!byIdOrRelease.has(choice.id)) byIdOrRelease.set(choice.id, choice);
    if (choice.release !== undefined && !byIdOrRelease.has(choice.release)) byIdOrRelease.set(choice.release, choice);
    for (let pos = choice.id.indexOf("["); pos >= 0; pos = choice.id.indexOf("[", pos + 1)) {
      const prefix = choice.id.slice(0, pos);
      const list = byBracketPrefix.get(prefix);
      if (list) list.push(i);
      else byBracketPrefix.set(prefix, [i]);
    }
    for (let pos = choice.name.indexOf(" · "); pos >= 0; pos = choice.name.indexOf(" · ", pos + 3)) {
      const prefix = choice.name.slice(0, pos);
      const list = byDotPrefix.get(prefix);
      if (list) list.push(i);
      else byDotPrefix.set(prefix, [i]);
    }
  }

  const latest: T[] = [];
  const latestSet = new Set<T>();
  const add = (choice: T) => {
    if (!latestSet.has(choice)) {
      latestSet.add(choice);
      latest.push(choice);
    }
  };
  for (const id of top) {
    const model = byIdOrRelease.get(id);
    if (!model) continue;
    add(model);
    const a = byBracketPrefix.get(id);
    const b = byDotPrefix.get(model.name);
    if (a && b) {
      let ia = 0;
      let ib = 0;
      while (ia < a.length || ib < b.length) {
        let idx: number;
        if (ib >= b.length || (ia < a.length && a[ia]! < b[ib]!)) {
          idx = a[ia++]!;
        } else if (ia >= a.length || b[ib]! < a[ia]!) {
          idx = b[ib++]!;
        } else {
          idx = a[ia++]!;
          ib += 1;
        }
        const choice = all[idx]!;
        if (choice !== model) add(choice);
      }
    } else if (a || b) {
      const list = (a ?? b)!;
      for (let i = 0; i < list.length; i += 1) {
        const choice = all[list[i]!]!;
        if (choice !== model) add(choice);
      }
    }
  }
  if (latest.length === 0) return sections;
  // A live menu that names older versions too (Claude Code through a gateway lists Opus 4.8 beside
  // Opus 5.5) keeps each line's newest on top; the rest fold under More models.
  const folded = olderInMenu(latest);
  let shown: T[];
  let shownSet: Set<T>;
  if (folded.size === 0) {
    shown = latest;
    shownSet = latestSet;
  } else {
    shown = [];
    shownSet = new Set<T>();
    for (let i = 0; i < latest.length; i += 1) {
      const choice = latest[i]!;
      if (!folded.has(choice)) {
        shown.push(choice);
        shownSet.add(choice);
      }
    }
  }
  const older: T[] = [];
  for (let i = 0; i < all.length; i += 1) {
    const choice = all[i]!;
    if (!shownSet.has(choice)) older.push(choice);
  }
  return { latest: shown, older };
}
