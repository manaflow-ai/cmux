import type { GalleryEntry } from "../format";
import { frameQuery, type GalleryEnv } from "../env";

export type BrowseItem = {
  entry: GalleryEntry;
  variant: string;
};

export type BrowseKind = "all" | "static" | "motion";
export type BrowseMode = "entries" | "variants";

export type BrowseState = {
  filter: string;
  kind: BrowseKind;
  mode: BrowseMode;
  cycle: boolean;
  page: number;
  picks: Record<string, string>;
};

export const DEFAULT_BROWSE: BrowseState = {
  filter: "",
  kind: "all",
  mode: "entries",
  cycle: false,
  page: 1,
  picks: {},
};

const BROWSE_QUERY_KEYS = [
  "browse-filter",
  "browse-kind",
  "browse-mode",
  "browse-cycle",
  "browse-page",
  "browse-pick",
] as const;

function readPick(value: string): [string, string] | undefined {
  const separator = value.indexOf("=");
  if (separator <= 0) return undefined;
  try {
    const entry = decodeURIComponent(value.slice(0, separator));
    const variant = decodeURIComponent(value.slice(separator + 1));
    return entry && variant ? [entry, variant] : undefined;
  } catch {
    return undefined;
  }
}

/** Read the contact-sheet controls that make a Browse URL reproducible. */
export function readBrowse(params: URLSearchParams): BrowseState {
  const kind = params.get("browse-kind");
  const mode = params.get("browse-mode");
  const page = Number(params.get("browse-page"));
  const picks: Record<string, string> = {};
  for (const value of params.getAll("browse-pick")) {
    const pick = readPick(value);
    if (pick) picks[pick[0]] = pick[1];
  }
  return {
    filter: (params.get("browse-filter") ?? "").trim(),
    kind: kind === "static" || kind === "motion" ? kind : DEFAULT_BROWSE.kind,
    mode: mode === "variants" ? mode : DEFAULT_BROWSE.mode,
    cycle: params.get("browse-cycle") === "1" || params.get("browse-cycle") === "true",
    page: Number.isInteger(page) && page > 0 ? page : DEFAULT_BROWSE.page,
    picks,
  };
}

/** Write only non-default contact-sheet controls, preserving unrelated query keys. */
export function writeBrowse(state: BrowseState, params = new URLSearchParams()): URLSearchParams {
  for (const key of BROWSE_QUERY_KEYS) params.delete(key);
  const filter = state.filter.trim();
  if (filter) params.set("browse-filter", filter);
  if (state.kind !== DEFAULT_BROWSE.kind) params.set("browse-kind", state.kind);
  if (state.mode !== DEFAULT_BROWSE.mode) params.set("browse-mode", state.mode);
  if (state.cycle) params.set("browse-cycle", "1");
  if (state.page !== DEFAULT_BROWSE.page) params.set("browse-page", String(state.page));
  const pickKeys = Object.keys(state.picks);
  if (pickKeys.length > 1) pickKeys.sort((a, b) => a.localeCompare(b));
  for (let i = 0; i < pickKeys.length; i += 1) {
    const entry = pickKeys[i]!;
    const variant = state.picks[entry];
    if (entry && variant) params.append("browse-pick", `${encodeURIComponent(entry)}=${encodeURIComponent(variant)}`);
  }
  return params;
}

/** Whether the concrete card variant has a recorded play sequence. */
export function browseItemHasMotion(item: BrowseItem): boolean {
  return Boolean(item.entry.variants[item.variant]?.play);
}

/** Advance a card to the next real variant, wrapping so a cycle never invents a state. */
export function nextBrowseVariant(current: string, variants: readonly string[]): string | undefined {
  if (variants.length === 0) return undefined;
  const index = variants.indexOf(current);
  return variants[(index + 1 + variants.length) % variants.length] ?? variants[0];
}

/** Keep a card on a real variant after a registry refresh removes its selected state. */
export function resolveBrowseVariant(
  current: string,
  fallback: string | undefined,
  variants: readonly string[],
): string | undefined {
  if (variants.includes(current)) return current;
  if (fallback && variants.includes(fallback)) return fallback;
  return variants[0];
}

/** The variant a contact-sheet card starts on: the recorded recommendation, otherwise the first. */
export function browseVariant(entry: GalleryEntry): string | undefined {
  const rec = entry.pick?.recommendedId;
  if (rec && Object.hasOwn(entry.variants, rec)) return rec;
  for (const key in entry.variants) {
    if (Object.hasOwn(entry.variants, key)) return key;
  }
  return undefined;
}

/** Stable card data for ready registry entries. Empty entries cannot produce a useful stage. */
export function browseItems(entries: readonly GalleryEntry[], mode: BrowseMode = "entries"): BrowseItem[] {
  const out: BrowseItem[] = [];
  if (mode === "variants") {
    for (let i = 0; i < entries.length; i += 1) {
      const entry = entries[i]!;
      for (const variant in entry.variants) {
        if (Object.hasOwn(entry.variants, variant)) out.push({ entry, variant });
      }
    }
    return out;
  }
  for (let i = 0; i < entries.length; i += 1) {
    const entry = entries[i]!;
    const variant = browseVariant(entry);
    if (variant) out.push({ entry, variant });
  }
  return out;
}

function browseMatchesNormalized(item: BrowseItem, needle: string, hasSpace: boolean): boolean {
  if (!needle) return true;
  const entry = item.entry;
  if (!hasSpace) {
    if (
      entry.area.toLowerCase().includes(needle) ||
      entry.title.toLowerCase().includes(needle) ||
      entry.id.toLowerCase().includes(needle) ||
      item.variant.toLowerCase().includes(needle)
    ) {
      return true;
    }
    for (const key in entry.variants) {
      if (Object.hasOwn(entry.variants, key) && key.toLowerCase().includes(needle)) return true;
    }
    return false;
  }
  const variants = Object.keys(entry.variants).join(" ");
  return `${entry.area} ${entry.title} ${entry.id} ${variants} ${item.variant}`.toLowerCase().includes(needle);
}

/** Match the contact sheet's human-facing entry and variant labels. */
export function browseMatches(item: BrowseItem, query: string): boolean {
  const needle = query.trim().toLowerCase();
  if (!needle) return true;
  return browseMatchesNormalized(item, needle, needle.includes(" "));
}

function entryVariantMatchesKind(entry: GalleryEntry, variant: string, kind: BrowseKind): boolean {
  return kind === "all" || Boolean(entry.variants[variant]?.play) === (kind === "motion");
}

/** Filter contact-sheet cards by text and available motion, without changing the stable
 * recommended variant unless the query or kind selects another matching variant. */
export function filterBrowseItems(
  entries: readonly GalleryEntry[],
  query: string,
  kind: BrowseKind = "all",
  mode: BrowseMode = "entries",
  picks: Readonly<Record<string, string>> = {},
): BrowseItem[] {
  const needle = query.trim().toLowerCase();
  const hasSpace = needle.includes(" ");
  let variantQuery: Set<string> | undefined;
  if (mode === "variants" && needle) {
    for (let i = 0; i < entries.length; i += 1) {
      const variants = entries[i]!.variants;
      for (const variant in variants) {
        if (Object.hasOwn(variants, variant) && variant.toLowerCase().includes(needle)) {
          variantQuery ??= new Set();
          variantQuery.add(variant);
        }
      }
    }
  }
  const out: BrowseItem[] = [];
  if (mode === "variants") {
    for (let i = 0; i < entries.length; i += 1) {
      const entry = entries[i]!;
      for (const variant in entry.variants) {
        if (!Object.hasOwn(entry.variants, variant)) continue;
        if (!entryVariantMatchesKind(entry, variant, kind)) continue;
        if (variantQuery && !variantQuery.has(variant)) continue;
        const item: BrowseItem = { entry, variant };
        if (browseMatchesNormalized(item, needle, hasSpace)) out.push(item);
      }
    }
    return out;
  }
  for (let i = 0; i < entries.length; i += 1) {
    const entry = entries[i]!;
    const baseVariant = browseVariant(entry);
    if (!baseVariant) continue;
    const baseItem: BrowseItem = { entry, variant: baseVariant };
    if (!browseMatchesNormalized(baseItem, needle, hasSpace)) continue;
    const picked = picks[entry.id];
    let firstKind: string | undefined;
    let matchedQuery: string | undefined;
    let hasPicked = false;
    let hasBase = false;
    for (const v in entry.variants) {
      if (!Object.hasOwn(entry.variants, v)) continue;
      if (!entryVariantMatchesKind(entry, v, kind)) continue;
      if (firstKind === undefined) firstKind = v;
      if (needle && matchedQuery === undefined && v.toLowerCase().includes(needle)) matchedQuery = v;
      if (picked && v === picked) hasPicked = true;
      if (v === baseVariant) hasBase = true;
    }
    const variant = matchedQuery ?? (hasPicked ? picked : undefined) ?? (hasBase ? baseVariant : firstKind);
    if (variant) out.push({ entry, variant });
  }
  return out;
}

/** A card's external frame link keeps the same env and tunables as its embedded stage. */
export function browseFrameHref(
  entry: GalleryEntry,
  variant: string,
  env: GalleryEnv,
  tune = "",
  source?: string,
): string {
  return `frame.html?${frameQuery({ entry: entry.id, variant, tune, source }, env)}`;
}
