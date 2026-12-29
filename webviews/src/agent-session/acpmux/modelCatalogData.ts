import { isDefaultChoice } from "./defaultChoice";
import { isEffortOption } from "./heldOptions";
import { FEED_PROVIDERS } from "./feedHarnesses";
import { isModelRouterKind } from "./routerKinds";
import { CLAUDE_STDIO_KIND } from "./modelPickerModel";
import currentFamilies from "../../../../web/data/model-catalog/current-families.json";
import { agentName } from "./agents";
import type { AcpmuxSnapshot } from "./model";
import { replacedFrom } from "./sessionIndex";
import { agentKey } from "../shared/agentKey";
import { agentBrand } from "../shared/agentBrands.generated";
import type { SearchWords } from "./modelQuery";

function allocArray<T>(length: number): T[] {
  const arr: T[] = [];
  arr.length = length;
  return arr;
}

// The composer's model catalog as data (decision M2; contract .cmux-scratch/nx-model-catalog/
// CONTRACT.md). Three layers meet here: the cmux catalog (the server's projection of the public
// model feed plus cmux overrides, delivered by the app host, else the snapshot bundled with the
// page), the user's cmux.json `agentPane.models`, and what acpmux reports it can run. The picker
// reads only `PickerCatalog`; it never matches model ids itself.

/** A reasoning level the picker names and orders itself (`EFFORT_ORDER`). */
export type KnownEffortValue =
  | "off"
  | "none"
  | "thinking"
  | "minimal"
  | "low"
  | "medium"
  | "high"
  | "xhigh"
  | "max"
  | "ultra";
/** A reasoning level: a known one, or any other a harness advertises for a model, kept as it wrote it
 *  (the 2026-12-13 live sweep: Pi's `off`, OpenCode MiniMax M3's `thinking` were dropped). */
export type EffortValue = KnownEffortValue | (string & {});
/** `disabled`: the catalog withdrew the model; it never shows (see `readModelCatalog`). */
export type ModelStatus = "preview" | "deprecated" | "disabled";

export type ModelInfo = {
  name: string;
  family?: string;
  releaseDate?: string;
  knowledge?: string;
  contextWindow?: number;
  maxOutput?: number;
  input?: string[];
  reasoning?: boolean;
  toolCall?: boolean;
  openWeights?: boolean;
  cost?: { input?: number; output?: number; cacheRead?: number; cacheWrite?: number };
  status?: ModelStatus;
};

export type HarnessModel = {
  id: string;
  ref?: string;
  name: string;
  shortName: string;
  family?: string;
  provider?: string;
  efforts?: EffortValue[];
  defaultEffort?: EffortValue;
  fast?: boolean;
  inlineFast?: boolean;
  serviceTiers?: (string | { id: string; name?: string; description?: string })[];
  aliases?: string[];
  status?: ModelStatus;
  /** Context window for a user-added model with no feed ref. */
  contextWindow?: number;
};

export type CatalogHarness = {
  id: string;
  name: string;
  brand: string;
  families: string[];
  modelSource: "catalog" | "probe";
  pickable?: boolean;
  kind?: string;
  defaultModel?: string;
  /** Where to install and set the harness up (the Harnesses page's Install…). */
  docsUrl?: string;
  models: HarnessModel[];
};

export type ModelCatalog = {
  schemaVersion: 1;
  generatedAt: string;
  source: "live" | "snapshot";
  delivery?: "network" | "disk" | "bundled";
  harnesses: CatalogHarness[];
  models: Record<string, ModelInfo>;
  providers: Record<string, { name: string }>;
  /** Words the picker's search reads besides model names (modelQuery.ts `SearchWords`): the server
   *  adds a spelling without an app release. Absent from an older server's catalog. */
  searchWords?: SearchWords;
  diagnostics?: { path: string; message: string }[];
};

/** cmux.json `agentPane.models`, as the host passes it (unchecked JSON). */
export type ModelUserLayer = {
  remoteCatalog?: boolean;
  harnesses?: Record<string, { hidden?: boolean; name?: string; order?: number; defaultModel?: string }>;
  overrides?: Record<string, Partial<HarnessModel> & { hidden?: boolean }>;
};

// Identity-only rows are useful in the bundled/offline catalog, but a connected account's
// probed list is authoritative. Keep these IDs sourced from the same family file so a feed lag
// cannot make an unverified release appear selectable for a live account.
const currentFamilyIds = new Set(
  Object.values(currentFamilies)
    .flat()
    .map((model) => model.id),
);
const isIdentityOnlyCurrentModel = (model: HarnessModel) =>
  currentFamilyIds.has(model.id) &&
  model.ref === undefined &&
  model.efforts === undefined &&
  model.fast === undefined &&
  model.aliases === undefined;

export type PickerModel = {
  id: string;
  name: string;
  shortName: string;
  family?: string;
  providerName?: string;
  efforts: EffortValue[];
  /** Whether the catalog/profile explicitly declared this model's effort capability.
   * An empty array is meaningful only when this is true; omitted capabilities may use live session options. */
  effortsDeclared?: boolean;
  defaultEffort?: EffortValue;
  fast: boolean;
  inlineFast?: boolean;
  serviceTiers?: (string | { id: string; name?: string; description?: string })[];
  contextWindow?: number;
  reasoning?: boolean;
  input?: string[];
  status?: ModelStatus;
  unavailable?: string;
  codexUpdateVersion?: string;
  /** The catalog release an alias row stands for; `id` is the alias the harness offers. */
  release?: string;
  /** What the profile's declaration or the user's override set: the session's options keep it. */
  own?: Own;
  searchText: string;
};

/** The fields a profile declared or the user overrode, over the catalog's. */
type Own = { efforts?: true; fast?: true };

export type PickerHarness = {
  /** The installed harness's own model-menu order, separate from the full catalog. */
  topModels?: string[];
  id: string;
  endpoint?: true;
  name: string;
  /** acpmux family, when this profile was reported (for family-specific picker behavior). */
  family?: string;
  /** AgentMark brand id; null = no brand (use `iconUrl`, else the generic glyph). */
  brand: string | null;
  /** A host-served icon an acpmux profile declared (`_acpmux/harnesses` `icon` that is not a brand). */
  iconUrl?: string;
  acpmuxHarness: string | null;
  /** acpmux has a harness of this family. A catalog harness that is not installed still lists. */
  installed: boolean;
  pickable: boolean;
  unavailable?: string;
  /** `unavailable` is only a failed model probe: the harness may still run. */
  probeFailed?: boolean;
  /** `unavailable` is the agent's own sign-in (acpmux's `probeSignIn`): the picker offers its login. */
  signInRefusal?: true;
  /** acpmux is retrying a failed model probe: unknown, so the picker says Checking…, not Unavailable. */
  checking?: true;
  defaultModel?: string;
  docsUrl?: string;
  /** The catalog harness whose releases a profile the catalog does not map runs ("claude-sr2" runs
   *  Claude Code's): its curated top models apply, and its releases name the profile's models. */
  kin?: string;
  models: PickerModel[];
};

/** `searchWords`: the catalog's search words, with each catalog model's `aliases` as its other names. */
export type PickerCatalog = { harnesses: PickerHarness[]; provisional: boolean; searchWords?: SearchWords };

type AcpmuxCatalog = AcpmuxSnapshot["catalog"];
type AcpmuxHarness = AcpmuxCatalog[number];
type AcpmuxModel = AcpmuxHarness["models"][number];
type ConfigOptions = NonNullable<NonNullable<AcpmuxSnapshot["summary"]>["configOptions"]>;

const providerHarnesses: CatalogHarness[] = [
  {
    id: "antigravity",
    // l10n-allow: a product's name
    name: "Antigravity",
    brand: "antigravity",
    families: ["antigravity"],
    modelSource: "probe",
    docsUrl: "https://antigravity.google",
    models: [],
  },
  {
    id: "muse",
    // l10n-allow: a product's name
    name: "Muse Code",
    brand: "meta",
    families: ["muse", "muse-code"],
    modelSource: "probe",
    docsUrl: "https://dev.meta.ai/docs/muse-code",
    models: [],
  },
  {
    id: "grok",
    // l10n-allow: a product's name
    name: "Grok Build",
    brand: "grok",
    families: ["grok"],
    modelSource: "catalog",
    defaultModel: "grok-build-0.1",
    models: [
      // l10n-allow: a product's name
      { id: "grok-build-0.1", name: "Grok Build", shortName: "Grok Build" },
      { id: "grok-4.7", name: "Grok 4.7", shortName: "4.7" },
    ],
  },
  {
    id: "kimi-code",
    // l10n-allow: product name
    name: "Kimi Code",
    brand: "kimi",
    families: ["kimi-code"],
    modelSource: "probe",
    models: [],
  },
  {
    id: "qwen-code",
    // l10n-allow: product name
    name: "Qwen Code",
    brand: "qwen",
    families: ["qwen-code"],
    modelSource: "probe",
    models: [],
  },
  {
    id: "factory-droid",
    // l10n-allow: product name
    name: "Factory Droid",
    brand: "factory",
    families: ["factory-droid"],
    modelSource: "probe",
    models: [],
  },
  {
    id: "github-copilot-cli",
    // l10n-allow: product name
    name: "GitHub Copilot CLI",
    brand: "copilot",
    families: ["github-copilot-cli", "copilot"],
    modelSource: "probe",
    docsUrl: "https://docs.github.com/copilot/how-tos/copilot-cli/install-copilot-cli",
    models: [],
  },
  {
    id: "github-copilot",
    // l10n-allow: a product's name
    name: "GitHub Copilot (OpenCode)",
    brand: "opencode",
    families: ["github-copilot"],
    modelSource: "catalog",
    defaultModel: "github-copilot/gpt-5-mini",
    models: [
      { id: "github-copilot/gpt-5-mini", name: "GPT-5 mini", shortName: "GPT-5 mini" },
      { id: "github-copilot/gpt-5.4", name: "GPT-5.4", shortName: "GPT-5.4" },
    ],
  },
  {
    id: "openrouter",
    name: "OpenRouter",
    brand: "opencode",
    families: ["openrouter"],
    modelSource: "catalog",
    defaultModel: "openrouter/openai/gpt-5.4-mini",
    models: [
      { id: "openrouter/openai/gpt-5.4-mini", name: "GPT-5.4 mini", shortName: "GPT-5.4 mini" },
      { id: "openrouter/google/gemini-3.1-pro-preview", name: "Gemini 3.1 Pro", shortName: "3.1 Pro" },
    ],
  },
  {
    // The models are whatever the person's Ollama can run (acpmux `ollama.rs`), so none is named here.
    id: "ollama",
    // l10n-allow: a product's name
    name: "Ollama",
    brand: "ollama",
    families: ["ollama"],
    modelSource: "probe",
    docsUrl: "https://docs.ollama.com/quickstart",
    models: [],
  },
];

/** Probe-only CLI install rows mirrored from snapshot.json (verified in model-catalog-lazy-bundle.test.ts)
 *  so withProviderHarnesses preserves newly supported CLIs even before the 250 kB bundled snapshot loads. */
export const PROBE_HARNESS_STUBS: readonly CatalogHarness[] = [
  {
    id: "opencode",
    name: "OpenCode",
    brand: "opencode",
    families: ["opencode"],
    modelSource: "probe",
    docsUrl: "https://opencode.ai/docs",
    models: [],
  },
  {
    id: "pi",
    name: "Pi",
    brand: "pi",
    families: ["pi"],
    modelSource: "probe",
    docsUrl: "https://github.com/earendil-works/pi",
    models: [],
  },
  {
    id: "prime",
    name: "Prime Intellect",
    brand: "prime",
    families: ["prime"],
    modelSource: "probe",
    docsUrl: "https://github.com/PrimeIntellect-ai/prime-agent",
    models: [],
  },
  {
    id: "omp",
    name: "oh-my-pi",
    brand: "omp",
    families: ["omp"],
    modelSource: "probe",
    docsUrl: "https://github.com/can1357/oh-my-pi",
    models: [],
  },
  {
    id: "grok",
    name: "Grok",
    brand: "grok",
    families: ["grok"],
    modelSource: "probe",
    models: [],
  },
  {
    id: "cursor",
    name: "Cursor",
    brand: "cursor",
    families: ["cursor"],
    modelSource: "probe",
    models: [],
  },
  {
    id: "hermes",
    name: "Hermes Agent",
    brand: "hermes",
    families: ["hermes"],
    modelSource: "probe",
    docsUrl: "https://github.com/NousResearch/hermes-agent",
    models: [],
  },
  {
    id: "deepseek",
    name: "DeepSeek",
    brand: "deepseek",
    families: ["deepseek"],
    modelSource: "probe",
    models: [],
  },
  {
    id: "openclaw",
    name: "OpenClaw",
    brand: "openclaw",
    families: ["openclaw"],
    modelSource: "probe",
    docsUrl: "https://github.com/openclaw/openclaw",
    models: [],
  },
  {
    id: "kiro",
    name: "Kiro",
    brand: "kiro",
    families: ["kiro"],
    modelSource: "probe",
    docsUrl: "https://kiro.dev/docs/cli/acp/",
    models: [],
  },
];

const CLAUDE_PREFIX_RE = /^claude\s+/i;
const CATALOG_WS_RE = /\s+/g;

export function withProviderHarnesses(harnesses: CatalogHarness[]): CatalogHarness[] {
  const byId = new Map<string, CatalogHarness>();
  for (let i = 0; i < harnesses.length; i += 1) {
    const harness = harnesses[i]!;
    byId.set(harness.id, harness);
  }
  // The network feed can predate a newly supported CLI (for example Kiro).
  // Preserve its install row without reviving models removed by the feed.
  for (const bundled of bundledCatalogFallback?.harnesses ?? PROBE_HARNESS_STUBS) {
    if (bundled.modelSource === "probe" && !bundled.models.length && !byId.has(bundled.id)) {
      byId.set(bundled.id, bundled);
    }
  }
  for (const fallback of providerHarnesses) {
    const harness = byId.get(fallback.id);
    if (!harness) byId.set(fallback.id, fallback);
    else if (!harness.models.length)
      byId.set(harness.id, {
        ...harness,
        modelSource: fallback.modelSource,
        defaultModel: harness.defaultModel ?? fallback.defaultModel,
        models: fallback.models,
      });
  }
  const provider = byId.get("github-copilot");
  if (provider?.name === "GitHub Copilot" && provider.brand === "opencode")
    byId.set(provider.id, { ...provider, name: "GitHub Copilot (OpenCode)" });
  return [...byId.values()];
}

/** Empty placeholder catalog while a first-launch page fetches the host or bundled catalog. */
export const EMPTY_MODEL_CATALOG: ModelCatalog = {
  schemaVersion: 1,
  generatedAt: "",
  source: "snapshot",
  harnesses: [],
  models: {},
  providers: {},
  delivery: "bundled",
};

let bundledCatalogFallback: ModelCatalog | undefined;

/** Registers the lazily loaded bundled catalog so identity recovery and cold-start fallback can read it. */
export function registerBundledCatalogFallback(catalog: ModelCatalog): void {
  bundledCatalogFallback = catalog;
}

/** Returns the bundled catalog if already loaded, else undefined. */
export function getBundledCatalogFallback(): ModelCatalog | undefined {
  return bundledCatalogFallback;
}

/** The known levels, lowest first: the order a model's levels are listed in, the rest after them. */
export const EFFORT_ORDER: readonly KnownEffortValue[] = [
  "off",
  "none",
  "thinking",
  "minimal",
  "low",
  "medium",
  "high",
  "xhigh",
  "max",
  "ultra",
];

/** Values an effort option lists that are no level: the agent's own default (an internal sentinel),
 *  Claude Code's Ultracode (its own switch) and Ultrathink (a prompt keyword). */
const NOT_LEVELS = new Set(["default", "ultracode", "ultrathink"]);

/** The levels among `values` a harness advertised, once each and in its order: every one but the
 *  non-levels. A value no list names is kept beside another level (MiniMax M3's `thinking` beside
 *  `none`); alone it is no choice of a level, and a model that offers only it has none. */
const EFFORT_ORDER_RANK = new Map<string, number>(EFFORT_ORDER.map((effort, index) => [effort, index]));

export function advertisedEfforts(values: readonly unknown[]): EffortValue[] {
  const len = values.length;
  if (len === 0) return [];
  const kept: EffortValue[] = [];
  let seen: Set<string> | undefined;
  for (let i = 0; i < len; i += 1) {
    const value = values[i];
    if (typeof value !== "string" || value.length === 0 || value.length > 64 || NOT_LEVELS.has(value)) continue;
    if (seen) {
      if (seen.has(value)) continue;
      seen.add(value);
    } else if (kept.length < 12) {
      if (kept.includes(value)) continue;
    } else {
      seen = new Set<string>(kept);
      if (seen.has(value)) continue;
      seen.add(value);
    }
    kept.push(value);
  }
  if (kept.length === 1 && !EFFORT_ORDER_RANK.has(kept[0]!)) return [];
  return kept;
}

/** `advertisedEfforts`, the known levels first in their order and the rest after, as advertised. */
export function orderedEfforts(values: readonly unknown[]): EffortValue[] {
  const kept = advertisedEfforts(values);
  if (kept.length <= 1) return kept;
  const knownSlots = allocArray<EffortValue | undefined>(EFFORT_ORDER.length);
  let knownCount = 0;
  let extra: EffortValue[] | undefined;
  for (let i = 0; i < kept.length; i += 1) {
    const effort = kept[i]!;
    const rank = EFFORT_ORDER_RANK.get(effort);
    if (rank !== undefined) {
      knownSlots[rank] = effort;
      knownCount += 1;
    } else {
      extra ??= [];
      extra.push(effort);
    }
  }
  const out: EffortValue[] = [];
  if (knownCount > 0) {
    for (let i = 0; i < knownSlots.length; i += 1) {
      const slot = knownSlots[i];
      if (slot !== undefined) out.push(slot);
    }
  }
  if (extra) {
    for (let i = 0; i < extra.length; i += 1) out.push(extra[i]!);
  }
  return out;
}

/** A host payload when it is a schema 1 catalog, else undefined (the page keeps what it has). */
export function readModelCatalog(value: unknown): ModelCatalog | undefined {
  if (!isRecord(value) || value.schemaVersion !== 1 || !Array.isArray(value.harnesses)) return undefined;
  if (!isRecord(value.models) || !isRecord(value.providers)) return undefined;
  const rawHarnesses = value.harnesses as unknown[];
  const harnesses: CatalogHarness[] = [];
  for (let i = 0; i < rawHarnesses.length; i += 1) {
    const candidate = rawHarnesses[i];
    if (isCatalogHarness(candidate)) harnesses.push(withoutDisabled(candidate));
  }
  const { searchWords: rawWords, ...rest } = value as ModelCatalog;
  const searchWords = readSearchWords(rawWords);
  return { ...rest, ...(searchWords ? { searchWords } : {}), harnesses: withProviderHarnesses(harnesses) };
}

/** A catalog's `searchWords` with only well-formed tables kept (string lists by id); a malformed one
 *  is left out, never the catalog: the built-in words still stand. */
function readSearchWords(value: unknown): SearchWords | undefined {
  if (!isRecord(value)) return undefined;
  const table = (raw: unknown) => {
    if (!isRecord(raw)) return undefined;
    const out: Record<string, string[]> = {};
    let hasAny = false;
    for (const id in raw) {
      if (!Object.hasOwn(raw, id)) continue;
      const words = raw[id];
      if (!Array.isArray(words)) continue;
      let kept: string[] | undefined;
      for (let i = 0; i < words.length; i += 1) {
        const word = words[i];
        if (typeof word === "string" && word.length <= 64) {
          kept ??= [];
          kept.push(word);
        }
      }
      if (kept) {
        out[id] = kept;
        hasAny = true;
      }
    }
    return hasAny ? out : undefined;
  };
  const efforts = table(value.efforts);
  const modes = table(value.modes);
  const models = table(value.models);
  if (!efforts && !modes && !models) return undefined;
  return { ...(efforts ? { efforts } : {}), ...(modes ? { modes } : {}), ...(models ? { models } : {}) };
}

/** The picker's search words: the catalog's, with each catalog model's `aliases` added to its names.
 *  One value per catalog, so a picker catalog built again for the same catalog keeps its search index. */
const searchWordsOf = new WeakMap<ModelCatalog, { words: SearchWords | undefined }>();
function pickerSearchWords(catalog: ModelCatalog): SearchWords | undefined {
  let kept = searchWordsOf.get(catalog);
  if (!kept) searchWordsOf.set(catalog, (kept = { words: catalogSearchWords(catalog) }));
  return kept.words;
}

function catalogSearchWords(catalog: ModelCatalog): SearchWords | undefined {
  const models: Record<string, string[]> = {};
  let hasModels = false;
  const baseModels = catalog.searchWords?.models;
  if (baseModels) {
    for (const id in baseModels) {
      if (!Object.hasOwn(baseModels, id)) continue;
      models[id] = baseModels[id]!.slice();
      hasModels = true;
    }
  }
  for (let h = 0; h < catalog.harnesses.length; h += 1) {
    const harnessModels = catalog.harnesses[h]!.models;
    for (let m = 0; m < harnessModels.length; m += 1) {
      const model = harnessModels[m]!;
      const aliases = model.aliases;
      if (!aliases || aliases.length === 0) continue;
      const existing = Object.hasOwn(models, model.id) ? models[model.id] : undefined;
      const merged: string[] = [];
      const seen = new Set<string>();
      if (existing) {
        for (let i = 0; i < existing.length; i += 1) {
          const word = existing[i]!;
          if (!seen.has(word)) {
            seen.add(word);
            merged.push(word);
          }
        }
      }
      for (let i = 0; i < aliases.length; i += 1) {
        const alias = aliases[i]!;
        if (!seen.has(alias)) {
          seen.add(alias);
          merged.push(alias);
        }
      }
      models[model.id] = merged;
      hasModels = true;
    }
  }
  if (!catalog.searchWords && !hasModels) return undefined;
  return { ...catalog.searchWords, ...(hasModels ? { models } : {}) };
}

/** Drops the models the catalog disabled, and a default model that is one of them. */
function withoutDisabled(harness: CatalogHarness): CatalogHarness {
  let disabled: Set<string> | undefined;
  const rawModels = harness.models;
  for (let i = 0; i < rawModels.length; i += 1) {
    const model = rawModels[i];
    if (model?.status === "disabled") {
      disabled ??= new Set();
      disabled.add(model.id);
    }
  }
  if (!disabled) return harness;
  const kept: typeof rawModels = [];
  for (let i = 0; i < rawModels.length; i += 1) {
    const model = rawModels[i]!;
    if (!disabled.has(model.id)) kept.push(model);
  }
  const { defaultModel, ...rest } = harness;
  return {
    ...rest,
    models: kept,
    ...(defaultModel && !disabled.has(defaultModel) ? { defaultModel } : {}),
  };
}

function hasOwnKeys(obj: Record<string, unknown> | undefined): boolean {
  if (!obj) return false;
  for (const key in obj) {
    if (Object.hasOwn(obj, key)) return true;
  }
  return false;
}

/** Applies cmux.json `agentPane.models` to a catalog. Bad entries are skipped and reported. */
export function applyUserLayer(catalog: ModelCatalog, user: unknown): ModelCatalog {
  if (!isRecord(user)) return catalog;
  const harnessConfig = isRecord(user.harnesses) ? user.harnesses : undefined;
  const overrides = isRecord(user.overrides) ? user.overrides : undefined;
  const hasHarnessCfg = hasOwnKeys(harnessConfig);
  const hasOvr = hasOwnKeys(overrides);
  if (!hasHarnessCfg && !hasOvr) return catalog;

  const diagnostics: { path: string; message: string }[] = catalog.diagnostics ? [...catalog.diagnostics] : [];
  let harnesses: CatalogHarness[];
  if (hasHarnessCfg) {
    const entries: Array<{ harness: CatalogHarness; order: number }> = [];
    let needsSort = false;
    let prevOrder = -Infinity;
    for (let i = 0; i < catalog.harnesses.length; i += 1) {
      const harness = catalog.harnesses[i]!;
      const config = harnessConfig![harness.id];
      if (isRecord(config) && config.hidden === true) continue;
      const order = orderOf(config, entries.length);
      if (order < prevOrder) needsSort = true;
      prevOrder = order;
      entries.push({ harness: withHarnessConfig(harness, config), order });
    }
    if (needsSort) entries.sort((a, b) => a.order - b.order);
    harnesses = allocArray<CatalogHarness>(entries.length);
    for (let i = 0; i < entries.length; i += 1) harnesses[i] = entries[i]!.harness;
  } else {
    harnesses = catalog.harnesses.slice();
  }

  if (hasOvr) {
    const clonedModels = new Set<number>();
    const ensureMutableHarness = (idx: number): CatalogHarness => {
      if (!clonedModels.has(idx)) {
        const current = harnesses[idx]!;
        harnesses[idx] = { ...current, models: current.models.slice() };
        clonedModels.add(idx);
      }
      return harnesses[idx]!;
    };
    for (const [key, raw] of Object.entries(overrides!)) {
      const slash = key.indexOf("/");
      if (slash <= 0 || slash === key.length - 1 || !isRecord(raw)) {
        diagnostics.push({
          path: `agentPane.models.overrides.${key}`,
          message: 'expected "<harness>/<model>": {…}',
        });
        continue;
      }
      const harnessId = key.slice(0, slash);
      const modelId = key.slice(slash + 1);
      if (harnessId === "*") {
        for (let i = 0; i < harnesses.length; i += 1) {
          applyModelOverride(harnesses[i]!, modelId, raw, false, () => ensureMutableHarness(i));
        }
      } else {
        for (let i = 0; i < harnesses.length; i += 1) {
          if (harnesses[i]!.id === harnessId) {
            applyModelOverride(harnesses[i]!, modelId, raw, true, () => ensureMutableHarness(i));
          }
        }
      }
    }
  }
  return { ...catalog, harnesses, ...(diagnostics.length > 0 ? { diagnostics } : {}) };
}

function withHarnessConfig(harness: CatalogHarness, config: unknown): CatalogHarness {
  if (!isRecord(config)) return harness;
  const trimmedName = typeof config.name === "string" ? config.name.trim() : "";
  const hasName = trimmedName.length > 0;
  const hasDefault = typeof config.defaultModel === "string" && config.defaultModel.length > 0;
  if (!hasName && !hasDefault) return harness;
  const copy: CatalogHarness = { ...harness };
  if (hasName) copy.name = trimmedName;
  if (hasDefault) copy.defaultModel = config.defaultModel as string;
  return copy;
}

function orderOf(config: unknown, index: number): number {
  return isRecord(config) && typeof config.order === "number" && Number.isFinite(config.order)
    ? config.order - 0.5
    : index;
}

/** A known model takes the fields; an unknown one is added, but only to a harness the key names
 *  directly (a "*" key never invents a model in every harness). */
function applyModelOverride(
  harness: CatalogHarness,
  modelId: string,
  raw: Record<string, unknown>,
  add: boolean,
  getMutable: () => CatalogHarness,
): void {
  const models = harness.models;
  let index = -1;
  for (let i = 0; i < models.length; i += 1) {
    const model = models[i]!;
    if (model.id === modelId || (model.aliases !== undefined && model.aliases.includes(modelId))) {
      index = i;
      break;
    }
  }
  if (raw.hidden === true) {
    if (index >= 0) getMutable().models.splice(index, 1);
    return;
  }
  const fields = modelFields(raw);
  if (index >= 0) {
    const mutable = getMutable();
    mutable.models[index] = { ...mutable.models[index]!, ...fields };
  } else if (add) {
    const name = fields.name ?? modelId;
    getMutable().models.push({ id: modelId, shortName: name, ...fields, name });
  }
}

function modelFields(raw: Record<string, unknown>): Partial<HarnessModel> {
  const fields: Partial<HarnessModel> = {};
  for (const key of ["name", "shortName", "family", "provider"] as const)
    if (typeof raw[key] === "string" && (raw[key] as string).trim()) fields[key] = (raw[key] as string).trim();
  if (Array.isArray(raw.efforts)) fields.efforts = orderedEfforts(raw.efforts as unknown[]);
  if (typeof raw.defaultEffort === "string" && advertisedEfforts([raw.defaultEffort]).length === 1)
    fields.defaultEffort = raw.defaultEffort;
  if (typeof raw.fast === "boolean") fields.fast = raw.fast;
  if (typeof raw.inlineFast === "boolean") fields.inlineFast = raw.inlineFast;
  if (typeof raw.contextWindow === "number" && Number.isInteger(raw.contextWindow) && raw.contextWindow > 0)
    fields.contextWindow = raw.contextWindow;
  return fields;
}

export type PickerInputs = {
  catalog: ModelCatalog;
  /** cmux.json `agentPane.models` (unchecked); it wins over the catalog and declared metadata. */
  user?: unknown;
  /** acpmux's harnesses and probed models (snapshot.catalog), each with its `family` when known. */
  acpmux: AcpmuxCatalog;
  /** The attached session: its harness and live config options win for effort and fast mode.
   *  `model` is the model it reports running (summary.model), also when no model option names it. */
  session?: { harness?: string; model?: string; configOptions?: ConfigOptions };
  /** Profiles whose chats' last turn completed, the latest first (workedProfiles). */
  worked?: string[];
  provisional?: boolean;
};

type Worked = { harness?: string; updatedAt?: number; worked?: boolean };
/// Each profile's newest chat whose last turn completed: its time and place in the list.
type WorkedBest = ReadonlyMap<string, { time: number; at: number }>;
/// What `workedProfiles` found per list it read, which a list made from one in place (sessionIndex.ts
/// `noteReplaced`) updates at the replaced entries.
const workedOf = new WeakMap<readonly Worked[], WorkedBest>();
const workedSortedOf = new WeakMap<readonly Worked[], string[]>();

/** The profiles of the chats whose last turn completed, most recently updated first, each once. */
export function workedProfiles(sessions: readonly Worked[]) {
  // A stable sort of the completed chats, newest first, and each profile's first: each profile at
  // its newest chat (the first in the list of those as new), ordered by that chat's time, then its
  // place. Kept per profile, so one chat's change costs that chat, not a sort of every listed chat.
  const cachedSorted = workedSortedOf.get(sessions);
  if (cachedSorted) return cachedSorted.slice();
  let best = workedOf.get(sessions);
  if (!best) workedOf.set(sessions, (best = workedBest(sessions)));
  const sorted = [...best].sort(([, a], [, b]) => b.time - a.time || a.at - b.at).map(([harness]) => harness);
  workedSortedOf.set(sessions, sorted);
  return sorted.slice();
}

function workedBest(sessions: readonly Worked[]): WorkedBest {
  const made = replacedFrom(sessions, (list) => list !== sessions && workedOf.has(list));
  if (made) {
    const best = new Map(workedOf.get(made.from)!);
    let whole = false;
    for (const at of made.at) {
      const before = made.from[at];
      const was = before?.worked && before.harness ? best.get(before.harness) : undefined;
      const entry = sessions[at]!;
      const time = entry.updatedAt ?? 0;
      if (was?.at === at) {
        // A profile's newest chat changed: it stays so only while still newest (same profile, completed, no older).
        if (entry.worked && entry.harness === before!.harness && time >= was.time)
          best.set(entry.harness!, { time, at });
        else whole = true;
        continue;
      }
      if (!entry.worked || !entry.harness) continue;
      const now = best.get(entry.harness);
      if (!now || time > now.time || (time === now.time && at < now.at)) best.set(entry.harness, { time, at });
    }
    if (!whole) return best;
  }
  const best = new Map<string, { time: number; at: number }>();
  sessions.forEach((entry, at) => {
    if (!entry.worked || !entry.harness) return;
    const time = entry.updatedAt ?? 0;
    const now = best.get(entry.harness);
    if (!now || time > now.time) best.set(entry.harness, { time, at });
  });
  return best;
}

/** Joins the catalog with what acpmux reports (CONTRACT section 3, join rules 1-6). */
export function buildPickerCatalog({
  catalog,
  user,
  acpmux,
  session,
  worked = [],
  provisional = false,
}: PickerInputs): PickerCatalog {
  // A chat folder's own profiles stay out of the join: the picker lists them on their own, and a
  // folder profile must never stand in for a catalog harness of its family.
  // A router can report the same family as a real launcher. Exclude it before choosing that
  // family's representative, so it cannot replace or hide the actual harness.
  // A catalog harness whose own profile acpmux lists as no picker choice (`pickerHidden`: the cmux
  // model router, Claude Code's automatic fallback, whose catalog entry is the router's model list)
  // is no harness of the picker either: it drew a second Claude Code tab under DeepSeek.
  const hiddenProfiles = new Set<string>();
  const filteredAcpmux: AcpmuxHarness[] = [];
  let shared: AcpmuxHarness | undefined;
  for (let i = 0; i < acpmux.length; i += 1) {
    const entry = acpmux[i]!;
    if (entry.folder) continue;
    if (entry.pickable === false) hiddenProfiles.add(entry.id);
    if (isModelRouterKind(entry.kind)) continue;
    filteredAcpmux.push(entry);
    if (!shared && entry.id === "opencode" && !entry.endpoint && !entry.unavailable) {
      shared = entry;
    }
  }
  // OpenCode exposes a shared menu. Provider tabs must keep the qualified
  // launch id and its own variants, never another provider's default.
  for (let i = 0; i < filteredAcpmux.length; i += 1) {
    const row = filteredAcpmux[i]!;
    if (row.endpoint) continue;
    // Saved registry profiles infer the first word as their family. Discovery reports the
    // full id. Match both without folding the separate legacy "kimi" CLI into Kimi Code.
    if (row.id === "kimi-code" || row.id === "qwen-code" || row.id === "factory-droid") {
      const dash = row.id.indexOf("-");
      if (!row.family || row.family === row.id.slice(0, dash)) {
        filteredAcpmux[i] = { ...row, family: row.id };
      }
      continue;
    }
    if (row.id !== "openrouter" && row.id !== "github-copilot") continue;
    const prefix = `${row.id}/`;
    const belongs = (id: string) => id.startsWith(prefix);
    const live =
      session?.harness === row.id
        ? session.configOptions?.find((option) => option.category === "model" || option.id === "model")?.options
        : undefined;
    if (live?.length && live.some((option) => option.value.includes("/"))) {
      const previous = new Map<string, AcpmuxModel>();
      for (let j = 0; j < row.models.length; j += 1) previous.set(row.models[j]!.id, row.models[j]!);
      const models: AcpmuxModel[] = [];
      const topModels: string[] = [];
      for (let j = 0; j < live.length; j += 1) {
        const opt = live[j]!;
        if (!opt.value.startsWith(prefix)) continue;
        const m = previous.get(opt.value) ?? { id: opt.value, name: opt.name || opt.value };
        models.push(m);
        topModels.push(m.id);
      }
      filteredAcpmux[i] = { ...row, models, topModels };
      continue;
    }
    const own = row.models.filter((model) => model.id.startsWith(prefix));
    const source = own.length || row.topModels !== undefined || !shared ? row : shared;
    const models = source === row ? own : source.models.filter((model) => model.id.startsWith(prefix));
    // Named, non-OpenCode profiles may report native ids. Keep their explicit
    // unqualified choices, but never borrow a different provider's ids.
    if (
      !models.length &&
      row.models.length &&
      row.models.every((model) => !model.id.includes("/") && !isDefaultChoice(model))
    )
      continue;
    if (!models.length && !row.models.length && row.topModels === undefined) continue;
    filteredAcpmux[i] = {
      ...row,
      models,
      topModels: source.topModels?.filter(belongs) ?? models.map((model) => model.id),
    };
  }
  acpmux = filteredAcpmux;
  const layered = applyUserLayer(catalog, user);
  const overrides = userOverrides(user);
  const sourceIndexes = getCatalogIndexes(catalog);
  const layeredIndexes = layered === catalog ? sourceIndexes : getCatalogIndexes(layered);
  const join: Join = {
    catalog: layered,
    sourceCatalog: catalog,
    session,
    worked,
    harnessSettings: isRecord(user) && isRecord(user.harnesses) ? user.harnesses : EMPTY_RECORD,
    overrides,
    hasOverrides: hasOwnKeys(overrides),
    releaseNameKeys: sourceIndexes.releaseNameKeys,
    sourceHarnesses: sourceIndexes.sourceHarnesses,
    sourceCatalogModels: sourceIndexes.sourceCatalogModels,
    layeredCatalogByFamily: layeredIndexes.catalogByFamily,
    layeredIndexes,
    bundledCatalogModels: bundledCatalogFallback
      ? getCatalogIndexes(bundledCatalogFallback).sourceCatalogModels
      : undefined,
  };
  const hidden = hiddenHarnesses(user);
  const acpmuxByFamily = new Map<string, Array<{ entry: AcpmuxHarness; index: number }>>();
  for (let index = 0; index < acpmux.length; index += 1) {
    const entry = acpmux[index]!;
    if (entry.endpoint) continue;
    const fam = familyOf(entry);
    const list = acpmuxByFamily.get(fam);
    if (list) list.push({ entry, index });
    else acpmuxByFamily.set(fam, [{ entry, index }]);
  }
  const membersForFamilies = (families: readonly string[]): AcpmuxHarness[] => {
    if (families.length === 0) return [];
    if (families.length === 1) {
      const list = acpmuxByFamily.get(families[0]!);
      return list ? list.map((item) => item.entry) : [];
    }
    const seenFamilies = new Set<string>();
    const collected: Array<{ entry: AcpmuxHarness; index: number }> = [];
    for (const fam of families) {
      if (seenFamilies.has(fam)) continue;
      seenFamilies.add(fam);
      const list = acpmuxByFamily.get(fam);
      if (list) for (const item of list) collected.push(item);
    }
    if (collected.length > 1) collected.sort((a, b) => a.index - b.index);
    return collected.map((item) => item.entry);
  };
  const covered = new Set<string>();
  const harnesses: CatalogHarness[] = [];
  for (let i = 0; i < layered.harnesses.length; i += 1) {
    const harness = layered.harnesses[i]!;
    const members = membersForFamilies(harness.families);
    for (let j = 0; j < members.length; j += 1) covered.add(members[j]!.id);
    // The remote feed's `cmux` entry is the model router's list, never a CLI a person installs on this Mac:
    // drop it unless acpmux actually serves an installed, pickable `cmux` harness (avoids "Cmux not installed").
    if ((harness.id === "cmux" || hiddenProfiles.has(harness.id)) && !members.some(entryPickable)) continue;
    harnesses.push(catalogHarness(harness, members, join));
  }
  // A profile whose family a hidden catalog harness covers stays hidden with it.
  if (hidden.size > 0) {
    for (const harness of catalog.harnesses) {
      if (!hidden.has(harness.id)) continue;
      for (const fam of harness.families) {
        const list = acpmuxByFamily.get(fam);
        if (list) for (const item of list) covered.add(item.entry.id);
      }
    }
  }
  for (const entry of acpmux) {
    if (!covered.has(entry.id) && !hidden.has(entry.id)) harnesses.push(uncataloguedHarness(entry, join));
  }
  const searchWords = pickerSearchWords(catalog);
  return { harnesses, provisional, ...(searchWords ? { searchWords } : {}) };
}

type CatalogIndexes = {
  releaseNameKeys: Map<string, Set<string>>;
  sourceHarnesses: Map<string, CatalogHarness>;
  sourceCatalogModels: Map<string, Map<string, HarnessModel>>;
  catalogByFamily: Map<string, CatalogHarness>;
  uninstalledProbeModels?: Map<string, { bundled: ModelCatalog | undefined; models: PickerModel[] }>;
};

type FeedIndex = {
  byProvider: Map<string, Array<{ model: AcpmuxModel; order: number }>>;
  byHarness: Map<string, AcpmuxModel[]>;
};

type Join = {
  catalog: ModelCatalog;
  /** The unlayered catalog keeps alias declarations that hidden overrides remove from `catalog`. */
  sourceCatalog: ModelCatalog;
  session: PickerInputs["session"];
  worked: string[];
  harnessSettings: Record<string, unknown>;
  overrides: Record<string, Record<string, unknown>>;
  hasOverrides: boolean;
  /** Each catalog release's normalized names, before the user layer renames it: what a harness
   *  alias's reported name is matched against (`foldAliases`). */
  releaseNameKeys: Map<string, Set<string>>;
  sourceHarnesses: Map<string, CatalogHarness>;
  sourceCatalogModels: Map<string, Map<string, HarnessModel>>;
  layeredCatalogByFamily: Map<string, CatalogHarness>;
  layeredIndexes: CatalogIndexes;
  bundledCatalogModels: Map<string, Map<string, HarnessModel>> | undefined;
};

const EMPTY_STRING_SET: ReadonlySet<string> = new Set();
const EMPTY_RECORD: Record<string, unknown> = Object.freeze({});
const EMPTY_OVERRIDES: Record<string, Record<string, unknown>> = Object.freeze({});
const EMPTY_PROBED_MAP: ReadonlyMap<string, AcpmuxModel> = new Map();
const EMPTY_REPORTED_MAP: Map<string, string> = new Map();

const catalogIndexesOf = new WeakMap<ModelCatalog, CatalogIndexes>();
const feedIndexOf = new WeakMap<Record<string, ModelInfo>, FeedIndex>();

function getCatalogIndexes(catalog: ModelCatalog): CatalogIndexes {
  let cached = catalogIndexesOf.get(catalog);
  if (cached) return cached;

  const releaseNameKeys = new Map<string, Set<string>>();
  const sourceHarnesses = new Map<string, CatalogHarness>();
  const sourceCatalogModels = new Map<string, Map<string, HarnessModel>>();
  const catalogByFamily = new Map<string, CatalogHarness>();

  const harnesses = catalog.harnesses;
  for (let i = 0; i < harnesses.length; i += 1) {
    const harness = harnesses[i]!;
    const firstHarness = !sourceHarnesses.has(harness.id);
    if (firstHarness) sourceHarnesses.set(harness.id, harness);
    if (harness.modelSource === "catalog") {
      for (let j = 0; j < harness.families.length; j += 1) {
        const fam = harness.families[j]!;
        if (!catalogByFamily.has(fam)) catalogByFamily.set(fam, harness);
      }
    }
    let byModel: Map<string, HarnessModel> | undefined;
    if (firstHarness) {
      byModel = new Map<string, HarnessModel>();
      sourceCatalogModels.set(harness.id, byModel);
    }
    const models = harness.models;
    for (let j = 0; j < models.length; j += 1) {
      const model = models[j]!;
      if (byModel && !byModel.has(model.id)) byModel.set(model.id, model);
      let keySet = releaseNameKeys.get(model.id);
      if (!keySet) {
        keySet = new Set();
        releaseNameKeys.set(model.id, keySet);
      }
      if (model.name) {
        const k = nameKey(model.name);
        if (k) keySet.add(k);
      }
      if (model.shortName) {
        const k = nameKey(model.shortName);
        if (k) keySet.add(k);
      }
    }
  }

  cached = { releaseNameKeys, sourceHarnesses, sourceCatalogModels, catalogByFamily };
  catalogIndexesOf.set(catalog, cached);
  return cached;
}

function indexProbedById(probed: readonly AcpmuxModel[]): Map<string, AcpmuxModel> {
  const map = new Map<string, AcpmuxModel>();
  for (let i = 0; i < probed.length; i += 1) {
    const probe = probed[i]!;
    if (!map.has(probe.id)) map.set(probe.id, probe);
  }
  return map;
}

function userOverrides(user: unknown): Join["overrides"] {
  if (!isRecord(user) || !isRecord(user.overrides)) return EMPTY_OVERRIDES;
  let out: Record<string, Record<string, unknown>> | undefined;
  for (const key in user.overrides) {
    if (!Object.hasOwn(user.overrides, key)) continue;
    const val = user.overrides[key];
    if (isRecord(val)) {
      out ??= {};
      out[key] = val;
    }
  }
  return out ?? EMPTY_OVERRIDES;
}

function hiddenHarnesses(user: unknown): ReadonlySet<string> {
  if (!isRecord(user) || !isRecord(user.harnesses)) return EMPTY_STRING_SET;
  let out: Set<string> | undefined;
  for (const id in user.harnesses) {
    if (!Object.hasOwn(user.harnesses, id)) continue;
    const value = user.harnesses[id];
    if (isRecord(value) && value.hidden === true) {
      out ??= new Set();
      out.add(id);
    }
  }
  return out ?? EMPTY_STRING_SET;
}

function probeHasDeclaredFields(probe: AcpmuxModel): boolean {
  const raw = probe as unknown as Record<string, unknown>;
  return (
    raw.shortName !== undefined ||
    raw.family !== undefined ||
    raw.efforts !== undefined ||
    raw.defaultEffort !== undefined ||
    raw.fast !== undefined ||
    raw.inlineFast !== undefined ||
    raw.contextWindow !== undefined ||
    probe.serviceTiers !== undefined
  );
}

/** Catalog values, then what the profile declared, then the user's override fields. */
function layeredModel(
  model: HarnessModel,
  harnessId: string,
  probe: AcpmuxModel | undefined,
  join: Join,
): HarnessModel & { own?: Own } {
  const hasProbeMeta = probe !== undefined && probeHasDeclaredFields(probe);
  if (!hasProbeMeta && !join.hasOverrides) return model;
  // A profile declares metadata, not the model's identity: its name and provider stay the catalog's.
  let declared: Partial<HarnessModel> | undefined;
  if (hasProbeMeta) {
    declared = modelFields(probe as unknown as Record<string, unknown>);
    delete declared.name;
    delete declared.provider;
    if (probe!.serviceTiers) declared.serviceTiers = probe!.serviceTiers;
  }
  let fields: Partial<HarnessModel> | undefined;
  if (join.hasOverrides) {
    // An override of a catalog alias ("<harness>/opus") is one of its release, as applyUserLayer has it.
    let user: Record<string, unknown> | undefined;
    if (model.aliases) {
      for (let i = 0; i < model.aliases.length; i += 1) {
        const alias = model.aliases[i]!;
        const star = join.overrides[`*/${alias}`];
        if (star) Object.assign((user ??= {}), star);
        const scoped = join.overrides[`${harnessId}/${alias}`];
        if (scoped) Object.assign((user ??= {}), scoped);
      }
    }
    const starId = join.overrides[`*/${model.id}`];
    if (starId) Object.assign((user ??= {}), starId);
    const scopedId = join.overrides[`${harnessId}/${model.id}`];
    if (scopedId) Object.assign((user ??= {}), scopedId);
    if (user) fields = modelFields(user);
  }
  if (!declared && !fields) return model;
  const existingOwn = (model as { own?: Own }).own;
  const ownEfforts = Boolean(existingOwn?.efforts || declared?.efforts || fields?.efforts);
  const ownFast = Boolean(existingOwn?.fast || declared?.fast !== undefined || fields?.fast !== undefined);
  const result: HarnessModel & { own?: Own } = { ...model, ...declared, ...fields };
  if (ownEfforts || ownFast) {
    const own: Own = {};
    if (ownEfforts) own.efforts = true;
    if (ownFast) own.fast = true;
    result.own = own;
  }
  return result;
}

function catalogHarness(harness: CatalogHarness, members: AcpmuxHarness[], join: Join): PickerHarness {
  const { session } = join;
  // The shown chat's profile, else the one this person's chats last finished a turn on (claude-sr
  // where only the subrouter is signed in), never a bare harness its chats only failed on.
  let chosen = session?.harness !== undefined ? members.find((entry) => entry.id === session.harness) : undefined;
  if (!chosen) {
    for (const id of join.worked) {
      const entry = members.find(
        (candidate) => candidate.id === id && (!candidate.unavailable || candidate.probeFailed),
      );
      if (entry) {
        chosen = entry;
        break;
      }
    }
  }
  chosen ??= members.find((entry) => entry.id === harness.id) ?? members[0];
  const live = session?.harness !== undefined && chosen?.id === session.harness ? session.configOptions : undefined;
  const runs = chosen?.id === session?.harness ? runningModel(session, live) : undefined;
  const isUninstalledProbe = chosen === undefined && harness.modelSource === "probe";
  const probed = chosen?.models ?? (isUninstalledProbe ? feedModels(harness.id, join) : []);

  let offered: PickerModel[];
  let reported: Map<string, string> = EMPTY_REPORTED_MAP;
  let ownMenu: ReadonlyMap<string, AcpmuxModel> | undefined;

  if (isUninstalledProbe && runs === undefined && !join.hasOverrides) {
    const cache = (join.layeredIndexes.uninstalledProbeModels ??= new Map());
    const hit = cache.get(harness.id);
    if (hit && hit.bundled === bundledCatalogFallback) {
      offered = hit.models.slice();
    } else {
      const built: PickerModel[] = [];
      for (let i = 0; i < probed.length; i += 1) {
        const probe = probed[i]!;
        if (!includeReportedIdentity(probe, undefined, harness.id, undefined, join, undefined)) continue;
        built.push(probedModel(probe, harness.id, join));
      }
      cache.set(harness.id, { bundled: bundledCatalogFallback, models: built });
      offered = built.slice();
    }
  } else {
    const topModelSet = chosen?.topModels ? new Set(chosen.topModels) : undefined;
    const needsProbedById =
      probed.length > 0 &&
      (harness.modelSource === "catalog" ||
        chosen?.topModels !== undefined ||
        live !== undefined ||
        runs !== undefined);
    const probedById = needsProbedById ? indexProbedById(probed) : EMPTY_PROBED_MAP;
    // An ACP harness that reported its own menu lists only the catalog models it reported, as acpmux
    // does (models_view.rs `offered`): Codex names what this account runs, and on a ChatGPT account it
    // refuses the catalog's gpt-5.6 and gpt-5.5 ("not supported when using Codex with a ChatGPT
    // account"). Claude Code reports only its current aliases, and its older catalog releases run.
    ownMenu =
      chosen?.topModels !== undefined &&
      chosen.kind !== CLAUDE_STDIO_KIND &&
      (harness as CatalogHarness & { runsAnyModel?: boolean }).runsAnyModel !== true
        ? probedById
        : undefined;
    const listed: HarnessModel[] = [];
    const listedById = new Map<string, HarnessModel>();
    if (harness.modelSource === "catalog") {
      for (let i = 0; i < harness.models.length; i += 1) {
        const model = harness.models[i]!;
        if (!includeCatalogIdentity(model, chosen, runs, harness.id, join, topModelSet, probedById)) continue;
        if (
          ownMenu &&
          !ownMenu.has(model.id) &&
          !(model.aliases !== undefined && model.aliases.some((id) => ownMenu!.has(id))) &&
          model.id !== runs &&
          !userDeclaresModel(model.id, chosen?.id, harness.id, join)
        ) {
          continue;
        }
        listed.push(model);
        if (!listedById.has(model.id)) listedById.set(model.id, model);
      }
    }
    const needsReported =
      join.hasOverrides || listedById.size > 0 || chosen?.topModels !== undefined || live !== undefined;
    reported = needsReported ? reportedNames(probed, live) : EMPTY_REPORTED_MAP;
    const hiddenReleases = join.hasOverrides
      ? hiddenReleaseIds(harness.id, harness.id, reported, join)
      : EMPTY_STRING_SET;
    const models: PickerModel[] = allocArray<PickerModel>(listed.length);
    for (let i = 0; i < listed.length; i += 1) {
      models[i] = listedModel(listed[i]!, harness.id, probedById, join);
    }
    for (let i = 0; i < probed.length; i += 1) {
      const probe = probed[i]!;
      if (!includeReportedIdentity(probe, chosen, harness.id, runs, join, topModelSet)) continue;
      if (listedById.has(probe.id)) continue;
      if (isHiddenByUser(harness.id, probe.id, join)) continue;
      if (hiddenReleases.has(probe.id)) continue;
      models.push(probedModel(probe, harness.id, join));
    }
    addSessionModels(
      sessionMenu(live, chosen, runs),
      harness.id,
      listedById,
      join,
      probedById,
      runs,
      hiddenReleases,
      models,
    );
    const releases = listedById.size > 0 ? models.filter((model) => listedById.has(model.id)) : [];
    offered = foldAliases(models, releases, runs, reported, join, (release, alias) =>
      aliasRow(listedById, release, alias, harness.id, probedById, join),
    );
  }
  // A signed-in menu can replace the catalog default or omit an install-time fallback.
  // Keep the account's choice inside the models this picker can actually offer.
  const settings = join.harnessSettings[harness.id];
  const preferred = isRecord(settings) && typeof settings.defaultModel === "string" ? settings.defaultModel : undefined;
  const available = (id: string | undefined) => {
    if (!id) return undefined;
    for (let i = 0; i < offered.length; i += 1) {
      const model = offered[i]!;
      if (!model.unavailable && (model.id === id || model.release === id)) return model.id;
    }
    return undefined;
  };
  const defaultModel =
    available(preferred) ??
    available(probed.find((model) => model.isDefault)?.id) ??
    (ownMenu && harness.defaultModel
      ? (available(harness.defaultModel) ?? offered.find((model) => !model.unavailable && !isDefaultChoice(model))?.id)
      : harness.defaultModel);
  return {
    id: harness.id,
    name: harness.name,
    ...(chosen?.family ? { family: chosen.family } : {}),
    brand: harness.brand,
    acpmuxHarness: chosen?.id ?? null,
    installed: chosen !== undefined,
    pickable:
      harness.pickable !== false &&
      harness.kind !== "terminal" &&
      harness.kind !== "unknown" &&
      !isModelRouterKind(harness.kind) &&
      (chosen === undefined || entryPickable(chosen)),
    ...(chosen?.unavailable ? { unavailable: chosen.unavailable } : {}),
    ...(chosen?.probeFailed ? { probeFailed: true } : {}),
    ...(chosen?.signInRefusal ? { signInRefusal: true as const } : {}),
    ...(chosen?.checking && !chosen.signInRefusal ? { checking: true as const } : {}),
    ...(defaultModel ? { defaultModel } : {}),
    ...(harness.docsUrl ? { docsUrl: harness.docsUrl } : {}),
    topModels: menuModels(chosen?.topModels, live, offered, reported, join),
    models: live
      ? offered.map((model) =>
          !runs || model.id === runs || model.release === runs ? withLiveOptions(model, live) : model,
        )
      : offered,
  };
}

/**
 * What a probe harness this Mac does not have runs, from the model feed, so the picker's search
 * finds its models before its probe can name them (Lawrence 2026-11-07: "search for any model ...
 * download the relevant harness"). Deprecated models stay out; once acpmux lists the harness, its
 * own probe replaces these.
 */
function feedModels(harnessId: string, join: Join): AcpmuxModel[] {
  const providers = FEED_PROVIDERS[harnessId];
  if (!providers || providers.length === 0) return [];
  const catalogModels = join.catalog.models;
  let feedIndex = feedIndexOf.get(catalogModels);
  if (!feedIndex) {
    const byProvider = new Map<string, Array<{ model: AcpmuxModel; order: number }>>();
    let order = 0;
    for (const id in catalogModels) {
      if (!Object.hasOwn(catalogModels, id)) continue;
      const info = catalogModels[id]!;
      if (info.status === "deprecated") continue;
      const slash = id.indexOf("/");
      const provider = slash >= 0 ? id.slice(0, slash) : "";
      const entry = { model: { id, name: info.name }, order: order++ };
      const list = byProvider.get(provider);
      if (list) list.push(entry);
      else byProvider.set(provider, [entry]);
    }
    feedIndex = { byProvider, byHarness: new Map() };
    feedIndexOf.set(catalogModels, feedIndex);
  }
  const cached = feedIndex.byHarness.get(harnessId);
  if (cached) return cached;

  let result: AcpmuxModel[];
  if (providers.length === 1) {
    const list = feedIndex.byProvider.get(providers[0]!);
    result = list ? list.map((entry) => entry.model) : [];
  } else {
    const seen = new Set<string>();
    const collected: Array<{ model: AcpmuxModel; order: number }> = [];
    for (let i = 0; i < providers.length; i += 1) {
      const provider = providers[i]!;
      if (seen.has(provider)) continue;
      seen.add(provider);
      const list = feedIndex.byProvider.get(provider);
      if (list) {
        for (let j = 0; j < list.length; j += 1) collected.push(list[j]!);
      }
    }
    if (collected.length > 1) collected.sort((a, b) => a.order - b.order);
    result = allocArray<AcpmuxModel>(collected.length);
    for (let i = 0; i < collected.length; i += 1) result[i] = collected[i]!.model;
  }
  feedIndex.byHarness.set(harnessId, result);
  return result;
}

function uncataloguedHarness(entry: AcpmuxHarness, join: Join): PickerHarness {
  const live = entry.id === join.session?.harness ? join.session.configOptions : undefined;
  const runs = entry.id === join.session?.harness ? runningModel(join.session, live) : undefined;
  // A profile of a catalogued agent ("claude-sr2" is Claude Code) runs that agent's releases: they
  // name the release its session pins, and the aliases the agent names as one fold into it.
  const key = !entry.endpoint ? agentKey(familyOf(entry)) : undefined;
  const kin = key !== undefined ? join.layeredCatalogByFamily.get(key) : undefined;
  const probedById = indexProbedById(entry.models);
  const topModelSet = entry.topModels ? new Set(entry.topModels) : undefined;
  const reported = reportedNames(entry.models, live);
  const hiddenReleases = join.hasOverrides ? hiddenReleaseIds(entry.id, kin?.id, reported, join) : EMPTY_STRING_SET;
  const hiddenReportedKeys = join.hasOverrides ? collectHiddenReportedKeys(entry.id, reported, join) : undefined;
  const kinId = kin?.id ?? entry.id;
  // A release the user hid here, by its id, a catalog alias or an alias the harness reports as it,
  // is not one of this profile's releases (applyUserLayer drops it so from its own harness).
  const listed: HarnessModel[] = [];
  const listedById = new Map<string, HarnessModel>();
  if (kin) {
    for (let i = 0; i < kin.models.length; i += 1) {
      const model = kin.models[i]!;
      if (
        includeCatalogIdentity(model, entry, runs, kinId, join, topModelSet, probedById) &&
        !isModelHiddenById(entry.id, model, join) &&
        !matchesAnyReleaseKey(hiddenReportedKeys, model, join)
      ) {
        listed.push(model);
        if (!listedById.has(model.id)) listedById.set(model.id, model);
      }
    }
  }
  const models: PickerModel[] = [];
  for (let i = 0; i < entry.models.length; i += 1) {
    const probe = entry.models[i]!;
    if (!includeReportedIdentity(probe, entry, kinId, runs, join, topModelSet)) continue;
    if (isHiddenByUser(entry.id, probe.id, join) || hiddenReleases.has(probe.id)) continue;
    models.push(probedModel(probe, entry.id, join, kin?.id));
  }
  if (join.hasOverrides) {
    const modelIds = new Set<string>();
    for (let i = 0; i < models.length; i += 1) modelIds.add(models[i]!.id);
    for (const model of listed) {
      if (
        !userDeclaresModel(model.id, entry.id, kin?.id ?? entry.id, join) &&
        !model.aliases?.some((id) => userDeclaresModel(id, entry.id, kin?.id ?? entry.id, join))
      )
        continue;
      if (!modelIds.has(model.id)) {
        modelIds.add(model.id);
        models.push(listedModel(model, entry.id, probedById, join));
      }
    }
  }
  addSessionModels(
    sessionMenu(live, entry, runs),
    entry.id,
    listedById,
    join,
    probedById,
    runs,
    hiddenReleases,
    models,
    kin?.id,
  );
  const releases = listed.map((model) => listedModel(model, entry.id, probedById, join));
  const offered = kin
    ? foldAliases(models, releases, runs, reported, join, (release, alias) =>
        aliasRow(listedById, release, alias, entry.id, probedById, join),
      )
    : models;
  const declaredBrand = entry.icon ? agentBrand(entry.icon) : undefined;
  const iconUrl = entry.icon && !declaredBrand && isIconFile(entry.icon) ? entry.icon : undefined;
  return {
    id: entry.id,
    ...(entry.endpoint ? { endpoint: true as const } : {}),
    name: agentName(entry.id, entry.name),
    ...(entry.family ? { family: entry.family } : {}),
    brand: declaredBrand ?? agentBrand(entry.id) ?? null,
    ...(iconUrl ? { iconUrl } : {}),
    acpmuxHarness: entry.id,
    installed: true,
    pickable: entryPickable(entry),
    ...(entry.unavailable ? { unavailable: entry.unavailable } : {}),
    ...(entry.probeFailed ? { probeFailed: true } : {}),
    ...(entry.signInRefusal ? { signInRefusal: true as const } : {}),
    ...(entry.checking && !entry.signInRefusal ? { checking: true as const } : {}),
    ...(kin ? { kin: kin.id } : {}),
    topModels: menuModels(entry.topModels, live, offered, reported, join),
    models: live
      ? offered.map((model) =>
          !runs || model.id === runs || model.release === runs ? withLiveOptions(model, live) : model,
        )
      : offered,
  };
}

/** Keep the harness menu's order after aliases fold into their catalog releases. */
function menuModels(
  top: readonly string[] | undefined,
  options: ConfigOptions | undefined,
  models: PickerModel[],
  reported: Map<string, string>,
  join: Join,
): string[] | undefined {
  const option = options?.find((choice) => choice.category === "model" || choice.id === "model");
  const ids = top ?? option?.options?.map((choice) => choice.value);
  if (!ids) return undefined;
  if (ids.length === 0 || models.length === 0) return [];

  const byIdOrRelease = new Map<string, PickerModel>();
  const byNameKey = new Map<string, PickerModel>();
  const wideById = new Map<string, PickerModel>();
  for (const choice of models) {
    if (!byIdOrRelease.has(choice.id)) byIdOrRelease.set(choice.id, choice);
    if (choice.release !== undefined && !byIdOrRelease.has(choice.release)) byIdOrRelease.set(choice.release, choice);
    const releaseId = choice.release ?? choice.id;
    const knownKeys = join.releaseNameKeys.get(releaseId);
    if (knownKeys) {
      for (const k of knownKeys) if (!byNameKey.has(k)) byNameKey.set(k, choice);
    } else {
      const k1 = nameKey(choice.name);
      if (k1 && !byNameKey.has(k1)) byNameKey.set(k1, choice);
      const k2 = nameKey(choice.shortName);
      if (k2 && !byNameKey.has(k2)) byNameKey.set(k2, choice);
    }
    if (choice.contextWindow === 1_000_000 && !wideById.has(choice.id)) wideById.set(choice.id, choice);
  }

  const out: string[] = [];
  const seen = new Set<string>();
  for (const id of ids) {
    // A 1M option of a release whose own context is 1M (Fable 5.2) is that release's row once
    // `foldAliases` folds it into the release a session runs.
    let model = byIdOrRelease.get(id);
    if (!model) {
      const key = nameKey(reported.get(id));
      if (key) model = byNameKey.get(key);
    }
    if (!model && id.endsWith("[1m]")) {
      model = wideById.get(id.slice(0, -4));
    }
    if (model && !isDefaultChoice(model) && !seen.has(model.id)) {
      seen.add(model.id);
      out.push(model.id);
    }
  }
  return out;
}

/**
 * One catalog model, by its own id. A catalog alias is never used to guess what a harness alias
 * runs: that depends on the installed harness (Claude Code 2.1.287's `haiku` is Haiku 4.5,
 * 2.1.295's is Haiku 5.5), so only the harness's own report names an alias (`foldAliases`).
 */
function listedModel(
  model: HarnessModel,
  harnessId: string,
  probedById: ReadonlyMap<string, AcpmuxModel>,
  join: Join,
): PickerModel {
  const probe = probedById.get(model.id);
  return pickerModel(
    layeredModel(model, harnessId, probe, join),
    join.catalog,
    probe?.unavailable,
    probe?.codexUpdateVersion,
  );
}

/** The model the session runs: its model option's value, else the model it reports (a session can
 *  report `summary.model` with no model option, direct.ts). */
function runningModel(session: Join["session"], options: ConfigOptions | undefined): string | undefined {
  const current = options?.find((option) => option.category === "model" || option.id === "model")?.currentValue;
  if (typeof current === "string" && current) return current;
  return session?.model || undefined;
}

function isAsciiSpace(code: number): boolean {
  return code === 32 || code === 9 || code === 10 || code === 13 || code === 11 || code === 12;
}

/** "Claude Opus 5.5" and "Opus 5.5" name one model. */
function nameKey(name: string | undefined): string | undefined {
  if (name === undefined) return undefined;
  const len = name.length;
  if (len === 0) return "";
  let pos = 0;
  // Strip leading /^claude\s+/i before trimming, matching the regex pipeline exactly.
  if (
    len > 6 &&
    (name.charCodeAt(0) | 32) === 99 &&
    (name.charCodeAt(1) | 32) === 108 &&
    (name.charCodeAt(2) | 32) === 97 &&
    (name.charCodeAt(3) | 32) === 117 &&
    (name.charCodeAt(4) | 32) === 100 &&
    (name.charCodeAt(5) | 32) === 101
  ) {
    const c6 = name.charCodeAt(6);
    if (isAsciiSpace(c6)) {
      pos = 7;
      while (pos < len && isAsciiSpace(name.charCodeAt(pos))) pos += 1;
    } else if (c6 >= 128) {
      return name.replace(CLAUDE_PREFIX_RE, "").replace(CATALOG_WS_RE, " ").trim().toLowerCase();
    }
  }
  while (pos < len && isAsciiSpace(name.charCodeAt(pos))) pos += 1;
  let end = len;
  while (end > pos && isAsciiSpace(name.charCodeAt(end - 1))) end -= 1;
  if (pos >= end) return "";

  let out = "";
  let inSpace = false;
  for (let i = pos; i < end; i += 1) {
    const c = name.charCodeAt(i);
    if (c >= 128) {
      return name.replace(CLAUDE_PREFIX_RE, "").replace(CATALOG_WS_RE, " ").trim().toLowerCase();
    }
    if (isAsciiSpace(c)) {
      inSpace = true;
      continue;
    }
    if (inSpace) {
      out += " ";
      inSpace = false;
    }
    out += c >= 65 && c <= 90 ? String.fromCharCode(c + 32) : name[i]!;
  }
  return out;
}

/** The names the harness itself gives its models (its probe, then its session's model option),
 *  by id: a user's rename of an alias does not change which release it is. */
function reportedNames(probes: readonly AcpmuxModel[], options: ConfigOptions | undefined): Map<string, string> {
  const names = new Map<string, string>();
  for (const probe of probes) if (probe.name) names.set(probe.id, probe.name);
  const option = options?.find((candidate) => candidate.category === "model" || candidate.id === "model");
  for (const choice of option?.options ?? [])
    if (choice.name && !names.has(choice.value)) names.set(choice.value, choice.name);
  return names;
}

/**
 * One row per model. A model the harness reports under an alias and names as a catalog release
 * ("opus" named "Opus 5.5", from Claude Code's initialize reply) is that release: one row, the
 * alias (so a pick follows the harness's newest), with the release's catalog metadata. A session
 * that runs the pinned release itself (`current`) keeps the release's row, checked, and the alias
 * folds into it (Leo 2026-10-21: Opus 5.5 was listed twice, the alias and the release the chat runs).
 * `releases` are the catalog's rows for the harness's releases.
 */
function foldAliases(
  models: PickerModel[],
  releases: PickerModel[],
  current: string | undefined,
  reported: Map<string, string>,
  join: Join,
  asAlias: (release: PickerModel, alias: PickerModel) => PickerModel,
): PickerModel[] {
  if (releases.length === 0) return models;
  const releaseById = new Map<string, PickerModel>();
  for (let index = 0; index < releases.length; index += 1) {
    const candidate = releases[index]!;
    if (!releaseById.has(candidate.id)) releaseById.set(candidate.id, candidate);
  }
  let hasAliasCandidate = false;
  for (let i = 0; i < models.length; i += 1) {
    if (!releaseById.has(models[i]!.id)) {
      hasAliasCandidate = true;
      break;
    }
  }
  if (!hasAliasCandidate) {
    const running = current !== undefined ? releaseById.get(current) : undefined;
    return running && !models.some((model) => model.id === running.id) ? [...models, running] : models;
  }
  const byNameKey = new Map<string, Array<{ release: PickerModel; index: number }>>();
  const wideById = new Map<string, Array<{ release: PickerModel; index: number }>>();
  for (let index = 0; index < releases.length; index += 1) {
    const candidate = releases[index]!;
    const knownKeys = join.releaseNameKeys.get(candidate.id);
    const entry = { release: candidate, index };
    if (knownKeys) {
      for (const k of knownKeys) {
        const list = byNameKey.get(k);
        if (list) list.push(entry);
        else byNameKey.set(k, [entry]);
      }
    } else {
      const k1 = nameKey(candidate.name);
      if (k1) {
        const list = byNameKey.get(k1);
        if (list) list.push(entry);
        else byNameKey.set(k1, [entry]);
      }
      const k2 = nameKey(candidate.shortName);
      if (k2 && k2 !== k1) {
        const list = byNameKey.get(k2);
        if (list) list.push(entry);
        else byNameKey.set(k2, [entry]);
      }
    }
    if (candidate.contextWindow === 1_000_000) {
      const list = wideById.get(candidate.id);
      if (list) list.push(entry);
      else wideById.set(candidate.id, [entry]);
    }
  }
  // release id -> the alias that is it (the first alias the harness names as it)
  const takenBy = new Map<string, PickerModel>();
  for (const model of models) {
    if (releaseById.has(model.id)) continue;
    const key = nameKey(reported.get(model.id) ?? model.name);
    let best: { release: PickerModel; index: number } | undefined;
    if (key) {
      const list = byNameKey.get(key);
      if (list) {
        for (const candidate of list) {
          if (!takenBy.has(candidate.release.id)) {
            best = candidate;
            break;
          }
        }
      }
    }
    // A 1M option for a release whose normal context is already 1M (Fable 5.1) is the
    // same model. Keep the harness's launch ID and use the release's plain name.
    if (model.id.endsWith("[1m]")) {
      const list = wideById.get(model.id.slice(0, -4));
      if (list) {
        for (const candidate of list) {
          if (!takenBy.has(candidate.release.id)) {
            if (!best || candidate.index < best.index) best = candidate;
            break;
          }
        }
      }
    }
    if (best) takenBy.set(best.release.id, model);
  }
  const aliasFor = new Map<string, string>();
  for (const [release, alias] of takenBy) aliasFor.set(alias.id, release);
  const rowIds = new Set<string>();
  for (const model of models) rowIds.add(model.id);
  // The running release keeps its own id (so it stays the checked row), with what is declared and
  // overridden for the alias it stands for: the same model, the same limits.
  const asRunning = (row: PickerModel, id: string): PickerModel => {
    const { release: _release, ...running } = row;
    return { ...running, id };
  };
  const folded: PickerModel[] = [];
  for (const model of models) {
    const releaseId = aliasFor.get(model.id);
    if (releaseId !== undefined) {
      // Where the release has a row, that row stands for both (below); else the alias takes the
      // release's catalog row here, under the release's id when the session runs the release (a
      // direct session reports `summary.model` with no model option, and the probe lists the alias).
      if (rowIds.has(releaseId)) continue;
      const row = asAlias(releaseById.get(releaseId)!, model);
      folded.push(releaseId === current ? asRunning(row, releaseId) : row);
      continue;
    }
    const alias = takenBy.get(model.id);
    if (!alias) {
      folded.push(model);
      continue;
    }
    const row = asAlias(model, alias);
    folded.push(model.id === current ? asRunning(row, model.id) : row);
  }
  // A release the session runs that nothing lists still gets its row, so the running model is shown.
  const running = current !== undefined ? releaseById.get(current) : undefined;
  return running && !folded.some((model) => model.id === running.id) ? [...folded, running] : folded;
}

/**
 * The release's row under the alias's id: the release's catalog metadata (and what is declared and
 * overridden for the release), then what the harness declares for the alias and the user's
 * overrides of the alias on top, so an alias the user limited (`<harness>/opus`: no fast, one
 * effort) stays limited once it takes the release's row.
 */
function aliasRow(
  listedById: ReadonlyMap<string, HarnessModel>,
  release: PickerModel,
  alias: PickerModel,
  harnessId: string,
  probedById: ReadonlyMap<string, AcpmuxModel>,
  join: Join,
): PickerModel {
  const pinned = listedById.get(release.id);
  if (!pinned)
    return {
      ...release,
      id: alias.id,
      release: release.id,
      ...(alias.unavailable ? { unavailable: alias.unavailable } : {}),
      searchText: `${alias.id} ${release.searchText}`,
    };
  const asRelease = layeredModel(pinned, harnessId, probedById.get(pinned.id), join);
  const asAlias = layeredModel({ ...asRelease, id: alias.id }, harnessId, probedById.get(alias.id), join);
  const row = pickerModel(asAlias, join.catalog, alias.unavailable);
  return { ...row, release: release.id, searchText: `${alias.id} ${row.searchText}` };
}

/**
 * The session's options whose model menu the picker merges. Claude Code's session (acpmux's
 * claude-stdio translator) lists a fixed menu, the one it offers until Claude Code's own list
 * answers: its aliases ("Opus", "Opus · 1M context", "Opus plan · Sonnet execute") and every catalog
 * release. Once that list answered (`topModels`: acpmux probed Claude Code's `list_models`), it is
 * the menu, so a started chat lists what a New Tab's composer lists for the same harness, not that
 * fallback too (the composer's four models turned into twenty-two once the chat started). Keeping
 * only the choice matching the running model preserves its friendly name (e.g. `opusplan`) when a
 * session already runs one of those aliases.
 */
function sessionMenu(
  options: ConfigOptions | undefined,
  entry: AcpmuxHarness | undefined,
  current: string | undefined,
): ConfigOptions | undefined {
  if (!options || entry?.kind !== CLAUDE_STDIO_KIND || entry.topModels === undefined) return options;
  return options.map((option) =>
    option.category === "model" || option.id === "model"
      ? {
          ...option,
          options: current ? (option.options ?? []).filter((choice) => choice.value === current) : [],
        }
      : option,
  );
}

/**
 * The harness is the authority: every model the running session's own model option lists (and the
 * one it runs) is offered, also when neither the catalog nor acpmux's model list has it.
 */
function addSessionModels(
  options: ConfigOptions | undefined,
  harnessId: string,
  listedById: ReadonlyMap<string, HarnessModel>,
  join: Join,
  probedById: ReadonlyMap<string, AcpmuxModel>,
  current: string | undefined,
  hiddenReleases: ReadonlySet<string>,
  models: PickerModel[],
  identityHarnessId = harnessId,
): void {
  const option = options?.find((candidate) => candidate.category === "model" || candidate.id === "model");
  const optionChoices = option?.options;
  if (!optionChoices?.length && !current) return;
  const choices: { id: string; name?: string }[] = (optionChoices ?? []).map((choice) => ({
    id: choice.value,
    name: choice.name || undefined,
  }));
  if (current) choices.push({ id: current });
  const modelIndexById = new Map<string, number>();
  for (let i = 0; i < models.length; i += 1) {
    const id = models[i]!.id;
    if (!modelIndexById.has(id)) modelIndexById.set(id, i);
  }
  for (const choice of choices) {
    if (!choice.id) continue;
    if (
      (harnessId === "openrouter" || harnessId === "github-copilot") &&
      choice.id.includes("/") &&
      !choice.id.startsWith(harnessId + "/")
    )
      continue;
    const existingAt = modelIndexById.get(choice.id);
    if (existingAt !== undefined) {
      const existing = models[existingAt]!;
      // The running session can receive its provider's new list before the background probe.
      if (existing.codexUpdateVersion) {
        const next = { ...existing };
        delete next.codexUpdateVersion;
        delete next.unavailable;
        models[existingAt] = next;
      }
      continue;
    }
    if (isHiddenByUser(harnessId, choice.id, join)) continue;
    if (hiddenReleases.has(choice.id)) continue;
    const pinned = listedById.get(choice.id);
    const probe = probedById.get(choice.id);
    const added = pinned
      ? pickerModel(layeredModel(pinned, harnessId, probe, join), join.catalog, probe?.unavailable)
      : probedModel({ ...probe, id: choice.id, name: choice.name ?? probe?.name }, harnessId, join, identityHarnessId);
    modelIndexById.set(added.id, models.length);
    models.push(added);
  }
}

function pickerModel(
  model: HarnessModel & { own?: Own },
  catalog: ModelCatalog,
  unavailable?: string,
  codexUpdateVersion?: string,
): PickerModel {
  const info = model.ref ? catalog.models[model.ref] : undefined;
  const providerName = model.provider ? catalog.providers[model.provider]?.name : undefined;
  const contextWindow = model.contextWindow ?? info?.contextWindow;
  const status = model.status ?? info?.status;
  let search = model.id;
  if (model.name) search = search ? `${search} ${model.name}` : model.name;
  if (model.family) search = search ? `${search} ${model.family}` : model.family;
  if (providerName) search = search ? `${search} ${providerName}` : providerName;
  if (model.aliases) {
    for (let i = 0; i < model.aliases.length; i += 1) {
      const alias = model.aliases[i];
      if (alias) search = search ? `${search} ${alias}` : alias;
    }
  }
  const out: PickerModel = {
    id: model.id,
    name: model.name,
    shortName: model.shortName || model.name,
    efforts: model.efforts ?? [],
    // Keep provenance when the normalized picker model materializes an omitted capability as [].
    effortsDeclared: model.efforts !== undefined || Boolean(model.own?.efforts),
    fast: model.fast === true,
    searchText: search.toLowerCase(),
  };
  if (model.family) out.family = model.family;
  if (providerName) out.providerName = providerName;
  if (model.defaultEffort) out.defaultEffort = model.defaultEffort;
  if (model.inlineFast === true) out.inlineFast = true;
  if (model.serviceTiers) out.serviceTiers = model.serviceTiers;
  if (contextWindow) out.contextWindow = contextWindow;
  if (info?.reasoning !== undefined) out.reasoning = info.reasoning;
  if (info?.input) out.input = info.input;
  if (status) out.status = status;
  if (unavailable) {
    out.unavailable = unavailable;
    out.codexUpdateVersion = codexUpdateVersion;
  }
  if (model.own) out.own = model.own;
  return out;
}

/** A model acpmux probed that the catalog does not list: described by its ref ("provider/model",
 *  as OpenCode and Pi report it) when the catalog knows it, else by the name the harness gave. */
function probedModel(probe: AcpmuxModel, harnessId: string, join: Join, identityHarnessId = harnessId): PickerModel {
  const id = probe.id;
  const info = join.catalog.models[id];
  const slash = id.indexOf("/");
  const provider = slash >= 0 ? id.slice(0, slash) : undefined;
  const catalogModel = catalogIdentity(id, identityHarnessId, join);
  const name = info?.name ?? catalogModel?.name ?? probe.name ?? id;
  const base: HarnessModel = {
    id,
    name,
    shortName: catalogModel?.shortName || name,
  };
  const ref = catalogModel?.ref ?? (info ? id : undefined);
  if (ref) base.ref = ref;
  const family = catalogModel?.family || info?.family;
  if (family) base.family = family;
  const resolvedProvider = catalogModel?.provider || provider;
  if (resolvedProvider) base.provider = resolvedProvider;
  return pickerModel(
    layeredModel(base, harnessId, probe, join),
    join.catalog,
    probe.unavailable,
    probe.codexUpdateVersion,
  );
}

/** Once a profile is present, its models own availability. With no profile, the catalog remains
 * an offline fallback; the session's running model remains reachable through an empty probe. */
function includeCatalogIdentity(
  model: HarnessModel,
  profile: AcpmuxHarness | undefined,
  runs: string | undefined,
  harnessId: string,
  join: Join,
  topModelSet?: ReadonlySet<string>,
  probedById?: ReadonlyMap<string, AcpmuxModel>,
): boolean {
  if (model.id === runs) return true;
  if (userDeclaresModel(model.id, profile?.id, harnessId, join)) return true;
  if (harnessId === "codex" && profile?.topModels !== undefined) {
    if (probedById) {
      const direct = probedById.get(model.id);
      if (direct && includeReportedIdentity(direct, profile, harnessId, runs, join, topModelSet)) return true;
      if (model.aliases) {
        for (let i = 0; i < model.aliases.length; i += 1) {
          const hit = probedById.get(model.aliases[i]!);
          if (hit && includeReportedIdentity(hit, profile, harnessId, runs, join, topModelSet)) return true;
        }
      }
      return false;
    }
    return profile.models.some(
      (row) =>
        (row.id === model.id || model.aliases?.includes(row.id)) &&
        includeReportedIdentity(row, profile, harnessId, runs, join, topModelSet),
    );
  }
  return !isIdentityOnlyCurrentModel(model) || profile === undefined;
}

/** User overrides also add models; their explicit entries outrank fallback availability. */
function userDeclaresModel(id: string, profileId: string | undefined, harnessId: string, join: Join): boolean {
  if (!join.hasOverrides) return false;
  const star = join.overrides[`*/${id}`];
  if (star !== undefined && star.hidden !== true) return true;
  const scoped = join.overrides[`${harnessId}/${id}`];
  if (scoped !== undefined && scoped.hidden !== true) return true;
  if (profileId) {
    const prof = join.overrides[`${profileId}/${id}`];
    if (prof !== undefined && prof.hidden !== true) return true;
  }
  return false;
}

/** Recover identity metadata even when the host's catalog predates the daemon's bundle.
 * A newer catalog's real metadata wins; missing metadata never verifies account availability. */
function catalogIdentity(id: string, harnessId: string, join: Join): HarnessModel | undefined {
  const model = join.sourceCatalogModels.get(harnessId)?.get(id) ?? join.bundledCatalogModels?.get(harnessId)?.get(id);
  return model && isIdentityOnlyCurrentModel(model) ? model : undefined;
}

/** The daemon also returns curated fallback rows when a probe has no answer. Only its
 * reported menu, an explicit profile declaration, or the running session verifies those IDs. */
function includeReportedIdentity(
  probe: AcpmuxModel,
  profile: AcpmuxHarness | undefined,
  harnessId: string,
  runs: string | undefined,
  join: Join,
  topModelSet?: ReadonlySet<string>,
): boolean {
  return (
    !probe.curated ||
    probe.declared === true ||
    userDeclaresModel(probe.id, profile?.id, harnessId, join) ||
    probe.id === runs ||
    (topModelSet ? topModelSet.has(probe.id) : profile?.topModels?.includes(probe.id) === true) ||
    catalogIdentity(probe.id, harnessId, join) === undefined
  );
}

function isHiddenByUser(harnessId: string, modelId: string, join: Join): boolean {
  if (!join.hasOverrides) return false;
  return join.overrides[`${harnessId}/${modelId}`]?.hidden === true || join.overrides[`*/${modelId}`]?.hidden === true;
}

function isModelHiddenById(harnessId: string, model: HarnessModel, join: Join): boolean {
  if (!join.hasOverrides) return false;
  if (isHiddenByUser(harnessId, model.id, join)) return true;
  return model.aliases?.some((id) => isHiddenByUser(harnessId, id, join)) === true;
}

function collectHiddenReportedKeys(
  harnessId: string,
  reported: Map<string, string>,
  join: Join,
): Set<string> | undefined {
  if (!join.hasOverrides || reported.size === 0) return undefined;
  let keys: Set<string> | undefined;
  for (const [id, name] of reported) {
    if (!isHiddenByUser(harnessId, id, join)) continue;
    const key = nameKey(name);
    if (!key) continue;
    keys ??= new Set();
    keys.add(key);
  }
  return keys;
}

function matchesAnyReleaseKey(
  hiddenKeys: ReadonlySet<string> | undefined,
  model: { id: string; name: string; shortName: string },
  join: Join,
): boolean {
  if (!hiddenKeys || hiddenKeys.size === 0) return false;
  const known = join.releaseNameKeys.get(model.id);
  if (known) {
    for (const k of known) if (hiddenKeys.has(k)) return true;
    return false;
  }
  const k1 = nameKey(model.name);
  if (k1 && hiddenKeys.has(k1)) return true;
  const k2 = nameKey(model.shortName);
  return Boolean(k2 && hiddenKeys.has(k2));
}

/**
 * Hidden catalog aliases must also hide a concrete release probe that is reported alongside them.
 * The layered catalog has already removed that release, so use the source catalog's aliases here
 * before the probe loop can re-add it as an unlisted model.
 */
function hiddenReleaseIds(
  harnessId: string,
  sourceHarnessId: string | undefined,
  reported: Map<string, string>,
  join: Join,
): ReadonlySet<string> {
  if (!join.hasOverrides || !sourceHarnessId) return EMPTY_STRING_SET;
  const source = join.sourceHarnesses.get(sourceHarnessId);
  if (!source || source.models.length === 0) return EMPTY_STRING_SET;
  const hiddenReportedKeys = collectHiddenReportedKeys(harnessId, reported, join);
  const hidden = new Set<string>();
  for (const model of source.models) {
    if (isModelHiddenById(harnessId, model, join) || matchesAnyReleaseKey(hiddenReportedKeys, model, join)) {
      hidden.add(model.id);
    }
  }
  return hidden;
}

/** A host-served icon file: an http(s) or cmux page URL, or an absolute path the host serves. */
function isIconFile(icon: string): boolean {
  return /^(?:https?:|cmux-[a-z-]+:)\/\//.test(icon) || icon.startsWith("/");
}

/** The session's own effort and fast options are the truth for the model it runs. */
function withLiveOptions(model: PickerModel, options: ConfigOptions): PickerModel {
  const effort = options.find(isEffortOption);
  const offered = effort?.options ? advertisedEfforts(effort.options.map((choice) => choice.value)) : undefined;
  // An adapter can list one set for every model (Claude Code's): the model's own levels bound it.
  // Levels the profile declared or the user set (none included) are only narrowed, never widened.
  const efforts =
    offered && (model.efforts.length > 0 || model.effortsDeclared)
      ? offered.filter((value) => model.efforts.includes(value))
      : offered;
  // An adapter can offer fast mode for every model too (Claude Code's, honored on a few): a model
  // the catalog describes keeps its own, and so does one whose profile or user set it.
  const fast =
    !model.own?.fast &&
    model.efforts.length === 0 &&
    options.some((option) => option.id === "fast" || option.id === "fast_mode" || option.id === "fast-mode");
  return {
    ...model,
    ...(efforts && (efforts.length || model.effortsDeclared) ? { efforts, effortsDeclared: true } : {}),
    ...(efforts && model.defaultEffort && !efforts.includes(model.defaultEffort) ? { defaultEffort: undefined } : {}),
    ...(fast ? { fast: true } : {}),
  };
}

function familyOf(entry: AcpmuxHarness): string {
  return entry.family ?? (entry.id === "github-copilot" ? entry.id : (agentKey(entry.id) ?? entry.id));
}

function isCatalogHarness(value: unknown): value is CatalogHarness {
  return (
    isRecord(value) &&
    typeof value.id === "string" &&
    typeof value.name === "string" &&
    Array.isArray(value.families) &&
    Array.isArray(value.models)
  );
}

function entryPickable(entry: AcpmuxHarness): boolean {
  const value = entry as AcpmuxHarness & { pickable?: unknown; kind?: unknown };
  return (
    value.pickable !== false && value.kind !== "terminal" && value.kind !== "unknown" && !isModelRouterKind(value.kind)
  );
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}
