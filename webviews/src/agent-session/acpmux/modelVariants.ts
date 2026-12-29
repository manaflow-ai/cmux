function allocArray<T>(length: number): T[] {
  const arr: T[] = [];
  arr.length = length;
  return arr;
}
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
const PROVIDER_NAMES: Record<string, string> = Object.assign(Object.create(null), {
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
});

/// A provider's name as it writes it, for its id ("opencode-go" is "OpenCode Go"); any other id
/// capitalized.
export function providerName(id: string): string {
  const direct = PROVIDER_NAMES[id];
  if (direct !== undefined) return direct;
  const lower = id.toLowerCase();
  const known = PROVIDER_NAMES[lower];
  if (known !== undefined) return known;
  return id ? id[0]!.toUpperCase() + id.slice(1) : id;
}

const BRACKET_TAG = /\s*\[([^\]]+)\]\s*$/;

function isAsciiWs(code: number): boolean {
  return code === 32 || code === 9 || code === 10 || code === 13 || code === 11 || code === 12;
}

/** Zero-regex fast path for `/\s*\[([^\]]+)\]\s*$/`, falling back only on non-ASCII whitespace. */
function splitBracketTag(text: string): { name: string; tag: string | undefined } {
  let end = text.length;
  while (end > 0) {
    const code = text.charCodeAt(end - 1);
    if (isAsciiWs(code)) {
      end -= 1;
      continue;
    }
    if (code >= 128) {
      const match = BRACKET_TAG.exec(text);
      if (!match) return { name: text, tag: undefined };
      return { name: text.slice(0, match.index), tag: match[1] };
    }
    break;
  }
  if (end < 3 || text.charCodeAt(end - 1) !== 93) return { name: text, tag: undefined };
  let open = end - 2;
  while (open >= 0) {
    const code = text.charCodeAt(open);
    if (code === 93) return { name: text, tag: undefined };
    if (code === 91) break;
    open -= 1;
  }
  if (open < 0 || open === end - 2) return { name: text, tag: undefined };
  const tag = text.slice(open + 1, end - 1);
  let nameEnd = open;
  while (nameEnd > 0) {
    const code = text.charCodeAt(nameEnd - 1);
    if (isAsciiWs(code)) {
      nameEnd -= 1;
      continue;
    }
    if (code >= 128) {
      return { name: text.slice(0, open).trimEnd(), tag };
    }
    break;
  }
  return { name: text.slice(0, nameEnd), tag };
}

/// Who serves a row and what model it is: `provider` (absent for a bare id), `key` (the model's id
/// without any provider path, which rows of one model share) and the name without a provider prefix
/// ("OpenRouter/DeepSeek V4 Pro" is "DeepSeek V4 Pro") or bracketed tag.
export function providerOf(model: VariantModel): {
  provider?: string;
  key: string;
  name: string;
  tag?: string;
} {
  const idStr = model.id;
  const firstSlash = idStr.indexOf("/");
  const rawProvider = firstSlash >= 0 ? idStr.slice(0, firstSlash) : undefined;
  const lastSlash = firstSlash >= 0 ? idStr.lastIndexOf("/") : -1;
  const slash = model.name.lastIndexOf("/");
  const bare = slash > 0 ? model.name.slice(slash + 1).trim() : model.name.trim();
  const { name, tag } = splitBracketTag(bare);
  // The route prefix is authoritative. Names can carry an owner ("Qwen/Coder 3")
  // that must never be shown as the provider (OpenRouter).
  const provider = rawProvider ? providerName(rawProvider) : undefined;
  const key = (lastSlash >= 0 ? idStr.slice(lastSlash + 1) : idStr).toLowerCase();
  const result: { provider?: string; key: string; name: string; tag?: string } = { key, name };
  if (provider) result.provider = provider;
  if (tag) result.tag = tag;
  return result;
}

/// `models` as one row per model, in order of each model's first row. Only rows that name a
/// provider join, only rows of one owner join, and only one row per provider: two bare ids are two
/// models, and so are "openrouter/qwen/m" and "together/mistral/m". A row that names no owner
/// ("groq/m") joins the one owner its model has, or the owner its provider is ("mistral/m"); with
/// several and neither, it is its own model. `current` is the running row's id: its group lands it.
/// A provider's row is named without the provider ("Z.ai/GLM 5.3" is "GLM 5.3"); the menu names the
/// provider beside it. When one provider repeats a route, its offer is the available row, the running
/// one first.
export function groupVariants<T extends VariantModel>(models: readonly T[], current?: string): ModelGroup<T>[] {
  const count = models.length;
  if (count === 0) return [];

  const providers = allocArray<string | undefined>(count);
  const providerLowers = allocArray<string>(count);
  const keys = allocArray<string>(count);
  const names = allocArray<string>(count);
  const tags = allocArray<string | undefined>(count);
  const rowOwners = allocArray<string | undefined>(count);
  // Every owner each model key is named under: single string for the common 1-owner case, Set for 2+.
  const owners = new Map<string, string | Set<string>>();

  for (let i = 0; i < count; i += 1) {
    const model = models[i]!;
    const idStr = model.id;
    const firstSlash = idStr.indexOf("/");
    let provider: string | undefined;
    let providerLower = "";
    let key: string;
    let owner: string | undefined;

    if (firstSlash >= 0) {
      const lastSlash = idStr.lastIndexOf("/");
      const rawProvider = idStr.slice(0, firstSlash);
      providerLower = rawProvider.toLowerCase();
      if (rawProvider) {
        provider = PROVIDER_NAMES[providerLower] ?? rawProvider[0]!.toUpperCase() + rawProvider.slice(1);
      }
      key = idStr.slice(lastSlash + 1).toLowerCase();
      if (lastSlash > firstSlash) {
        owner = idStr.slice(firstSlash + 1, lastSlash).toLowerCase();
      }
    } else {
      key = idStr.toLowerCase();
    }

    const slash = model.name.lastIndexOf("/");
    const bare = slash > 0 ? model.name.slice(slash + 1).trim() : model.name.trim();
    const stripped = splitBracketTag(bare);

    providers[i] = provider;
    providerLowers[i] = providerLower;
    keys[i] = key;
    names[i] = stripped.name;
    tags[i] = stripped.tag;
    rowOwners[i] = owner;

    if (provider && owner) {
      const existing = owners.get(key);
      if (existing === undefined) {
        owners.set(key, owner);
      } else if (typeof existing === "string") {
        if (existing !== owner) owners.set(key, new Set([existing, owner]));
      } else {
        existing.add(owner);
      }
    }
  }

  const groups: ModelGroup<T>[] = [];
  const groupOfferProviders: string[][] = [];
  const byIdentity = new Map<string, number>();
  const byBareId = new Map<string, number>();

  for (let i = 0; i < count; i += 1) {
    const model = models[i]!;
    const provider = providers[i];
    const providerLower = providerLowers[i]!;
    const key = keys[i]!;
    const tag = tags[i];
    let identity: string | undefined;
    if (provider) {
      const owner = rowOwners[i];
      let resolved: string | undefined;
      if (owner !== undefined) {
        resolved = owner;
      } else {
        const named = owners.get(key);
        if (named === undefined) resolved = "";
        else if (typeof named === "string") resolved = named;
        else resolved = named.has(providerLower) ? providerLower : undefined;
      }
      identity = `${key}\u0000${resolved === undefined ? `provider:${providerLower}` : resolved}`;
    }

    const joinedIdx = identity === undefined ? byBareId.get(model.id) : byIdentity.get(identity);
    if (joinedIdx !== undefined) {
      const joined = groups[joinedIdx]!;
      const offerProvs = groupOfferProviders[joinedIdx]!;
      joined.count += 1;
      joined.ids.push(model.id);
      const duplicateIndex = offerProvs.indexOf(providerLower);
      if (duplicateIndex < 0) {
        joined.offers.push({ model, provider: provider ?? "" });
        offerProvs.push(providerLower);
      } else {
        const existing = joined.offers[duplicateIndex]!;
        const existingUnavailable = Boolean((existing.model as VariantModel & { unavailable?: unknown }).unavailable);
        const incomingUnavailable = Boolean((model as T & { unavailable?: unknown }).unavailable);
        const existingRank = (existingUnavailable ? 0 : 2) + (existing.model.id === current ? 1 : 0);
        const incomingRank = (incomingUnavailable ? 0 : 2) + (model.id === current ? 1 : 0);
        if (incomingRank > existingRank) joined.offers[duplicateIndex] = { model, provider: provider ?? "" };
      }
      if (model.id === current) joined.model = model;
      if (joined.tag === undefined && tag !== undefined) joined.tag = tag;
      continue;
    }

    const displayName = provider ? names[i]! : splitBracketTag(model.name).name;
    const next: ModelGroup<T> = {
      model,
      name: displayName,
      offers: [{ model, provider: provider ?? "" }],
      count: 1,
      ids: [model.id],
    };
    if (tag) next.tag = tag;
    const nextIdx = groups.length;
    groups.push(next);
    groupOfferProviders.push([providerLower]);
    if (identity !== undefined) {
      if (!byIdentity.has(identity)) byIdentity.set(identity, nextIdx);
    } else if (!byBareId.has(model.id)) {
      byBareId.set(model.id, nextIdx);
    }
  }
  return groups;
}
