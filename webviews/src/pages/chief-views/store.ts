// The Chief view gallery's state owner. React reads it through `useSyncExternalStore`.
// - Agents: one `agents` read on start, then the app's `agents_changed` stream (no polling).
// - Fleet and Landing: read when a shown view needs them and on Refresh, never on a timer.
// - Layout: which views are turned on, the one in the pane and the one beside it (split or
//   sidebar). Client view state: kept in this page's localStorage, nothing reaches the app.
import { isPageError, type PageClient } from "../shared/pageClient";
import { keptAgents, keptReply } from "./model";
import { OWNER_SENTENCE, userMessage } from "../shared/userMessage";
import {
  ChiefViewsErrors,
  ChiefViewsOps,
  type ChiefAgent,
  type ChiefAgentsReply,
  type FleetReply,
  type LandingReply,
  type Placement,
} from "./types";

export type Load<T> =
  | { status: "idle" }
  | { status: "loading"; reply?: T }
  | { status: "ready"; reply: T }
  /** `configured` false: the person has not named a dashboard yet (Fleet only). */
  | { status: "unavailable"; configured?: boolean; message?: string; reply?: T }
  | { status: "failed"; reply?: T };

/** The data a view reads; the store loads only what a shown view names. */
export type ViewNeed = "agents" | "fleet" | "landing";

export type Layout = {
  /** The views turned on, in gallery order. */
  enabled: string[];
  /** The view in the pane; absent when every view is off. */
  main?: string;
  /** A second view beside it. */
  side?: { id: string; placement: Exclude<Placement, "pane"> };
};

export type ChiefViewsSnapshot = {
  agents: Load<ChiefAgent[]>;
  fleet: Load<FleetReply>;
  landing: Load<LandingReply>;
  layout: Layout;
  /** The gallery (every view, its description and where to open it) is showing. */
  catalog: boolean;
  /** The page has no host to ask. */
  offline: boolean;
};

/** What the store knows of the registry: ids in order and which start on. */
export type ViewDefaults = readonly { id: string; defaultOn: boolean }[];

export const LAYOUT_KEY = "cmux.chiefViews.layout";

function readLayout(views: ViewDefaults): Layout | undefined {
  try {
    const text = globalThis.localStorage?.getItem(LAYOUT_KEY);
    const value: unknown = text ? JSON.parse(text) : undefined;
    if (!value || typeof value !== "object") return undefined;
    const known = new Set<string>();
    for (let i = 0; i < views.length; i += 1) known.add(views[i]!.id);
    const raw = value as Partial<Layout>;
    const enabledSet = new Set<string>();
    if (Array.isArray(raw.enabled)) {
      for (let i = 0; i < raw.enabled.length; i += 1) {
        const id = raw.enabled[i];
        if (typeof id === "string" && known.has(id)) enabledSet.add(id);
      }
    }
    const orderedEnabled = orderSet(enabledSet, views);
    const main = raw.main && enabledSet.has(raw.main) ? raw.main : orderedEnabled[0];
    const side =
      raw.side &&
      enabledSet.has(raw.side.id) &&
      raw.side.id !== main &&
      (raw.side.placement === "split" || raw.side.placement === "sidebar")
        ? raw.side
        : undefined;
    return { enabled: orderedEnabled, main, side };
  } catch {
    // No storage (a sandboxed page) or a malformed value: the defaults.
    return undefined;
  }
}

function writeLayout(layout: Layout) {
  try {
    const store = globalThis.localStorage;
    const raw = JSON.stringify(layout);
    if (store && store.getItem(LAYOUT_KEY) !== raw) store.setItem(LAYOUT_KEY, raw);
  } catch {
    // No storage: the layout lasts as long as the page.
  }
}

function orderSet(ids: ReadonlySet<string>, views: ViewDefaults): string[] {
  const out: string[] = [];
  for (let i = 0; i < views.length; i += 1) {
    const id = views[i]!.id;
    if (ids.has(id)) out.push(id);
  }
  return out;
}

const EMPTY_AGENTS: ChiefAgent[] = [];
const EMPTY_PARAMS: Record<string, unknown> = {};
const EMPTY_INITIAL: { layout?: Layout; catalog?: boolean; persist?: boolean } = {};
const NOOP = () => {};

function orderWithAdded(ids: readonly string[], added: string, views: ViewDefaults): string[] {
  const present = new Set(ids);
  present.add(added);
  return orderSet(present, views);
}

export function defaultLayout(views: ViewDefaults): Layout {
  const enabled: string[] = [];
  for (let i = 0; i < views.length; i += 1) {
    const view = views[i]!;
    if (view.defaultOn) enabled.push(view.id);
  }
  return { enabled, main: enabled[0] };
}

export class ChiefViewsStore {
  private snapshot: ChiefViewsSnapshot;
  private listeners = new Set<() => void>();
  private listenersSnapshot: (() => void)[] | null = null;
  private unsubscribe?: () => void;
  private reads = { fleet: 0, landing: 0 };
  private readonly persist: boolean;

  constructor(
    private readonly client: PageClient | null,
    private readonly views: ViewDefaults,
    initial: { layout?: Layout; catalog?: boolean; persist?: boolean } = EMPTY_INITIAL,
  ) {
    this.persist = initial.persist ?? true;
    const layout = initial.layout ?? (this.persist ? readLayout(views) : undefined) ?? defaultLayout(views);
    this.snapshot = {
      agents: { status: "loading" },
      fleet: { status: "idle" },
      landing: { status: "idle" },
      layout,
      catalog: initial.catalog ?? layout.enabled.length === 0,
      offline: client === null,
    };
  }

  subscribe = (listener: () => void) => {
    this.listeners.add(listener);
    this.listenersSnapshot = null;
    return () => {
      if (this.listeners.delete(listener)) this.listenersSnapshot = null;
    };
  };

  getSnapshot = () => this.snapshot;

  /** The first agents read, then the stream. */
  async start(): Promise<void> {
    if (!this.client) return this.set({ agents: { status: "unavailable" } });
    await Promise.all([
      this.client
        .subscribe<ChiefAgentsReply>(ChiefViewsOps.agentsChanged, (reply) => {
          const previous = this.snapshot.agents.status === "ready" ? this.snapshot.agents.reply : EMPTY_AGENTS;
          this.set({ agents: { status: "ready", reply: keptAgents(previous, reply.agents ?? EMPTY_AGENTS) } });
        })
        .then((unsubscribe) => {
          this.unsubscribe = unsubscribe;
        })
        // An app without the stream still answers the read; the rows then show as of the read.
        .catch(NOOP),
      this.client
        .call<ChiefAgentsReply>(ChiefViewsOps.agents, EMPTY_PARAMS)
        .then((reply) => {
          // A stream event that arrived first is as new as the read.
          if (this.snapshot.agents.status !== "ready")
            this.set({ agents: { status: "ready", reply: reply.agents ?? EMPTY_AGENTS } });
        })
        .catch(() => {
          if (this.snapshot.agents.status !== "ready") this.set({ agents: { status: "failed" } });
        }),
    ]);
  }

  stop() {
    this.unsubscribe?.();
    this.unsubscribe = undefined;
  }

  /** Loads what the shown views need and has not been read yet. */
  need(needs: readonly ViewNeed[]) {
    if (this.snapshot.fleet.status === "idle" && needs.includes("fleet")) void this.load("fleet");
    if (this.snapshot.landing.status === "idle" && needs.includes("landing")) void this.load("landing");
  }

  /** Reads again what the shown views need (the Refresh button). */
  refresh(needs: readonly ViewNeed[]) {
    if (this.snapshot.fleet.status !== "loading" && needs.includes("fleet")) void this.load("fleet");
    if (this.snapshot.landing.status !== "loading" && needs.includes("landing")) void this.load("landing");
  }

  private async load(kind: "fleet" | "landing"): Promise<void> {
    if (!this.client) return this.set({ [kind]: { status: "unavailable" } });
    const id = ++this.reads[kind];
    const previous = this.snapshot[kind];
    const reply = "reply" in previous ? previous.reply : undefined;
    this.set({ [kind]: { status: "loading", reply } });
    try {
      const op = kind === "fleet" ? ChiefViewsOps.fleet : ChiefViewsOps.landing;
      const value = await this.client.call<FleetReply | LandingReply>(op, EMPTY_PARAMS);
      // Unchanged pull requests and machines keep their objects, so their rows do not draw again.
      if (id === this.reads[kind])
        this.set({ [kind]: { status: "ready", reply: reply ? keptReply(reply, value) : value } });
    } catch (error) {
      if (id !== this.reads[kind]) return;
      const unavailable =
        isPageError(error) &&
        (error.code === ChiefViewsErrors.fleetUnavailable || error.code === ChiefViewsErrors.landingUnavailable);
      if (unavailable) {
        const configured = (error.details as { configured?: unknown } | undefined)?.configured;
        this.set({
          [kind]: {
            status: "unavailable",
            configured: configured !== false,
            // The owner words both for the person (ChiefViewsStrings).
            message: userMessage(error, { [error.code]: OWNER_SENTENCE }),
            reply,
          },
        });
      } else this.set({ [kind]: { status: "failed", reply } });
    }
  }

  /** The person names the CI dashboard (Fleet's empty state); then Fleet reads it. */
  async setFleetURL(url: string): Promise<boolean> {
    if (!this.client) return false;
    try {
      await this.client.call(ChiefViewsOps.setFleetURL, { url: url.trim() });
    } catch {
      return false;
    }
    void this.load("fleet");
    return true;
  }

  /** Reveals the agent's chat or terminal (a row's click). */
  open(agent: ChiefAgent) {
    void this.client?.call(ChiefViewsOps.open, { kind: agent.kind, id: agent.id }).catch(NOOP);
  }

  /** Opens a pull request on Home's right side (a card's click). */
  openURL(url: string) {
    void this.client?.call(ChiefViewsOps.openURL, { url }).catch(NOOP);
  }

  setCatalog(open: boolean) {
    if (open !== this.snapshot.catalog) this.set({ catalog: open });
  }

  /** Turns a view on or off in the gallery. Off also takes it out of the pane and the side. */
  toggle(id: string) {
    const { layout } = this.snapshot;
    if (layout.enabled.includes(id)) {
      const enabled: string[] = [];
      for (let i = 0; i < layout.enabled.length; i += 1) {
        const other = layout.enabled[i]!;
        if (other !== id) enabled.push(other);
      }
      const side = layout.side?.id === id ? undefined : layout.side;
      let main = layout.main;
      if (main === id) {
        main = undefined;
        for (let i = 0; i < enabled.length; i += 1) {
          if (enabled[i] !== side?.id) {
            main = enabled[i];
            break;
          }
        }
      }
      if (!main && side) main = side.id;
      this.setLayout({ enabled, main, side: side && side.id !== main ? side : undefined });
    } else {
      const enabled = orderWithAdded(layout.enabled, id, this.views);
      this.setLayout({ ...layout, enabled, main: layout.main ?? id });
    }
  }

  /** Opens `id` in the pane, or beside the pane's view as a split or a sidebar (turning it on). */
  show(id: string, placement: Placement) {
    const { layout } = this.snapshot;
    const enabled = layout.enabled.includes(id) ? layout.enabled : orderWithAdded(layout.enabled, id, this.views);
    if (placement === "pane" || !layout.main || layout.main === id) {
      // The view that was in the pane moves beside it when the new one was the side view.
      const side = layout.side?.id === id && layout.main ? { ...layout.side, id: layout.main } : layout.side;
      this.setLayout({ enabled, main: id, side: side?.id === id ? undefined : side });
    } else {
      this.setLayout({ enabled, main: layout.main, side: { id, placement } });
    }
  }

  /** Closes the view beside the pane. */
  closeSide() {
    if (this.snapshot.layout.side) this.setLayout({ ...this.snapshot.layout, side: undefined });
  }

  private setLayout(layout: Layout) {
    if (this.persist) writeLayout(layout);
    this.set({ layout });
  }

  private set(change: Partial<ChiefViewsSnapshot>) {
    this.snapshot = { ...this.snapshot, ...change };
    const size = this.listeners.size;
    if (size === 0) return;
    if (size === 1) {
      this.listeners.values().next().value!();
      return;
    }
    let snapshot = this.listenersSnapshot;
    if (snapshot === null) {
      snapshot = Array.from(this.listeners);
      this.listenersSnapshot = snapshot;
    }
    for (let i = 0; i < snapshot.length; i += 1) {
      const listener = snapshot[i]!;
      if (this.listeners.has(listener)) listener();
    }
  }
}
