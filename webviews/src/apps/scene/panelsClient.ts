import { isPageError, type PageClient } from "../../pages/shared/pageClient";
import { parseVisibleSlice, VISIBLE_SLICE_OP, VisibleSliceInput } from "../../ui/visibleSlice";
import type { SceneAssetResolver } from "./SceneRenderer";
import { SceneStore, type SceneOp } from "./store";

export type AppPanel = { app: string; section: string; title: string; symbol?: string };
export type MountContext = { session_id: string; cwd?: string; branch?: string; harness?: string };
/** Where a mount shows (`cmux.apps.panels.mount {surface}`); the host resolves the app's implementation for it. */
export type MountSurface =
  | "pane"
  | "sidebarSection"
  | "hoverCard"
  | "sessionInfoSection"
  | "chatWidget"
  | "newTab"
  | "widget";
/** The scene stream's two events: an ops batch, or the mount's status (`loading`, `ready`,
 * `failed {reason}`, `disconnected {reason}`). A batch's `revision` is the mount's scene revision: 1 for the
 * first batch, one more for each batch the host sends the mount (a reset included), and kept across a
 * re-subscribe (which replays from the current revision). A status carries none and moves none. */
export type SceneEvent =
  | { mount_id: string; ops: SceneOp[]; reset?: boolean; revision?: number }
  | { mount_id: string; status: "loading" | "ready" | "failed" | "disconnected"; reason?: string };
/** A batch's scene revision, strictly: a finite integer of at least 1, else null (an unrevisioned batch,
 * from a host before revisions, which no slice applies to). */
export function sceneRevision(value: unknown): number | null {
  return typeof value === "number" && Number.isInteger(value) && value >= 1 ? value : null;
}

export const panelId = (panel: AppPanel): `app:${string}#${string}` => `app:${panel.app}#${panel.section}`;
export type MountedPanel = {
  panel: AppPanel;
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
};
type Entry = MountedPanel & {
  visibleSlice: VisibleSliceInput;
  cancelled: boolean;
  failed: boolean;
  mountId?: string;
  assetBase?: string;
  /** The drawn height the page measured last, and the one the host last heard. */
  height?: number;
  sentHeight?: number;
  unsubscribe?: () => void;
  unsubscribeSlice?: () => void;
};

/** A bundle-relative path (already checked by the renderer) under the host's asset base, each
 * component encoded once, so a decoded `%2F` can never become a separator. */
export function bundleAssetURL(base: string, path: string): string | undefined {
  try {
    const rawParts = path.split("/");
    let encoded = base;
    for (let i = 0; i < rawParts.length; i += 1) {
      const part = decodeURIComponent(rawParts[i]!);
      if (!part || part === "." || part === ".." || part.includes("/") || part.includes("\\")) return undefined;
      encoded += i > 0 ? `/${encodeURIComponent(part)}` : encodeURIComponent(part);
    }
    return encoded;
  } catch {
    return undefined;
  }
}
const EMPTY: readonly MountedPanel[] = [];
const EMPTY_PARAMS: Record<string, unknown> = {};
const NOOP = () => undefined;

function readPanels(value: unknown): AppPanel[] {
  const panels = (value as { panels?: unknown } | null)?.panels;
  if (!Array.isArray(panels) || panels.length === 0) return [];
  const seen = new Set<string>();
  const out: AppPanel[] = [];
  for (let i = 0; i < panels.length; i += 1) {
    const panel = panels[i] as Record<string, unknown> | null;
    if (
      !panel ||
      typeof panel !== "object" ||
      typeof panel.app !== "string" ||
      !panel.app ||
      typeof panel.section !== "string" ||
      !panel.section ||
      typeof panel.title !== "string"
    )
      continue;
    const item: AppPanel =
      typeof panel.symbol === "string"
        ? { app: panel.app, section: panel.section, title: panel.title, symbol: panel.symbol }
        : { app: panel.app, section: panel.section, title: panel.title };
    const id = panelId(item);
    if (seen.has(id)) continue;
    seen.add(id);
    out.push(item);
  }
  return out;
}

/** One pane/context's mount lifetime. Scene events notify the touched scene nodes only, never the
 * panel list. Entries exist before mount starts so concurrent list updates cannot mount twice. */
export class AppPanelsClient {
  private snapshot: readonly MountedPanel[] = EMPTY;
  private readonly listeners = new Set<() => void>();
  private listenersSnapshot: (() => void)[] | null = null;
  private readonly entries = new Map<ReturnType<typeof panelId>, Entry>();
  private active = false;
  private lifetime = 0;
  private listing = 0;
  private unwatch?: () => void;

  constructor(
    private readonly client: PageClient | null,
    private readonly context: MountContext | undefined,
  ) {}
  getSnapshot = (): readonly MountedPanel[] => this.snapshot;
  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    this.listenersSnapshot = null;
    return () => {
      if (this.listeners.delete(listener)) this.listenersSnapshot = null;
    };
  };

  start(): void {
    if (this.active || !this.client || !this.context?.session_id) return;
    this.active = true;
    const lifetime = ++this.lifetime;
    void this.client
      .subscribe("cmux.apps.panels.changed", () => {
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
      .catch(NOOP);
    void this.refresh();
  }

  stop(): void {
    this.active = false;
    ++this.lifetime;
    ++this.listing;
    this.unwatch?.();
    this.unwatch = undefined;
    for (const entry of this.entries.values()) this.release(entry);
    this.entries.clear();
    this.snapshot = EMPTY;
  }

  async refresh(): Promise<void> {
    if (!this.active || !this.client) return;
    const listing = ++this.listing;
    let panels: AppPanel[];
    try {
      panels = readPanels(await this.client.call("cmux.apps.panels.list", EMPTY_PARAMS));
    } catch {
      panels = [];
    } // An older host offers no sections and no user-facing error.
    if (!this.active || listing !== this.listing) return;
    const wanted = new Set<ReturnType<typeof panelId>>();
    for (let i = 0; i < panels.length; i += 1) wanted.add(panelId(panels[i]!));
    for (const [id, entry] of this.entries) {
      if (wanted.has(id)) continue;
      this.release(entry);
      this.entries.delete(id);
    }
    const next = panels.map((panel) => {
      const id = panelId(panel);
      let entry = this.entries.get(id);
      if (entry?.failed) {
        this.release(entry);
        this.entries.delete(id);
        entry = undefined;
      }
      if (!entry) {
        const created: Entry = {
          panel,
          store: new SceneStore(),
          cancelled: false,
          failed: false,
          dispatch: (node, event, payload) => {
            if (!this.active || created.cancelled || !created.mountId) return;
            const params: Record<string, unknown> = { mount_id: created.mountId, node, event };
            if (payload !== undefined) params.payload = payload;
            void this.client?.call("cmux.apps.panels.dispatch", params).catch(NOOP);
          },
          reload: () => {
            if (!this.active || created.cancelled || !created.mountId) return;
            void this.client?.call("cmux.apps.panels.reload", { mount_id: created.mountId }).catch(NOOP);
          },
          layout: (height) => {
            const rounded = Math.max(0, Math.ceil(height));
            if (!this.active || created.cancelled || !Number.isFinite(rounded)) return;
            created.height = rounded;
            // Before the mount answers, the height waits for it (`mount` sends it then).
            this.sendLayout(created);
          },
          resolveAsset: (path) => (created.assetBase ? bundleAssetURL(created.assetBase, path) : undefined),
          visibleSlice: new VisibleSliceInput(),
        };
        entry = created;
        this.entries.set(id, entry);
        void this.mount(entry);
      } else if (entry.panel.title !== panel.title || entry.panel.symbol !== panel.symbol) {
        entry.panel = panel;
      }
      // A separate snapshot prevents later metadata updates mutating a prior render's value.
      return {
        panel: entry.panel,
        store: entry.store,
        dispatch: entry.dispatch,
        reload: entry.reload,
        layout: entry.layout,
        resolveAsset: entry.resolveAsset,
        visibleSlice: entry.visibleSlice,
      };
    });
    if (
      next.length === this.snapshot.length &&
      next.every((entry, index) => {
        const old = this.snapshot[index];
        return old?.panel === entry.panel && old.store === entry.store;
      })
    )
      return;
    this.snapshot = next.length > 0 ? next : EMPTY;
    if (this.listeners.size === 0) return;
    if (this.listeners.size === 1) {
      this.listeners.values().next().value!();
      return;
    }
    if (this.listenersSnapshot === null) this.listenersSnapshot = Array.from(this.listeners);
    const snapshot = this.listenersSnapshot;
    for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
  }

  private async mount(entry: Entry): Promise<void> {
    const client = this.client!;
    try {
      const result = await client.call<{ mount_id?: unknown; asset_base?: unknown }>("cmux.apps.panels.mount", {
        surface: "sessionInfoSection" satisfies MountSurface,
        app: entry.panel.app,
        section: entry.panel.section,
        context: this.context,
      });
      if (typeof result?.mount_id !== "string" || !result.mount_id) {
        entry.failed = true;
        return;
      }
      entry.mountId = result.mount_id;
      if (typeof result.asset_base === "string" && result.asset_base.endsWith("/")) entry.assetBase = result.asset_base;
      if (entry.cancelled) {
        this.unmount(entry);
        return;
      }
      const mountId = result.mount_id;
      const stop = await client.subscribe<SceneEvent>(
        "cmux.apps.panels.scene",
        (event) => {
          if (entry.cancelled || event?.mount_id !== mountId) return;
          if ("status" in event) entry.store.setStatus(event.status, event.reason);
          else if (Array.isArray(event.ops)) {
            entry.store.apply(event.ops, event.reset === true);
            entry.visibleSlice.setDrawn(sceneRevision(event.revision));
          }
        },
        { mount_id: mountId },
      );
      if (entry.cancelled) stop();
      else {
        entry.unsubscribe = stop;
        this.sendLayout(entry);
        this.watchSlice(entry, mountId);
      }
    } catch (error) {
      entry.failed = true;
      // The row says why, as the host's model does when its mount call fails; the next list mounts again.
      if (!entry.cancelled) entry.store.setStatus("failed", error instanceof Error ? error.message : String(error));
      this.unmount(entry); // A failed scene subscription must not leave a daemon mount alive.
    }
  }

  /** The host's visible slice of this mount (`VISIBLE_SLICE_OP`, the mount id as its surface), when it has
   * the stream; without it the scene draws whole. A slice applies only to the scene revision it names, read
   * from the batch that drew it (`SceneEvent`'s `revision`): an unrevisioned batch takes none. */
  private watchSlice(entry: Entry, mountId: string): void {
    void this.client
      ?.subscribe<unknown>(
        VISIBLE_SLICE_OP,
        (event) => {
          const slice = entry.cancelled ? null : parseVisibleSlice(event, mountId);
          if (slice) entry.visibleSlice.show(slice);
        },
        { surface: mountId },
      )
      .then((stop) => (entry.cancelled ? stop() : (entry.unsubscribeSlice = stop)))
      .catch((error: unknown) => {
        if (isPageError(error) && error.code === "cmux.protocol.unknown_op") return;
        console.error("app panels: no slice stream", error);
      });
  }

  private sendLayout(entry: Entry): void {
    const { mountId, height } = entry;
    if (!this.active || entry.cancelled || !mountId || height === undefined || height === entry.sentHeight) return;
    entry.sentHeight = height;
    void this.client?.call("cmux.apps.panels.layout", { mount_id: mountId, height }).catch(NOOP);
  }

  private unmount(entry: Entry): void {
    if (!entry.mountId) return;
    const mountId = entry.mountId;
    entry.mountId = undefined;
    void this.client?.call("cmux.apps.panels.unmount", { mount_id: mountId }).catch(NOOP);
  }

  private release(entry: Entry): void {
    entry.cancelled = true;
    entry.unsubscribe?.();
    entry.unsubscribe = undefined;
    entry.unsubscribeSlice?.();
    entry.unsubscribeSlice = undefined;
    this.unmount(entry);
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
