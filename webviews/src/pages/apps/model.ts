// Pure presentation model of the App Store page (plans/cmux-next/react-pages.md 3.3). Catalog
// semantics (tiers, install states, grants) belong to the app platform lead's owner; this file
// only filters, orders and labels what the owner returns.
import {
  APP_STORE_ID,
  HOME_ID,
  type AppIconRef,
  type AppTier,
  type CatalogApp,
  type GrantRow,
  type ScopeRisk,
} from "./types";
import { intl } from "../../ui/intl";

export const RiskLabel: Record<ScopeRisk, string> = {
  standard: "store.risk.standard",
  sensitive: "store.risk.sensitive",
  restricted: "store.risk.restricted",
};

export type StoreTab = "discover" | "features" | "installed";

/**
 * How the Features tab lays out its switches (`features=` in the route, like `card=`): `list` is
 * the default, grouped rows with a switch each (Settings' look); `tiles` (a card per feature) and
 * `chips` (one compact toggle chip per feature) are DEV variants shown in the gallery.
 */
export type FeaturesStyle = "list" | "tiles" | "chips";

export function parseFeaturesStyle(value: string | null | undefined): FeaturesStyle {
  return value === "tiles" || value === "chips" ? value : "list";
}

/** `apps.store.layout` (Debug Settings): grid is the default; list and split are DEV variants. */
export type StoreLayout = "grid" | "list" | "split";

export function parseLayout(value: string | null | undefined): StoreLayout {
  return value === "list" || value === "split" ? value : "grid";
}

/**
 * How Discover draws a listing card (`card=` in the route, like `layout=`): `standard` is the
 * default; `compact` and `artwork` are DEV variants shown in the gallery (design/app-store.md).
 */
export type CardStyle = "standard" | "compact" | "artwork";

export function parseCardStyle(value: string | null | undefined): CardStyle {
  return value === "compact" || value === "artwork" ? value : "standard";
}

/**
 * The shelf Discover shows (the owner's `Shelf`, cmux-tui-core apps/store.rs): `store` is the
 * first-party apps cmux ships (Cloud, CodeRouter); `example` the SDK examples, offered only when
 * the owner says so (developer mode, or a `cmux ext dev` app). A `local` listing (`cmux ext dev`)
 * is never on Discover: Installed shows it as Local (dev).
 */
export type DiscoverShelf = "store" | "example";

/** Whether `app` is on `shelf`; a listing from an owner older than shelves is on the store shelf. */
export function onShelf(app: { shelf?: string }, shelf: DiscoverShelf): boolean {
  return (app.shelf ?? "store") === shelf;
}

/**
 * Where Discover offers the Examples shelf (`examples=` in the route, like `card=`): `chip` is the
 * default, an Examples filter after the categories; `tab` and `section` are DEV variants shown in
 * the gallery (a third toolbar tab; a section under the store's apps).
 */
export type ExamplesStyle = "chip" | "tab" | "section";

export function parseExamplesStyle(value: string | null | undefined): ExamplesStyle {
  return value === "tab" || value === "section" ? value : "chip";
}

/**
 * How a listing's page is laid out (`listing=` in the route, like `card=`): `carousel` is the
 * default, a screenshot carousel with the facts in a column on its right (the App Store mocks);
 * `stacked` (iOS App Store: a screenshot strip, then an Information grid) and `compact` (Raycast
 * Store: one narrow column) are DEV variants shown in the gallery.
 */
export type ListingStyle = "carousel" | "stacked" | "compact";

export function parseListingStyle(value: string | null | undefined): ListingStyle {
  return value === "stacked" || value === "compact" ? value : "carousel";
}

/**
 * How Discover's home is laid out (`browse=`): `hero` is the default, the top first-party app as
 * a large hero with a screenshot, then a row of cards per category; `pair` (two featured cards
 * side by side, then a grid) and `list` (Raycast Store rows: icon, name, one line, category
 * chips, the action) are DEV variants shown in the gallery.
 */
export type BrowseStyle = "hero" | "pair" | "list";

export function parseBrowseStyle(value: string | null | undefined): BrowseStyle {
  return value === "pair" || value === "list" ? value : "hero";
}

/** A listing's state on its card: not installed, installed and on, or installed and turned off. */
export type ItemState = "available" | "installed" | "off";

export function itemState(app: { installed: boolean; enabled?: boolean }): ItemState {
  if (!app.installed) return "available";
  return app.enabled === false ? "off" : "installed";
}

/** The page's route from its URL fragment: `#/discover?layout=list&app=<id>`, `#/installed`. */
export interface StoreRoute {
  tab: StoreTab;
  layout: StoreLayout;
  card: CardStyle;
  examples: ExamplesStyle;
  listing: ListingStyle;
  browse: BrowseStyle;
  features: FeaturesStyle;
  /** `shelf=examples` opens Discover on the Examples shelf (when the owner offers it). */
  shelf: DiscoverShelf;
  app?: string;
}

export function parseRoute(hash: string): StoreRoute {
  const text = hash.startsWith("#") ? hash.slice(1) : hash;
  const qIndex = text.indexOf("?");
  const path = qIndex < 0 ? text : text.slice(0, qIndex);
  const query = qIndex < 0 ? "" : text.slice(qIndex + 1);
  const params = new URLSearchParams(query);
  const name = path.startsWith("/") ? path.slice(1) : path;
  const tab: StoreTab = name === "installed" ? "installed" : name === "features" ? "features" : "discover";
  return {
    tab,
    layout: parseLayout(params.get("layout")),
    card: parseCardStyle(params.get("card")),
    examples: parseExamplesStyle(params.get("examples")),
    listing: parseListingStyle(params.get("listing")),
    browse: parseBrowseStyle(params.get("browse")),
    features: parseFeaturesStyle(params.get("features")),
    shelf: params.get("shelf") === "examples" ? "example" : "store",
    app: params.get("app") || undefined,
  };
}

/**
 * Every whitespace-separated word must appear in id, name, description, publisher, categories or
 * keywords (Swift `AppStoreListing.matches`), case insensitive.
 */
const SEARCH_SPLIT_RE = /\s+/;
const appSearchBlobCache = new WeakMap<CatalogApp, string>();

function parseQueryWords(query: string): string[] {
  const trimmed = query.trim();
  if (!trimmed) return [];
  return trimmed.toLowerCase().split(SEARCH_SPLIT_RE);
}

function appSearchBlob(app: CatalogApp): string {
  let blob = appSearchBlobCache.get(app);
  if (blob !== undefined) return blob;
  const parts: string[] = [app.id, app.name, app.description, app.publisher];
  const cats = app.categories;
  for (let i = 0; i < cats.length; i += 1) parts.push(cats[i]!);
  const kws = app.keywords;
  if (kws) {
    for (let i = 0; i < kws.length; i += 1) parts.push(kws[i]!);
  }
  // Query words contain no whitespace, so joining with "\n" never creates cross-field matches.
  blob = parts.join("\n").toLowerCase();
  appSearchBlobCache.set(app, blob);
  return blob;
}

function matchesWords(app: CatalogApp, words: readonly string[]): boolean {
  if (words.length === 0) return true;
  const blob = appSearchBlob(app);
  for (let i = 0; i < words.length; i += 1) {
    if (!blob.includes(words[i]!)) return false;
  }
  return true;
}

export function matches(app: CatalogApp, query: string): boolean {
  return matchesWords(app, parseQueryWords(query));
}

/**
 * Whether the page shows `app` at all: never the App Store itself or Home, which are places in
 * cmux, not apps to get (FIRST-PARTY-APPS; extensibility-DESIGN.md).
 */
export function listedInStore(app: { id: string }): boolean {
  return app.id !== APP_STORE_ID && app.id !== HOME_ID;
}

/**
 * Whether the page offers Remove for `app`. First-party apps are hidable, never removable
 * (FIRST-PARTY-APPS): the page offers Hide/Show instead, and the owner refuses an uninstall.
 */
export function isRemovable(app: { tier?: AppTier; hide_only?: boolean }): boolean {
  return app.hide_only === undefined ? app.tier !== "first-party" : !app.hide_only;
}

/**
 * Whether Discover shows `app`: a store listing needs a description and an app the host loaded.
 * A broken or half-written listing never reaches the store (the Examples shelf is for developers
 * and shows everything it has).
 */
export function presentable(app: CatalogApp, shelf: DiscoverShelf = "store"): boolean {
  return shelf !== "store" || (app.description.trim() !== "" && app.failed !== true);
}

export function filterApps(
  apps: readonly CatalogApp[],
  query: string,
  category: string | undefined,
  shelf: DiscoverShelf = "store",
): CatalogApp[] {
  const words = parseQueryWords(query);
  const out: CatalogApp[] = [];
  for (let i = 0; i < apps.length; i += 1) {
    const app = apps[i]!;
    if (
      onShelf(app, shelf) &&
      presentable(app, shelf) &&
      (!category || app.categories.includes(category)) &&
      matchesWords(app, words)
    ) {
      out.push(app);
    }
  }
  return out;
}

/**
 * The catalog's listings, each one that did not change kept as the object the page already holds:
 * every reload re-reads the whole catalog, and a memoized card draws again only for the listing
 * that changed.
 */
export function keepUnchangedApps(previous: readonly CatalogApp[], next: readonly CatalogApp[]): CatalogApp[] {
  if (previous.length === 0) return next as CatalogApp[];
  const held = new Map<string, CatalogApp>();
  for (let i = 0; i < previous.length; i += 1) {
    const app = previous[i]!;
    held.set(app.id, app);
  }
  const out: CatalogApp[] = [];
  for (let i = 0; i < next.length; i += 1) {
    const app = next[i]!;
    const old = held.get(app.id);
    out.push(old && sameApp(old, app) ? old : app);
  }
  return out;
}

function sameApp(a: CatalogApp, b: CatalogApp): boolean {
  if (a === b) return true;
  let aCount = 0;
  for (const key in a) {
    if (!Object.hasOwn(a, key)) continue;
    aCount += 1;
    const k = key as keyof CatalogApp;
    const x = a[k];
    const y = b[k];
    if (x === y) continue;
    if (Array.isArray(x) && Array.isArray(y)) {
      if (x.length !== y.length) return false;
      for (let i = 0; i < x.length; i += 1) {
        if (x[i] !== y[i]) return false;
      }
      continue;
    }
    if (key === "icon" && x && y && typeof x === "object" && typeof y === "object") {
      const p = x as AppIconRef;
      const q = y as AppIconRef;
      if (p.path === q.path && p.asset === q.asset && p.symbol === q.symbol) continue;
    }
    return false;
  }
  let bCount = 0;
  for (const key in b) {
    if (Object.hasOwn(b, key)) bCount += 1;
  }
  return aCount === bCount;
}

/** Discover's catalog grid: a card is at least this wide, and cards and rows are this far apart
 *  (styles.css `.apps-grid`). The windowed grid counts its columns the way `auto-fill` does. */
export const GRID_CARD_MIN = 260;
export const GRID_GAP = 14;
/** The list layout's rows are this far apart (styles.css `.apps-rows`). */
export const LIST_GAP = 2;
/** A grid row's and a list row's height before the first of its kind is measured. */
export const GRID_ROW_ESTIMATE = 150;
export const LIST_ROW_ESTIMATE = 56;

/** The columns `repeat(auto-fill, minmax(min(100%, 260px), 1fr))` makes in `width` px. */
export function gridColumns(width: number): number {
  if (!(width > GRID_CARD_MIN)) return 1;
  return Math.max(1, Math.floor((width + GRID_GAP) / (GRID_CARD_MIN + GRID_GAP)));
}

/** The windowed catalog: its rows (`columns` listings each), and each listing's row, built once per
 *  catalog or column count. A row whose listings are all the ones `previous` held keeps its array,
 *  so its memoized row component does not draw again. */
export interface CatalogRows {
  rows: CatalogApp[][];
  /** Listing id to its row index: a selection or focus finds its row without a scan. */
  rowOf: Map<string, number>;
}

export function catalogRows(apps: readonly CatalogApp[], columns: number, previous?: CatalogRows): CatalogRows {
  const rows: CatalogApp[][] = [];
  const rowOf = new Map<string, number>();
  for (let start = 0; start < apps.length; start += columns) {
    const index = rows.length;
    const end = Math.min(start + columns, apps.length);
    const len = end - start;
    const first = apps[start]!;
    const oldIdx = previous?.rowOf.get(first.id);
    const old = oldIdx !== undefined ? previous!.rows[oldIdx] : undefined;
    let same = old !== undefined && old.length === len;
    if (same) {
      for (let i = 0; i < len; i += 1) {
        if (old![i] !== apps[start + i]) {
          same = false;
          break;
        }
      }
    }
    const row = same ? old! : apps.slice(start, end);
    rows.push(row);
    for (let i = 0; i < len; i += 1) rowOf.set(row[i]!.id, index);
  }
  return { rows, rowOf };
}

/** Categories present on `shelf` of the catalog, in first-seen order. */
export function categories(apps: readonly CatalogApp[], shelf: DiscoverShelf = "store"): string[] {
  const seen = new Set<string>();
  for (const app of apps)
    if (onShelf(app, shelf) && presentable(app, shelf)) for (const category of app.categories) seen.add(category);
  return [...seen];
}

/**
 * The apps Discover features first, in order: Cloud, then CodeRouter (the store's curation; the
 * owner sends no ranking, and its install counts are all 0 today).
 */
const FEATURED_FIRST = ["cmux/cloud", "cmux/coderouter"];
const FEATURED_RANK = new Map<string, number>(FEATURED_FIRST.map((id, idx) => [id, idx]));

/** The first-party apps Discover features: the curated ones first, then most installed, then by name. */
export function featuredApps(apps: readonly CatalogApp[], count: number): CatalogApp[] {
  const firstParty: CatalogApp[] = [];
  for (let i = 0; i < apps.length; i += 1) {
    const app = apps[i]!;
    if (app.tier === "first-party") firstParty.push(app);
  }
  if (firstParty.length > 1) {
    const fallback = FEATURED_FIRST.length;
    const collator = intl.Collator();
    firstParty.sort(
      (a, b) =>
        (FEATURED_RANK.get(a.id) ?? fallback) - (FEATURED_RANK.get(b.id) ?? fallback) ||
        b.install_count - a.install_count ||
        collator.compare(a.name, b.name),
    );
  }
  if (count <= 0) return [];
  if (firstParty.length > count) firstParty.length = count;
  return firstParty;
}

/** A listing's one line: its tagline, else its description (clamped where it shows). */
export function oneLine(app: { tagline?: string; description: string }): string {
  return app.tagline ?? app.description;
}

// Maps, not object literals: a kind or namespace such as "__proto__" must not resolve.
const PLACE_KEYS = new Map<string, string>([
  ["section", "store.contribution.section"],
  ["sidebarWidget", "store.contribution.sidebarWidget"],
  ["statusItem", "store.contribution.statusItem"],
  ["pane", "store.contribution.pane"],
  ["newTab", "store.contribution.newTab"],
  ["sessionInfo", "store.contribution.sessionInfo"],
  ["command", "store.contribution.command"],
]);

/** The place a contribution kind shows up in, in the person's words; undefined for an unknown kind. */
export function placeLabel(kind: string, t: (key: string) => string): string | undefined {
  const key = PLACE_KEYS.get(kind);
  return key ? t(key) : undefined;
}

const SCOPE_HEADINGS = new Map<string, string>([
  ["cloud", "store.scope.cloud"],
  ["coderouter", "store.scope.coderouter"],
  ["fs", "store.scope.files"],
  ["terminal", "store.scope.terminal"],
  ["actions", "store.scope.actions"],
  ["net", "store.scope.network"],
  ["op", "store.scope.cmux"],
  ["workspace", "store.scope.workspaces"],
  ["notifications", "store.scope.notifications"],
  ["integration", "store.scope.accounts"],
  ["clipboard", "store.scope.clipboard"],
  ["storage", "store.scope.storage"],
  ["sidebar", "store.scope.sidebar"],
  ["process", "store.scope.programs"],
]);

/**
 * A permission's plain heading, from its scope's namespace (`cloud:write` is Cloud machines);
 * undefined for a namespace the table does not know. The scope id itself is never shown.
 */
export function scopeHeading(scope: string, t: (key: string) => string): string | undefined {
  const sep = scope.indexOf(":");
  const key = SCOPE_HEADINGS.get(sep < 0 ? scope : scope.slice(0, sep));
  return key ? t(key) : undefined;
}

/** Permissions in order (orderScopes), grouped under their plain heading; no heading groups alone. */
export function groupScopes<T extends { scope: string; risk: ScopeRisk; optional: boolean }>(
  scopes: readonly T[],
  t: (key: string) => string,
): { heading?: string; rows: T[] }[] {
  const groups: { heading?: string; rows: T[] }[] = [];
  const byHeading = new Map<string, { heading?: string; rows: T[] }>();
  for (const row of orderScopes(scopes)) {
    const heading = scopeHeading(row.scope, t);
    const known = heading === undefined ? undefined : byHeading.get(heading);
    if (known) known.rows.push(row);
    else {
      const group = { heading, rows: [row] };
      groups.push(group);
      if (heading !== undefined) byHeading.set(heading, group);
    }
  }
  return groups;
}

export const TierLabel: Record<AppTier, string> = {
  "first-party": "store.tier.firstParty",
  verified: "store.tier.verified",
  unverified: "store.tier.unverified",
};

const CATEGORY_KEYS: Record<string, string> = {
  sidebar: "store.category.sidebar",
  agents: "store.category.agents",
  git: "store.category.git",
  productivity: "store.category.productivity",
  monitoring: "store.category.monitoring",
  themes: "store.category.themes",
  browser: "store.category.browser",
  cloud: "store.category.cloud",
  "developer-tools": "store.category.developerTools",
  fun: "store.category.fun",
};

/** A category's label: its string key when known, else the id itself. */
export function categoryLabel(id: string, t: (key: string) => string): string {
  const key = CATEGORY_KEYS[id];
  return key ? t(key) : id;
}

/** Risk classes shown first in the permissions list: restricted, then sensitive, then standard. */
const RISK_RANK: Readonly<Record<ScopeRisk, number>> = { restricted: 0, sensitive: 1, standard: 2 };

/** Required scopes before optional ones, then by risk, then by name. */
export function orderScopes<T extends { scope: string; risk: ScopeRisk; optional: boolean }>(
  scopes: readonly T[],
): T[] {
  return scopes
    .slice()
    .sort(
      (a, b) =>
        Number(a.optional) - Number(b.optional) ||
        (RISK_RANK[a.risk] ?? -1) - (RISK_RANK[b.risk] ?? -1) ||
        (a.scope < b.scope ? -1 : a.scope > b.scope ? 1 : 0),
    );
}

/** Sandboxed apps get no network or integration scopes; those rows show dimmed (Swift AppGrantsView). */
export function dimmedWhenSandboxed(row: GrantRow): boolean {
  return row.scope.startsWith("net:") || row.scope.startsWith("integration:");
}

/** Initials for an app with no image and no host glyph (no SF Symbols on the web; coordinator Q5). */
export { initials } from "../../ui/initials";
