// The App Store page's state on the page side: a projection of the app supervisor
// (`cmux.apps.catalog.list`, `installed.list`, `grants.get`, `logs`, `asset.get`) plus view state
// (tab, query, category, selection). No optimistic copy: every mutation re-reads after the owner
// answers, and install, uninstall, update and grant changes go through the host's native
// confirmation (coordinator Q4), so the page shows the owner's result, never its own guess.
import { isPageError, type PageClient } from "../shared/pageClient";
import { userMessage } from "../shared/userMessage";
import { LINK_CLOSED, subscribePageStreams } from "../shared/pageStreams";
// The theme route that carries Settings > Advanced > Experiments to this page (no agent bridge here):
// `experiments.appStoreFeatures` turning on or off re-reads the Features list, which says whether the
// tab shows.
import "../../experiments/hostSettings";
import { subscribeExperimentSwitches } from "../../experiments/switches";
import { fromDetail, listCatalog, listInstalled, listUpdates, type WireDetail } from "./wire";
import {
  categories,
  featuredApps,
  filterApps,
  listedInStore,
  parseRoute,
  type BrowseStyle,
  type CardStyle,
  type DiscoverShelf,
  type ExamplesStyle,
  type ListingStyle,
  type StoreLayout,
  type StoreTab,
  keepUnchangedApps,
  type FeaturesStyle,
} from "./model";
import {
  AppsOps,
  OPEN_ACTION,
  type AppDetail,
  type AppIconRef,
  type AppUpdate,
  type AppsChanged,
  type CatalogApp,
  type Grants,
  type ServerCredential,
  type InstalledApp,
  type LogLine,
  type WireAsset,
  type WireLogs,
  CUSTOMIZE_ACTION,
  type FeatureRow,
  type FeaturesList,
} from "./types";

export type Connection = "connecting" | "connected" | "disconnected";

export type CatalogStatus = "loading" | "ready" | "error";
export type DetailStatus = "idle" | "loading" | "ready" | "not-found" | "error";

export interface AppsSnapshot {
  tab: StoreTab;
  layout: StoreLayout;
  /** The Discover card style (`card=`); `standard` unless a DEV route asks for another. */
  card: CardStyle;
  /** Where Discover offers the Examples shelf (`examples=`); `chip` unless a DEV route asks. */
  examplesStyle: ExamplesStyle;
  /** How a listing's page is laid out (`listing=`); `carousel` unless a DEV route asks. */
  listing: ListingStyle;
  /** How Discover's home is laid out (`browse=`); `hero` unless a DEV route asks. */
  browse: BrowseStyle;
  /** How the Features tab lays out its switches (`features=`); `list` unless a DEV route asks. */
  featuresStyle: FeaturesStyle;
  /** Built-in features as switches (`cmux.apps.features.list`), each an existing setting. */
  features: FeatureRow[];
  featuresStatus: "idle" | "loading" | "ready" | "error";
  /** `experiments.appStoreFeatures` is on (the daemon's `apps.features.list` says so): the toolbar
   * shows the Features tab. Off by default (Leo's UI rule: a new look merges default-off). */
  featuresEnabled: boolean;
  /** The owner link answers no `apps.features.*` (an older daemon): the tab says so. */
  featuresUnsupported?: boolean;
  /** The owner link offers the Examples shelf (developer mode, or a `cmux ext dev` app). */
  examplesOffered: boolean;
  /** The shelf Discover shows; `store` whenever the owner does not offer Examples. */
  shelf: DiscoverShelf;
  query: string;
  category?: string;
  /** Every listing on every shelf (the `cmux ext dev` apps too, for Installed's icons). */
  catalog: CatalogApp[];
  /** The catalog's listings on the shelf, filtered by query and category. */
  visible: CatalogApp[];
  categories: string[];
  installed: InstalledApp[];
  /** Updates reported by the supervisor. This may be stale when updates.list is unavailable. */
  updates: AppUpdate[];
  updatesLoading: boolean;
  updatesStale: boolean;
  updatesError?: string;
  updatesRevision?: number;
  selection?: string;
  detail?: AppDetail;
  /** The first screenshot of each featured app (a data URL), for Discover's hero. */
  previews: Record<string, string>;
  /**
   * A deep link named an app the store does not list (`appStore.show` for a sample that left
   * Discover): the page shows Discover with this quiet note, cleared by the next navigation.
   */
  notice?: "notInStore";
  grants: Record<string, Grants>;
  /** Installed row panels. */
  grantsShown?: string;
  /**
   * The external server credential the person just made, shown once in its app's grants panel.
   * It lives only here: the daemon keeps its digest, so it is gone once the page closes.
   */
  serverCredential?: ServerCredential;
  logsShown?: string;
  logs: Record<string, LogLine[]>;
  loading: boolean;
  /** The catalog request state; stale rows remain visible while a retry is in flight. */
  catalogStatus: CatalogStatus;
  catalogError?: string;
  /** The selected detail request state; selection is retained across failures and retries. */
  detailStatus: DetailStatus;
  detailError?: string;
  connection: Connection;
  error?: string;
}

const LOG_LINES = 200;

/** The host's code for a declined native sheet: the person said no, which is not an error. */
const CANCELLED = "cmux.page.cancelled";

export class AppsStore {
  private snapshot: AppsSnapshot;
  private readonly listeners = new Set<() => void>();
  private unwatch?: () => void;
  private unpage?: () => void;
  private unswitches?: () => void;
  /**
   * Package files (icons, screenshots) as data URLs by `app\u0000path`; a failed load is "" so it
   * is not asked again.
   */
  private readonly icons = new Map<string, string>();
  private starting = false;
  private lifetime = 0;
  private generation = 0;
  /** Monotonic token so a slower updates.list response cannot replace a newer one. */
  private updatesGeneration = 0;
  private detailGeneration = 0;
  private grantsGeneration = 0;
  private logsGeneration = 0;
  private featuresGeneration = 0;
  /**
   * The idempotency key of each action still in flight or failed with a retryable error, by op and
   * params: the person's next try of the same action sends the same key, so a retry after a
   * timeout never installs or toggles twice. Success, a refusal or a declined sheet ends it.
   */
  private readonly pendingKeys = new Map<string, string>();
  // A mutation already waiting on its native confirmation: a second click on Install (or on any
  // other mutation) while the first sheet loads joins that call instead of asking again.
  private readonly inFlight = new Map<string, Promise<void>>();

  constructor(
    private readonly client: PageClient | null,
    hash = "",
  ) {
    const route = parseRoute(hash);
    this.snapshot = {
      tab: route.tab,
      layout: route.layout,
      card: route.card,
      listing: route.listing,
      browse: route.browse,
      featuresStyle: route.features,
      features: [],
      featuresStatus: "idle",
      featuresEnabled: false,
      examplesStyle: route.examples,
      examplesOffered: false,
      shelf: route.shelf,
      query: "",
      catalog: [],
      visible: [],
      categories: [],
      installed: [],
      updates: [],
      updatesLoading: client !== null,
      updatesStale: false,
      selection: route.app && listedInStore({ id: route.app }) ? route.app : undefined,
      catalogStatus: client ? "loading" : "ready",
      detailStatus: client && route.app && listedInStore({ id: route.app }) ? "loading" : "idle",
      grants: {},
      logs: {},
      previews: {},
      loading: client !== null,
      connection: client ? "connecting" : "disconnected",
    };
  }

  getSnapshot = (): AppsSnapshot => this.snapshot;

  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    if (this.listeners.size === 1) void this.start();
    return () => {
      this.listeners.delete(listener);
      if (this.listeners.size === 0) this.stop();
    };
  };

  /** Watches the owner and loads the first view. Idempotent, also while a start is in flight. */
  async start(): Promise<void> {
    if (!this.client || this.unwatch || this.unpage || this.starting) return;
    const lifetime = ++this.lifetime;
    this.starting = true;
    try {
      const [watchResult, pageResult] = await Promise.allSettled([
        this.client.subscribe<AppsChanged>(AppsOps.watch, () => {
          if (lifetime === this.lifetime) void this.reload();
        }),
        subscribePageStreams(this.client, {
          onConnection: (connected) => {
            if (lifetime === this.lifetime) this.onConnection(connected);
          },
        }),
      ]);
      const unwatch = watchResult.status === "fulfilled" ? watchResult.value : undefined;
      const unpage = pageResult.status === "fulfilled" ? pageResult.value : undefined;
      if (lifetime !== this.lifetime) {
        unwatch?.();
        unpage?.();
        return;
      }
      if (watchResult.status === "rejected") {
        // Older owners without a change stream can still answer reads.
        if (!(isPageError(watchResult.reason) && watchResult.reason.code === "cmux.protocol.unknown_op")) {
          unpage?.();
          this.set({ connection: "disconnected", loading: false, error: message(watchResult.reason) });
          return;
        }
      } else {
        this.unwatch = unwatch;
      }
      if (pageResult.status === "rejected") {
        this.set(failure(pageResult.reason));
      } else {
        this.unpage = unpage;
      }
      if (lifetime === this.lifetime) {
        // Whether the Features tab shows comes from the daemon's gate; a flip of the switch re-reads.
        this.unswitches = subscribeExperimentSwitches(() => {
          if (lifetime === this.lifetime) void this.loadFeatures();
        });
        void this.loadFeatures();
        await this.reload();
      }
    } finally {
      if (lifetime === this.lifetime) this.starting = false;
    }
  }

  /** The host reports the owner link: down shows the disconnected state; back up re-reads. */
  private onConnection(connected: boolean): void {
    if (!connected) {
      this.set({ connection: "disconnected", loading: false });
    } else if (this.snapshot.connection === "disconnected") {
      this.set({ connection: "connecting" });
      void this.reload();
    }
  }

  stop(): void {
    ++this.lifetime;
    ++this.generation;
    ++this.updatesGeneration;
    ++this.detailGeneration;
    ++this.grantsGeneration;
    ++this.logsGeneration;
    ++this.featuresGeneration;
    this.unpage?.();
    this.unpage = undefined;
    this.unswitches?.();
    this.unswitches = undefined;
    this.starting = false;
    this.unwatch?.();
    this.unwatch = undefined;
  }

  /** Re-reads the catalog, installed list, and update list owned by the supervisor. */
  async reload(): Promise<void> {
    if (!this.client) return;
    const generation = ++this.generation;
    const updatesGeneration = ++this.updatesGeneration;
    this.set({ loading: true, catalogStatus: "loading", catalogError: undefined });
    try {
      const [catalog, installed, updateResponse] = await Promise.all([
        listCatalog(this.client),
        listInstalled(this.client),
        listUpdates(this.client)
          .then((result) => ({ result, error: undefined as unknown }))
          .catch((error: unknown) => ({ result: undefined, error })),
      ]);
      if (generation !== this.generation) return;
      // The icons already loaded go on first, so a listing that did not change keeps its object
      // (and its memoized card) across the reload.
      const listed = keepUnchangedApps(
        this.snapshot.catalog,
        catalog.apps.filter(listedInStore).map((app) => {
          const icon = this.withIcon(app.id, app.icon);
          return icon === app.icon ? app : { ...app, icon };
        }),
      );
      // Installed rows carry no icon: they take their listing's.
      const iconOf = new Map(listed.map((app) => [app.id, app.icon]));
      const installedRows = installed.apps
        .filter(listedInStore)
        .map((app) => (app.icon || !iconOf.get(app.id) ? app : { ...app, icon: iconOf.get(app.id) }));
      const installedIds = new Set(installedRows.map((app) => app.id));
      const acceptUpdates = updatesGeneration === this.updatesGeneration;
      const updates = (
        acceptUpdates
          ? (updateResponse.result?.updates ?? installedRows.flatMap(updateFromInstalled))
          : this.snapshot.updates
      ).filter((update) => installedIds.has(update.app));
      const updatesByApp = new Map(updates.map((update) => [update.app, update]));
      const mergedInstalled = installedRows.map((app) => {
        const update = updatesByApp.get(app.id);
        if (!update) return app;
        return {
          ...app,
          update: { version: update.version },
          failure: update.failure ?? app.failure,
        };
      });
      const examplesOffered = catalog.examples === true;
      const shelf: DiscoverShelf = examplesOffered ? this.snapshot.shelf : "store";
      this.set({
        catalog: listed,
        examplesOffered,
        shelf,
        visible: filterApps(listed, this.snapshot.query, this.snapshot.category, shelf),
        categories: categories(listed, shelf),
        installed: mergedInstalled,
        updates,
        updatesLoading: acceptUpdates ? false : this.snapshot.updatesLoading,
        updatesStale: acceptUpdates ? !updateResponse.result : this.snapshot.updatesStale,
        updatesError: acceptUpdates
          ? updateResponse.error
            ? message(updateResponse.error)
            : undefined
          : this.snapshot.updatesError,
        updatesRevision: acceptUpdates
          ? (updateResponse.result?.revision ?? installed.revision)
          : this.snapshot.updatesRevision,
        loading: false,
        catalogStatus: "ready",
        catalogError: undefined,
        connection: "connected",
        error: undefined,
      });
      if (generation !== this.generation) return;
      const selection = this.snapshot.selection;
      if (selection && !listed.some((app) => app.id === selection)) this.leaveUnlisted();
      if (this.snapshot.selection) await this.loadDetail(this.snapshot.selection);
      if (generation !== this.generation) return;
      if (this.snapshot.grantsShown) await this.loadGrants(this.snapshot.grantsShown);
      if (generation !== this.generation) return;
      if (this.snapshot.logsShown) await this.loadLogs(this.snapshot.logsShown);
      if (generation !== this.generation) return;
      this.showIcons();
      void this.loadIcons(generation);
      // Awaited so a reload settles with Discover's hero art, the way it settles the detail above.
      await this.loadPreviews(generation);
    } catch (error) {
      if (generation !== this.generation) return;
      const failed = failure(error);
      this.set({
        loading: false,
        updatesLoading: false,
        catalogStatus: "error",
        catalogError: failed.error,
        // A deep-linked detail waits on the catalog; the banner's Reload retries both.
        ...(this.snapshot.detailStatus === "loading" ? { detailStatus: "error", detailError: failed.error } : {}),
        ...failed,
        error: undefined,
      });
    }
  }

  /** Re-reads only the update list without guessing at a new version after a failure. */
  async refreshUpdates(): Promise<void> {
    if (!this.client) return;
    const updatesGeneration = ++this.updatesGeneration;
    this.set({ updatesLoading: true });
    try {
      const result = await listUpdates(this.client);
      if (updatesGeneration !== this.updatesGeneration) return;
      const installedIds = new Set(this.snapshot.installed.map((app) => app.id));
      const updates = result.updates.filter((update) => installedIds.has(update.app));
      const updatesByApp = new Map(updates.map((update) => [update.app, update]));
      this.set({
        updates,
        updatesLoading: false,
        updatesStale: false,
        updatesError: undefined,
        updatesRevision: result.revision,
        installed: this.snapshot.installed.map((app) => {
          const update = updatesByApp.get(app.id);
          if (!update) return app.update ? { ...app, update: undefined, failure: undefined } : app;
          return {
            ...app,
            update: { version: update.version },
            failure: update.failure ?? app.failure,
          };
        }),
      });
    } catch (error) {
      if (updatesGeneration !== this.updatesGeneration) return;
      this.set({ updatesLoading: false, updatesStale: true, updatesError: message(error) });
    }
  }

  /** The host set a new fragment (`appStore.show {app}`, `showInstalled`): its tab and listing. */
  applyRoute(hash: string): void {
    const route = parseRoute(hash);
    this.setTab(route.tab);
    if (route.layout !== this.snapshot.layout) this.set({ layout: route.layout });
    if (route.card !== this.snapshot.card) this.set({ card: route.card });
    if (route.listing !== this.snapshot.listing) this.set({ listing: route.listing });
    if (route.browse !== this.snapshot.browse) this.set({ browse: route.browse });
    if (route.features !== this.snapshot.featuresStyle) this.set({ featuresStyle: route.features });
    if (route.app !== this.snapshot.selection) void this.select(route.app);
  }

  setTab(tab: StoreTab): void {
    if (tab !== this.snapshot.tab)
      this.set({
        tab,
        notice: undefined,
        selection: this.snapshot.layout === "split" ? this.snapshot.selection : undefined,
      });
  }

  setQuery(query: string): void {
    this.set({
      query,
      notice: undefined,
      visible: filterApps(this.snapshot.catalog, query, this.snapshot.category, this.snapshot.shelf),
    });
  }

  setCategory(category: string | undefined): void {
    const next = this.snapshot.category === category ? undefined : category;
    this.set({
      category: next,
      notice: undefined,
      visible: filterApps(this.snapshot.catalog, this.snapshot.query, next, this.snapshot.shelf),
    });
  }

  /** Shows `shelf` on Discover; Examples only while the owner offers it. A category resets. */
  setShelf(shelf: DiscoverShelf): void {
    const next: DiscoverShelf = this.snapshot.examplesOffered ? shelf : "store";
    if (next === this.snapshot.shelf && this.snapshot.tab === "discover") return;
    const { catalog, query } = this.snapshot;
    this.set({
      tab: "discover",
      notice: undefined,
      shelf: next,
      category: undefined,
      selection: this.snapshot.layout === "split" ? this.snapshot.selection : undefined,
      visible: filterApps(catalog, query, undefined, next),
      categories: categories(catalog, next),
    });
  }

  async select(app: string | undefined): Promise<void> {
    if (app && !listedInStore({ id: app })) app = undefined;
    // Once the catalog is in, an app it does not list goes to Discover, never an error page.
    if (app && this.snapshot.catalogStatus === "ready" && !this.snapshot.catalog.some((row) => row.id === app)) {
      this.leaveUnlisted();
      return;
    }
    this.set({
      notice: undefined,
      selection: app,
      detail: app === this.snapshot.detail?.id ? this.snapshot.detail : undefined,
      detailStatus: app ? "loading" : "idle",
      detailError: undefined,
    });
    if (app) await this.loadDetail(app);
  }

  private async loadDetail(app: string): Promise<void> {
    if (!this.client) return;
    const generation = ++this.detailGeneration;
    if (this.snapshot.selection === app) this.set({ detailStatus: "loading", detailError: undefined });
    try {
      const detail = fromDetail(await this.client.call<WireDetail>(AppsOps.catalogGet, { app }));
      if (generation === this.detailGeneration && this.snapshot.selection === app) {
        this.set({
          detail: { ...detail, icon: this.withIcon(app, detail.icon), screenshotImages: this.loadedShots(detail) },
          detailStatus: "ready",
          detailError: undefined,
        });
        void this.loadScreenshots(detail, generation);
      }
      if (detail.installed && generation === this.detailGeneration && this.snapshot.selection === app)
        await this.loadGrants(app);
    } catch (error) {
      if (generation === this.detailGeneration && this.snapshot.selection === app) {
        const failed = failure(error);
        const notFound = isPageError(error) && error.code === "cmux.apps.not_found";
        if (notFound) {
          this.leaveUnlisted();
          return;
        }
        this.set({
          detailStatus: notFound ? "not-found" : "error",
          detailError: failed.error,
          ...failed,
          error: undefined,
        });
      }
    }
  }

  /** Drops a selection the store does not list: Discover, with the quiet "not in the store" note. */
  private leaveUnlisted(): void {
    ++this.detailGeneration;
    this.set({
      selection: undefined,
      detail: undefined,
      detailStatus: "idle",
      detailError: undefined,
      notice: "notInStore",
    });
  }

  /** Retries the selected app without dropping its route or list selection. */
  retryDetail(): Promise<void> {
    const app = this.snapshot.selection;
    return app ? this.loadDetail(app) : Promise.resolve();
  }

  private async loadGrants(app: string): Promise<void> {
    if (!this.client) return;
    const lifetime = this.lifetime;
    const generation = ++this.grantsGeneration;
    try {
      const grants = await this.client.call<Grants>(AppsOps.grantsGet, { app });
      if (lifetime !== this.lifetime || generation !== this.grantsGeneration) return;
      this.set({ grants: { ...this.snapshot.grants, [app]: grants } });
    } catch (error) {
      if (lifetime !== this.lifetime || generation !== this.grantsGeneration) return;
      this.set(failure(error));
    }
  }

  async toggleGrants(app: string): Promise<void> {
    const shown = this.snapshot.grantsShown === app ? undefined : app;
    this.set({ grantsShown: shown });
    if (shown) await this.loadGrants(shown);
  }

  /** Shows or hides an installed app's logs: the owner's last lines, read again on each reload. */
  async toggleLogs(app: string): Promise<void> {
    const shown = this.snapshot.logsShown === app ? undefined : app;
    this.set({
      logsShown: shown,
      logs: shown ? { ...this.snapshot.logs, [app]: [] } : this.snapshot.logs,
    });
    if (shown) await this.loadLogs(shown);
  }

  private async loadLogs(app: string): Promise<void> {
    if (!this.client) return;
    const lifetime = this.lifetime;
    const generation = ++this.logsGeneration;
    try {
      const wire = await this.client.call<WireLogs>(AppsOps.logs, { app, limit: LOG_LINES });
      const lines: LogLine[] = wire.lines.map((line) => ({
        level: line.level,
        message: line.message,
        at_ms: line.ts_ms,
      }));
      if (lifetime === this.lifetime && generation === this.logsGeneration && this.snapshot.logsShown === app)
        this.set({ logs: { ...this.snapshot.logs, [app]: lines } });
    } catch (error) {
      if (lifetime !== this.lifetime || generation !== this.logsGeneration) return;
      this.set(failure(error));
    }
  }

  /** The icon with its data URL when the store loaded it. */
  private withIcon(app: string, icon: AppIconRef | undefined): AppIconRef | undefined {
    if (!icon?.asset) return icon;
    const url = this.icons.get(`${app}\u0000${icon.asset}`);
    return url ? { ...icon, path: url } : icon;
  }

  /** Puts the loaded icons on every row that shows one. */
  private showIcons(): void {
    const patch = <T extends { id: string; icon?: AppIconRef }>(app: T): T => {
      const icon = this.withIcon(app.id, app.icon);
      return icon === app.icon ? app : { ...app, icon };
    };
    const { catalog, visible, installed, detail } = this.snapshot;
    // A visible listing is its catalog object, patched once: the next reload keeps the same one.
    const patched = new Map<CatalogApp, CatalogApp>();
    const nextCatalog = catalog.map((app) => {
      const next = patch(app);
      if (next !== app) patched.set(app, next);
      return next;
    });
    this.set({
      catalog: patched.size ? nextCatalog : catalog,
      visible: patched.size ? visible.map((app) => patched.get(app) ?? patch(app)) : visible,
      installed: installed.map(patch),
      detail: detail ? patch(detail) : detail,
    });
  }

  /** Loads one package file through `asset.get` (cached by app and path); "" when it has none. */
  private async asset(app: string, path: string): Promise<string> {
    const key = `${app}\u0000${path}`;
    const known = this.icons.get(key);
    if (known !== undefined || !this.client) return known ?? "";
    try {
      const wire = await this.client.call<WireAsset>(AppsOps.assetGet, { app, path });
      const url = wire.data_url.startsWith("data:image/") ? wire.data_url : "";
      this.icons.set(key, url);
      return url;
    } catch {
      // A missing screenshot is not an error: the page shows the ones it has.
      this.icons.set(key, "");
      return "";
    }
  }

  /** The screenshots of `detail` already loaded, in order; undefined while none are. */
  private loadedShots(detail: AppDetail): string[] | undefined {
    const urls = detail.screenshots.map((path) => this.icons.get(`${detail.id}\u0000${path}`));
    if (urls.some((url) => url === undefined)) return undefined;
    return urls.filter((url): url is string => !!url);
  }

  /** Loads the selected app's screenshots and shows them on its page. */
  private async loadScreenshots(detail: AppDetail, generation: number): Promise<void> {
    if (detail.screenshots.length === 0 || this.loadedShots(detail)) return;
    const urls = await Promise.all(detail.screenshots.map((path) => this.asset(detail.id, path)));
    const current = this.snapshot.detail;
    if (generation !== this.detailGeneration || current?.id !== detail.id) return;
    this.set({ detail: { ...current, screenshotImages: urls.filter(Boolean) } });
  }

  /**
   * Loads the first screenshot of the apps Discover features (its hero shows one): their details,
   * then that one file. An app with no screenshot keeps its icon art.
   */
  private async loadPreviews(generation: number): Promise<void> {
    const client = this.client;
    if (!client || this.snapshot.layout !== "grid") return;
    const wanted = featuredApps(
      this.snapshot.catalog.filter((app) => (app.shelf ?? "store") === "store"),
      2,
    ).filter((app) => !(app.id in this.snapshot.previews));
    if (wanted.length === 0) return;
    const found = await Promise.all(
      wanted.map(async (app) => {
        try {
          const detail = fromDetail(await client.call<WireDetail>(AppsOps.catalogGet, { app: app.id }));
          const path = detail.screenshots[0];
          return [app.id, path ? await this.asset(app.id, path) : ""] as const;
        } catch {
          return [app.id, ""] as const;
        }
      }),
    );
    if (generation !== this.generation) return;
    this.set({ previews: { ...this.snapshot.previews, ...Object.fromEntries(found) } });
  }

  /** Loads the icons no earlier reload loaded (`cmux.apps.asset.get`), then shows them. */
  private async loadIcons(generation: number): Promise<void> {
    const client = this.client;
    if (!client) return;
    const wanted = this.snapshot.catalog.filter(
      (app) => app.icon?.asset && !this.icons.has(`${app.id}\u0000${app.icon.asset}`),
    );
    if (wanted.length === 0) return;
    await Promise.all(
      wanted.map(async (app) => {
        const asset = app.icon?.asset ?? "";
        try {
          const wire = await client.call<WireAsset>(AppsOps.assetGet, { app: app.id, path: asset });
          if (generation !== this.generation) return;
          this.icons.set(`${app.id}\u0000${asset}`, wire.data_url.startsWith("data:image/") ? wire.data_url : "");
        } catch {
          // No icon is not an error: the generic glyph stays.
          if (generation !== this.generation) return;
          this.icons.set(`${app.id}\u0000${asset}`, "");
        }
      }),
    );
    if (generation === this.generation) this.showIcons();
  }

  // Mutations. The Install click is the consent only for an app that gets read scopes alone (the
  // listing's `one_click`): it shows no card. An app that asks for more gets the host's native
  // consent sheet, which lists the scopes and alone grants them (no grant without disclosure);
  // uninstall, update and grant changes show one too. The page waits for the owner's answer and
  // re-reads.

  install(app: string): Promise<void> {
    // The card the person read (the open listing, else the list card's catalog row): the owner
    // grants what it showed, and refuses the install if the app's scopes changed since.
    const { detail, catalog } = this.snapshot;
    const shown = detail?.id === app ? detail : catalog.find((row) => row.id === app);
    const digest = shown?.scopes_digest;
    return this.intent(AppsOps.install, { app, grant_optional: false, ...(digest ? { scopes_digest: digest } : {}) });
  }

  uninstall(app: string): Promise<void> {
    return this.intent(AppsOps.uninstall, { app });
  }

  update(app: string): Promise<void> {
    return this.intent(AppsOps.update, { app });
  }

  setEnabled(app: string, enabled: boolean): Promise<void> {
    return this.intent(AppsOps.set, { app, enabled });
  }

  /** Hides or shows an app in the app areas; the only way to put a first-party app away. It needs
   * only the person's click (page-router.json `gesture`), never a sheet. */
  setHidden(app: string, hidden: boolean): Promise<void> {
    return this.intent(AppsOps.hiddenSet, { app, hidden });
  }

  setSandboxed(app: string, sandboxed: boolean): Promise<void> {
    return this.intent(AppsOps.set, { app, sandboxed });
  }

  /** Allowing a scope asks on the host's native sheet; revoking needs only the person's click. */
  setGranted(app: string, scope: string, granted: boolean): Promise<void> {
    return granted
      ? this.intent(AppsOps.grantSet, { app, scope, granted })
      : this.intent(AppsOps.grantRevoke, { app, scope });
  }

  /**
   * Makes a credential for `app`'s external server (behind the host's native sheet) and keeps it to
   * show once. A new one voids the last, so the shown one is always the one that works.
   */
  async makeServerCredential(app: string): Promise<void> {
    const lifetime = this.lifetime;
    const reply = await this.intentReply(AppsOps.serverCredential, { app }, { reread: false });
    if (lifetime !== this.lifetime) return;
    const credential = (reply as Partial<ServerCredential> | undefined)?.credential;
    if (typeof credential === "string" && credential !== "") this.set({ serverCredential: { app, credential } });
  }

  /** Forgets the shown credential (Done). */
  dismissServerCredential(): void {
    if (this.snapshot.serverCredential) this.set({ serverCredential: undefined });
  }

  /**
   * Re-reads the Features tab's switches. Each is an existing setting another surface (Settings,
   * the CLI) can change too, so the tab reads on open and when the window comes back.
   */
  async loadFeatures(): Promise<void> {
    if (!this.client) return;
    const generation = ++this.featuresGeneration;
    if (this.snapshot.features.length === 0) this.set({ featuresStatus: "loading" });
    try {
      const list = await this.client.call<FeaturesList>(AppsOps.featuresList, {});
      if (generation !== this.featuresGeneration) return;
      const enabled = list.enabled === true;
      this.set({
        features: enabled ? (list.features ?? []) : [],
        featuresStatus: "ready",
        featuresUnsupported: false,
        featuresEnabled: enabled,
      });
    } catch (error) {
      if (generation !== this.featuresGeneration) return;
      const unsupported = isPageError(error) && error.code === "cmux.protocol.unknown_op";
      this.set({
        featuresStatus: "error",
        featuresUnsupported: unsupported,
        ...(unsupported ? { featuresEnabled: false } : {}),
      });
    }
  }

  /** Turns one built-in feature on or off: its own setting, written the way Settings writes it. A
   * switch needs only the person's click (page-router.json `gesture`), never a sheet. */
  async setFeature(id: string, on: boolean): Promise<void> {
    const before = this.snapshot.features;
    // The switch moves on the click; a refusal puts it back when the list is read again.
    this.set({ features: before.map((row) => (row.id === id ? { ...row, on } : row)) });
    await this.intent(AppsOps.featuresSet, { id, on }, { reread: false });
    await this.loadFeatures();
  }

  /** Opens the app's page: the host action `app.open` (a host verb, not a daemon op). */
  open(app: string): Promise<void> {
    return this.intent(
      OPEN_ACTION.op,
      { action: OPEN_ACTION.action, args: { app } },
      { reread: false, mutation: false },
    );
  }

  /** Opens Settings > Customize, every customization one click each (the Customize cmux… card). */
  openCustomize(): Promise<void> {
    return this.intent(
      CUSTOMIZE_ACTION.op,
      { action: CUSTOMIZE_ACTION.action, args: CUSTOMIZE_ACTION.args },
      { reread: false, mutation: false },
    );
  }

  private intent(
    op: string,
    params: Record<string, unknown>,
    options: { reread?: boolean; mutation?: boolean } = {},
  ): Promise<void> {
    if (options.mutation === false) return this.run(op, params, options);
    const action = `${op}\u0000${JSON.stringify(params)}`;
    const pending = this.inFlight.get(action);
    if (pending) return pending;
    const call = this.run(op, params, options).finally(() => {
      if (this.inFlight.get(action) === call) this.inFlight.delete(action);
    });
    this.inFlight.set(action, call);
    return call;
  }

  private async run(
    op: string,
    params: Record<string, unknown>,
    options: { reread?: boolean; mutation?: boolean } = {},
  ): Promise<void> {
    await this.intentReply(op, params, options);
  }

  /** `intent` that answers the owner's reply, or undefined when the call failed or was declined. */
  private async intentReply(
    op: string,
    params: Record<string, unknown>,
    { reread = true, mutation = true }: { reread?: boolean; mutation?: boolean } = {},
  ): Promise<unknown> {
    if (!this.client) return undefined;
    const lifetime = this.lifetime;
    const action = `${op}\u0000${JSON.stringify(params)}`;
    let key = mutation ? this.pendingKeys.get(action) : undefined;
    if (mutation && !key) {
      key = newKey();
      this.pendingKeys.set(action, key);
    }
    let reply: unknown;
    try {
      reply = await this.client.call(op, key ? { ...params, idempotency_key: key } : params);
      if (key && this.pendingKeys.get(action) === key) this.pendingKeys.delete(action);
      if (lifetime !== this.lifetime) return undefined;
      if (this.snapshot.error) this.set({ error: undefined });
    } catch (error) {
      if (!(isPageError(error) && error.retryable) && (!key || this.pendingKeys.get(action) === key))
        this.pendingKeys.delete(action);
      if (lifetime !== this.lifetime) return undefined;
      if (!(isPageError(error) && error.code === CANCELLED)) this.set(failure(error));
      return undefined;
    }
    if (lifetime !== this.lifetime) return undefined;
    if (reread) await this.reload();
    return reply;
  }

  private set(patch: Partial<AppsSnapshot>): void {
    this.snapshot = { ...this.snapshot, ...patch };
    for (const listener of this.listeners) listener();
  }
}

/** A random key; `getRandomValues` works outside secure contexts, unlike `randomUUID`. */
function newKey(): string {
  const bytes = crypto.getRandomValues(new Uint8Array(16));
  return `pg_${Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("")}`;
}

/** The plain sentence of a failure; the owner's own text stays in the error, for logs. */
const message = (error: unknown): string => userMessage(error);

function updateFromInstalled(app: InstalledApp): AppUpdate[] {
  return app.update
    ? [
        {
          app: app.id,
          name: app.name,
          current_version: app.version,
          version: app.update.version,
          failure: app.failure,
        },
      ]
    : [];
}

function failure(error: unknown): Partial<AppsSnapshot> {
  if (isPageError(error) && error.code === LINK_CLOSED) return { connection: "disconnected", error: message(error) };
  return { error: message(error) };
}
