// One row per model in the model menu (Lawrence 2026-10-22, an OpenCode chat's menu listing "DeepSeek
// V4 Pro [New]", "OpenRouter/DeepSeek V4 Pro", "DeepSeek/DeepSeek V4 Pro" and more: "spacing + needs
// search", "we should just have a standard model picker"). A harness that routes to several providers
// (OpenCode, Pi) reports one model per provider, "provider/model". Those rows are one model: the
// menu lists it once and offers its providers as a second choice. Pure functions; no React.

/// A row the grouping reads: its id ("openrouter/deepseek/deepseek-v4-pro") and its name.
export type VariantModel = { id: string; name: string };

/// A provider's offer of a model: the row it is, and the provider's name.
export type ProviderOffer<T> = { model: T; provider: string };

/// A model as the menu lists it: `model` is the row a pick lands (the running provider's, else the
/// first listed), `name` the model's name without a provider, `tag` a bracketed note the name
/// carried ("New"), `offers` every provider's row, and `ids` every original catalog ID, including aliases.
export type ModelGroup<T> = {
  model: T;
  name: string;
  tag?: string;
  offers: ProviderOffer<T>[];
  count: number;
  ids: string[];
};

/// Providers' names as they write them; any other is its id, capitalized.
const PROVIDER_NAMES: Record<string, string> = {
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

/// A provider's name as it writes it, for its id ("opencode-go" is "OpenCode Go"); any other id
/// capitalized.
export function providerName(id: string): string {
  return PROVIDER_NAMES[id.toLowerCase()] ?? (id ? id[0]!.toUpperCase() + id.slice(1) : id);
}

const BRACKET_TAG = /\s*\[([^\]]+)\]\s*$/;

type ProviderParts = { provider?: string; key: string; name: string; tag?: string };

/// Parts by id and name: a search groups each harness's matches on every key, and a router's thousands
/// of rows are the same rows each time. Bounded; past it, the next read starts over.
const PARTS_KEPT = 50_000;
/// Kept by id, with the name they were read with (`of`): no key string is made per model (cmux#74194: an id
/// and name joined, for each of a router's thousands of models, held more memory than their parts).
const partsKept = new Map<string, { of: string; parts: Readonly<ProviderParts> }>();

/// Who serves a row and what model it is: `provider` (absent for a bare id), `key` (the model's id
/// without any provider path, which rows of one model share) and the name without a provider prefix
/// ("OpenRouter/DeepSeek V4 Pro" is "DeepSeek V4 Pro") or bracketed tag.
export function providerOf(model: VariantModel): Readonly<ProviderParts> {
  const known = partsKept.get(model.id);
  if (known?.of === model.name) return known.parts;
  const parts = readProvider(model);
  if (!known && partsKept.size >= PARTS_KEPT) partsKept.clear();
  partsKept.set(model.id, { of: model.name, parts });
  return parts;
}

function readProvider(model: VariantModel): ProviderParts {
  const parts = model.id.split("/");
  const id = parts.length > 1 ? parts[0]! : undefined;
  const slash = model.name.lastIndexOf("/");
  const bare = slash > 0 ? model.name.slice(slash + 1).trim() : model.name.trim();
  const tag = BRACKET_TAG.exec(bare)?.[1];
  // The route prefix is authoritative. Names can carry an owner ("Qwen/Coder 3")
  // that must never be shown as the provider (OpenRouter).
  const provider = id ? providerName(id) : undefined;
  return {
    ...(provider ? { provider } : {}),
    key: (parts.at(-1) ?? model.id).toLowerCase(),
    name: bare.replace(BRACKET_TAG, ""),
    ...(tag ? { tag } : {}),
  };
}

/// The name `groupVariants` gives a group whose first row is `model`: a provider's row without the provider,
/// else the model's name without its bracketed tag. Every group's name is one of its rows' (`groupName`), so
/// two groups of a list share a name only if two of its rows give it.
export function groupName(model: VariantModel): string {
  const { provider, name } = providerOf(model);
  return provider ? name : model.name.replace(BRACKET_TAG, "");
}

/// What `groupVariants` can join a row with: a row that names a provider joins only rows of its model
/// key ("openrouter/x/m" and "groq/m"), a bare id only the same id. A list's groups are each class's own,
/// so a class grouped once groups the same whenever all of it is listed again in the same order: the
/// compact menu's search groups a harness's classes once and reuses them on each key (ModelPicker
/// `choiceClasses`).
export function variantClass(model: VariantModel): string {
  const { provider, key } = providerOf(model);
  return provider ? `p\u0000${key}` : `i\u0000${model.id}`;
}

/// The owner a row's id names between its provider and its model ("openrouter/qwen/coder-3" is
/// "qwen"); a "provider/model" id names none. Read in place: no array of the id's parts.
const ownerOf = (id: string): string | undefined => {
  const lower = id.toLowerCase();
  const first = lower.indexOf("/");
  const last = lower.lastIndexOf("/");
  return first !== last ? lower.slice(first + 1, last) : undefined;
};

/// The provider id a row's id starts with, lowercased ("OpenRouter/x/m" is "openrouter"; a bare id is itself).
const providerIdOf = (id: string): string => {
  const slash = id.indexOf("/");
  return (slash < 0 ? id : id.slice(0, slash)).toLowerCase();
};

/// The owners a model key is named under: one, held as itself, else a set (a router's thousands of keys
/// have one owner each, and a set apiece was garbage of every grouping).
type Owners = string | Set<string>;
const ownersSize = (owners: Owners | undefined) =>
  owners === undefined ? 0 : typeof owners === "string" ? 1 : owners.size;
const ownersHas = (owners: Owners | undefined, owner: string) =>
  owners !== undefined && (typeof owners === "string" ? owners === owner : owners.has(owner));
const firstOwner = (owners: Owners | undefined) =>
  owners === undefined ? undefined : typeof owners === "string" ? owners : owners.values().next().value;

/// `models` as one row per model, in order of each model's first row. Only rows that name a
/// provider join, only rows of one owner join, and only one row per provider: two bare ids are two
/// models, and so are "openrouter/qwen/m" and "together/mistral/m". A row that names no owner
/// ("groq/m") joins the one owner its model has, or the owner its provider is ("mistral/m"); with
/// several and neither, it is its own model. `current` is the running row's id: its group lands it.
/// A provider's row is named without the provider ("Z.ai/GLM 5.3" is "GLM 5.3"); the menu names the
/// provider beside it. When one provider repeats a route, its offer is the available row, the running
/// one first.
export function groupVariants<T extends VariantModel>(models: readonly T[], current?: string): ModelGroup<T>[] {
  // Each row's parts and owner by its place, read once: no row object, split id or joined key string per
  // row (cmux#74194: the menu groups a router's thousands of models as it opens, and that garbage outlived
  // the young generation's collections, so the page's first full collection fell on a key).
  const count = models.length;
  const parts = new Array<Readonly<ProviderParts>>(count);
  const ownerAt = new Array<string | undefined>(count);
  // Every owner each model key is named under.
  const owners = new Map<string, Owners>();
  for (let at = 0; at < count; at++) {
    const model = models[at]!;
    const own = providerOf(model);
    parts[at] = own;
    const owner = own.provider ? ownerOf(model.id) : undefined;
    ownerAt[at] = owner;
    if (!own.provider || !owner) continue;
    const named = owners.get(own.key);
    if (named === undefined) owners.set(own.key, owner);
    else if (typeof named === "string") {
      if (named !== owner) owners.set(own.key, new Set([named, owner]));
    } else named.add(owner);
  }
  const groups: ModelGroup<T>[] = [];
  // The model a provider's row is: its id's last part and its owner, else the provider that serves it
  // when its owner cannot be told; by key, then by that owner ("provider:" and the provider id).
  const byIdentity = new Map<string, Map<string, ModelGroup<T>>>();
  const byBareId = new Map<string, ModelGroup<T>>();
  for (let at = 0; at < count; at++) {
    const model = models[at]!;
    const { provider, key, name, tag } = parts[at]!;
    const offer = { model, provider: provider ?? "" };
    let identity: string | undefined;
    if (provider) {
      const named = owners.get(key);
      const by = providerIdOf(model.id);
      const owner =
        ownerAt[at] ?? (ownersSize(named) <= 1 ? (firstOwner(named) ?? "") : ownersHas(named, by) ? by : undefined);
      identity = owner === undefined ? "provider:" + by : owner;
    }
    const sameKey = identity === undefined ? undefined : byIdentity.get(key);
    const joined = identity === undefined ? byBareId.get(model.id) : sameKey?.get(identity);
    if (joined) {
      joined.count += 1;
      joined.ids.push(model.id);
      const providerId = providerIdOf(model.id);
      const duplicateIndex = joined.offers.findIndex((each) => providerIdOf(each.model.id) === providerId);
      if (duplicateIndex < 0) {
        joined.offers.push(offer);
      } else {
        const existing = joined.offers[duplicateIndex]!;
        const existingUnavailable = Boolean((existing.model as VariantModel & { unavailable?: unknown }).unavailable);
        const incomingUnavailable = Boolean((model as T & { unavailable?: unknown }).unavailable);
        const existingCurrent = existing.model.id === current;
        const incomingCurrent = model.id === current;
        const rank = (current: boolean, unavailable: boolean) => (unavailable ? 0 : 2) + (current ? 1 : 0);
        const existingRank = rank(existingCurrent, existingUnavailable);
        const incomingRank = rank(incomingCurrent, incomingUnavailable);
        if (incomingRank > existingRank) joined.offers[duplicateIndex] = offer;
      }
      if (model.id === current) joined.model = model;
      joined.tag ??= tag;
      continue;
    }
    const shown = provider ? name : model.name.replace(BRACKET_TAG, "");
    const next: ModelGroup<T> = tag
      ? { model, name: shown, tag, offers: [offer], count: 1, ids: [model.id] }
      : { model, name: shown, offers: [offer], count: 1, ids: [model.id] };
    groups.push(next);
    if (identity !== undefined) {
      if (sameKey) sameKey.set(identity, next);
      else byIdentity.set(key, new Map([[identity, next]]));
    } else byBareId.set(model.id, next);
  }
  return groups;
}
