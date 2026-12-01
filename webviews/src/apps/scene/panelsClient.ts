import { isPageError, type PageClient } from "../../pages/shared/pageClient";
import { parseVisibleSlice, VISIBLE_SLICE_OP, VisibleSliceInput } from "../../ui/visibleSlice";
import type { SceneAssetResolver } from "./SceneRenderer";
import { symbolImageURL, type SceneSymbolResolver } from "./SceneSymbol";
import { SceneStore, type SceneOp, type SceneLimits, type SceneViolation } from "./store";

/** A page panel: a Session Info section, or a New Tab widget (`size` is a widget's cell). */
export type AppPanel = { app: string; section: string; title: string; symbol?: string; size?: "small" | "wide" };
export type MountContext = { session_id: string; cwd?: string; branch?: string; harness?: string };
/** A New Tab widget's mount context (`cmux.newtab.widget/1`): the page, not a chat. */
export type NewTabMountContext = { surface: "newTab" };
/** Where a mount shows (`cmux.apps.panels.mount {surface}`); the host resolves the app's implementation for it. */
export type MountSurface =
  | "pane"
  | "sidebarSection"
  | "hoverCard"
  | "sessionInfoSection"
  | "chatWidget"
  | "newTab"
  | "widget";
/** The scene stream's three events: an ops batch, the mount's status (`loading`, `ready`,
 * `failed {reason}`, `disconnected {reason}`), or its kept view's refused save (`reload_failure`:
 * the app's last saved script did not load; `null` once a scene of one that loaded replaces it). A
 * batch's `revision` is the mount's scene revision: 1 for the first batch, one more for each batch the
 * host sends the mount (a reset included), and kept across a re-subscribe (which replays from the
 * current revision). A status or reload failure carries none and moves none. */
export type SceneEvent =
  | { mount_id: string; ops: SceneOp[]; reset?: boolean; revision?: number }
  | { mount_id: string; status: "loading" | "ready" | "failed" | "disconnected"; reason?: string }
  | { mount_id: string; reload_failure: { reason: string } | null };
/** A batch's scene revision, strictly: a finite integer of at least 1, else null (an unrevisioned batch,
 * from a host before revisions, which no slice applies to). */
export function sceneRevision(value: unknown): number | null {
  return typeof value === "number" && Number.isInteger(value) && value >= 1 ? value : null;
}

export const panelId = (panel: AppPanel): `app:${string}#${string}` => `app:${panel.app}#${panel.section}`;
/** Why a mounted panel draws nothing: its mount failed, or its scene broke its interface's limits
 * (it is unmounted then). Absent while it draws. */
export type PanelProblem = { kind: "failed" } | { kind: "over"; violation: SceneViolation };
/** One mounted scene as a host draws it (`SceneMount`). */
export type MountedScene = {
  store: SceneStore;
  dispatch: (node: string, event: string, payload?: unknown) => void;
  /** The failure row's Reload: runs the app's saved script again. Call it synchronously from the click.
   * retry-prompt-ok: re-running an app's script is the person's call (the host takes it only from a gesture). */
  reload: () => void;
  /** Reports the drawn height, so the host can size a native frame around the page (sent once per change). */
  layout: (height: number) => void;
  /** The mount's bundle images, once the host serves them (`asset_base` in the mount reply). */
  resolveAsset: SceneAssetResolver;
  /** The part of the scene the host shows (`VISIBLE_SLICE_OP`, surface = the mount id), bound to the
   * scene revision drawn; null until the host sends one for it. */
  visibleSlice?: VisibleSliceInput;
  /** Any SF Symbol, drawn by the host as the native renderer draws it (`symbol_base` in the mount reply). */
  resolveSymbol?: SceneSymbolResolver;
};
export type MountedPanel = MountedScene & { panel: AppPanel; problem?: PanelProblem };
/** What `cmux.apps.panels.mount` takes: the surface, the app, the section of a sidebar, Session
 * Info or New Tab mount, and the members the host adds to the mount's context. */
export type MountRequest = { surface: MountSurface; app: string; section?: string; context: object };
/** What a page shows: every listed panel (the New Tab page's Add Widgets lists them), the person's
 * layout (New Tab only: placed widget ids and built-in names, in order), and the mounted ones. */
export type PanelsView = {
  readonly panels: readonly AppPanel[];
  readonly layout: readonly string[];
  readonly mounted: readonly MountedPanel[];
  /** The host lists this interface with a layout and saves `layout.set`. A host that does not (an
   * older Mac bridge drops `interface` and `layout`, and refuses `layout.set`) gets no edits. */
  readonly editable: boolean;
};
export type PanelsOptions = {
  /** The interface listed (`cmux.apps.panels.list {interface}`); Session Info's sections when unset. */
  interface?: string;
  /** The interface's scene limits (`nodes`, `maxNodes`), applied to each mount's store. */
  limits?: SceneLimits;
  /** Which listed panels mount (New Tab: the placed ones); all when unset. */
  mounts?: (panel: AppPanel, layout: readonly string[]) => boolean;
};
/** A bundle-relative path (already checked by the renderer) under the host's asset base, each
 * component encoded once, so a decoded `%2F` can never become a separator. */
export function bundleAssetURL(base: string, path: string): string | undefined {
  try {
    const parts = path.split("/").map((part) => decodeURIComponent(part));
    if (parts.some((part) => !part || part === "." || part === ".." || part.includes("/") || part.includes("\\")))
      return undefined;
    return base + parts.map(encodeURIComponent).join("/");
  } catch {
    return undefined;
  }
}
const EMPTY: readonly MountedPanel[] = [];
const EMPTY_VIEW: PanelsView = { panels: [], layout: [], mounted: EMPTY, editable: false };

function readPanels(value: unknown): AppPanel[] {
  const panels = (value as { panels?: unknown } | null)?.panels;
  if (!Array.isArray(panels)) return [];
  const seen = new Set<string>();
  return panels
    .filter((panel): panel is AppPanel => {
      if (
        !panel ||
        typeof panel !== "object" ||
        typeof panel.app !== "string" ||
        !panel.app ||
        typeof panel.section !== "string" ||
        !panel.section ||
        typeof panel.title !== "string"
      )
        return false;
      const id = panelId(panel);
      if (seen.has(id)) return false;
      seen.add(id);
      return true;
    })
    .map(({ app, section, title, symbol, size }) => ({
      app,
      section,
      title,
      ...(typeof symbol === "string" && { symbol }),
      ...((size === "small" || size === "wide") && { size }),
    }));
}

/** The listing's layout; `undefined` when the host sent none (it does not keep one). */
function readLayout(value: unknown): string[] | undefined {
  const layout = (value as { layout?: unknown } | null)?.layout;
  if (!Array.isArray(layout)) return undefined;
  return [...new Set(layout.filter((id): id is string => typeof id === "string" && id.length > 0))];
}

function sameIds(a: readonly string[], b: readonly string[]): boolean {
  return a.length === b.length && a.every((id, index) => id === b[index]);
}

/** How a mount ends early. `limits`: the interface's scene limits, applied to its store; a scene
 * over them is unmounted. `onFail`: the mount failed or broke its limits (`failed` is set first). */
export type SceneMountOptions = { limits?: SceneLimits; onFail?: (problem: PanelProblem) => void };

/** One mount's lifetime on the host: `start` mounts and subscribes to its scene, `release` ends
 * it. Events after `release`, or before the mount answers, go nowhere. */
export class AppSceneMount implements MountedScene {
  readonly store: SceneStore;
  cancelled = false;
  /** The mount call failed, answered no id, or its scene broke its limits: the owner mounts again on its next list. */
  failed = false;
  private mountId?: string;
  private assetBase?: string;
  private symbolBase?: string;
  /** The drawn height the page measured last, and the one the host last heard. */
  private height?: number;
  private sentHeight?: number;
  private unsubscribe?: () => void;
  private unsubscribeSlice?: () => void;
  /** The host's visible slice of this mount, bound to the scene revision drawn. */
  readonly visibleSlice = new VisibleSliceInput();

  constructor(
    private readonly client: PageClient,
    private readonly request: MountRequest,
    private readonly options: SceneMountOptions = {},
  ) {
    this.store = new SceneStore(options.limits);
  }

  dispatch = (node: string, event: string, payload?: unknown): void => {
    if (this.cancelled || !this.mountId) return;
    void this.client
      .call("cmux.apps.panels.dispatch", {
        mount_id: this.mountId,
        node,
        event,
        ...(payload !== undefined && { payload }),
      })
      .catch(() => undefined);
  };

  reload = (): void => {
    if (this.cancelled || !this.mountId) return;
    void this.client.call("cmux.apps.panels.reload", { mount_id: this.mountId }).catch(() => undefined);
  };

  layout = (height: number): void => {
    const rounded = Math.max(0, Math.ceil(height));
    if (this.cancelled || !Number.isFinite(rounded)) return;
    this.height = rounded;
    // Before the mount answers, the height waits for it (`start` sends it then).
    this.sendLayout();
  };

  resolveAsset: SceneAssetResolver = (path) => (this.assetBase ? bundleAssetURL(this.assetBase, path) : undefined);

  resolveSymbol: SceneSymbolResolver = (name) => symbolImageURL(this.symbolBase, name);

  async start(): Promise<void> {
    const client = this.client;
    try {
      const result = await client.call<{ mount_id?: unknown; asset_base?: unknown; symbol_base?: unknown }>(
        "cmux.apps.panels.mount",
        {
          surface: this.request.surface,
          app: this.request.app,
          ...(this.request.section !== undefined && { section: this.request.section }),
          context: this.request.context,
        },
      );
      if (typeof result?.mount_id !== "string" || !result.mount_id) {
        this.fail({ kind: "failed" });
        return;
      }
      this.mountId = result.mount_id;
      if (typeof result.asset_base === "string" && result.asset_base.endsWith("/")) this.assetBase = result.asset_base;
      if (typeof result.symbol_base === "string" && result.symbol_base.endsWith("/"))
        this.symbolBase = result.symbol_base;
      if (this.cancelled) {
        this.unmount();
        return;
      }
      const mountId = result.mount_id;
      const stop = await client.subscribe<SceneEvent>(
        "cmux.apps.panels.scene",
        (event) => {
          if (this.cancelled || event?.mount_id !== mountId) return;
          if ("reload_failure" in event) {
            this.store.setReloadFailure(event.reload_failure?.reason);
            return;
          }
          if ("status" in event) {
            this.store.setStatus(event.status, event.reason);
            return;
          }
          if (!Array.isArray(event.ops)) return;
          this.store.apply(event.ops, event.reset === true);
          this.visibleSlice.setDrawn(sceneRevision(event.revision));
          const violation = this.store.violation;
          if (violation && this.options.limits) {
            // Over its interface's limits: it stops (no more work in its VM for this page) and says why.
            this.unsubscribe?.();
            this.unsubscribe = undefined;
            this.unmount();
            this.fail({ kind: "over", violation });
          }
        },
        { mount_id: mountId },
      );
      if (this.cancelled || this.failed) stop();
      else {
        this.unsubscribe = stop;
        this.sendLayout();
        this.watchSlice(mountId);
      }
    } catch (error) {
      // The row says why, as the host's model does when its mount call fails; the next list mounts again.
      if (!this.cancelled) this.store.setStatus("failed", error instanceof Error ? error.message : String(error));
      this.unmount(); // A failed scene subscription must not leave a daemon mount alive.
      this.fail({ kind: "failed" });
    }
  }

  release(): void {
    this.cancelled = true;
    this.unsubscribe?.();
    this.unsubscribe = undefined;
    this.unsubscribeSlice?.();
    this.unsubscribeSlice = undefined;
    this.unmount();
  }

  /** The host's visible slice of this mount (`VISIBLE_SLICE_OP`, the mount id as its surface), when it has
   * the stream; without it the scene draws whole. A slice applies only to the scene revision it names, read
   * from the batch that drew it (`SceneEvent`'s `revision`): an unrevisioned batch takes none. */
  private watchSlice(mountId: string): void {
    void this.client
      .subscribe<unknown>(
        VISIBLE_SLICE_OP,
        (event) => {
          const slice = this.cancelled ? null : parseVisibleSlice(event, mountId);
          if (slice) this.visibleSlice.show(slice);
        },
        { surface: mountId },
      )
      .then((stop) => (this.cancelled ? stop() : (this.unsubscribeSlice = stop)))
      .catch((error: unknown) => {
        if (isPageError(error) && error.code === "cmux.protocol.unknown_op") return;
        console.error("app panels: no slice stream", error);
      });
  }

  private fail(problem: PanelProblem): void {
    this.failed = true;
    if (!this.cancelled) this.options.onFail?.(problem);
  }

  private sendLayout(): void {
    const { mountId, height } = this;
    if (this.cancelled || !mountId || height === undefined || height === this.sentHeight) return;
    this.sentHeight = height;
    void this.client.call("cmux.apps.panels.layout", { mount_id: mountId, height }).catch(() => undefined);
  }

  private unmount(): void {
    if (!this.mountId) return;
    const mountId = this.mountId;
    this.mountId = undefined;
    void this.client.call("cmux.apps.panels.unmount", { mount_id: mountId }).catch(() => undefined);
  }
}

type Entry = { panel: AppPanel; mount: AppSceneMount; problem?: PanelProblem };

/** One pane/context's mount lifetime. Scene events notify the touched scene nodes only, never the
 * panel list. Entries exist before mount starts so concurrent list updates cannot mount twice. */
export class AppPanelsClient {
  private snapshot: readonly MountedPanel[] = EMPTY;
  private view: PanelsView = EMPTY_VIEW;
  private listed: readonly AppPanel[] = [];
  private layout: readonly string[] = [];
  /** The layout the host last listed: what a refused save falls back to. */
  private saved: readonly string[] = [];
  private editable = false;
  /** The host answered `layout.set` with unknown-op: it keeps no layout, for this client's life. */
  private refused = false;
  private readonly listeners = new Set<() => void>();
  private readonly entries = new Map<ReturnType<typeof panelId>, Entry>();
  private active = false;
  private lifetime = 0;
  private listing = 0;
  private edits = 0;
  private unwatch?: () => void;

  constructor(
    private readonly client: PageClient | null,
    private readonly context: MountContext | NewTabMountContext | undefined,
    private readonly options: PanelsOptions = {},
  ) {}
  getSnapshot = (): readonly MountedPanel[] => this.snapshot;
  getView = (): PanelsView => this.view;
  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
    };
  };

  /** Session Info mounts per chat; another interface mounts per page. */
  private get ready(): boolean {
    if (!this.client || !this.context) return false;
    return this.options.interface !== undefined || ("session_id" in this.context && !!this.context.session_id);
  }

  start(): void {
    if (this.active || !this.ready) return;
    this.active = true;
    const lifetime = ++this.lifetime;
    void this.client!.subscribe("cmux.apps.panels.changed", () => {
      if (this.active && lifetime === this.lifetime) void this.refresh();
    })
      .then((stop) => {
        if (!this.active || lifetime !== this.lifetime) stop();
        else {
          this.unwatch = stop;
          // The eager list may have answered before the host installed this subscription.
          // Read once with the watch active so a change in that gap cannot be missed.
          void this.refresh();
        }
      })
      .catch(() => undefined);
    void this.refresh();
  }

  stop(): void {
    this.active = false;
    ++this.lifetime;
    ++this.listing;
    this.unwatch?.();
    this.unwatch = undefined;
    for (const entry of this.entries.values()) entry.mount.release();
    this.entries.clear();
    this.snapshot = EMPTY;
    this.view = EMPTY_VIEW;
  }

  async refresh(): Promise<void> {
    if (!this.active || !this.client) return;
    const listing = ++this.listing;
    const edits = this.edits;
    let reply: unknown;
    try {
      reply = await this.client.call(
        "cmux.apps.panels.list",
        this.options.interface ? { interface: this.options.interface } : {},
      );
    } catch {
      reply = undefined;
    } // An older host offers no sections and no user-facing error.
    if (!this.active || listing !== this.listing) return;
    // Only this interface's panels: a host that ignores the filter (it lists Session Info's
    // sections) yields none, so nothing else is offered or mounted here.
    const wanted = this.options.interface;
    this.listed = readPanels(reply).filter((panel) => !wanted || panel.section === wanted);
    const listedLayout = wanted && !this.refused ? readLayout(reply) : undefined;
    this.editable = listedLayout !== undefined;
    const layout = listedLayout ?? [];
    this.saved = layout;
    // A layout edited while this list was in flight is newer than the one it read.
    if (edits === this.edits && !sameIds(layout, this.layout)) this.layout = layout;
    this.reconcile(true);
  }

  /** The New Tab page's edit mode: the person's new layout, drawn at once and saved by the daemon
   * (`apps.panels.layout.set`). Called from the click, drop or key handler itself: the page host checks
   * the gesture. */
  setLayout(layout: readonly string[]): void {
    if (!this.active || !this.client || !this.options.interface || !this.editable) return;
    const next = [...new Set(layout)];
    if (sameIds(next, this.layout)) return;
    this.layout = next;
    const edit = ++this.edits;
    const lifetime = this.lifetime;
    void this.client
      .call("cmux.apps.panels.layout.set", {
        interface: this.options.interface,
        layout: next,
        idempotency_key: `newtab-layout-${Date.now()}-${edit}`,
      })
      .then(
        () => {
          if (edit === this.edits) this.saved = next;
        },
        (error: unknown) => {
          if (!this.active || lifetime !== this.lifetime) return;
          // An unsaved edit is not shown as saved: the row goes back to the host's layout. A host
          // without the op keeps no layout at all, so edits end here.
          if (isPageError(error) && error.code === "cmux.protocol.unknown_op") {
            this.refused = true;
            this.editable = false;
            this.saved = [];
          }
          if (edit !== this.edits && !this.refused) return;
          this.layout = this.saved;
          this.reconcile(false);
        },
      );
    this.reconcile(false);
  }

  /** `retry`: a list read again retries the mounts that failed (a fixed app gets another chance);
   * a layout edit or a failure never does, so a failing widget cannot loop. */
  private reconcile(retry: boolean): void {
    const panels = this.listed;
    const layout = this.layout;
    const mounts = this.options.mounts;
    const shown = mounts ? panels.filter((panel) => mounts(panel, layout)) : panels;
    const wanted = new Set(shown.map(panelId));
    for (const [id, entry] of this.entries) {
      if (wanted.has(id)) continue;
      entry.mount.release();
      this.entries.delete(id);
    }
    const next = shown.map((panel) => {
      const id = panelId(panel);
      let entry = this.entries.get(id);
      if (entry?.mount.failed && retry) {
        entry.mount.release();
        this.entries.delete(id);
        entry = undefined;
      }
      if (!entry) {
        // `onFail` runs only after `start` awaits, once `created` exists.
        const mount = new AppSceneMount(
          this.client!,
          {
            surface: this.context && "surface" in this.context ? this.context.surface : "sessionInfoSection",
            app: panel.app,
            section: panel.section,
            context: this.context ?? {},
          },
          { limits: this.options.limits, onFail: (problem) => this.fail(created, problem) },
        );
        const created: Entry = { panel, mount };
        entry = created;
        this.entries.set(id, entry);
        void mount.start();
      } else if (
        entry.panel.title !== panel.title ||
        entry.panel.symbol !== panel.symbol ||
        entry.panel.size !== panel.size
      ) {
        entry.panel = panel;
      }
      // A separate snapshot prevents later metadata updates mutating a prior render's value.
      const { mount } = entry;
      return {
        panel: entry.panel,
        store: mount.store,
        dispatch: mount.dispatch,
        reload: mount.reload,
        layout: mount.layout,
        resolveAsset: mount.resolveAsset,
        resolveSymbol: mount.resolveSymbol,
        visibleSlice: mount.visibleSlice,
        ...(entry.problem && { problem: entry.problem }),
      };
    });
    const sameMounted =
      next.length === this.snapshot.length &&
      next.every((entry, index) => {
        const old = this.snapshot[index];
        return old?.panel === entry.panel && old.store === entry.store && old.problem === entry.problem;
      });
    const sameView =
      sameMounted &&
      this.view.layout === layout &&
      this.view.editable === this.editable &&
      this.view.panels.length === panels.length &&
      panels.every((panel, index) => {
        const old = this.view.panels[index];
        return (
          old !== undefined &&
          panelId(old) === panelId(panel) &&
          old.title === panel.title &&
          old.symbol === panel.symbol &&
          old.size === panel.size
        );
      });
    if (sameView) return;
    if (!sameMounted) this.snapshot = next;
    this.view = { panels, layout, mounted: this.snapshot, editable: this.editable };
    this.notify();
  }

  private notify(): void {
    for (const listener of this.listeners) listener();
  }

  /** A mount that failed or broke its limits. Session Info keeps a failed section empty (it
   * retries on the next list); another interface, or a scene over its limits, shows why in the
   * panel's place. */
  private fail(entry: Entry, problem: PanelProblem): void {
    if (entry.mount.cancelled) return;
    if (problem.kind === "failed" && !this.options.interface) return;
    entry.problem = problem;
    this.reconcile(false);
  }
}

let devClient: PageClient | null = null;
/** The browser dev entry installs its mock before React mounts. Production never selects a mock
 * from a URL, and tests/gallery can inject their own PageClient directly. */
export function installAppPanelsDevClient(client: PageClient | null): void {
  devClient = client;
}
export function appPanelsDevClient(): PageClient | null {
  return devClient;
}
