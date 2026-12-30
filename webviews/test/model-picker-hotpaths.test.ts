// l10n-allow-file: synthetic model IDs, names, and catalogs for differential parity and fuzz tests.
import { describe, expect, test } from "bun:test";
import snapshotJson from "../../web/data/model-catalog/snapshot.json";
import currentFamilies from "../../web/data/model-catalog/current-families.json";
import { isDefaultChoice } from "../src/agent-session/acpmux/defaultChoice";
import { newestFirst as rankNewestFirst, newestFirstInPlaces } from "../src/agent-session/acpmux/modelRank";
import {
  advertisedEfforts,
  applyUserLayer,
  buildPickerCatalog,
  EFFORT_ORDER,
  orderedEfforts,
  readModelCatalog,
  workedProfiles,
  type PickerInputs,
  type ModelCatalog,
} from "../src/agent-session/acpmux/modelCatalogData";
import {
  classify,
  defaultModel,
  effortFor,
  familyDefault,
  newestFirst,
  versionOf,
  type CatalogModel,
  type TaxModel,
} from "../src/agent-session/acpmux/modelTaxonomy";
import { groupVariants, providerName, providerOf, type VariantModel } from "../src/agent-session/acpmux/modelVariants";
import {
  familyTabs,
  leadRoute,
  menuSizeNames,
  searchGroups,
  twinRows,
  type QuickFamily,
  type QuickModel,
  type QuickSearchGroup,
} from "../src/agent-session/acpmux/quickModelMenuModel";
import { olderInMenu, relevantModelSections } from "../src/agent-session/acpmux/relevantModels";

// ---- Deterministic PRNG for reproducible fuzzing ----
function makeRng(seed: number): () => number {
  let s = seed >>> 0;
  return () => {
    s = (Math.imul(s, 1664525) + 1013904223) >>> 0;
    return s / 0x100000000;
  };
}

// ---- Verbatim baseline oracles ----

type RelModel = {
  id: string;
  name: string;
  family?: string;
  release?: string;
  unavailable?: string;
  offers?: readonly { id: string; release?: string; unavailable?: string }[];
};

function refFamilyKey(model: RelModel): string {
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

const refFamilyOrder = new Map(
  Object.values(currentFamilies)
    .flat()
    .flatMap((model, index): [string, number][] => [
      [refFamilyKey(model), index],
      [refFamilyKey({ ...model, family: undefined }), index],
    ]),
);

const refVersion = (model: RelModel) =>
  (
    (model.name.split(" · ")[0] ?? "").match(/\d+(?:\.\d+)*/)?.[0]?.split(".") ??
    (model.release ?? model.id).match(/\d+/g) ??
    []
  ).map(Number);

function refNewer(a: RelModel, b: RelModel): boolean {
  const left = refVersion(a);
  const right = refVersion(b);
  for (let index = 0; index < Math.max(left.length, right.length); index++) {
    const difference = (left[index] ?? 0) - (right[index] ?? 0);
    if (difference) return difference > 0;
  }
  const variant = (model: RelModel) => model.id.includes("[") || model.name.includes(" · ");
  return variant(b) && !variant(a);
}

function refOlderVersion(a: RelModel, b: RelModel): boolean {
  const release = (model: RelModel) => refVersion(model).filter((part) => part < 100_000);
  const left = release(a);
  const right = release(b);
  if (left.length === 0 || right.length === 0) return false;
  for (let index = 0; index < Math.max(left.length, right.length); index++) {
    const difference = (left[index] ?? 0) - (right[index] ?? 0);
    if (difference) return difference < 0;
  }
  return false;
}

const refLineKey = (model: RelModel) => `${refFamilyKey(model)}\u0000${refFamilyKey({ ...model, family: undefined })}`;

function refOlderInMenu<T extends RelModel>(menu: Iterable<T>, running?: string): Set<T> {
  const models = [...menu];
  const isRunning = (model: T) =>
    !!running && (model.offers ?? [model]).some((offer) => offer.id === running || offer.release === running);
  const inferred = (model: T) => refFamilyKey({ ...model, family: undefined });
  const lines = new Map<string, string>();
  for (const model of models) if (model.family) lines.set(inferred(model), model.family);
  const line = (model: T) => {
    const family = model.family ?? lines.get(inferred(model));
    return family ? refLineKey({ ...model, family }) : undefined;
  };
  const newest = new Map<string, T>();
  for (const model of models) {
    if ((model.offers ?? [model]).every((offer) => !!offer.unavailable)) continue;
    const key = line(model);
    if (!key) continue;
    const previous = newest.get(key);
    if (!previous || refOlderVersion(previous, model)) newest.set(key, model);
  }
  return new Set(
    models.filter((model) => {
      const key = line(model);
      const lead = key ? newest.get(key) : undefined;
      return !!lead && refOlderVersion(model, lead) && !isRunning(model);
    }),
  );
}

function refRelevantModelSections<T extends RelModel>(
  models: readonly T[],
  top: readonly string[] | undefined,
  running?: string,
): { shown: T[]; more: T[] } {
  const available = (model: T) => (model.offers ?? [model]).some((offer) => !offer.unavailable);
  const chosen = new Set<T>();
  if (top !== undefined) {
    for (const id of top) {
      const model = models.find((candidate) =>
        (candidate.offers ?? [candidate]).some((offer) => offer.id === id || offer.release === id),
      );
      if (model && available(model)) chosen.add(model);
    }
    for (const model of refOlderInMenu(chosen, running)) chosen.delete(model);
  } else {
    const families = new Map<string, T>();
    for (const model of models) {
      if (!available(model)) continue;
      const key = refFamilyKey(model);
      const previous = families.get(key);
      if (!previous || refNewer(model, previous)) families.set(key, model);
    }
    const ordered = [...families.values()].sort(
      (a, b) => (refFamilyOrder.get(refFamilyKey(a)) ?? Infinity) - (refFamilyOrder.get(refFamilyKey(b)) ?? Infinity),
    );
    for (const model of ordered) chosen.add(model);
  }
  const isRunning = (model: T) =>
    !!running && (model.offers ?? [model]).some((offer) => offer.id === running || offer.release === running);
  return newestFirstInPlaces(
    [...chosen],
    models.filter((model) => !chosen.has(model)),
    (model) => model.name,
    { fixed: (model) => !available(model) || isDefaultChoice(model), keep: isRunning },
  );
}

// Verbatim modelVariants oracle
const REF_PROVIDERS: Record<string, string> = {
  anthropic: "Anthropic",
  deepseek: "DeepSeek",
  google: "Google",
  groq: "Groq",
  mistral: "Mistral",
  moonshot: "Moonshot",
  openai: "OpenAI",
  opencode: "OpenCode",
  "opencode-go": "OpenCode Go",
  "opencode-zen": "OpenCode Zen",
  openrouter: "OpenRouter",
  qwen: "Qwen",
  together: "Together",
  xai: "xAI",
  zai: "Z.ai",
};
const REF_BRACKET = /\s*\[([^\]]+)\]\s*$/;
const refProviderName = (id: string) =>
  REF_PROVIDERS[id.toLowerCase()] ?? (id ? id[0]!.toUpperCase() + id.slice(1) : id);
function refProviderOf(model: VariantModel) {
  const parts = model.id.split("/");
  const id = parts.length > 1 ? parts[0]! : undefined;
  const slash = model.name.lastIndexOf("/");
  const bare = slash > 0 ? model.name.slice(slash + 1).trim() : model.name.trim();
  const tag = REF_BRACKET.exec(bare)?.[1];
  const provider = id ? refProviderName(id) : undefined;
  return {
    ...(provider ? { provider } : {}),
    key: (parts.at(-1) ?? model.id).toLowerCase(),
    name: bare.replace(REF_BRACKET, ""),
    ...(tag ? { tag } : {}),
  };
}
const refOwnerOf = (id: string): string | undefined => {
  const parts = id.toLowerCase().split("/");
  return parts.length > 2 ? parts.slice(1, -1).join("/") : undefined;
};
function refGroupVariants<T extends VariantModel>(models: readonly T[], current?: string) {
  const rows = models.map((model) => ({ model, ...refProviderOf(model), owner: refOwnerOf(model.id) }));
  const owners = new Map<string, Set<string>>();
  for (const row of rows)
    if (row.provider && row.owner) owners.set(row.key, (owners.get(row.key) ?? new Set<string>()).add(row.owner));
  const identity = (row: (typeof rows)[number]): string | undefined => {
    if (!row.provider) return undefined;
    const named = owners.get(row.key) ?? new Set<string>();
    const by = row.model.id.split("/")[0]!.toLowerCase();
    const owner = row.owner ?? (named.size <= 1 ? ([...named][0] ?? "") : named.has(by) ? by : undefined);
    return row.key + "\u0000" + (owner === undefined ? "provider:" + by : owner);
  };
  const groups: Array<{
    model: T;
    name: string;
    tag?: string;
    offers: Array<{ model: T; provider: string }>;
    count: number;
    ids: string[];
  }> = [];
  const byIdentity = new Map<string, (typeof groups)[number]>();
  const byBareId = new Map<string, (typeof groups)[number]>();
  for (const row of rows) {
    const { model, provider, name, tag } = row;
    const offer = { model, provider: provider ?? "" };
    const id = identity(row);
    const bareId = id === undefined ? row.model.id : undefined;
    const joined = id === undefined ? byBareId.get(bareId!) : byIdentity.get(id);
    if (joined) {
      joined.count += 1;
      joined.ids.push(model.id);
      const providerId = row.model.id.split("/")[0]!.toLowerCase();
      const duplicateIndex = joined.offers.findIndex(
        (each) => each.model.id.split("/")[0]!.toLowerCase() === providerId,
      );
      if (duplicateIndex < 0) {
        joined.offers.push(offer);
      } else {
        const existing = joined.offers[duplicateIndex]!;
        const existingUnavailable = Boolean((existing.model as VariantModel & { unavailable?: unknown }).unavailable);
        const incomingUnavailable = Boolean((model as T & { unavailable?: unknown }).unavailable);
        const rank = (cur: boolean, unavail: boolean) => (unavail ? 0 : 2) + (cur ? 1 : 0);
        if (
          rank(model.id === current, incomingUnavailable) > rank(existing.model.id === current, existingUnavailable)
        ) {
          joined.offers[duplicateIndex] = offer;
        }
      }
      if (model.id === current) joined.model = model;
      joined.tag ??= tag;
      continue;
    }
    const next = {
      model,
      name: provider ? name : model.name.replace(REF_BRACKET, ""),
      ...(tag ? { tag } : {}),
      offers: [offer],
      count: 1,
      ids: [model.id],
    };
    groups.push(next);
    if (id !== undefined && !byIdentity.has(id)) byIdentity.set(id, next);
    if (bareId !== undefined && !byBareId.has(bareId)) byBareId.set(bareId, next);
  }
  return groups;
}

// Verbatim modelTaxonomy oracle
const refCap = (w: string) => (w ? w[0]!.toUpperCase() + w.slice(1) : w);
function refClassify(model: CatalogModel, harnessName: string): { provider: string; family: string } {
  const id = model.id.toLowerCase().replace(/^[a-z0-9.-]+\//, "");
  const name = (model.name || model.id).trim();
  const claude = /^claude-(?:[\d-]+-)?([a-z]+)/.exec(id);
  if (claude) return { provider: "Anthropic", family: refCap(claude[1]!) };
  const anthropicName = /^(?:claude\s+)?(opus|sonnet|haiku|fable)\b/i.exec(name);
  if (anthropicName) return { provider: "Anthropic", family: refCap(anthropicName[1]!.toLowerCase()) };
  if (id.startsWith("gpt-oss")) return { provider: "OpenAI", family: "gpt-oss" };
  const gpt = /^gpt-(\d+)/.exec(id);
  if (gpt) return { provider: "OpenAI", family: `GPT-${gpt[1]}` };
  const reasoning = /^o(\d+)(?:-|$)/.exec(id);
  if (reasoning) return { provider: "OpenAI", family: `o${reasoning[1]}` };
  const gemini = /^gemini-(\d+)/.exec(id);
  if (gemini) return { provider: "Google", family: `Gemini ${gemini[1]}` };
  const first = (text: string) => text.split(/[\s\-_:/]+/)[0] ?? text;
  if (/^(?:mistral|devstral|codestral|magistral)/.test(id)) return { provider: "Mistral", family: refCap(first(id)) };
  if (id.startsWith("qwen")) return { provider: "Qwen", family: refCap(first(id)) };
  if (id.startsWith("deepseek"))
    return { provider: "DeepSeek", family: refCap(first(id).replace(/^deepseek/, "DeepSeek")) };
  if (/^(?:meta-)?llama/.test(id)) return { provider: "Meta", family: "Llama" };
  if (id.startsWith("glm")) return { provider: "Z.ai", family: "GLM" };
  if (id.startsWith("kimi")) return { provider: "Moonshot", family: "Kimi" };
  if (id.startsWith("minimax")) return { provider: "MiniMax", family: "MiniMax" };
  return { provider: harnessName, family: refCap(first(name)) };
}

function refVersionOf(model: CatalogModel): number[] {
  const fromName = /\d+(?:\.\d+)*/.exec(model.name ?? "");
  if (fromName) return fromName[0].split(".").map(Number);
  return (model.id.match(/\d+/g) ?? []).map(Number);
}

// ---- Differential & fuzz tests ----

describe("relevantModels differential parity & fuzz", () => {
  test("adversarial inferFamily and version edge cases match verbatim 5-regex baseline", () => {
    const adversarialIds = [
      "claude-opus-4-5",
      "claude-opus-4-5-20251101",
      "claude-v4.5-pro",
      "claude-v4-5-20250101[1m]",
      "a-v1-2.x",
      "a-1.2.x",
      "1-2a",
      "1.a",
      "v1-v2",
      "a--v4__5--",
      "openrouter/openai/gpt-5.4-mini[fast][1m]",
      "unclosed[bracket-v2-3",
      "a[1]2-v3",
      "a[-x]v2",
      "a[x]-v2",
      "gpt4o",
      "v4o",
      "GPT_5.2_PRO",
      "/leading-slash-v2",
      "trailing-slash/",
      "",
      "12345",
      "v1.2.3.4",
      "a-1_2-3",
      "Über-Model-V3-2",
    ];
    const models: RelModel[] = adversarialIds.map((id, i) => ({
      id,
      name: i % 3 === 0 ? `Model ${i}.${i % 4} · 1M context` : i % 3 === 1 ? `Plain · 200k` : `Model ${i}.`,
      family: i % 2 === 0 ? "SharedFam" : undefined,
      unavailable: i % 7 === 0 ? "update" : undefined,
    }));
    expect([...olderInMenu(models, adversarialIds[2])]).toEqual([...refOlderInMenu(models, adversarialIds[2])]);
    expect(relevantModelSections(models, undefined, adversarialIds[2])).toEqual(
      refRelevantModelSections(models, undefined, adversarialIds[2]),
    );
    expect(
      relevantModelSections(
        models,
        adversarialIds.filter((_, i) => i % 2 === 0),
        adversarialIds[4],
      ),
    ).toEqual(
      refRelevantModelSections(
        models,
        adversarialIds.filter((_, i) => i % 2 === 0),
        adversarialIds[4],
      ),
    );
  });

  test("2,000 randomized fuzz models match olderInMenu & relevantModelSections with 0 mismatches", () => {
    const rng = makeRng(0x26a1_cafe);
    const tokens = [
      "claude",
      "gpt",
      "gemini",
      "v",
      "V",
      "0",
      "1",
      "4",
      "5",
      "20251101",
      "-",
      "_",
      ".",
      "[1m]",
      "[x",
      "]",
      "a",
      "B",
      "pro",
      "mini",
      "/",
    ];
    const vendors = ["", "openai/", "anthropic/", "openrouter/deepseek/", "groq/"];
    const fams = [undefined, "Opus", "GPT", "Gemini", "Shared", ""];

    for (let trial = 0; trial < 80; trial += 1) {
      const n = 25;
      const models: RelModel[] = [];
      for (let i = 0; i < n; i += 1) {
        let id = vendors[Math.floor(rng() * vendors.length)]!;
        const parts = 2 + Math.floor(rng() * 6);
        for (let p = 0; p < parts; p += 1) id += tokens[Math.floor(rng() * tokens.length)]!;
        const ver = rng() < 0.7 ? ` ${Math.floor(rng() * 8)}.${Math.floor(rng() * 10)}` : "";
        const suffix = rng() < 0.3 ? " · 1M context" : "";
        const fam = fams[Math.floor(rng() * fams.length)];
        const unavail = rng() < 0.2 ? "offline" : undefined;
        models.push({
          id: `${id}#${i}`,
          name: `M${i}${ver}${suffix}`,
          ...(fam !== undefined ? { family: fam } : {}),
          ...(unavail ? { unavailable: unavail } : {}),
        });
      }
      const running = rng() < 0.5 ? models[Math.floor(rng() * n)]!.id : undefined;
      expect([...olderInMenu(models, running)]).toEqual([...refOlderInMenu(models, running)]);
      const top = rng() < 0.5 ? models.filter(() => rng() < 0.6).map((m) => m.id) : undefined;
      expect(relevantModelSections(models, top, running)).toEqual(refRelevantModelSections(models, top, running));
    }
  });
});

describe("modelVariants differential parity & fuzz", () => {
  test("production 843-model snapshot + duplicate providers + adversarial bracket tags match baseline", () => {
    const catalog = readModelCatalog(snapshotJson)!;
    const realModels: Array<VariantModel & { unavailable?: string }> = Object.entries(catalog.models).map(
      ([id, info], idx) => ({
        id,
        name: idx % 5 === 0 ? `${info.name} [New]` : idx % 7 === 0 ? `OpenRouter/${info.name}  [Fast]  ` : info.name,
        ...(idx % 11 === 0 ? { unavailable: "auth" } : {}),
      }),
    );
    // Add multi-provider duplicates and adversarial edge cases
    const edgeCases: Array<VariantModel & { unavailable?: string }> = [
      { id: "openrouter/qwen/coder-3", name: "OpenRouter/Coder 3 [Beta]" },
      { id: "together/qwen/coder-3", name: "Together/Coder 3" },
      { id: "groq/coder-3", name: "Groq/Coder 3" },
      { id: "together/mistral/coder-3", name: "Together/Coder 3 [Alt]" },
      { id: "mistral/coder-3", name: "Mistral/Coder 3" },
      { id: "openrouter/qwen/coder-3", name: "OpenRouter/Coder 3", unavailable: "down" },
      { id: "bare-model", name: "  Bare Model [Tag]  " },
      { id: "bare-no-tag", name: "  Untrimmed Name  " },
      { id: "empty-tag", name: "Empty []" },
      { id: "double-tag", name: "Double [a][b]" },
      { id: "/leading", name: "Leading / Name [T]" },
      { id: "a//c", name: "Double Slash [X]" },
      { id: "unicode-ws", name: "Unicode\u00a0[Tag]\u00a0" },
    ];
    const all = [...realModels, ...edgeCases];
    for (const m of all) {
      expect(providerOf(m)).toEqual(refProviderOf(m));
    }
    expect(groupVariants(all, "together/qwen/coder-3")).toEqual(refGroupVariants(all, "together/qwen/coder-3"));
    expect(groupVariants(all, "openrouter/qwen/coder-3")).toEqual(refGroupVariants(all, "openrouter/qwen/coder-3"));
    expect(providerName("OpenRouter")).toBe(refProviderName("OpenRouter"));
    expect(providerName("opencode-go")).toBe(refProviderName("opencode-go"));
    expect(providerName("custom-prov")).toBe(refProviderName("custom-prov"));
    expect(providerName("")).toBe(refProviderName(""));
  });
});

describe("modelTaxonomy differential parity & fuzz", () => {
  test("all 843 production models + adversarial edge cases match classify, versionOf, defaultModel", () => {
    const catalog = readModelCatalog(snapshotJson)!;
    const cases: CatalogModel[] = [
      ...Object.entries(catalog.models).map(([id, info]) => ({ id, name: info.name })),
      { id: "claude-opus-4-5", name: "Claude Opus 4.5" },
      { id: "claude-4-5-sonnet", name: "Sonnet 4.5" },
      { id: "claude-45opus", name: "Plain" },
      { id: "claude--haiku", name: "Haiku" },
      { id: "custom/wrapper", name: "Claude  Fable 5.2" },
      { id: "custom/wrapper2", name: "OpusExtra 1" },
      { id: "gpt-oss-120b", name: "GPT OSS 120B" },
      { id: "gpt-5.4-codex", name: "GPT 5.4" },
      { id: "o3-mini", name: "o3 mini" },
      { id: "o4", name: "o4" },
      { id: "o3pro", name: "o3pro" },
      { id: "gemini-3-pro", name: "Gemini 3 Pro" },
      { id: "mistral-large-2", name: "Mistral Large" },
      { id: "devstral-small", name: "Devstral" },
      { id: "codestral-2501", name: "Codestral" },
      { id: "magistral-medium", name: "Magistral" },
      { id: "qwen/qwen3.7-flash", name: "Qwen 3.7" },
      { id: "deepseek/deepseek-r1", name: "DeepSeek R1" },
      { id: "deepseekv3-pro", name: "DeepSeek V3" },
      { id: "meta-llama-3.3", name: "Llama 3.3" },
      { id: "llama-4-maverick", name: "Llama 4" },
      { id: "z-ai/glm-5.3", name: "GLM 5.3" },
      { id: "moonshot/kimi-k2", name: "Kimi K2" },
      { id: "minimax-m3", name: "MiniMax M3" },
      { id: "-leading-dash", name: "-Weird Name" },
      { id: "no-digits", name: "No Digits" },
      { id: "big-99999999999999999999", name: "" },
    ];
    for (const model of cases) {
      expect(classify(model, "CustomHarness")).toEqual(refClassify(model, "CustomHarness"));
      expect(versionOf(model)).toEqual(refVersionOf(model));
    }

    // defaultModel + familyDefault + effortFor parity on large lists (both > 64 and <= 64 branches)
    const taxModels: TaxModel[] = cases.slice(0, 120).map((m, idx) => {
      const c = classify(m, "H");
      return {
        id: m.id,
        name: m.name ?? m.id,
        provider: c.provider,
        family: c.family,
        version: versionOf(m),
        order: idx,
      };
    });
    const recents = Array.from({ length: 20 }, (_, i) => ({
      harness: "h",
      model: i === 15 ? taxModels[77]!.id : `missing-${i}`,
      effort: i === 15 ? "high" : undefined,
    }));
    expect(defaultModel(taxModels, recents, {})).toBe(taxModels[77]);
    expect(defaultModel(taxModels, recents, { model: taxModels[5]!.id })).toBe(taxModels[5]);
    const sortedBest = [...taxModels].sort(newestFirst)[0];
    expect(defaultModel(taxModels, [], {})).toBe(sortedBest);
    expect(familyDefault({ key: "k", name: "n", provider: "p", models: taxModels }, [], {})).toBe(sortedBest);
    expect(effortFor(taxModels[77]!.id, recents, { effort: "low" })).toBe("high");
    expect(effortFor("other", recents, { effort: "low" })).toBe("low");
  });
});

describe("quickModelMenuModel parity", () => {
  test("menuSizeNames, familyTabs, leadRoute, searchGroups, twinRows preserve exact semantics", () => {
    const mkModel = (id: string, name: string, family: string, extra: Partial<QuickModel> = {}): QuickModel => ({
      id,
      name,
      family,
      ...extra,
    });
    const rail: QuickFamily[] = [
      {
        id: "starred",
        name: "Starred",
        starred: true,
        models: [mkModel("m1", "Opus 5.5", "claude", { tag: "New" })],
        more: [],
      },
      {
        id: "claude",
        name: "Claude Code",
        models: [mkModel("m1", "Opus 5.5", "claude", { tag: "New" })],
        more: [mkModel("m2", "Sonnet 5.1", "claude", { tag: "Included · Non-ZDR (1.5x)", tagTitle: "Long" })],
      },
      {
        id: "claude-sr2",
        name: "Claude Code (SR2)",
        group: "claude",
        models: [mkModel("m1", "Opus 5.5", "claude-sr2")],
        more: [],
      },
      {
        id: "codex",
        name: "Codex",
        models: [mkModel("g1", "GPT-5.4", "codex")],
        more: [],
      },
      {
        id: "gemini",
        name: "Gemini CLI",
        models: [mkModel("gem1", "Gemini 3", "gemini")],
        more: [],
      },
      {
        id: "antigravity",
        name: "Antigravity",
        models: [mkModel("gem1", "Gemini 3", "antigravity")],
        more: [],
      },
      {
        id: "cmux",
        name: "cmux models",
        models: [mkModel("c1", "Cmux Auto", "cmux")],
        more: [],
      },
      {
        id: "opencode",
        name: "OpenCode",
        models: [mkModel("o1", "DeepSeek V4", "opencode", { provider: "OpenRouter" })],
        more: [],
      },
    ];

    expect(menuSizeNames(rail)).toEqual([
      "Cmux Auto",
      "DeepSeek V4",
      "GPT-5.4",
      "Gemini 3",
      "Opus 5.5",
      "Opus 5.5  New",
      "Sonnet 5.1",
    ]);

    const tabs = familyTabs(rail.filter((f) => !f.starred));
    expect(tabs.map((t) => t.key)).toEqual(["claude", "openai", "gemini", "cmux", "opencode"]);
    expect(tabs.find((t) => t.key === "gemini")?.name).toBe("Antigravity");
    expect(
      leadRoute(
        tabs.find((t) => t.key === "gemini")!,
        undefined,
      ).id,
    ).toBe("antigravity");

    const found: QuickModel[] = [
      mkModel("m1", "Opus 5.5", "claude-sr2", { match: 2, tier: 1 }),
      mkModel("m1", "Opus 5.5", "claude", { match: 2, tier: 1 }),
      mkModel("m2", "Sonnet 5.1", "claude", { match: 1, tier: 1 }),
      mkModel("g1", "GPT-5.4", "codex", { match: 3, tier: 0 }),
      mkModel("o1", "DeepSeek V4", "opencode", { provider: "OpenRouter", rank: 1, setupNote: "Not installed" }),
      mkModel("o2", "DeepSeek V4", "opencode", { provider: "OpenRouter", rank: 1 }),
    ];
    const grouped: QuickSearchGroup[] = searchGroups(found, rail, "claude");
    expect(grouped.map((g) => g.id)).toEqual(["openai", "claude", "opencode"]);
    expect(grouped[1]!.rows.map((r) => r.family)).toEqual(["claude", "claude"]);
    expect(grouped[2]!.note).toBe("Not installed");
    expect(twinRows(grouped).size).toBe(2);
    // Verify newestFirst ordering matches rankNewestFirst
    expect(grouped[1]!.rows.map((r) => r.id)).toEqual(
      rankNewestFirst(
        [found[1]!, found[2]!],
        (r) => r.name,
        (r) => r.match ?? 0,
      ).map((r) => r.id),
    );
  });
});

describe("modelCatalogData parity & caching safety", () => {
  test("advertisedEfforts and orderedEfforts match baseline across edge cases", () => {
    const cases: unknown[][] = [
      [],
      ["default", "ultracode", "ultrathink"],
      ["custom-only"],
      ["high"],
      ["high", "low", "medium", "high", "xhigh", "default"],
      ["thinking", "none", "custom-a", "max", "off", "custom-b", "custom-a"],
      [123, null, "", "x".repeat(65), "minimal", "ultra"],
      Array.from({ length: 20 }, (_, i) => (i < EFFORT_ORDER.length ? EFFORT_ORDER[i] : `extra-${i}`)),
    ];
    for (const input of cases) {
      const refKept = [
        ...new Set(
          input.filter(
            (v): v is string =>
              typeof v === "string" &&
              v.length > 0 &&
              v.length <= 64 &&
              v !== "default" &&
              v !== "ultracode" &&
              v !== "ultrathink",
          ),
        ),
      ];
      const refAdv =
        refKept.length > 1 ? refKept : refKept.filter((v) => (EFFORT_ORDER as readonly string[]).includes(v));
      const refOrd = [
        ...EFFORT_ORDER.filter((e) => refAdv.includes(e)),
        ...refAdv.filter((e) => !(EFFORT_ORDER as readonly string[]).includes(e)),
      ];
      expect(advertisedEfforts(input)).toEqual(refAdv);
      expect(orderedEfforts(input)).toEqual(refOrd);
    }
  });

  test("buildPickerCatalog cold vs warm and applyUserLayer empty vs overrides are identical and mutation-safe", () => {
    const catalog = readModelCatalog(snapshotJson)!;
    const freshCopy = (): ModelCatalog => structuredClone(catalog);
    const acpmux: PickerInputs["acpmux"] = [
      {
        id: "claude",
        name: "Claude Code",
        family: "claude",
        kind: "claude-stdio",
        topModels: ["opus", "sonnet"],
        models: [
          { id: "opus", name: "Claude Opus 4.5", isDefault: true, efforts: ["low", "medium", "high"] },
          { id: "sonnet", name: "Claude Sonnet 4.5" },
        ],
      },
      {
        id: "codex",
        name: "Codex",
        family: "openai",
        topModels: ["gpt-5.4"],
        models: [{ id: "gpt-5.4", name: "GPT-5.4", declared: true, efforts: ["low", "high", "xhigh"] }],
      },
      {
        id: "claude-sr2",
        name: "Claude Code (SR2)",
        family: "claude",
        models: [{ id: "opus", name: "Opus 4.5" }],
      },
    ];
    const worked = workedProfiles([
      { harness: "codex", worked: true, updatedAt: 10 },
      { harness: "claude", worked: true, updatedAt: 20 },
    ]);
    expect(worked).toEqual(["claude", "codex"]);
    // Mutating returned array must not corrupt cache
    worked.push("corrupted");
    expect(
      workedProfiles([
        { harness: "codex", worked: true, updatedAt: 10 },
        { harness: "claude", worked: true, updatedAt: 20 },
      ]),
    ).toEqual(["claude", "codex"]);

    const cold1 = buildPickerCatalog({ catalog: freshCopy(), acpmux, user: {} });
    const warm1 = buildPickerCatalog({ catalog, acpmux, user: {} });
    const warm2 = buildPickerCatalog({ catalog, acpmux, user: {} });
    expect(warm1).toEqual(cold1);
    expect(warm2).toEqual(cold1);

    // Mutating returned uninstalled probe models array does not poison WeakMap cache
    const opencodeWarm = warm1.harnesses.find((h) => h.id === "opencode");
    expect(opencodeWarm && opencodeWarm.models.length > 50).toBe(true);
    const originalLen = opencodeWarm!.models.length;
    opencodeWarm!.models.pop();
    const warm3 = buildPickerCatalog({ catalog, acpmux, user: {} });
    expect(warm3.harnesses.find((h) => h.id === "opencode")!.models.length).toBe(originalLen);

    // applyUserLayer with overrides matches cold copy
    const user = {
      harnesses: { codex: { order: 0, name: "Codex Custom" } },
      overrides: {
        "claude/opus": { fast: false, efforts: ["high", "low"] },
        "*/gpt-5.4": { name: "GPT 5.4 Overridden" },
      },
    };
    const withUserA = buildPickerCatalog({ catalog: freshCopy(), acpmux, user });
    const withUserB = buildPickerCatalog({ catalog, acpmux, user });
    expect(withUserB).toEqual(withUserA);
    expect(applyUserLayer(catalog, {})).toBe(catalog);
  });
});
