import { describe, expect, test } from "bun:test";
import bundled from "../../web/data/model-catalog/snapshot.json";
import currentFamilies from "../../web/data/model-catalog/current-families.json";
import { isDefaultChoice } from "../src/agent-session/acpmux/defaultChoice";
import { newestFirstInPlaces } from "../src/agent-session/acpmux/modelRank";
import { modelSections } from "../src/agent-session/acpmux/modelSections";
import { classify } from "../src/agent-session/acpmux/modelTaxonomy";
import { relevantModelSections } from "../src/agent-session/acpmux/relevantModels";
import routers from "./fixtures/lawrence-router-models.json";

const ids = (rows: readonly { id: string }[]) => rows.map((row) => row.id);
// Twelve lines, one model each: a line's versions order themselves (the first test below).
const models = [
  "Alpha",
  "Bravo",
  "Charlie",
  "Delta",
  "Echo",
  "Foxtrot",
  "Golf",
  "Hotel",
  "India",
  "Juliett",
  "Kilo",
  "Lima",
].map((name, index) => ({ id: `model-${index}`, name }));

// Lawrence 2026-12-03: "make search heuristic put bigger numbers first since usually we want models
// with bigger numbers", then that his Claude Code tab still showed Fable 5.1 where he wants 5.2. The
// harness's menu sets the order of its lines; within one line the higher version goes first, and
// takes the place the menu gave an older one. The agent's Default stays where the menu put it.
test("the harness's menu orders its lines; within a line the bigger version goes first, in its place", () => {
  const catalog = [
    { id: "default", name: "Default" },
    { id: "opus-5-5", name: "Opus 5.5" },
    { id: "sonnet-5-5", name: "Sonnet 5.5" },
    { id: "fable-5-2", name: "Fable 5.2" },
    { id: "fable-5-1", name: "Fable 5.1" },
    { id: "fable-5", name: "Fable 5" },
    { id: "fable-5-9", name: "Fable 5.9" },
    { id: "fable-5-10", name: "Fable 5.10" },
  ];
  // The menu names Fable 5.1, the catalog also has 5.2: 5.2 takes 5.1's row, Sonnet stays before Opus.
  const menu = relevantModelSections(catalog.slice(0, 6), ["default", "fable-5-1", "sonnet-5-5", "opus-5-5"]);
  expect(ids(menu.shown)).toEqual(["default", "fable-5-2", "sonnet-5-5", "opus-5-5"]);
  expect(ids(menu.more)).toEqual(["fable-5-1", "fable-5"]);
  // 5.10 above 5.9, whatever order the menu names them in.
  expect(ids(relevantModelSections(catalog, ["fable-5-9", "fable-5-10"]).shown)).toEqual(["fable-5-10", "fable-5-9"]);
});

test("only a strictly bigger version of the same line takes a menu row; the running model stays", () => {
  const catalog = [
    { id: "sonnet-4", name: "Sonnet 4" },
    { id: "fable-latest", name: "Claude Fable Latest" },
    { id: "gpt-4o", name: "GPT-4o" },
    { id: "opus-wide", name: "Opus 5.5 · 1M context" },
    { id: "fable-5-1", name: "Fable 5.1" },
    { id: "sonnet-4-20250514", name: "Sonnet 4 2025-05-14" },
    { id: "claude-fable-5-2", name: "Claude Fable 5.2" },
    { id: "gpt-4", name: "GPT-4" },
    { id: "opus-5-6", name: "Opus 5.6" },
    { id: "fable-5-2", name: "Fable 5.2" },
  ];
  const top = ["sonnet-4", "fable-latest", "gpt-4o", "opus-wide", "fable-5-1"];
  // A dated snapshot, a numbered release beside an alias, an older number beside GPT-4o, and another
  // detail never take a row; Fable 5.2 takes Fable 5.1's.
  expect(ids(relevantModelSections(catalog, top).shown)).toEqual([
    "sonnet-4",
    "fable-latest",
    "gpt-4o",
    "opus-wide",
    "fable-5-2",
  ]);
  // The chat runs Fable 5.1: it keeps its row, after the bigger version.
  expect(ids(relevantModelSections(catalog, top, "fable-5-1").shown)).toEqual([
    ...top.slice(0, 4),
    "fable-5-2",
    "fable-5-1",
  ]);
});

test("a bigger version the person can't pick never takes the menu's row", () => {
  const catalog = [
    { id: "fable-5-2", name: "Fable 5.2", unavailable: "Not on your plan" },
    { id: "fable-5-1", name: "Fable 5.1" },
  ];
  const result = relevantModelSections(catalog, ["fable-5-1"]);
  expect(ids(result.shown)).toEqual(["fable-5-1"]);
  expect(ids(result.more)).toEqual(["fable-5-2"]);
});

test("the harness's menu order wins over catalog order across lines, without a fixed count", () => {
  const lines = ["Alpha", "Bravo", "Charlie", "Delta", "Echo", "Foxtrot"].map((name) => ({
    id: name.toLowerCase(),
    name,
  }));
  for (const top of [["bravo", "alpha"], ids(lines).reverse()]) {
    const result = relevantModelSections(lines, top);
    expect(ids(result.shown)).toEqual(top);
    expect(ids(result.more)).toEqual(ids(lines).filter((id) => !top.includes(id)));
  }
});

test("the harness's menu includes each model once and leaves its other models folded", () => {
  const result = relevantModelSections(models, ["model-2", "model-2", "model-8"]);
  expect(ids(result.shown)).toEqual(["model-2", "model-8"]);
  expect(ids(result.more)).toContain("model-0");
});

test("a provider alias names the same grouped row and unavailable models stay folded", () => {
  const grouped = {
    id: "provider-a/opus",
    name: "Opus",
    offers: [
      { id: "provider-a/opus", release: "opus-5" },
      { id: "provider-b/opus", unavailable: "Signed out" },
    ],
  };
  const blocked = { id: "blocked", name: "Blocked", unavailable: "No access" };
  const result = relevantModelSections(
    [grouped, blocked, ...models],
    ["opus-5", "provider-b/opus", "blocked", "absent"],
  );
  expect(result.shown).toEqual([grouped]);
  expect(result.more).toEqual([blocked, ...models]);
});

// https://github.com/manaflow-ai/cmux/issues/29915: Codex reports its whole live list as its menu,
// so its tab listed 13 models flat while Claude's folded the rest under Legacy models.
test("a harness menu that lists older versions of a catalog family folds them, keeping variants", () => {
  const catalog = [
    { id: "gpt-6.1-sol", name: "GPT-6.1 Sol", family: "Sol" },
    { id: "gpt-6.1-terra", name: "GPT-6.1 Terra", family: "Terra" },
    { id: "gpt-6-sol", name: "GPT-6 Sol", family: "Sol" },
    { id: "gpt-5.6-terra", name: "GPT-5.6 Terra", family: "Terra" },
    { id: "gpt-6-astra", name: "GPT-6 Astra", family: "Astra" },
    { id: "gpt-5.5", name: "GPT-5.5", family: "GPT" },
    { id: "opus[1m]", name: "Opus 5.5 · 1M context", family: "Opus", release: "claude-opus-5-5" },
    { id: "opus", name: "Opus 5.5", family: "Opus", release: "claude-opus-5-5" },
    { id: "plain", name: "Plain", family: "Opus" },
  ];
  const result = relevantModelSections(catalog, ids(catalog));
  expect(ids(result.shown)).toEqual([
    "gpt-6.1-sol",
    "gpt-6.1-terra",
    "gpt-6-astra",
    "gpt-5.5",
    "opus[1m]",
    "opus",
    "plain",
  ]);
  expect(ids(result.more)).toEqual(["gpt-6-sol", "gpt-5.6-terra"]);
});

test("a vendor-wide family folds within one product line only", () => {
  const catalog = [
    { id: "openai/gpt-6.1-sol", name: "GPT-6.1 Sol", family: "OpenAI" },
    { id: "openai/gpt-6-astra", name: "GPT-6 Astra", family: "OpenAI" },
    { id: "openai/gpt-5.4-mini", name: "GPT-5.4 mini", family: "OpenAI" },
    { id: "openai/gpt-6-sol", name: "GPT-6 Sol", family: "OpenAI" },
    { id: "gpt-5.6", name: "GPT-5.6", family: "Sol" },
    { id: "gpt-6-sol", name: "GPT-6 Sol", family: "Sol" },
  ];
  const result = relevantModelSections(catalog, ids(catalog));
  expect(ids(result.shown)).toEqual([
    "openai/gpt-6.1-sol",
    "openai/gpt-6-astra",
    "openai/gpt-5.4-mini",
    "gpt-5.6",
    "gpt-6-sol",
  ]);
  expect(ids(result.more)).toEqual(["openai/gpt-6-sol"]);
});

test("the running model keeps its row and a dated snapshot never folds its alias", () => {
  const catalog = [
    { id: "gpt-6.1-terra", name: "GPT-6.1 Terra", family: "Terra" },
    { id: "gpt-5.6-terra", name: "GPT-5.6 Terra", family: "Terra" },
    { id: "claude-opus-4-5-20251101", name: "", family: "Opus" },
    { id: "claude-opus-4-5", name: "", family: "Opus" },
  ];
  const result = relevantModelSections(catalog, ids(catalog), "gpt-5.6-terra");
  expect(ids(result.shown)).toEqual(ids(catalog));
  expect(ids(relevantModelSections(catalog, ids(catalog)).more)).toEqual(["gpt-5.6-terra"]);
});

test("without a harness menu, newest provider families are inferred without model-name allowlists", () => {
  const catalog = [
    { id: "gpt-6-sol", name: "GPT-6-Sol" },
    { id: "gpt-6.1-sol", name: "GPT-6.1-Sol" },
    { id: "gpt-6-astra", name: "GPT-6-Astra" },
    { id: "gpt-5.6-terra", name: "GPT-5.6-Terra" },
    { id: "gpt-6.1-terra", name: "GPT-6.1-Terra" },
    { id: "gpt-6-luna", name: "GPT-6-Luna" },
    { id: "gpt-6.1-luna", name: "GPT-6.1-Luna" },
  ];
  expect(ids(relevantModelSections(catalog, undefined).shown)).toEqual([
    "gpt-6.1-sol",
    "gpt-6.1-terra",
    "gpt-6.1-luna",
    "gpt-6-astra",
  ]);
});

test("catalog family metadata is authoritative and context variants do not duplicate its newest row", () => {
  const catalog = [
    { id: "wide[1m]", name: "Opus 5.5 · 1M context", family: "Opus" },
    { id: "opus-old", name: "Opus 4.1", family: "Opus" },
    { id: "opus", name: "Opus 5.5", family: "Opus" },
    { id: "sonnet", name: "Sonnet 5.5", family: "Sonnet" },
    { id: "haiku", name: "Haiku 5.5", family: "Haiku" },
    { id: "fable", name: "Fable 5.1", family: "Fable" },
  ];
  expect(ids(relevantModelSections(catalog, undefined).shown)).toEqual(["opus", "sonnet", "haiku", "fable"]);
});

test("a different provider's same family name remains distinct", () => {
  const catalog = [
    { id: "openrouter/qwen/coder-3", name: "Coder 3", family: "Coder" },
    { id: "openrouter/mistral/coder-2", name: "Coder 2", family: "Coder" },
  ];
  expect(relevantModelSections(catalog, undefined).shown).toEqual(catalog);
});

// Nov 9: Claude Code listed claude-fable-5-2 before the catalog knew it. The new release has no
// catalog family, so it never led its line: Fable 5.1 stayed beside it and Fable 5.2 read as an
// unrelated model. A release the catalog lacks takes the family its id's line already has.
test("a release the catalog has not seen leads its line and folds the older version", () => {
  const menu = [
    { id: "opus", name: "Opus 5.5", family: "Opus", release: "claude-opus-5-5" },
    { id: "claude-fable-5-2", name: "Claude Fable 5.2" },
    { id: "claude-fable-5-1", name: "Fable 5.1", family: "Fable" },
    { id: "claude-fable-5", name: "Fable 5", family: "Fable" },
    { id: "sonnet", name: "Sonnet 5.5", family: "Sonnet", release: "claude-sonnet-5-5" },
  ];
  const result = relevantModelSections(menu, ids(menu));
  expect(ids(result.shown)).toEqual(["opus", "claude-fable-5-2", "sonnet"]);
  expect(ids(result.more)).toEqual(["claude-fable-5-1", "claude-fable-5"]);
});

// The tab's fold as it was read before cmux#74194 cut its garbage (familyKey and version read in place, a
// declared family not inferred too): kept here as the reference, on the router lists ten times over, the
// bundled catalog's harnesses, and names that stress the parse (details, dates, long numbers).
type Model = {
  id: string;
  name: string;
  family?: string;
  release?: string;
  unavailable?: string;
  offers?: readonly { id: string; release?: string; unavailable?: string }[];
};

/** Unknown family names stay data: remove version tokens, not a maintained list of model names. */
function familyKey(model: Model): string {
  const parts = (model.release ?? model.id).split("/");
  const vendor = parts.length > 1 ? parts.at(-2) : "";
  const inferred = (parts.at(-1) ?? model.name)
    .replace(/\[[^\]]*\]/g, "")
    .replace(/(?:^|[-_])v?\d+(?:[.-]\d+)*(?=[-_]|$)/gi, "-")
    .replace(/\d+(?:\.\d+)*/g, "")
    .replace(/[-_]+/g, "-")
    .replace(/^-|-$/g, "");
  return `${vendor}\u0000${model.family ?? inferred}`.toLowerCase();
}

// This orders known families, never limits their number or pins a reported family's version.
const familyOrder = new Map<string, number>(
  Object.values(currentFamilies)
    .flat()
    .flatMap((model, index): [string, number][] => [
      [familyKey(model), index],
      [familyKey({ ...model, family: undefined }), index],
    ]),
);

const version = (model: Model) =>
  (
    (model.name.split(" · ")[0] ?? "").match(/\d+(?:\.\d+)*/)?.[0]?.split(".") ??
    (model.release ?? model.id).match(/\d+/g) ??
    []
  ).map(Number);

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
function olderInMenu<T extends Model>(menu: Iterable<T>, running?: string): Set<T> {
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

function referenceSections<T extends Model>(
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
    const families = new Map<string, { model: T; version: readonly number[] }>();
    for (const model of models) {
      if (!available(model)) continue;
      const key = familyKey(model);
      const previous = families.get(key);
      const own = version(model);
      if (!previous || newer(model, own, previous.model, previous.version)) families.set(key, { model, version: own });
    }
    // Each family's place read once, not twice per comparison.
    const ordered = [...families].map(([key, { model }]) => ({ model, place: familyOrder.get(key) ?? Infinity }));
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

describe("the fold reads as before", () => {
  const routed = (ids: readonly string[], copies: number) =>
    Array.from({ length: copies }, (_, copy) =>
      ids.map((id) => {
        const model = copy === 0 ? id : `${id}-copy${copy}`;
        return { id: model, name: model };
      }),
    ).flat();
  const lists: { name: string; models: Model[]; top?: string[] }[] = [
    { name: "opencode", models: routed(routers.opencode, 10) },
    { name: "pi", models: routed(routers.pi, 10) },
    ...(
      bundled as { harnesses: { id: string; models: (Model & { top?: boolean })[]; top?: string[] }[] }
    ).harnesses.map((harness) => ({ name: harness.id, models: harness.models, top: harness.top })),
    { name: "current", models: Object.values(currentFamilies).flat() as Model[] },
    {
      name: "odd",
      models: [
        { id: "x/opus-5-5", name: "Opus 5.5 · 1M context" },
        { id: "x/opus-5-10", name: "Opus 5.10" },
        { id: "x/opus-5-9", name: "Opus 5.9", release: "claude-opus-5-9-20251101" },
        { id: "y/gpt-6.1-sol-2025-11", name: "GPT-6.1 Sol 2025-11" },
        { id: "y/gpt-6.1-sol-2026-01-14", name: "GPT-6.1 Sol 2026-01-14" },
        { id: "z/model-1234567890123456789", name: "Model 1234567890123456789" },
        { id: "z/model-123456789012345", name: "Model 123456789012345" },
        { id: "v/llama-v3-70b", name: "Llama v3 70B", family: "Llama" },
        { id: "v/llama-v4-70b[1m]", name: "Llama v4 70B" },
        { id: "w/no-digits", name: "No digits", unavailable: "Sign in" },
        { id: "/lead", name: "Lead 2" },
        { id: "a/b/c/deep-7_2", name: "Deep 7_2 · " },
        { id: "a/b/c/deep-7_3", name: "Deep 7.3. · x · y" },
      ],
    },
  ];
  test("the shown and folded rows, with and without a menu or a running model", () => {
    for (const { name, models: list, top } of lists) {
      const running = list[Math.floor(list.length / 3)]?.id;
      for (const menu of [top, undefined, list.slice(0, 7).map((model) => model.id)])
        for (const runs of [undefined, running]) {
          const now = relevantModelSections(list, menu, runs);
          const before = referenceSections(list, menu, runs);
          expect(ids(now.shown), name).toEqual(ids(before.shown));
          expect(ids(now.more), name).toEqual(ids(before.more));
        }
    }
  });
});

// A harness's sections as modelSections read them before cmux#74194 (an object per model, its name split):
// the reference, on the same lists.
describe("modelSections reads as before", () => {
  const versionOfBefore = (model: { name: string }) => {
    const match = /\d+(?:\.\d+)*/.exec(model.name.split(" · ")[0] ?? "");
    return match ? match[0].split(".").map(Number) : [];
  };
  const compareBefore = (a: number[], b: number[]) => {
    for (let index = 0; index < Math.max(a.length, b.length); index += 1) {
      const difference = (a[index] ?? -1) - (b[index] ?? -1);
      if (difference !== 0) return difference;
    }
    return 0;
  };
  function sectionsBefore<T extends { id: string; name: string; family?: string }>(
    models: readonly T[],
    harnessName: string,
  ) {
    const seen = new Set<string>();
    const unique = models.filter((model) => !seen.has(model.id) && seen.add(model.id));
    const entries = unique.map((model, order) => {
      const family = (model.family ?? classify(model, harnessName).family).toLowerCase();
      return { model, order, family, version: versionOfBefore(model) };
    });
    const newest = new Map<string, number[]>();
    for (const entry of entries) {
      if (isDefaultChoice(entry.model) || entry.version.length === 0) continue;
      const best = newest.get(entry.family);
      if (!best || compareBefore(entry.version, best) > 0) newest.set(entry.family, entry.version);
    }
    const isLatest = (entry: (typeof entries)[number]) =>
      entry.version.length === 0 || compareBefore(entry.version, newest.get(entry.family) ?? []) === 0;
    const defaults = entries.filter((entry) => isDefaultChoice(entry.model));
    const rest = entries.filter((entry) => !isDefaultChoice(entry.model));
    return {
      latest: [...defaults, ...rest.filter(isLatest)].map((entry) => entry.model),
      older: rest
        .filter((entry) => !isLatest(entry))
        .sort((a, b) => compareBefore(b.version, a.version) || a.order - b.order)
        .map((entry) => entry.model),
    };
  }
  test("latest and older, on router lists ten times over and the bundled harnesses", () => {
    const routed = (ids: readonly string[], copies: number) =>
      Array.from({ length: copies }, (_, copy) =>
        ids.map((id) => {
          const model = copy === 0 ? id : `${id}-copy${copy}`;
          return { id: model, name: model };
        }),
      ).flat();
    const harnesses = (
      bundled as { harnesses: { id: string; name: string; models: { id: string; name: string; family?: string }[] }[] }
    ).harnesses;
    const lists = [
      { name: "Pi", models: routed(routers.pi, 10) },
      { name: "OpenCode", models: [...routed(routers.opencode, 10), { id: "default", name: "Default" }] },
      ...harnesses.map((harness) => ({ name: harness.name, models: harness.models })),
      {
        name: "Odd",
        models: [
          { id: "a", name: "Opus 5.5 · 1M" },
          { id: "a", name: "Opus 5.5 again" },
          { id: "b", name: "Opus 5.10" },
          { id: "c", name: "Opus" },
          { id: "d", name: "Default (agent's choice)" },
          { id: "e", name: "Model 1234567890123456789.2" },
          { id: "f", name: "Model 1234567890123456789.3" },
        ],
      },
    ];
    for (const { name, models: list } of lists) {
      const now = modelSections(list, name);
      const before = sectionsBefore(list, name);
      expect(ids(now.latest), name).toEqual(ids(before.latest));
      expect(ids(now.older), name).toEqual(ids(before.older));
    }
  });
});
