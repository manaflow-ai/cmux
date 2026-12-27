// Wire types of `cmux.apps/1` (plans/cmux-next/app-platform.md section 15). The app platform
// lead owns these ops and their Rust types (schemars, cmux-tui-core/src/apps/store.rs); this file
// is a draft that the generated client replaces after their pane-protocol merge. Field names follow
// the section 15 table and the Swift prototype (AppStoreListing, InstalledApp).

export type AppTier = "first-party" | "verified" | "unverified";

export type AppSource = "default" | "user" | "bundled" | "local";

/**
 * Where a listing belongs (the owner's `Shelf`, cmux-tui-core apps/store.rs): `store` is Discover,
 * `example` the SDK examples (developers only), `local` a `cmux ext dev` app (Installed only).
 */
export type AppShelf = "store" | "example" | "local";

/** The risk class of a scope (cmux-app-host schema/v2/scope-classes.json). */
export type ScopeRisk = "standard" | "sensitive" | "restricted";

export interface AppIconRef {
  /** The image as a `data:` URL (from `cmux.apps.asset.get`); absent means the generic glyph. */
  path?: string;
  /** The manifest path of the image in the package, which `cmux.apps.asset.get` serves. */
  asset?: string;
  /** A symbol name: the host draws cmux's own icon for it at `glyph/<symbol>` (never an SF Symbol). */
  symbol?: string;
}

/**
 * Where an app installed from a git repo came from (the daemon's git source on catalog and
 * installed rows). All absent for an app that did not come from git.
 */
export interface AppGitSource {
  /** The repo's https URL, e.g. `https://github.com/OWNER/REPO`. */
  repository?: string;
  /** The app's subdirectory in the repo; absent at the root. */
  path?: string;
  /** The pinned commit (40 hex). */
  commit?: string;
  /** The tag the commit was resolved from, when there is one. */
  tag?: string;
}

/** One row of `cmux.apps.catalog.list`. */
export interface CatalogApp extends AppGitSource {
  id: string;
  name: string;
  description: string;
  /** One line on what the person gets (the manifest's `tagline`); absent from an older owner. */
  tagline?: string;
  publisher: string;
  publisher_verified: boolean;
  tier: AppTier;
  categories: string[];
  keywords?: string[];
  latest_version: string;
  install_count: number;
  icon?: AppIconRef;
  installed: boolean;
  enabled?: boolean;
  hidden?: boolean;
  /** The owner's word: hidable, never removable (first-party apps; FIRST-PARTY-APPS). */
  hide_only?: boolean;
  /** The app draws on the New Tab page (`cmux.newtab/1`), so it can be the New Tab app. */
  new_tab?: boolean;
  /** Absent from an owner older than shelves: the page treats it as `store`. */
  shelf?: AppShelf;
  /** The host failed to load the app (the listing's install `failure`); Discover leaves it out. */
  failed?: boolean;
  /** The scopes the card shows as one value: the install sends it back, and the owner refuses the
   * install if the app asks for other scopes by then. Without it the owner grants the tier
   * defaults only (read scopes). Absent from an owner older than list digests. */
  scopes_digest?: string;
}

export interface CatalogListResult {
  apps: CatalogApp[];
  revision: number;
  next_cursor?: string;
  /** The owner offers the Examples shelf (developer mode, or a `cmux ext dev` app). */
  examples?: boolean;
}

export interface ScopeRequest {
  scope: string;
  reason: string;
  risk: ScopeRisk;
  optional: boolean;
  /** Whether the Install click grants it (the owner's mark); absent from an older owner: it does. */
  granted_on_install?: boolean;
}

export interface AppVersion {
  version: string;
  engines: string;
  published_at_ms?: number;
  yanked?: boolean;
}

/** One place an app shows up in cmux (the owner's `contributes`): its kind and its title. */
export interface AppContribution {
  /**
   * `section`, `sidebarWidget`, `statusItem`, `pane`, `newTab`, `sessionInfo` or `command`; the
   * page names the place, and a kind it does not know shows only its title.
   */
  kind: string;
  title: string;
}

/**
 * Where a deployed app's server may run (the manifest's `deploy`, cmux-tui-core apps/store.rs):
 * machine kinds (`self-hosted`, `cloud-vm`, `team-vm`, `local`) and whose instance it is.
 */
export interface AppDeploy {
  targets: string[];
  tenancy: string[];
}

/** A deployed app's running server (`instance` on an installed row; apps/deploy.rs). */
export interface AppInstance {
  id: string;
  /** `self-hosted:<ssh destination>` or `cloud-vm:<machine id>`. */
  target: string;
  state: "deploying" | "running";
  /** Its tailnet or loopback address once it runs. */
  url?: string;
}

/** `cmux.apps.catalog.get`. */
export interface AppDetail extends CatalogApp {
  scopes: ScopeRequest[];
  versions: AppVersion[];
  repository?: string;
  /** Package paths (the manifest's `screenshots`); the store loads each through `asset.get`. */
  screenshots: string[];
  /** The screenshots the store loaded, as data URLs in the owner's order; a failed one is left out. */
  screenshotImages?: string[];
  notices?: string[];
  /** "Shows up in" on the app's page; absent until the owner sends it. */
  contributes?: AppContribution[];
  /** Where the app's server runs; absent for an app with no `deploy` block. */
  deploy?: AppDeploy;
}

/** One row of `cmux.apps.installed.list`. */
export interface InstalledApp extends AppGitSource {
  id: string;
  name: string;
  version: string;
  enabled: boolean;
  hidden: boolean;
  sandboxed: boolean;
  source: AppSource;
  /** The listing's tier; first-party apps are hidable, never removable (FIRST-PARTY-APPS). */
  tier?: AppTier;
  /** The owner's word on Hide versus Remove; wins over `tier`. */
  hide_only?: boolean;
  /** The app draws on the New Tab page (`cmux.newtab/1`). */
  new_tab?: boolean;
  icon?: AppIconRef;
  update?: { version: string };
  /** The host's last failure for this app, when it has one. */
  failure?: string;
  /** The deployed instance of an app with a `deploy` block, while it exists. */
  instance?: AppInstance;
}

/** One row returned by `cmux.apps.updates.list`. The supervisor owns the versions. */
export interface AppUpdate {
  app: string;
  name?: string;
  current_version?: string;
  version: string;
  failure?: string;
}

export interface UpdatesListResult {
  updates: AppUpdate[];
  revision: number;
}

export interface InstalledListResult {
  apps: InstalledApp[];
  revision: number;
}

export interface GrantRow extends ScopeRequest {
  granted: boolean;
}

/** `cmux.apps.grants.get`. */
export interface Grants {
  app: string;
  sandboxed: boolean;
  scopes: GrantRow[];
  /** The manifest's `server.kind` (`native`, `js`, `external`); absent without a server. */
  server?: string;
}

/** The scope that lets an app's `js` or `external` server run (servers.rs `APPROVAL_SCOPE`). */
export const SERVER_SCOPE = "server:execute";

/** `cmux.apps.server.credential`: a new credential for the app's external server, shown once. */
export interface ServerCredential {
  app: string;
  credential: string;
}

export interface LogLine {
  level: "debug" | "info" | "warn" | "error";
  message: string;
  at_ms: number;
}

/** `cmux.apps.logs`: the last lines of the app's log ring. */
export interface WireLogs {
  app: string;
  lines: { level: LogLine["level"]; message: string; ts_ms: number }[];
}

/** `cmux.apps.asset.get`. */
export interface WireAsset {
  app: string;
  path: string;
  data_url: string;
}

/** `cmux.apps.watch` event. */
export interface AppsChanged {
  revision: number;
  app?: string;
}

/** The App Store's own app id: the store never lists itself (FIRST-PARTY-APPS). */
export const APP_STORE_ID = "cmux/app-store";

/** Home's app id: a place in cmux, not a listing (extensibility-DESIGN.md). */
export const HOME_ID = "cmux/home";

export const AppsOps = {
  catalogList: "cmux.apps.catalog.list",
  catalogGet: "cmux.apps.catalog.get",
  assetGet: "cmux.apps.asset.get",
  installedList: "cmux.apps.installed.list",
  install: "cmux.apps.install",
  uninstall: "cmux.apps.uninstall",
  set: "cmux.apps.set",
  grantsGet: "cmux.apps.grants.get",
  grantSet: "cmux.apps.grant.set",
  grantRevoke: "cmux.apps.grant.revoke",
  serverCredential: "cmux.apps.server.credential",
  hiddenSet: "cmux.apps.hidden.set",
  updatesList: "cmux.apps.updates.list",
  update: "cmux.apps.update",
  logs: "cmux.apps.logs",
  /** Built-in features as switches (cmux-tui server/app_features.rs): each is an existing setting. */
  featuresList: "cmux.apps.features.list",
  featuresSet: "cmux.apps.features.set",
  /** The daemon's `apps-changed` on the page relay (page-router.json `events`; DaemonPageRelay). */
  watch: "cmux.apps.changed",
} as const;

/** Open is a host verb: the page runs the host action `app.open` (cx-hnmbt.13). */
export const OPEN_ACTION = { op: "cmux.app.action.run", action: "app.open" } as const;
/** Settings > Customize (the Customize cmux… card): `openSettings` on its checklist card, a
 * page-only category the host routes by card (WindowHandlers, `SettingsPageLayout.cardRoute`). */
export const CUSTOMIZE_ACTION = {
  op: "cmux.app.action.run",
  action: "openSettings",
  args: { setting: "card.customizeChecklist" },
} as const;

/** One built-in feature on the Features tab (`cmux.apps.features.list`): an existing settings key
 * the switch reads and writes, never a key of its own. */
export interface FeatureRow {
  id: string;
  /** The heading it is listed under (Backgrounds, Chief, Music, ..., Labs, Experiments). */
  group: string;
  /** The settings key it writes (Settings shows the same row). */
  key: string;
  kind: "toggle" | "choice";
  on: boolean;
  default_on: boolean;
  /** An organization manages the key: the switch shows its value and cannot change it. */
  managed: boolean;
  title: { key?: string | null; text: string };
  summary?: { key?: string | null; text: string } | null;
}

export interface FeaturesList {
  revision: number;
  /** Whether `experiments.appStoreFeatures` is on (off by default): off lists no features and the
   * page draws no Features tab. */
  enabled?: boolean;
  features: FeatureRow[];
}
