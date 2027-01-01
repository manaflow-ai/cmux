// The owner's `cmux.apps/1` shapes (apps lane, cmux-tui-core store.rs) and their mapping to the
// page's view types. Only this file knows the wire field names; the generated client replaces the
// wire types when it lands. Listing text is English until the owner localizes (later request).
import type { PageClient } from "../shared/pageClient";
import {
  AppsOps,
  type AppContribution,
  type AppDeploy,
  type AppDetail,
  type AppGitSource,
  type AppInstance,
  type AppIconRef,
  type AppSource,
  type AppTier,
  type AppVersion,
  type AppUpdate,
  type CatalogApp,
  type CatalogListResult,
  type InstalledApp,
  type ScopeRequest,
  type UpdatesListResult,
  type AppShelf,
} from "./types";

export interface WireInstallState {
  installed: boolean;
  enabled: boolean;
  hidden: boolean;
  sandboxed: boolean;
  source: AppSource;
  version: string | null;
  update: { version: string } | null;
  failure?: string | null;
}

export type WireIcon = { asset: string } | { symbol: string } | null;

/** Where an app installed from git came from; every field absent for any other app. */
export interface WireGitSource {
  repository?: string;
  path?: string;
  ref?: string;
  commit?: string;
  tag?: string;
}

export interface WireListing extends WireGitSource {
  app: string;
  name: string;
  summary: string;
  /** One line on what the person gets (en); absent from an older owner or an app with none. */
  tagline?: string | null;
  publisher: string;
  tier: AppTier;
  version: string;
  icon: WireIcon;
  categories: string[];
  keywords?: string[];
  hide_only: boolean;
  /** `cmux.newtab/1`: the app draws on the New Tab page; absent from an older owner. */
  new_tab?: boolean;
  /** Absent from an owner older than shelves. */
  shelf?: AppShelf;
  install: WireInstallState | null;
  /** The scopes the card shows as one value; absent from an older owner. */
  scopes_digest?: string;
}

/** `cmux.apps.catalog.get`: a listing plus what the detail and the native sheets need. */
export interface WireDetail extends WireListing {
  scopes: ScopeRequest[];
  versions?: AppVersion[];
  repository?: string;
  screenshots?: string[];
  /** Where the app shows up (`{kind, title}`); absent from an older owner. */
  contributes?: AppContribution[];
  /** Absent for an app with no `deploy` block. */
  deploy?: AppDeploy | null;
}

export interface WireCatalogPage {
  listings: WireListing[];
  next_cursor: string | null;
  revision: number;
  /** Whether the owner offers the Examples shelf; absent from an older owner. */
  examples?: boolean;
}

export interface WireInstalledApp extends WireGitSource {
  app: string;
  name: string;
  tier: AppTier;
  hide_only: boolean;
  new_tab?: boolean;
  state: WireInstallState;
  grants: unknown[];
  /** The deployed instance; null or absent for an app with none. */
  instance?: AppInstance | null;
}

export interface WireInstalledList {
  revision: number;
  apps: WireInstalledApp[];
}

/** `cmux.apps.updates.list`: only updates the supervisor currently knows about. */
export interface WireUpdate {
  app: string;
  name?: string;
  current_version?: string;
  version: string;
  failure?: string | null;
}

export interface WireUpdatesList {
  revision: number;
  updates: WireUpdate[];
}

/** The page asks for the owner's largest page and follows the cursor. */
export const CATALOG_PAGE = 200;

const EMPTY_PARAMS: Record<string, unknown> = {};
const FIRST_PAGE_PARAMS: Record<string, unknown> = { limit: CATALOG_PAGE };
const GIT_SOURCE_KEYS = ["repository", "path", "commit", "tag"] as const;

/** Copies non-empty string git source fields onto `target` without intermediate object allocation. */
function applyGitSource(target: AppGitSource, row: WireGitSource): void {
  for (let i = 0; i < GIT_SOURCE_KEYS.length; i += 1) {
    const key = GIT_SOURCE_KEYS[i]!;
    const value = row[key];
    if (typeof value === "string" && value !== "") target[key] = value;
  }
}

export function fromListing(listing: WireListing): CatalogApp {
  const app: CatalogApp = {
    id: listing.app,
    name: listing.name,
    description: listing.summary,
    tagline: textOrUndefined(listing.tagline),
    publisher: listing.publisher,
    // Verification is the tier's job on this wire; first-party and verified both show as verified.
    publisher_verified: listing.tier !== "unverified",
    tier: listing.tier,
    categories: listing.categories,
    keywords: listing.keywords,
    latest_version: listing.version,
    install_count: 0,
    // The store loads an asset through cmux.apps.asset.get; a symbol is the host's own drawing
    // of it (`glyph/<symbol>`), never Apple's symbol.
    icon: wireIcon(listing.icon),
    installed: listing.install?.installed === true,
    enabled: listing.install?.enabled,
    hidden: listing.install?.hidden,
    hide_only: listing.hide_only,
    new_tab: listing.new_tab === true,
    shelf: listing.shelf ?? "store",
    failed: typeof listing.install?.failure === "string" && listing.install.failure.trim() !== "",
    scopes_digest:
      typeof listing.scopes_digest === "string" && listing.scopes_digest !== "" ? listing.scopes_digest : undefined,
  };
  applyGitSource(app, listing);
  return app;
}

/** A non-blank string, trimmed; anything else (null, absent, a number) is undefined. */
function textOrUndefined(value: unknown): string | undefined {
  if (typeof value !== "string") return undefined;
  const trimmed = value.trim();
  return trimmed !== "" ? trimmed : undefined;
}

function wireIcon(icon: WireIcon): AppIconRef | undefined {
  if (!icon) return undefined;
  if ("asset" in icon) return { asset: icon.asset };
  return icon.symbol ? { symbol: icon.symbol } : undefined;
}

/** The owner's contributions, keeping only entries with a string kind and a non-blank title. */
function contributionsFrom(value: unknown): AppContribution[] | undefined {
  if (!Array.isArray(value)) return undefined;
  const out: AppContribution[] = [];
  for (let i = 0; i < value.length; i += 1) {
    const item = value[i];
    if (typeof item?.kind === "string" && typeof item.title === "string" && item.title.trim() !== "") {
      out.push(item as AppContribution);
    }
  }
  return out;
}

function onlyStrings(list: unknown): string[] {
  if (!Array.isArray(list)) return [];
  const out: string[] = [];
  for (let i = 0; i < list.length; i += 1) {
    const item = list[i];
    if (typeof item === "string") out.push(item);
  }
  return out;
}

export function fromDetail(detail: WireDetail): AppDetail {
  const screenshots: string[] = [];
  if (Array.isArray(detail.screenshots)) {
    for (let i = 0; i < detail.screenshots.length; i += 1) {
      const path = detail.screenshots[i];
      if (typeof path === "string" && path !== "") screenshots.push(path);
    }
  }
  return {
    ...fromListing(detail),
    scopes: detail.scopes ?? [],
    versions: detail.versions ?? [],
    repository: detail.repository,
    screenshots,
    contributes: contributionsFrom(detail.contributes),
    deploy: deployFrom(detail.deploy),
  };
}

/** The owner's deploy facts, keeping only string entries; undefined for an app with none. */
function deployFrom(value: AppDeploy | null | undefined): AppDeploy | undefined {
  if (!value || !Array.isArray(value.targets)) return undefined;
  return { targets: onlyStrings(value.targets), tenancy: onlyStrings(value.tenancy) };
}

/** The owner's instance object; undefined for null or a malformed one. */
function instanceFrom(value: AppInstance | null | undefined): AppInstance | undefined {
  if (!value || typeof value.id !== "string" || typeof value.target !== "string") return undefined;
  if (value.state !== "deploying" && value.state !== "running") return undefined;
  return {
    id: value.id,
    target: value.target,
    state: value.state,
    url: typeof value.url === "string" ? value.url : undefined,
  };
}

export function fromInstalled(row: WireInstalledApp): InstalledApp {
  const installed: InstalledApp = {
    id: row.app,
    name: row.name,
    version: row.state.version ?? "",
    enabled: row.state.enabled,
    hidden: row.state.hidden,
    sandboxed: row.state.sandboxed,
    source: row.state.source,
    tier: row.tier,
    hide_only: row.hide_only,
    new_tab: row.new_tab === true,
    update: row.state.update ?? undefined,
    failure: row.state.failure ?? undefined,
    instance: instanceFrom(row.instance),
  };
  applyGitSource(installed, row);
  return installed;
}

export function fromUpdate(row: WireUpdate): AppUpdate {
  return {
    app: row.app,
    name: row.name,
    current_version: row.current_version,
    version: row.version,
    failure: row.failure ?? undefined,
  };
}

/** Every listing, page by page (`limit` 200, then `cursor` until `next_cursor` is null). */
export async function listCatalog(client: Pick<PageClient, "call">): Promise<CatalogListResult> {
  const apps: CatalogApp[] = [];
  let cursor: string | null = null;
  let revision = 0;
  let examples = false;
  do {
    const params: Record<string, unknown> = cursor ? { limit: CATALOG_PAGE, cursor } : FIRST_PAGE_PARAMS;
    const page: WireCatalogPage = await client.call<WireCatalogPage>(AppsOps.catalogList, params);
    for (let i = 0; i < page.listings.length; i += 1) apps.push(fromListing(page.listings[i]!));
    revision = page.revision;
    examples = page.examples === true;
    cursor = page.next_cursor;
  } while (cursor);
  return { apps, revision, examples };
}

export async function listInstalled(
  client: Pick<PageClient, "call">,
): Promise<{ apps: InstalledApp[]; revision: number }> {
  const list = await client.call<WireInstalledList>(AppsOps.installedList, EMPTY_PARAMS);
  const apps: InstalledApp[] = [];
  for (let i = 0; i < list.apps.length; i += 1) apps.push(fromInstalled(list.apps[i]!));
  return { apps, revision: list.revision };
}

export async function listUpdates(client: Pick<PageClient, "call">): Promise<UpdatesListResult> {
  const list = await client.call<WireUpdatesList>(AppsOps.updatesList, EMPTY_PARAMS);
  const updates: AppUpdate[] = [];
  for (let i = 0; i < list.updates.length; i += 1) updates.push(fromUpdate(list.updates[i]!));
  return { updates, revision: list.revision };
}
