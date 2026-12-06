// The harness owns its default menu: which lines it lists, and in which order. Within one line the
// bigger version goes first and takes the place the menu gave the line (Lawrence 2026-12-03: "put
// bigger numbers first since usually we want models with bigger numbers"; Claude Code's menu named
// Fable 5.1 where he wants 5.2), modelRank.ts `newestFirstInPlaces`. Only a harness without a menu
// report falls back to its newest available model per family. Provider duplicates have already been
// grouped. Current/recent selections never promote rows.
import currentFamilies from "../../../../web/data/model-catalog/current-families.json";
import { isDefaultChoice } from "./defaultChoice";
import { newestFirstInPlaces } from "./modelRank";

type Model = {
  id: string;
  name: string;
  family?: string;
  release?: string;
  unavailable?: string;
  offers?: readonly { id: string; release?: string; unavailable?: string }[];
};

/** Unknown family names stay data: remove version tokens, not a maintained list of model names. Read
 *  for each of a router's thousands of models as its tab opens: the id's last two parts are read in
 *  place, and a declared family is not inferred too (cmux#74194: an array and an inferred name for
 *  each model were garbage that outlived the young generation's collections). */
function familyKey(model: Model): string {
  const source = model.release ?? model.id;
  const slash = source.lastIndexOf("/");
  const vendor = slash < 0 ? "" : source.slice(source.lastIndexOf("/", slash - 1) + 1, slash);
  const family = model.family ?? inferredFamily(slash < 0 ? source : source.slice(slash + 1));
  return `${vendor}\u0000${family}`.toLowerCase();
}

/** The family an id's last part names without its versions ("claude-opus-4-5" is "claude-opus"). */
const inferredFamily = (last: string) =>
  last
    .replace(/\[[^\]]*\]/g, "")
    .replace(/(?:^|[-_])v?\d+(?:[.-]\d+)*(?=[-_]|$)/gi, "-")
    .replace(/\d+(?:\.\d+)*/g, "")
    .replace(/[-_]+/g, "-")
    .replace(/^-|-$/g, "");

// This orders known families, never limits their number or pins a reported family's version.
const familyOrder = new Map(
  Object.values(currentFamilies)
    .flat()
    .flatMap((model, index): [string, number][] => [
      [familyKey(model), index],
      [familyKey({ ...model, family: undefined }), index],
    ]),
);

/** A model's version numbers: the first dotted number of its name before any " · " detail ("5.10" of
 *  "Opus 5.10 · 1M"), else every number of its release or id. Read in place, one array a model. */
function version(model: Model): number[] {
  const named = nameVersion(model.name);
  if (named) return named;
  const source = model.release ?? model.id;
  const numbers: number[] = [];
  for (let at = 0; at < source.length;) {
    if (!digitAt(source, at)) {
      at += 1;
      continue;
    }
    const start = at;
    while (at < source.length && digitAt(source, at)) at++;
    numbers.push(numberIn(source, start, at));
  }
  return numbers;
}

/** The first dotted number of a name before any " · " detail ("5.10" of "Opus 5.10 · 1M" is [5, 10]), as
 *  the pattern digits-then-dot-digits finds it; undefined for a name without one. Read in place: no part
 *  of the name is made. */
export function nameVersion(name: string): number[] | undefined {
  const cut = name.indexOf(" · ");
  const end = cut < 0 ? name.length : cut;
  for (let at = 0; at < end; at++) {
    if (!digitAt(name, at)) continue;
    const numbers: number[] = [];
    for (;;) {
      const start = at;
      while (at < end && digitAt(name, at)) at++;
      numbers.push(numberIn(name, start, at));
      if (at + 1 < end && name.charCodeAt(at) === 46 && digitAt(name, at + 1)) at += 1;
      else return numbers;
    }
  }
  return undefined;
}
const digitAt = (text: string, at: number) => {
  const code = text.charCodeAt(at);
  return code >= 48 && code <= 57;
};
/** The number the digits `text[start, end)` write, as `Number` reads them. */
function numberIn(text: string, start: number, end: number): number {
  // Up to 15 digits are exact either way; longer ones round as Number rounds them.
  if (end - start > 15) return Number(text.slice(start, end));
  let value = 0;
  for (let at = start; at < end; at++) value = value * 10 + (text.charCodeAt(at) - 48);
  return value;
}

/** `a` (version `left`) is newer than `b` (version `right`). */
function newer(a: Model, left: readonly number[], b: Model, right: readonly number[]): boolean {
  for (let index = 0; index < Math.max(left.length, right.length); index++) {
    const difference = (left[index] ?? 0) - (right[index] ?? 0);
    if (difference) return difference > 0;
  }
  // A context/mode variant belongs under More models when the ordinary model is also present.
  const variant = (model: Model) => model.id.includes("[") || model.name.includes(" · ");
  return variant(b) && !variant(a);
}

/** `a` is a strictly older version than `b`. A variant of the same version is not, nor is a model
 *  whose name and id carry no version (a bare alias). A snapshot date is no version part, so
 *  `claude-opus-4-5` is not older than its dated snapshot `claude-opus-4-5-20251101`. */
function olderVersion(a: Model, b: Model): boolean {
  const release = (model: Model) => version(model).filter((part) => part < 100_000);
  const left = release(a);
  const right = release(b);
  if (left.length === 0 || right.length === 0) return false;
  for (let index = 0; index < Math.max(left.length, right.length); index++) {
    const difference = (left[index] ?? 0) - (right[index] ?? 0);
    if (difference) return difference < 0;
  }
  return false;
}

/** One product line: the declared family and the version-stripped id together, so a harness whose
 *  families are whole vendors ("OpenAI", "Google") never folds one product line under another. */
const lineKey = (model: Model) => `${familyKey(model)}\u0000${familyKey({ ...model, family: undefined })}`;

/**
 * The models of `menu` that an entry of the same product line outdates: a menu model of a declared
 * catalog family whose line the same menu also lists at a newer version folds, so every tab shows
 * its lines' current versions. A release the catalog has not seen yet (claude-fable-5-2 the day it
 * ships) has no family; it takes the one its id's line already has in this menu, so it leads that
 * line at once. Context variants of one version stay, inferred families never fold, and the chat's
 * running model keeps its row: folding never hides the live choice.
 */
export function olderInMenu<T extends Model>(menu: Iterable<T>, running?: string): Set<T> {
  const models = [...menu];
  const isRunning = (model: T) =>
    !!running && (model.offers ?? [model]).some((offer) => offer.id === running || offer.release === running);
  const inferred = (model: T) => familyKey({ ...model, family: undefined });
  const lines = new Map<string, string>();
  for (const model of models) if (model.family) lines.set(inferred(model), model.family);
  const line = (model: T) => {
    const family = model.family ?? lines.get(inferred(model));
    return family ? lineKey({ ...model, family }) : undefined;
  };
  const newest = new Map<string, T>();
  for (const model of models) {
    const key = line(model);
    if (!key) continue;
    const previous = newest.get(key);
    if (!previous || olderVersion(previous, model)) newest.set(key, model);
  }
  return new Set(
    models.filter((model) => {
      const key = line(model);
      const lead = key ? newest.get(key) : undefined;
      return !!lead && olderVersion(model, lead) && !isRunning(model);
    }),
  );
}

export function relevantModelSections<T extends Model>(
  models: readonly T[],
  top: readonly string[] | undefined,
  running?: string,
): { shown: T[]; more: T[] } {
  // Read for every model of a tab, a router's thousands: no array made per model (cmux#74194).
  const available = (model: T) =>
    model.offers ? model.offers.some((offer) => !offer.unavailable) : !model.unavailable;
  const chosen = new Set<T>();
  if (top !== undefined) {
    for (const id of top) {
      const model = models.find((candidate) =>
        (candidate.offers ?? [candidate]).some((offer) => offer.id === id || offer.release === id),
      );
      if (model && available(model)) chosen.add(model);
    }
    // A harness that reports its whole live list (Codex: every GPT generation, Claude Code through
    // a gateway) would otherwise list its tab flat (https://github.com/manaflow-ai/cmux/issues/29915).
    for (const model of olderInMenu(chosen, running)) chosen.delete(model);
  } else {
    // Each model's version read once, not again for each comparison (cmux#74194: a router's thousands).
    // Each family's place read once, as it is first seen, not twice per comparison.
    const families = new Map<string, { model: T; version: readonly number[]; place: number }>();
    for (const model of models) {
      if (!available(model)) continue;
      const key = familyKey(model);
      const previous = families.get(key);
      const own = version(model);
      if (!previous) families.set(key, { model, version: own, place: familyOrder.get(key) ?? Infinity });
      else if (newer(model, own, previous.model, previous.version)) {
        previous.model = model;
        previous.version = own;
      }
    }
    const ordered = [...families.values()];
    ordered.sort((a, b) => a.place - b.place);
    for (const { model } of ordered) chosen.add(model);
  }
  const isRunning = (model: T) =>
    !!running &&
    (model.offers
      ? model.offers.some((offer) => offer.id === running || offer.release === running)
      : model.id === running || model.release === running);
  return newestFirstInPlaces(
    [...chosen],
    models.filter((model) => !chosen.has(model)),
    (model) => model.name,
    // The running model keeps its row (folding never hides the live choice); the agent's Default and
    // models the person can't pick never move.
    { fixed: (model) => !available(model) || isDefaultChoice(model), keep: isRunning },
  );
}
