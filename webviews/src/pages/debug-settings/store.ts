// The Debug Settings page's state on the page side: the last state the app sent and the intents
// the page sends. The app (DebugSettingsModel) owns search, selection, values and the notice; the
// page keeps no optimistic copy except the text being typed in the search field. React reads it
// through `useSyncExternalStore` (no effects).
import { isPageError, type PageClient } from "../shared/pageClient";
import { userMessage } from "../shared/userMessage";
import { LINK_CLOSED, subscribePageStreams } from "../shared/pageStreams";
import {
  CLIPBOARD_WRITE,
  DebugTunablesOps,
  DevKnobsOps,
  type DebugSettingsState,
  type DevKnobValue,
  type DevKnobsCatalog,
  type DevKnobsRead,
  type DevKnobsState,
  type TunableValue,
} from "./types";

export type Connection = "connecting" | "connected" | "disconnected";

export interface DebugSettingsSnapshot {
  state?: DebugSettingsState;
  /** The search field's text: what the person typed until the app answers for it, else the app's. */
  query: string;
  connection: Connection;
  /** The last failed intent's message, cleared by the next success. */
  error?: string;
}

export interface DebugSettingsStoreOptions {
  /** The pasteboard write the page can do itself; falls back to the host op when it rejects. */
  writeClipboard?: (text: string) => Promise<void>;
}

export class DebugSettingsStore {
  private snapshot: DebugSettingsSnapshot;
  private readonly listeners = new Set<() => void>();
  private unsubscribe?: () => void;
  private unpage?: () => void;
  private starting = false;
  private generation = 0;
  /** A typed search the app has not answered yet. */
  private pendingQuery?: string;

  constructor(
    private readonly client: PageClient | null,
    private readonly options: DebugSettingsStoreOptions = {},
  ) {
    this.snapshot = { query: "", connection: client ? "connecting" : "disconnected" };
  }

  getSnapshot = (): DebugSettingsSnapshot => this.snapshot;

  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    if (this.listeners.size === 1) void this.start();
    return () => {
      this.listeners.delete(listener);
      if (this.listeners.size === 0) this.stop();
    };
  };

  /** Subscribes to changes, then reads the first state. Idempotent. */
  async start(): Promise<void> {
    if (!this.client || this.unsubscribe || this.starting) return;
    this.starting = true;
    try {
      const unsubscribe = await this.client.subscribe<{ state?: DebugSettingsState }>(
        DebugTunablesOps.changed,
        (data) => {
          if (data?.state) this.accept(data.state);
        },
      );
      // The page went away while the subscribe was in flight.
      if (this.listeners.size === 0) return unsubscribe();
      this.unsubscribe = unsubscribe;
      const unpage = await subscribePageStreams(this.client, {
        onConnection: (connected) => {
          if (!connected) this.set({ connection: "disconnected" });
          else if (this.snapshot.connection === "disconnected") {
            // A start that failed while the host was gone tries again.
            if (!this.unsubscribe) void this.start();
            else void this.reload();
          }
        },
      });
      if (this.listeners.size === 0) {
        unpage();
        return this.stop();
      }
      this.unpage = unpage;
    } catch (error) {
      this.set(failure(error));
      return;
    } finally {
      this.starting = false;
    }
    await this.reload();
  }

  stop(): void {
    this.unsubscribe?.();
    this.unsubscribe = undefined;
    this.unpage?.();
    this.unpage = undefined;
  }

  async reload(): Promise<void> {
    await this.intent(DebugTunablesOps.state, {});
  }

  setQuery(query: string): Promise<void> {
    // Show the typed text at once; the app's reply carries the filtered rows.
    this.pendingQuery = query;
    this.set({ query });
    return this.intent(DebugTunablesOps.viewSet, { query });
  }

  /** A sidebar choice; the app clears the search. */
  select(selection: string): Promise<void> {
    this.pendingQuery = undefined;
    return this.intent(DebugTunablesOps.viewSet, { selection });
  }

  setValue(key: string, value: TunableValue | null): Promise<void> {
    return this.intent(DebugTunablesOps.set, { key, value });
  }

  reset(target: { key: string } | { section: string } | { all: true }): Promise<void> {
    return this.intent(DebugTunablesOps.reset, target);
  }

  /** Sets one dev knob; null resets it to its default. Rust validates it and answers the state. */
  setKnob(key: string, value: DevKnobValue | null): Promise<void> {
    return this.intent(DevKnobsOps.set, { key, value });
  }

  /** Applies a catalog preset (`off` resets every knob). */
  applyPreset(preset: string): Promise<void> {
    return this.intent(DevKnobsOps.preset, { preset });
  }

  /** Relaunches the app on a fresh empty data profile, or back on the build's own. */
  switchProfile(action: "fresh" | "default"): Promise<void> {
    return this.intent(DevKnobsOps.profile, { action });
  }

  /** Opens or closes the floating dev knobs HUD. */
  showHud(open: boolean): Promise<void> {
    return this.intent(DevKnobsOps.hud, { open });
  }

  /** Copies the changed values (`json`) or Swift defaults (`swift`); the app sets the notice. */
  copy(format: "json" | "swift"): Promise<void> {
    return this.copyFrom(DebugTunablesOps.export, { format });
  }

  /** Copies one hang file's text. */
  copyHang(path: string): Promise<void> {
    return this.copyFrom(DebugTunablesOps.hangsCopy, { path });
  }

  /** Shows one hang file in Finder, or their folder with no path. */
  async revealHang(path?: string): Promise<void> {
    if (!this.client) return;
    try {
      await this.client.call(DebugTunablesOps.hangsReveal, path ? { path } : {});
    } catch (error) {
      this.set(failure(error));
    }
  }

  /** Asks the app for `{text}` through `op` and writes it to the pasteboard. */
  private async copyFrom(op: string, params: unknown): Promise<void> {
    if (!this.client) return;
    let text: string;
    try {
      ({ text } = await this.client.call<{ text: string }>(op, params));
    } catch (error) {
      this.set(failure(error));
      return;
    }
    try {
      if (!this.options.writeClipboard) throw new Error("no page clipboard");
      await this.options.writeClipboard(text);
    } catch {
      try {
        await this.client.call(CLIPBOARD_WRITE, { text });
      } catch (error) {
        this.set(failure(error));
      }
    }
  }

  /** Every op answers the new state; an older reply that arrives late is dropped. */
  private async intent(op: string, params: unknown): Promise<void> {
    if (!this.client) return;
    const generation = ++this.generation;
    try {
      const state = await this.client.call<DebugSettingsState | null>(op, params);
      if (generation !== this.generation) return;
      // A dev knobs op may answer only `{}` (a relaunch, the HUD); its state comes on `changed`.
      if (isState(state)) this.accept(state);
      else if (this.snapshot.error) this.set({ error: undefined });
    } catch (error) {
      // A refused search must not hold the field: the app's query shows again.
      if (op === DebugTunablesOps.viewSet) this.pendingQuery = undefined;
      if (generation === this.generation) this.set(failure(error));
    }
  }

  private accept(state: DebugSettingsState): void {
    // While the person types, a change event for an older query must not move the field back.
    if (this.pendingQuery === state.query) this.pendingQuery = undefined;
    const devKnobs = state.devKnobs ? normalizeDevKnobs(state.devKnobs) : undefined;
    const accepted = devKnobs ? { ...state, devKnobs } : state;
    this.set({ state: accepted, query: this.pendingQuery ?? state.query, connection: "connected", error: undefined });
  }

  private set(patch: Partial<DebugSettingsSnapshot>): void {
    this.snapshot = { ...this.snapshot, ...patch };
    for (const listener of this.listeners) listener();
  }
}

function isState(value: unknown): value is DebugSettingsState {
  return typeof value === "object" && value !== null && Array.isArray((value as DebugSettingsState).groups);
}

function failure(error: unknown): Partial<DebugSettingsSnapshot> {
  if (isPageError(error) && error.code === LINK_CLOSED)
    return { connection: "disconnected", error: userMessage(error) };
  return { error: userMessage(error) };
}

/**
 * `devKnobs` with every list and map present. The app passes Rust's replies through, and an app
 * whose Rust library predates an op answers that op with an error object instead (a DEV build on an
 * older app FFI pin): the page then draws no knobs and says why, never a blank page.
 */
export function normalizeDevKnobs(raw: Partial<DevKnobsState>): DevKnobsState {
  const catalog: Partial<DevKnobsCatalog> = isObject<Partial<DevKnobsCatalog>>(raw.catalog) ? raw.catalog : {};
  const read: Partial<DevKnobsRead> = isObject<Partial<DevKnobsRead>>(raw.read) ? raw.read : {};
  const sections = Array.isArray(catalog.sections) ? catalog.sections : [];
  const notes = Array.isArray(raw.notes) ? raw.notes.filter((note) => typeof note === "string") : [];
  if (sections.length === 0) notes.unshift(DEV_KNOBS_NO_CATALOG);
  return {
    catalog: {
      version: typeof catalog.version === "number" ? catalog.version : 0,
      sections: sections.map((section) => ({ ...section, knobs: Array.isArray(section.knobs) ? section.knobs : [] })),
      presets: Array.isArray(catalog.presets) ? catalog.presets : [],
    },
    read: {
      values: isObject<Record<string, DevKnobValue>>(read.values) ? read.values : {},
      changed: isObject<Record<string, DevKnobValue>>(read.changed) ? read.changed : {},
      preset: typeof read.preset === "string" ? read.preset : null,
      active: read.active === true,
      problems: Array.isArray(read.problems) ? read.problems : [],
    },
    processes: Array.isArray(raw.processes) ? raw.processes : [],
    notes,
    profile: typeof raw.profile === "string" ? raw.profile : "default",
    file: typeof raw.file === "string" ? raw.file : null,
  };
}

/** The note when the app's Rust answered no knob catalog. */
export const DEV_KNOBS_NO_CATALOG =
  "This build's Rust library has no dev knobs yet (an older app FFI); its knobs appear once it does.";

function isObject<T>(value: unknown): value is T {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}
