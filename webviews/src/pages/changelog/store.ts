// The changelog page's state owner: the build list, the selected build and its notes. Notes are a
// projection of the provider; the page keeps no copy beyond a per-build cache. React reads it
// through `useSyncExternalStore` (no effects).
import type { PageClient } from "../shared/pageClient";
import { OWNER_SENTENCE, userMessage } from "../shared/userMessage";
import {
  ACTION_RUN,
  ChangelogOps,
  type ChangelogDesign,
  type IndexEntry,
  type ListResult,
  type NewsLayout,
  type SheetLayout,
  type SheetLinks,
  type CompareMode,
  type ReleaseNotes,
} from "./types";

export interface ChangelogSnapshot {
  builds: IndexEntry[];
  current?: string;
  selected?: string;
  notes?: ReleaseNotes;
  loading: boolean;
  /** The selected build has no verified notes (offline before the first fetch, or unsigned). */
  missing: boolean;
  failed?: string;
  /** An update's span (route `#/?from=<v>&to=<v>`): releases after `from` up to `to`. */
  span?: UpdateSpan;
  /** The listed builds inside the span. */
  inSpan: string[];
  /** Every build's notes loaded so far (the journal shows several releases at once). */
  loaded: Record<string, ReleaseNotes>;
  /** Builds whose notes could not be loaded (offline, unsigned). */
  unavailable: Record<string, true>;
  /** The host can restart into another listed build (``ChangelogStore.install``). */
  installs: boolean;
  /** The build an install is downloading and checking; the app restarts when it is done. */
  installing?: string;
  /** Why the last install did not run, for the build it was for. */
  installFailed?: { build: string; message: string };
}

export interface UpdateSpan {
  from?: string;
  to: string;
}

const SWALLOW = () => undefined;
let cachedHashKey: string | undefined;
let cachedHashParams: URLSearchParams | undefined;

function hashParams(hash: string): URLSearchParams {
  if (cachedHashKey === hash && cachedHashParams) return cachedHashParams;
  let start = 0;
  if (hash.charCodeAt(start) === 35) {
    start += 1;
    if (hash.charCodeAt(start) === 47) start += 1;
  }
  if (hash.charCodeAt(start) === 63) start += 1;
  const params = new URLSearchParams(start === 0 ? hash : hash.slice(start));
  cachedHashKey = hash;
  cachedHashParams = params;
  return params;
}

/** `#/?from=1.2.0&to=1.3.0` (the host's ChangelogPageTab.route); undefined without `to`. */
export function parseSpan(hash: string): UpdateSpan | undefined {
  const params = hashParams(hash);
  const to = params.get("to")?.trim();
  if (!to) return undefined;
  const from = params.get("from")?.trim();
  return from ? { from, to } : { to };
}

/** The change a click on the sidebar Updated card's list asks for (Leo 2026-11-08: "maybe just
    bring them to the section in what's new aka bringing that tab up"): `entry`, its title, and
    `area`, its app area (areas.ts), from the host's route `#/?…&area=<a>&entry=<t>&n=<nonce>`.
    `n` differs per click, so the same row clicked again scrolls again. Undefined without either. */
export interface ChangelogFocus {
  area?: string;
  entry?: string;
  n?: string;
}

export function parseFocus(hash: string): ChangelogFocus | undefined {
  const params = hashParams(hash);
  const area = params.get("area")?.trim();
  const entry = params.get("entry")?.trim();
  if (!area && !entry) return undefined;
  const n = params.get("n")?.trim();
  return { ...(area ? { area } : {}), ...(entry ? { entry } : {}), ...(n ? { n } : {}) };
}

/** The design the route names (`design=ledger|journal|rail|digest`, Debug Settings `whatsNew.design`); the sheet by default. */
export function parseDesign(hash: string): ChangelogDesign {
  const design = hashParams(hash).get("design");
  return design === "ledger" || design === "journal" || design === "rail" || design === "digest" ? design : "sheet";
}

/** The update's news layout the route names (`news=alternate|stack|lead`); grid by default. */
export function parseNewsLayout(hash: string): NewsLayout {
  const news = hashParams(hash).get("news");
  return news === "alternate" || news === "stack" || news === "lead" ? news : "grid";
}

/** The What's New sheet's row layout the route names (`sheet=stack|grid`); inline by default. */
export function parseSheetLayout(hash: string): SheetLayout {
  const sheet = hashParams(hash).get("sheet");
  return sheet === "stack" || sheet === "grid" ? sheet : "inline";
}

/** How a before/after pair shows (`compare=side|toggle`); the dragged split by default. */
export function parseCompareMode(hash: string): CompareMode {
  const compare = hashParams(hash).get("compare");
  return compare === "side" || compare === "toggle" ? compare : "slider";
}

export function parseSheetLinks(hash: string): SheetLinks {
  const prs = hashParams(hash).get("prs");
  return prs === "end" || prs === "row" ? prs : "hover";
}

/** Orders release versions (`1.2.3`, `1.0.0-nightly.42`): numbers first, a prerelease before its release. */
export function compareVersions(a: string, b: string): number {
  if (a === b) return 0;
  const da = a.indexOf("-");
  const db = b.indexOf("-");
  const ca = (da < 0 ? a : a.slice(0, da)).split(".");
  const cb = (db < 0 ? b : b.slice(0, db)).split(".");
  for (let i = 0, len = Math.max(ca.length, cb.length); i < len; i += 1) {
    const d = (Number(ca[i]) || 0) - (Number(cb[i]) || 0);
    if (d) return d;
  }
  const pa = da < 0 ? undefined : a.slice(da + 1);
  const pb = db < 0 ? undefined : b.slice(db + 1);
  if (pa === pb) return 0;
  if (pa === undefined || pb === undefined) return pa === undefined ? 1 : -1;
  const px = pa.split(".");
  const py = pb.split(".");
  for (let i = 0, len = Math.max(px.length, py.length); i < len; i += 1) {
    const s = px[i];
    const t = py[i];
    if (s === t) continue;
    if (s === undefined || t === undefined) return s === undefined ? -1 : 1;
    const n = Number(s);
    const m = Number(t);
    return Number.isFinite(n) && Number.isFinite(m) ? n - m : s < t ? -1 : 1;
  }
  return 0;
}

function within(version: string, span: UpdateSpan): boolean {
  return (!span.from || compareVersions(version, span.from) > 0) && compareVersions(version, span.to) <= 0;
}

/** The changelog page draws the host's list from disk first and refreshes it from the network
    behind it (no "Loading…" on an open when a list was kept). False: the page waits for the network
    as before. The Updated card keeps its own `cachedFirst` path either way. */
export const CHANGELOG_PAGE_CACHED_LIST_FIRST = true;

export class ChangelogStore {
  private snapshot: ChangelogSnapshot;
  private readonly listeners = new Set<() => void>();
  private listenersSnapshot: (() => void)[] | null = null;
  private readonly cache = new Map<string, ReleaseNotes>();
  private readonly pending = new Map<string, Promise<ReleaseNotes | undefined>>();
  private generation = 0;
  private listed = false;
  /** The latest span the route named; applied once the list has loaded. */
  private latestSpan?: UpdateSpan;
  /** ``start``'s load (the list, then the span's or the selected build's notes). */
  private started: Promise<void> = Promise.resolve();

  constructor(private readonly client: PageClient | null) {
    this.snapshot = {
      builds: [],
      loading: client !== null,
      missing: false,
      inSpan: [],
      loaded: {},
      unavailable: {},
      installs: false,
    };
  }

  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    this.listenersSnapshot = null;
    return () => {
      if (this.listeners.delete(listener)) this.listenersSnapshot = null;
    };
  };

  getSnapshot = (): ChangelogSnapshot => this.snapshot;

  private set(next: Partial<ChangelogSnapshot>): void {
    this.snapshot = { ...this.snapshot, ...next };
    if (this.listeners.size === 1) return this.listeners.values().next().value!();
    if (this.listeners.size < 2) return;
    const snap = (this.listenersSnapshot ??= Array.from(this.listeners));
    for (let i = 0; i < snap.length; i += 1) if (this.listeners.has(snap[i]!)) snap[i]!();
  }

  /** Loads the list, then the span's newest notes, else the running build's (or the newest listed).
      `cachedFirst` (the Updated card after a relaunch) takes the list the host kept on disk when it
      lists the span's newest build, and asks the network only when it does not. */
  start(span?: UpdateSpan, options: { cachedFirst?: boolean } = {}): Promise<void> {
    this.started =
      CHANGELOG_PAGE_CACHED_LIST_FIRST && options.cachedFirst !== true
        ? this.loadCachedThenFresh(span)
        : this.load(span, options.cachedFirst === true);
    return this.started;
  }

  /** The page's open: the host's list from disk draws at once (no "Loading…" while the network
      answers), then the network's list replaces it quietly. Without a list on disk it loads as before.
      Settles once the first screen is drawn; ``refreshed`` settles once the network answered. */
  private async loadCachedThenFresh(span?: UpdateSpan): Promise<void> {
    if (!this.client) return;
    this.latestSpan = span;
    const cached = await this.client.call<ListResult>(ChangelogOps.list, { cached: true }).catch(SWALLOW);
    if (!cached?.builds?.length) return this.load(span);
    await this.showList(cached);
    this.refreshed = this.revalidate();
  }

  /** The network's list after a cached one is on screen: the builds and the running build are
      replaced, the selection stays unless it is no longer listed. A failure keeps the cached list. */
  private async revalidate(): Promise<void> {
    if (!this.client) return;
    let fresh: ListResult;
    try {
      fresh = await this.client.call<ListResult>(ChangelogOps.list, {});
    } catch {
      return;
    }
    if (!fresh.builds.length) return;
    const same =
      fresh.current === this.snapshot.current &&
      fresh.builds.length === this.snapshot.builds.length &&
      fresh.builds.every((b, i) => b.build === this.snapshot.builds[i]?.build);
    if (same) return;
    this.set({ builds: fresh.builds, current: fresh.current });
    if (this.latestSpan) return this.setSpan(this.latestSpan);
    const selected = this.snapshot.selected;
    if (!selected || !fresh.builds.some((b) => b.build === selected))
      await this.select(fresh.current || fresh.builds[0]?.build);
  }

  /** Settles once the network's list replaced a cached one (tests); at once when none was shown. */
  refreshed: Promise<void> = Promise.resolve();

  /** The host's list from disk (`cached: true`, no network) when it lists `span`'s newest build. */
  private async cachedList(span: UpdateSpan): Promise<ListResult | undefined> {
    if (!this.client) return undefined;
    try {
      const list = await this.client.call<ListResult>(ChangelogOps.list, { cached: true });
      return list.builds.some((b) => compareVersions(b.shortVersion, span.to) === 0) ? list : undefined;
    } catch {
      return undefined;
    }
  }

  /** Settles once the first screen's data has: the list, the selected build's notes and the notes
      of every section in view (the journal asks for them as it renders), loaded or unavailable. */
  async firstScreen(): Promise<void> {
    await this.started;
    // Each load renders the page again, and a section that moved into view asks for its builds then.
    for (;;) {
      await new Promise((resolve) => setTimeout(resolve, 0));
      if (this.pending.size === 0) return;
      await Promise.allSettled(this.pending.values());
    }
  }

  private async load(span?: UpdateSpan, cachedFirst = false): Promise<void> {
    if (!this.client) return;
    this.latestSpan = span;
    try {
      const list =
        (cachedFirst && span ? await this.cachedList(span) : undefined) ??
        (await this.client.call<ListResult>(ChangelogOps.list, {}));
      await this.showList(list);
    } catch (error) {
      this.set({ loading: false, failed: userMessage(error) });
    }
  }

  private async showList(list: ListResult): Promise<void> {
    const builds = list.builds.length ? list.builds : [];
    this.listed = true;
    this.set({ builds, current: list.current, loading: false });
    void this.readInstallable();
    // A route change while the list loaded wins over the first route.
    if (this.latestSpan) return this.setSpan(this.latestSpan);
    await this.select(list.current || builds[0]?.build);
  }

  /** Shows an update's span: its builds marked, the newest one selected. */
  async setSpan(span: UpdateSpan | undefined): Promise<void> {
    this.latestSpan = span;
    if (!this.listed) return;
    const inSpanIds: string[] = [];
    let newest: IndexEntry | undefined;
    for (let i = 0; span && i < this.snapshot.builds.length; i += 1) {
      const b = this.snapshot.builds[i]!;
      if (!within(b.shortVersion, span)) continue;
      inSpanIds.push(b.build);
      if (!newest || compareVersions(b.shortVersion, newest.shortVersion) > 0) newest = b;
    }
    this.set({ span, inSpan: inSpanIds });
    for (let i = 0; i < inSpanIds.length; i += 1) void this.ensure(inSpanIds[i]!);
    await this.select(newest?.build ?? (this.snapshot.current || this.snapshot.builds[0]?.build));
  }

  async select(build: string | undefined): Promise<void> {
    if (!build || !this.client) return;
    const generation = ++this.generation;
    const cached = this.cache.get(build);
    this.set({ selected: build, notes: cached, missing: false });
    if (cached) return;
    const notes = await this.ensure(build);
    if (generation === this.generation)
      this.set(notes ? { notes, missing: false } : { notes: undefined, missing: true });
  }

  /** Loads one build's notes once (the journal asks as a release scrolls near); undefined when unavailable. */
  async ensure(build: string): Promise<ReleaseNotes | undefined> {
    const cached = this.cache.get(build);
    // An unavailable build is not asked again on every render (the page re-renders on each load).
    if (cached || !this.client || this.snapshot.unavailable[build]) return cached;
    const pending = this.pending.get(build);
    if (pending) return pending;
    const load = this.client
      .call<ReleaseNotes>(ChangelogOps.get, { build })
      .then((notes) => {
        this.cache.set(build, notes);
        this.set({ loaded: { ...this.snapshot.loaded, [build]: notes } });
        return notes;
      })
      .catch(() => {
        this.set({ unavailable: { ...this.snapshot.unavailable, [build]: true } });
        return undefined;
      })
      .finally(() => this.pending.delete(build));
    this.pending.set(build, load);
    return load;
  }

  /** The person's Try again on notes that did not load: a build is asked again (`ensure` remembers a failed
      build so a re-render does not ask on every frame, so only this clears it), the selected one shown when
      it loads; with no build, the update's span is not in the list yet, so the list is read again. Before,
      "not available offline yet" stayed until the page was reopened, with nothing to do about it. */
  async retry(build?: string): Promise<void> {
    if (!this.client) return;
    if (!build) return this.load(this.latestSpan);
    if (this.snapshot.unavailable[build]) {
      const { [build]: _dropped, ...rest } = this.snapshot.unavailable;
      this.set({ unavailable: rest });
    }
    if (build === this.snapshot.selected) return this.select(build);
    await this.ensure(build);
  }

  /** Whether the host lists Install (none on a DEV build, or a host without the op). */
  private async readInstallable(): Promise<void> {
    const answer = await this.client?.call<{ installs?: boolean }>(ChangelogOps.installable, {}).catch(SWALLOW);
    if (answer?.installs === true) this.set({ installs: true });
  }

  /** Install this version: the host downloads `build`, checks its signature and team, keeps it and
      restarts into it with every session. One at a time; a refusal (pulled, unsigned, a store the
      build cannot read) stays beside that build. */
  async install(build: string): Promise<void> {
    if (!this.client || this.snapshot.installing) return;
    this.set({ installing: build, installFailed: undefined });
    try {
      await this.client.call(ChangelogOps.install, { build });
    } catch (error) {
      // The updater words its refusals (pulled, unsigned, gone) for the person.
      this.set({ installFailed: { build, message: userMessage(error, { "cmux.page.refused": OWNER_SENTENCE }) } });
    } finally {
      this.set({ installing: undefined });
    }
  }

  /** "Try it": the host runs the action only when it is on the allow-list. */
  async tryIt(action: string): Promise<void> {
    try {
      await this.client?.call(ACTION_RUN, { action });
    } catch (error) {
      this.set({ failed: userMessage(error) });
    }
  }
}
