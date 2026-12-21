// The page's settings session. Setting data lives in the TanStack Query cache (queries.ts); values
// are read and written through the SettingsTransport (transport.ts), the one boundary to the owner
// (native host today, a Rust config service later). Other host ops go through the page client.
// This class drives the fetches and owns only UI state: the owner link and per-row refusals,
// which components read via useSettingsState (context.ts).
import type { InferenceTiers } from "../../agent-session/acpmux/inferenceConsent";
import { PROJECT_GLYPHS, type ProjectGlyphName, type ProjectIcon } from "../../agent-session/acpmux/projectIcon";
import type { QueryClient } from "@tanstack/react-query";
import type { GhosttyTheme } from "../../theme/ghosttyTheme";
import { userMessage } from "../shared/userMessage";
import { ACCOUNT_ACTIONS } from "../shared/signIn/accountSignIn";
import { AppearanceHistory, diff, type HistoryEntry, type TargetState, type WorkspaceState } from "./appearanceHistory";
import { type AppearancePreset, presetTargets } from "./appearancePresets";
import {
  appearanceKeys,
  captureAppearance,
  captureKeys,
  captureThemes,
  changeLabel,
  tracksAppearance,
  withLinked,
  type AppearanceArea,
  UNTRACKED_KEYS,
  durableLabel,
} from "./appearanceUndo";
import {
  areaResetGroup,
  type DurableEntry,
  isPersonOrigin,
  isBookkeeping,
  newestLookRevision,
  newestRevision,
  nextDurableUndo,
  parseDurableHistory,
  planUndo,
} from "./durableHistory";
import type { PageCommand } from "./keyboard";
import {
  createSettingsQueryClient,
  optimistic,
  optimisticAll,
  scopeData,
  shareScope,
  settingsKeys,
  type AccountsData,
  type DevicesData,
  type HarnessesData,
  type HostData,
  type ScopeData,
  type ThemeColorsData,
  type Write,
  type ModelsData,
} from "./queries";
import { rowsByKey } from "./schema";
import { HARNESS_PLACEMENT_KEY, harnessPlacement, resolveHarnessPlacement } from "../../ui/harnessPlacement";
import { isBackdropRefusal, linkRefusal } from "./backdropRefusal";
import { t, text as localized } from "./strings";
import { readLooksAnswer, type LooksOutcome } from "./looksGallery";
import { pageTransport, TransportError, type SettingsTransport } from "./transport";
import { readRecipe, readSetupReply, type ResolvedWorktreeRecipe, type WorktreeRecipe } from "../../worktreeRecipe";
import { readExtensionSettings, type ExtensionSettings } from "./extensionSettings";
import {
  errorCode,
  newIdempotencyKey,
  wireError,
  type AccountsRun,
  type AllotmentSet,
  type AllotmentView,
  type BillingSummary,
  type AccountsState,
  type AgentsRun,
  type AgentsState,
  type AppUpdateAction,
  type ChannelsState,
  type CloudEnvironmentsRun,
  type CloudEnvironmentsState,
  type LibraryListing,
  type LibraryRun,
  type SharesState,
  type TailnetState,
  type DevicesRun,
  type DevicesRunResult,
  type DevicesState,
  type Domains,
  type MenuLayout,
  type HarnessesRun,
  type HarnessesState,
  type HostLists,
  type IntegrationsRun,
  type IntegrationsState,
  type ListRow,
  type ManagedInfo,
  type MuseumArtResult,
  type SettingsClient,
  type SettingsOpName,
  type SettingsOps,
  type SettingsPageAction,
  type SettingsStreams,
  type WireError,
  type WorkspaceBackground,
  SETTINGS_SENTENCES,
  type CustomizeTryOn,
  type JoinConsentSurface,
  type KeysState,
  type ModelsRun,
  type ModelsAccessRun,
  type ModelsAccessResult,
  type ModelsState,
  type AgentToolsCardRun,
  type AgentToolsCardState,
  type McpServersRun,
  type McpServersState,
  type HubRun,
  type HubState,
  type RowNoteData,
  type AgentSkillsRun,
  type AgentSkillsState,
  type AgentMcpRun,
  type AgentMcpState,
  type AgentHooksRun,
  type AgentHooksState,
  type AgentConfigAnswer,
  type AgentConfigRun,
  type AccountsRunReply,
  type DoctorReport,
  type DoctorRun,
  type LooksRun,
  type Standup,
  type ArchivedRun,
  type ArchivedState,
  type HelperAppsRun,
  type HelperAppsState,
  type ConnectionsRun,
  type ConnectionsState,
  type TailnetVMReply,
  type AutocloudAction,
  type AutocloudAnswer,
  type AutocloudState,
  type Checklist,
  type ChecklistFact,
  type PreviousBuild,
  type ClassicSwitch,
  type CreatedToken,
  type DeveloperTokensRun,
  type DeveloperTokensState,
  type CloudPlanLimits,
  type CloudInferenceChange,
  type VaultRun,
  type VaultRunReply,
  type VaultState,
  type CloudEnvironmentMethod,
} from "./ops";

/** Git repository metadata for a local project folder (matching the composer folder picker's `repos`). */
export type WorktreeProjectRepo = { root: string; top?: string; name: string; branch?: string; github?: string };

/** One GitHub repository reachable through the cmux GitHub App (`cmux.settings.worktree.github_repos`). */
export type ConnectedGitHubRepo = { fullName: string; isPrivate: boolean; defaultBranch?: string };

/** One Settings > Agents > Worktree Setup / Environments project: folder, name, saved recipe, optional git repo. */
export type WorktreeProject = { path: string; name: string; saved?: WorktreeRecipe; repo?: WorktreeProjectRepo };

function readWorktreeProjectRepo(raw: unknown): WorktreeProjectRepo | undefined {
  if (!raw || typeof raw !== "object") return undefined;
  const record = raw as { root?: unknown; top?: unknown; name?: unknown; branch?: unknown; github?: unknown };
  if (typeof record.root !== "string" || !record.root || typeof record.name !== "string" || !record.name) {
    return undefined;
  }
  return {
    root: record.root,
    top: typeof record.top === "string" && record.top ? record.top : record.root,
    name: record.name,
    ...(typeof record.branch === "string" && record.branch ? { branch: record.branch } : {}),
    ...(typeof record.github === "string" && record.github ? { github: record.github } : {}),
  };
}

/** `project.list`'s projects still on disk, paired with any git repository info the host attached. */
export function readWorktreeProjects(value: unknown): WorktreeProject[] {
  const payload = value as { projects?: unknown; repos?: unknown } | null;
  const list = payload?.projects;
  const repos =
    payload?.repos && typeof payload.repos === "object" ? (payload.repos as Record<string, unknown>) : undefined;
  if (!Array.isArray(list)) return [];
  return list.flatMap((item): WorktreeProject[] => {
    const project = item as { path?: unknown; name?: unknown; state?: unknown; overlay?: { worktree?: unknown } };
    if (typeof project.path !== "string" || !project.path || project.state === "missing") return [];
    const name = typeof project.name === "string" && project.name ? project.name : project.path;
    const saved = project.overlay?.worktree;
    const repo = repos ? readWorktreeProjectRepo(repos[project.path]) : undefined;
    return [
      {
        path: project.path,
        name,
        ...(saved && typeof saved === "object" ? { saved: readRecipe(saved) } : {}),
        ...(repo ? { repo } : {}),
      },
    ];
  });
}

/** A refusal meaning this build has no route for the op, not that the op failed. */
export function isUnsupported(error: WireError): boolean {
  return /(^|\.)(unknown_op|unsupported|operation\.unsupported)$/.test(error.code);
}

/** A refused write: `message` is a page string; `detail` is the owner's English text. */
export type RowError = { code: string; message: string; detail?: string };

export type SettingsState = {
  /** The first read finished (successfully or not). */
  loaded: boolean;
  /** Rows came from the owner; until then editors are read-only. */
  readable: boolean;
  connected: boolean;
  revision: number;
  rows: ReadonlyMap<string, ListRow>;
  diagnostics: ReadonlyMap<string, string[]>;
  /** Row notes by schema row: where a value comes from, why it does not draw (#44894). */
  notes: ReadonlyMap<string, RowNoteData[]>;
  /** Every problem of the last load, in file order. */
  problems: ReadonlyArray<{ path: string; message: string }>;
  managed: ReadonlyMap<string, ManagedInfo>;
  errors: ReadonlyMap<string, RowError>;
  domains: Domains;
  /** Spaces, machines and browser profiles; null until read or when the host has none. */
  host: HostLists | null;
  /** The host lists' first read finished, with data or an error (`host` stays null). */
  hostSettled: boolean;
  /** The Accounts part; null until read or when the host has none. */
  accounts: AccountsState | null;
  /** The Harnesses part (Settings > Agents); null until read or when absent. */
  harnesses: HarnessesState | null;
  /** The Devices part (Settings > Devices); null until read or when absent. */
  devices: DevicesState | null;
  /** Settings > Models; null until read or when absent. */
  models: ModelsState | null;
  modelsSettled: boolean;
  /** Theme colors by name (cmux.settings.theme.colors); null until read or when absent. */
  themeColors: ReadonlyMap<string, GhosttyTheme> | null;
};

/** The page's own state; no setting values. `settling`: the link dropped less than
 * `DISCONNECT_GRACE_MS` ago, so rows still draw as live (a daemon reconnect is one blip; Leo,
 * 2026-11-29: "every now andthen the settings page refreshes"). Writes still check `connected`. */
export type UiState = { connected: boolean; errors: ReadonlyMap<string, RowError>; settling?: boolean };

/** How long a dropped link may stay down before the page shows it. A reconnect inside it
 * changes nothing on screen. */
export const DISCONNECT_GRACE_MS = 5000;

/** Settings > Models' automatic re-reads while this Mac's connections are unavailable (acpmux not
 * up yet on the window's first open, cmux#74437): `delayMs` apart, and the first `quietReads`
 * unavailable reads draw as loading, not as the card's error. */
export type ModelsRetry = { delayMs: number; quietReads: number };
export const MODELS_RETRY: ModelsRetry = { delayMs: 2000, quietReads: 3 };
/** The longest wait between re-reads once the quiet reads are spent. */
const MODELS_RETRY_MAX_MS = 30_000;

/** What the query cache holds, as the page composes it. */
export type CacheView = {
  scope: ScopeData | undefined;
  /** The scope's first read finished (data or error). */
  scopeSettled: boolean;
  host: HostData | undefined;
  /** The host lists' first read finished (data or error). */
  hostSettled?: boolean;
  accounts: AccountsData | undefined;
  harnesses?: HarnessesData | undefined;
  devices?: DevicesData | undefined;
  models?: ModelsData | undefined;
  modelsSettled?: boolean;
  themeColors: ThemeColorsData | undefined;
};

export type WriteResult = { ok: true } | { ok: false; error: WireError };

/** Where the page opens things it does not edit itself (catalog actions). */
export type NativeTarget = "cmuxJSON";

/** `appearance.background`, set by the picker's host ops. */
const BACKGROUND = "appearance.background";

const emptyDomains: Domains = { themes: [], font_families: [], ui_font_families: [], sounds: [], recent_fonts: [] };

/** The page state from cache and UI state (shared by hooks and getSnapshot). */
export function composeState(ui: UiState, cache: CacheView): SettingsState {
  const scope = cache.scope;
  let rows = scope?.rows ?? new Map<string, ListRow>();
  const placement = rows.get(HARNESS_PLACEMENT_KEY);
  if (placement) {
    const legacy = cache.host?.harness_placement;
    const managed = placement.managed ?? scope?.managed.get(HARNESS_PLACEMENT_KEY);
    const value = resolveHarnessPlacement(placement.stored, legacy, managed ? placement.value : undefined);
    // A saved override is resettable even if it matches the inherited choice.
    const customized = harnessPlacement(placement.stored) !== null;
    if (value !== placement.value || customized !== placement.customized) {
      rows = new Map(rows).set(HARNESS_PLACEMENT_KEY, { ...placement, value, customized });
    }
  }
  return {
    loaded: cache.scopeSettled,
    readable: (scope?.rows.size ?? 0) > 0,
    connected: ui.connected || ui.settling === true,
    revision: scope?.revision ?? 0,
    rows,
    diagnostics: scope?.diagnostics ?? new Map(),
    notes: scope?.notes ?? new Map(),
    problems: scope?.problems ?? [],
    managed: scope?.managed ?? new Map(),
    errors: ui.errors,
    domains: scope?.domains ?? emptyDomains,
    host: cache.host ?? null,
    hostSettled: cache.host !== undefined || (cache.hostSettled ?? false),
    accounts: cache.accounts ?? null,
    harnesses: cache.harnesses ?? null,
    devices: cache.devices ?? null,
    models: cache.models ?? null,
    modelsSettled: cache.modelsSettled ?? false,
    themeColors: cache.themeColors ?? null,
  };
}

export type Reply<R> = { ok: true; value: R } | { ok: false; error: WireError };

export class SettingsStore {
  readonly queryClient: QueryClient;
  readonly transport: SettingsTransport;
  private ui: UiState = { connected: true, errors: new Map() };
  private readonly listeners = new Set<() => void>();
  private readonly unsubscribers: Array<() => void> = [];
  private readonly commandListeners = new Set<(command: PageCommand) => void>();
  /** Settings > Extensions cards awaiting `cmux.settings.extensions.changed`. */
  private readonly extensionListeners = new Set<() => void>();
  private disposed = false;
  /** Ends a disconnect's grace (``DISCONNECT_GRACE_MS``). */
  private graceTimer: ReturnType<typeof setTimeout> | undefined;
  private readonly modelsRetry: ModelsRetry;
  /** The next automatic Models re-read (``modelsRead``). */
  private modelsRetryTimer: ReturnType<typeof setTimeout> | undefined;
  /** Models reads in a row that found the connections unavailable. */
  private modelsMisses = 0;
  private readonly disconnectGraceMs: number;
  private openingThemeFile = false;
  private themeColorsRequested = false;
  /** The last composed state and its inputs (getSnapshot returns it while they are equal). */
  private composed: { ui: UiState; cache: CacheView; state: SettingsState } | null = null;
  /** The cache changed since `composed` was made: getSnapshot reads the cache again only then
   * (every row's useSyncExternalStore calls it on every render, so the read stays O(1)). */
  private cacheChanged = true;
  /** The newest revision a finished or running scope read is sure to show. */
  private covered = 0;
  /** The newest read of the user scope still out (`refresh`); an older one ends with it. */
  private reading: Promise<void> | null = null;
  /** Settings > Appearance's undo stack (appearanceHistory.ts): page state, never written. */
  readonly appearance = new AppearanceHistory();
  /** Appearance targets as they were when Appearance first showed this visit. */
  private appearanceOpened: TargetState[] | null = null;
  /** Running appearance steps (`trackAppearance`); inner ones record nothing. */
  private tracking = 0;
  /** The daemon's durable settings history (durableHistory.ts), newest first; null until read
   * or when unsupported (`durableUnsupported`), where undo stays the page's own. */
  private durable: DurableEntry[] | null = null;
  private durableUnsupported = false;
  /** Whether an appearance page showed: only then does a change re-read the history. */
  private durableWanted = false;
  /** The newest read started; an older read finishing later is dropped. */
  private durableReads = 0;
  /** Each card's last host answer, by the card's fixed name (`useCardMemory`): a section drawn
   * again shows it in its first frame while the card's mount read runs. One entry per card. */
  private readonly cardMemory = new Map<string, { account: string | null; value: unknown }>();

  constructor(
    private readonly client: SettingsClient,
    options: {
      transport?: SettingsTransport;
      queryClient?: QueryClient;
      disconnectGraceMs?: number;
      modelsRetry?: ModelsRetry;
    } = {},
  ) {
    this.disconnectGraceMs = options.disconnectGraceMs ?? DISCONNECT_GRACE_MS;
    this.modelsRetry = options.modelsRetry ?? MODELS_RETRY;
    this.transport = options.transport ?? pageTransport(client);
    this.queryClient = options.queryClient ?? createSettingsQueryClient();
    // Per-key reads, for cache observers and refetches.
    this.queryClient.setQueryDefaults(settingsKeys.scope("user"), {
      queryFn: this.scopeQuery().queryFn,
    });
    // The native states below arrive whole on every push (`cmux.settings.host.changed` carries
    // every host list when one changed) and JSON-parsed, so no part of a push is the object the
    // page already holds. Structural sharing keeps each unchanged part (a section, a row) the same
    // object as before, so a selector or memo that reads an unchanged part sees no change and its
    // card does not draw again; a push equal to the cache leaves the page state as it was.
    this.queryClient.setQueryDefaults(settingsKeys.host, {
      queryFn: () => this.native("cmux.settings.host.lists"),
      structuralSharing: true,
    });
    this.queryClient.setQueryDefaults(settingsKeys.accounts, {
      queryFn: () => this.native("cmux.settings.accounts.state"),
      structuralSharing: true,
    });
    this.queryClient.setQueryDefaults(settingsKeys.harnesses, {
      queryFn: () => this.native("cmux.settings.harnesses.state"),
      structuralSharing: true,
    });
    this.queryClient.setQueryDefaults(settingsKeys.devices, {
      queryFn: () => this.native("cmux.settings.devices.state"),
      structuralSharing: true,
    });
    // No observer watches this query (reads are fetchQuery/ensureQueryData), so a `refetchInterval`
    // never fires: the store schedules its own re-read while the connections are unavailable.
    this.queryClient.setQueryDefaults(settingsKeys.models, {
      queryFn: async () => {
        const models = await this.native("cmux.settings.models.state");
        this.modelsRead(models.personal.available);
        return models;
      },
      retry: false,
      structuralSharing: true,
    });
    this.queryClient.setQueryDefaults(settingsKeys.themeColors, {
      queryFn: async (): Promise<ThemeColorsData> =>
        new Map((await this.native("cmux.settings.theme.colors")).themes.map((theme) => [theme.name, theme])),
    });
    // Any cache change is a new page state.
    this.unsubscribers.push(
      this.queryClient.getQueryCache().subscribe(() => {
        this.cacheChanged = true;
        this.emit();
      }),
    );
  }

  /** Subscribes to changes and the connection, then reads everything once. */
  async start(): Promise<void> {
    // Subscribe all at once (one round trip), before the reads, so no change lands between.
    const listening = Promise.all([
      this.listen("cmux.settings.host.changed", (host) => this.queryClient.setQueryData(settingsKeys.host, host)),
      this.listen("cmux.settings.accounts.changed", (accounts) => {
        const prev = this.queryClient.getQueryData<AccountsState>(settingsKeys.accounts);
        this.queryClient.setQueryData(settingsKeys.accounts, accounts);
        const scopeOf = (state: AccountsState | undefined) =>
          `${state?.cmux.detail ?? ""}\0${state?.teams?.options.find((option) => option.active)?.id ?? ""}`;
        if (prev === undefined || scopeOf(prev) !== scopeOf(accounts)) {
          void this.queryClient.invalidateQueries({ queryKey: [...settingsKeys.all, "cloudInference"] });
          void this.queryClient.invalidateQueries({ queryKey: [...settingsKeys.all, "billing"] });
        }
      }),
      this.listen("cmux.settings.harnesses.changed", (harnesses) => {
        this.queryClient.setQueryData(settingsKeys.harnesses, harnesses);
        void this.queryClient.invalidateQueries({ queryKey: settingsKeys.modelHarnesses });
      }),
      this.listen("cmux.settings.devices.changed", (devices) =>
        this.queryClient.setQueryData(settingsKeys.devices, devices),
      ),
      this.listen("cmux.settings.models.changed", (models) => this.modelsPushed(models)),
      // Extension installed, removed or saved (hot reload): Extensions re-reads.
      this.listen("cmux.settings.extensions.changed", () => {
        for (const listener of this.extensionListeners) listener();
      }),
      // Key request arrived or ended: Keys re-reads its list (the event has no values).
      this.listen("cmux.settings.keys.changed", () =>
        this.queryClient.invalidateQueries({ queryKey: [...settingsKeys.all, "keys"] }),
      ),
      // A machine's failed update (its toast's Details shows why) shows at once in the Channels
      // card's row, in every channel's read.
      this.listen("cmux.settings.channels.machines.changed", (machines) =>
        this.queryClient.setQueriesData<ChannelsState | null>(
          { queryKey: [...settingsKeys.all, "channels"] },
          (state) => (state ? { ...state, machines } : state),
        ),
      ),
      // Switch or Go Back stages move every channel's read, so the card shows progress however
      // it started.
      this.listen("cmux.settings.channels.switch.changed", (progress) =>
        this.queryClient.setQueriesData<ChannelsState | null>(
          { queryKey: [...settingsKeys.all, "channels"] },
          (state) => (state ? { ...state, progress } : state),
        ),
      ),
      this.listen("cmux.page.command", (event) => {
        for (const listener of this.commandListeners) listener(event.command);
      }),
    ]);
    const stopTransport = await this.transport.subscribe({
      changed: (event) => {
        if (this.disposed) return;
        // Another writer changed these keys: older refusals no longer apply.
        if (event.keys.some((key) => this.ui.errors.has(key))) {
          const errors = new Map(this.ui.errors);
          for (const key of event.keys) errors.delete(key);
          this.updateUi({ errors });
        }
        // A read already showing this revision (this page's own write) is enough.
        void this.refresh(typeof event.revision === "number" ? event.revision : undefined);
        // Any writer's change is a new entry the bar's Undo may name.
        if (this.durableWanted) void this.refreshDurableHistory();
      },
      connection: (connected) => {
        if (this.disposed) return;
        if (!connected) return this.linkDown();
        // The host says the link's state once right after the subscribe reply (PageRouter.subscribe).
        // With the link never down that is no news: a read for it threw away the one start() had
        // out, and the page's first paint waited for a second. A link that was down reads again,
        // and so does a page with no values and no read out.
        const back = !this.ui.connected;
        this.linkUp(true);
        const { queryKey } = this.scopeQuery();
        if (back || (!this.reading && this.queryClient.getQueryData(queryKey) === undefined)) void this.refresh();
      },
    });
    if (this.disposed) stopTransport();
    else this.unsubscribers.push(stopTransport);
    await listening;
    await Promise.all([this.refresh(), this.refreshHost()]);
  }

  /** The user scope's query (one key per scope), read through the transport. */
  scopeQuery() {
    return {
      queryKey: settingsKeys.scope("user"),
      // A re-read keeps unchanged rows' objects, so a change renders only its own rows.
      structuralSharing: (previous: unknown, next: unknown) =>
        shareScope(previous as ScopeData | undefined, next as ScopeData),
      queryFn: async (): Promise<ScopeData> => {
        try {
          const read = scopeData(await this.transport.get("user"));
          if (!this.ui.connected) this.linkUp(false);
          return read;
        } catch (error) {
          if (error instanceof TransportError && error.code === "unavailable") this.linkDown();
          throw error;
        }
      },
    };
  }

  /** Re-reads the scope; the newest read wins (an in-flight one is cancelled first). With
   * `revision`, nothing is read if a finished or running read already shows it: each read builds
   * every row on the owner. */
  async refresh(revision?: number): Promise<boolean> {
    if (this.disposed) return false;
    if (revision !== undefined && revision <= this.covered) return true;
    // Any read starting now shows at least `revision`: the owner applied it before announcing.
    if (revision !== undefined) this.covered = revision;
    const { queryKey } = this.scopeQuery();
    let end!: () => void;
    const mine = new Promise<void>((resolve) => (end = resolve));
    this.reading = mine;
    await this.queryClient.cancelQueries({ queryKey, exact: true });
    const read = await this.queryClient.fetchQuery({ ...this.scopeQuery(), staleTime: 0 }).catch(() => undefined);
    if (read) this.covered = Math.max(this.covered, read.revision);
    // A failed or cancelled read covers nothing it did not show: the next announcement reads again.
    else this.covered = this.queryClient.getQueryData<ScopeData>(queryKey)?.revision ?? 0;
    end();
    // A read that began meanwhile cancelled this one: this ends with that read, so whoever waits
    // for the values (start(), and the page's first paint on it) never goes on with none. A first
    // open showed every control disabled at its default for a few refreshes that way (2026-12-08).
    for (let newest = this.reading; newest && newest !== mine; newest = this.reading) {
      await newest;
      if (newest === this.reading) break;
    }
    if (this.reading === mine) this.reading = null;
    // Cancelled by a newer read: that read's outcome is this one's.
    return read !== undefined || this.queryClient.getQueryState(queryKey)?.status === "success";
  }

  /** Re-reads the host lists (after an action, or when the host has no change stream). */
  async refreshHost(): Promise<void> {
    await this.fetchNative(settingsKeys.host);
  }

  /** Reads the Accounts part. */
  async refreshAccounts(): Promise<void> {
    await this.fetchNative(settingsKeys.accounts);
  }

  /** Reads the Devices part (a host without a device hub rejects; the part stays null). */
  async refreshDevices(): Promise<void> {
    await this.fetchNative(settingsKeys.devices);
  }

  /** Reads the theme colors once (the Theme section asks on first draw). */
  async loadThemeColors(): Promise<void> {
    // An observer creates the query before any read, so the cache cannot say "already asked".
    if (this.themeColorsRequested) return;
    this.themeColorsRequested = true;
    await this.queryClient.fetchQuery({ queryKey: settingsKeys.themeColors }).catch(() => undefined);
  }

  /** Sets one theme level of the active window, then re-reads the lists. */
  async setTheme(level: string, spec: string | null): Promise<void> {
    await this.trackAppearance(
      [],
      async () => {
        await this.request("cmux.settings.theme.set", { level, spec });
        await this.refreshHost();
      },
      { themes: true },
    );
  }

  /** Save as Ghostty Theme (cx-wqn5.1): the host writes `base` plus edits as user theme `name`. */
  async saveThemeFile(name: string, base: string, replace: boolean): Promise<Reply<{ name?: string }>> {
    return this.themeFileSaved(await this.request("cmux.settings.theme.save", { name, base, replace }));
  }

  /**
   * Import Theme File: the host asks for the file in the cmux picker (`{}` if cancelled). A name
   * in use answers `cmux.settings.theme.exists` with a `token`; retry with `token` and `replace`.
   */
  async importThemeFile(retry?: { token: string; replace: boolean }): Promise<Reply<{ name?: string }>> {
    return this.themeFileSaved(await this.request("cmux.settings.theme.import", retry ?? {}));
  }

  /**
   * Let Themes Set Colors: the host comments out the Ghostty config's own color lines and reloads;
   * the host lists then drop the notice.
   */
  async releaseThemeOverrides(): Promise<Reply<{ files: number }>> {
    const reply = await this.request("cmux.settings.theme.overrides.release", {});
    if (reply.ok) await this.refreshHost();
    return reply;
  }

  openThemeOverrides(): void {
    void this.request("cmux.settings.theme.overrides.open", {});
  }

  /** Open Theme File: the host opens the active theme file, first making one from the current
   * look. A failure shows on the Theme File row as "Could not open the theme file." ("could not be
   * changed" would be wrong), with the CLI's reason as detail. */
  async openThemeFile(): Promise<void> {
    // One at a time: a second click would race for the same new name (`my-look`) and report
    // "exists" for the first click's file.
    if (this.openingThemeFile) return;
    this.openingThemeFile = true;
    try {
      const reply = await this.request("cmux.settings.theme.file.open", {});
      this.setError(
        "appearance.themeFile",
        reply.ok ? null : { ...rowError(reply.error), message: t("settingsPage.theme.file.openFailed") },
      );
    } finally {
      this.openingThemeFile = false;
    }
  }

  /** After a theme file lands, re-read theme names and colors so every picker lists it. */
  private async themeFileSaved(reply: Reply<{ name?: string }>): Promise<Reply<{ name?: string }>> {
    if (reply.ok && reply.value.name) await Promise.all([this.refresh(), this.fetchNative(settingsKeys.themeColors)]);
    return reply;
  }

  /** Whether `text` is a theme spec the host accepts. */
  async acceptsTheme(text: string): Promise<boolean> {
    const reply = await this.request("cmux.settings.theme.accepts", { text });
    return reply.ok && reply.value.accepts;
  }

  /** The section's action buttons (empty if none); `hint` says what one does. */
  async sectionActions(
    section: string,
  ): Promise<Array<{ id: string; title: string; enabled: boolean; hint?: string | null }>> {
    const reply = await this.request("cmux.settings.section.actions", { section });
    return reply.ok ? reply.value : [];
  }

  /** Runs a section button (a registry action; the host allows only the sections' own). */
  runSectionAction(id: string): void {
    void this.request("cmux.app.action.run", { action: id });
  }

  /** Opens the cmux picker for folder list `key`; the host writes the chosen folders. */
  async addFolders(key: string): Promise<void> {
    const reply = await this.request("cmux.settings.folders.add", { key });
    if (!reply.ok) this.setError(key, rowError(reply.error));
    else await this.refresh();
  }

  /** Opens the cmux picker for the person's own image; the host copies it to the backgrounds
   * folder and sets it. */
  async chooseBackdropImage(): Promise<void> {
    await this.trackAppearance([BACKGROUND], async () => {
      const reply = await this.request("cmux.settings.backdrop.choose_image", {});
      // A file that is no picture or movie says so, like a link, not "Invalid value".
      if (!reply.ok)
        this.setError(
          BACKGROUND,
          isBackdropRefusal(reply.error.code)
            ? { ...rowError(reply.error), message: linkRefusal(reply.error.code) }
            : rowError(reply.error),
        );
      else await Promise.all([this.refresh(), this.refreshHost()]);
    });
  }

  /** Shuffle a Folder…: the app asks for a folder and shuffles its pictures (`folder:<path>`). */
  async chooseBackdropFolder(): Promise<void> {
    await this.trackAppearance([BACKGROUND], async () => {
      const reply = await this.request("cmux.settings.backdrop.image.folder", {});
      if (!reply.ok) this.setError(BACKGROUND, rowError(reply.error));
      else await Promise.all([this.refresh(), this.refreshHost()]);
    });
  }

  /** Choose in Finder…: the native macOS open panel (Leo: "be able to fall back to the actual findr
   * that's native"). A folder shuffles (`folder:<path>`); a picture or movie is used as a picked
   * file is. The host writes `appearance.background`, so the recents update as with the cmux picker. */
  async chooseBackdropInFinder(): Promise<void> {
    await this.trackAppearance([BACKGROUND], async () => {
      const reply = await this.request("cmux.settings.backdrop.image.finder", {});
      if (!reply.ok)
        this.setError(
          BACKGROUND,
          isBackdropRefusal(reply.error.code)
            ? { ...rowError(reply.error), message: linkRefusal(reply.error.code) }
            : rowError(reply.error),
        );
      else await Promise.all([this.refresh(), this.refreshHost()]);
    });
  }

  /** Downloads the image or movie at `url` and sets it (backgrounds plan phase 3). Resolves to
   * the picker's refusal code, or null on success. */
  async addBackdropLink(url: string): Promise<string | null> {
    return this.trackAppearance([BACKGROUND], async () => {
      const reply = await this.request("cmux.settings.backdrop.image.link", { url });
      if (!reply.ok) return reply.error.code || "cmux.settings.backdrop.download_failed";
      await Promise.all([this.refresh(), this.refreshHost()]);
      return null;
    });
  }

  /** Deletes one of the person's images; resolves to the bytes the rest take, or null. */
  async removeBackdropImage(id: string): Promise<number | null> {
    const reply = await this.request("cmux.settings.backdrop.image.remove", { id });
    if (!reply.ok) return null;
    await this.refreshHost();
    return reply.value.bytes;
  }

  /** Shows one of the person's images, or with no id the backgrounds folder, in Finder. */
  revealBackdropImage(id?: string): void {
    void this.request("cmux.settings.backdrop.image.reveal", id ? { id } : {});
  }

  /** Bytes the person's images take, and their folder; null when the host cannot say. */
  async backdropUsage(): Promise<{ bytes: number; folder: string | null } | null> {
    const reply = await this.request("cmux.settings.backdrop.image.usage", {});
    return reply.ok ? { bytes: reply.value.bytes, folder: reply.value.folder ?? null } : null;
  }

  /** Use My Screen Saver: the macOS aerial's background id, or null (classic saver or host
   * cannot say). */
  async screenSaverBackdrop(): Promise<{ id: string; pending: boolean } | null> {
    const reply = await this.request("cmux.settings.backdrop.image.screen_saver", {});
    return reply.ok && reply.value.id ? { id: reply.value.id, pending: reply.value.pending } : null;
  }

  /** Opens System Settings' Wallpaper pane, where macOS downloads wallpapers the picker lists
   * as not downloaded. macOS signals nothing when done, so lists re-read on window focus. */
  async openWallpaperSettings(): Promise<void> {
    window.addEventListener("focus", () => void this.refreshHost(), { once: true });
    await this.request("cmux.settings.backdrop.wallpaper_settings", {});
  }

  /** The workspace `id`'s own background; null if the host has none or the workspace is gone. */
  async workspaceBackground(id: string): Promise<WorkspaceBackground | null> {
    const reply = await this.request("cmux.settings.backdrop.workspace", { workspace: id });
    return reply.ok ? reply.value : null;
  }

  /** Saves workspace `id`'s own background; null follows appearance.background. One appearance
   * undo step. */
  async setWorkspaceBackground(id: string, value: string | null): Promise<boolean> {
    return this.trackWorkspace(id, "value", value, async () => {
      const reply = await this.request("cmux.settings.backdrop.workspace.set", {
        workspace: id,
        value,
      });
      if (!reply.ok) this.setError("appearance.background", rowError(reply.error));
      return reply.ok;
    });
  }

  /** Saves workspace `id`'s own glass tint over art; null follows All Workspaces' opacity. One
   * appearance undo step. */
  async setWorkspaceOpacity(id: string, opacity: number | null): Promise<boolean> {
    return this.trackWorkspace(id, "opacity", opacity, async () => {
      const reply = await this.request("cmux.settings.backdrop.workspace.set", {
        workspace: id,
        opacity,
      });
      if (!reply.ok) this.setError("appearance.backgroundOpacity", rowError(reply.error));
      return reply.ok;
    });
  }

  /** Runs a workspace write (`work`, true if the host took it) as one appearance step; the prior
   * value is read from the host, as the page holds no copy. */
  private async trackWorkspace(
    id: string,
    field: WorkspaceState["field"],
    value: WorkspaceState["value"],
    work: () => Promise<boolean>,
  ): Promise<boolean> {
    if (this.tracking > 0) return work();
    const was = await this.workspaceBackground(id);
    const ok = await work();
    if (!ok || !was) return ok;
    const state = (next: WorkspaceState["value"]): WorkspaceState => ({
      kind: "workspace",
      workspace: id,
      title: was.title,
      field,
      value: next,
    });
    const changes = diff([state(field === "value" ? was.value : (was.opacity ?? null))], [state(value)]);
    if (changes.length > 0)
      this.appearance.record({
        label: changeLabel(this.getSnapshot(), changes[0]!.after),
        changes,
        revisions: [],
        head: newestRevision(this.durable),
      });
    return ok;
  }

  private workspaceListeners = new Set<(workspace: string) => void>();

  /** Tells `listener` which workspace's background an undo or redo wrote, so a picker re-reads it. */
  onWorkspaceBackground(listener: (workspace: string) => void): () => void {
    this.workspaceListeners.add(listener);
    return () => this.workspaceListeners.delete(listener);
  }

  /** Previews a tint over workspace `id`'s art without saving (slider moving). */
  previewWorkspaceOpacity(id: string, opacity: number): void {
    if (this.ui.connected) void this.request("cmux.settings.backdrop.workspace.preview", { workspace: id, opacity });
  }

  /** Previews `value` in workspace `id` without saving; `undefined` ends every preview. */
  previewWorkspaceBackground(id: string, value: string | null | undefined): void {
    if (value === undefined)
      void this.request("cmux.settings.backdrop.workspace.preview", { workspace: id, end: true });
    else if (this.ui.connected) void this.request("cmux.settings.backdrop.workspace.preview", { workspace: id, value });
  }

  /** Browse More Art: works matching `query`, or null if the host could not search. */
  async searchMuseumArt(query: string): Promise<MuseumArtResult[] | null> {
    const reply = await this.request("cmux.settings.art.search", { query });
    return reply.ok ? reply.value.results : null;
  }

  /** Downloads work `key` and sets it as the background; false on failure. */
  async useMuseumArt(key: string): Promise<boolean> {
    return this.trackAppearance([BACKGROUND], async () => {
      const reply = await this.request("cmux.settings.art.use", { key });
      if (reply.ok) await Promise.all([this.refresh(), this.refreshHost()]);
      return reply.ok;
    });
  }

  /** Writes `text` to the pasteboard (a row's Copy Setting Key) via the host. */
  async copy(text: string): Promise<void> {
    await this.request("cmux.app.clipboard.write", { text });
  }

  revealSettingsFile(): void {
    void this.request("cmux.settings.file.reveal", {});
  }

  /** Settings > Mobile: remove one of the account's phones, then re-read the host lists. */
  async removePhone(id: string): Promise<void> {
    await this.request("cmux.settings.mobile.remove_phone", { id });
    await this.refreshHost();
  }

  /** Settings > Devices: removes a device from every store admitting it, then re-reads the lists. */
  async removeDevice(id: string): Promise<void> {
    await this.request("cmux.settings.devices.remove", { id });
    await this.refreshHost();
  }

  /** Settings > Devices: toggles a paired client's Full access, then re-reads the lists. */
  async setDeviceFullAccess(id: string, on: boolean): Promise<void> {
    await this.request("cmux.settings.devices.full_access", { id, on });
    await this.refreshHost();
  }

  /** Settings > Devices: toggles one of this joined Mac's consent switches, then re-reads the lists.
   * Returns the host's refusal (an on without the person's own click) or a ran reply's `error`
   * (busy), else null; a later failure shows in `devices_join.error`. */
  async setJoinConsent(surface: JoinConsentSurface, on: boolean): Promise<string | null> {
    const reply = await this.request("cmux.settings.devices.join_consent", { surface, on });
    await this.refreshHost();
    if (!reply.ok) return userMessage(reply.error, SETTINGS_SENTENCES);
    return reply.value.error || null;
  }

  /** Settings > Machines: toggles a Cloud machine's "Dedicated agent machine", then re-reads the lists. */
  async setMachineVmHost(id: string, on: boolean): Promise<void> {
    await this.request("cmux.settings.machines.vm_host", { id, on });
    await this.refreshHost();
  }

  /** Settings > Mobile: answers a phone's pairing request, then re-reads the lists. */
  async answerPair(id: string, allow: boolean): Promise<void> {
    await this.request("cmux.settings.mobile.answer_pair", { id, allow });
    await this.refreshHost();
  }

  /** Settings > Server: Restart… opens the host's confirm; nothing restarts without it. */
  async restartServer(kind: string, host: string | null): Promise<void> {
    await this.request("cmux.settings.server.restart", { kind, host });
  }

  /** Settings > Server: Pair opens the Server panel's pairing card. */
  async pairServer(): Promise<void> {
    await this.request("cmux.settings.server.pair", {});
  }

  /** Settings > Mobile: Allow (macOS's prompt) or Open System Settings for one grant the iPhone needs, then re-reads the lists. */
  async grantPhoneAccess(kind: string): Promise<void> {
    await this.request("cmux.settings.phone_access.grant", { kind });
    await this.refreshHost();
  }

  /** Settings > Mobile: this Mac was removed; allows iPhone connections again, then re-reads the lists. */
  async allowPhonesAgain(): Promise<void> {
    await this.request("cmux.settings.mobile.allow_again", {});
    await this.refreshHost();
  }

  /** Updates > App Update: runs a button, then re-reads the lists; false if the host refused. */
  async runAppUpdate(action: AppUpdateAction): Promise<boolean> {
    const reply = await this.request("cmux.settings.app_update.run", { action });
    await this.refreshHost();
    return reply.ok;
  }

  /** Updates > App Update's Go Back row; null if no build is kept or no updater. */
  async previousBuild(): Promise<PreviousBuild | null> {
    const reply = await this.request("cmux.settings.app_update.previous", {});
    return reply.ok ? reply.value : null;
  }

  /** That row's Go Back: the app restarts into the kept build; else the host's reason. */
  async goBackToPreviousBuild(build: string): Promise<string | null> {
    const reply = await this.request("cmux.settings.app_update.rollback", { build });
    return reply.ok ? null : userMessage(reply.error, SETTINGS_SENTENCES);
  }

  /** Updates > App Update's Switch to cmux Classic row; null if this app did not replace Classic. */
  async classicSwitch(): Promise<ClassicSwitch | null> {
    const reply = await this.request("cmux.settings.app_update.classic", {});
    return reply.ok ? reply.value : null;
  }

  /** That row's Switch to Classic: the host asks, then the app quits into Classic; else the host's reason (null: it ran or was cancelled). */
  async switchToClassic(): Promise<string | null> {
    const reply = await this.request("cmux.settings.app_update.switch_classic", {});
    return reply.ok ? null : userMessage(reply.error, SETTINGS_SENTENCES);
  }

  /** Updates > Web UI: Check Now or Roll Back, then re-reads the lists; false if refused. */
  async runWebUpdates(action: "check" | "rollback"): Promise<boolean> {
    const reply = await this.request(`cmux.settings.web_updates.${action}` as const, {});
    await this.refreshHost();
    return reply.ok;
  }

  /** General > Language: Relaunch so native menus take the Language; false if the host refused. */
  async runLanguageRelaunch(): Promise<boolean> {
    const reply = await this.request("cmux.settings.language.relaunch", {});
    return reply.ok;
  }

  /** Settings > Menus: saves `menu`'s arrangement (null resets), then re-reads the lists.
   * Throws the host's refusal (managed key, unreadable cmux.json). */
  async setContextMenuLayout(menu: string, layout: MenuLayout | null): Promise<void> {
    const reply = await this.request("cmux.settings.context_menus.set", { menu, layout });
    await this.refreshHost();
    if (!reply.ok) throw new TransportError(reply.error);
  }

  /** Settings > Menus: whether right-click menus end with Customize Menu…; throws a refusal. */
  async setShowCustomizeMenuItem(show: boolean): Promise<void> {
    const reply = await this.request("cmux.settings.context_menus.show_item", { show });
    await this.refreshHost();
    if (!reply.ok) throw new TransportError(reply.error);
  }

  /** One Accounts gesture; returns a Keychain save's failure text, else null. */
  async runAccounts(run: AccountsRun): Promise<string | null> {
    const reply = await this.request("cmux.settings.accounts.run", run);
    await this.refreshAccounts();
    if (!reply.ok) return userMessage(reply.error, SETTINGS_SENTENCES);
    return reply.value.error ?? null;
  }

  /** One in-place sign-in gesture (shared/signIn ACCOUNT_ACTIONS), returning the host's whole
   * answer; nothing is kept here (the one-time code stays in the card). The list refreshes after
   * a gesture that changes it. */
  async runAccountSignIn(run: AccountsRun): Promise<Reply<AccountsRunReply>> {
    const reply = await this.request("cmux.settings.accounts.run", run);
    if (run.action !== ACCOUNT_ACTIONS.start) await this.refreshAccounts();
    return reply;
  }

  /** Host calls for Agents > Chiefs (`cmux.chief.profile.*`, `cmux.chief.backend.*`): the Chief
   * editor reaches the owner through the host's page relay, as Home does. */
  readonly chiefCalls = {
    call: <R>(op: string, params: unknown): Promise<R> => this.client.call<R>(op, params),
  };

  /** The Slack row owns its TS state; the host forwards authenticated Cloud requests only. */
  readonly slackCalls = {
    call: <R>(op: string, params: unknown): Promise<R> => this.client.call<R>(op, params),
  };

  /** Settings > Cloud's live Cloud ops (`cmux.cloud.*`, `cmux.app.action.run` for confirmed ops). */
  readonly cloudCalls = {
    call: <R>(op: string, params: unknown): Promise<R> => this.client.call<R>(op, params),
    subscribe: <E>(stream: string, onEvent: (event: E) => void): Promise<() => void> =>
      this.client.subscribe<E>(stream, onEvent),
  };

  /** Settings > Updates' channels, with the way back to `ring` (the Channel row's value); null
   * when the host has no updater. */
  async channelsState(ring?: string): Promise<ChannelsState | null> {
    const reply = await this.request("cmux.settings.channels.state", ring ? { ring } : {});
    return reply.ok ? reply.value : null;
  }

  /** Settings > Updates' Go Back: the app restarts into the kept build; else the host's reason. */
  async channelsGoBack(ring: string, build: string): Promise<string | null> {
    const reply = await this.request("cmux.settings.channels.go_back", { ring, build });
    return reply.ok ? null : userMessage(reply.error, SETTINGS_SENTENCES);
  }

  /** A build row's Switch in Settings > Updates' Channels card; answers the host's refusal, else
   * null (success quits the app into that build). */
  async channelsSwitchBuild(build: string): Promise<string | null> {
    const reply = await this.request("cmux.settings.channels.switch_build", { build });
    return reply.ok ? null : userMessage(reply.error, SETTINGS_SENTENCES);
  }

  /** The Update button of a machine in Settings > Updates' row of other machines; answers the
   * host's refusal, else null (the row's push then shows it updating). */
  async channelsUpdateMachine(id: string): Promise<string | null> {
    const reply = await this.request("cmux.settings.channels.update_machine", { id });
    return reply.ok ? null : userMessage(reply.error, SETTINGS_SENTENCES);
  }

  /** Settings > Agents' state; null when the host has no Agents part. */
  async agentsState(): Promise<AgentsState | null> {
    const reply = await this.request("cmux.settings.agents.state", {});
    return reply.ok ? reply.value : null;
  }

  /** One Agents gesture; the error says why the host or the daemon refused. */
  async runAgents(run: AgentsRun): Promise<Reply<unknown>> {
    return this.request("cmux.settings.agents.run", run);
  }

  /** Live Agents state while the card is shown (the host watches acpmux only then). */
  async watchAgents(onState: (state: AgentsState) => void): Promise<() => void> {
    try {
      return await this.client.subscribe<AgentsState>("cmux.settings.agents.changed", (state) => {
        if (!this.disposed) onState(state);
      });
    } catch {
      return () => {};
    }
  }

  /** Settings > Agents > Agent integrations; null when the host has none. */
  async integrationsState(): Promise<IntegrationsState | null> {
    const reply = await this.request("cmux.settings.integrations.state", {});
    return reply.ok ? reply.value : null;
  }

  /** Settings > Agents > Agents on This Mac: one gesture (a refresh reads), and the card as it is
   * after it; null when the host has none. */
  async runAgentTools(run: AgentToolsCardRun): Promise<AgentToolsCardState | null> {
    const reply = await this.request("cmux.settings.agentTools.run", run);
    return reply.ok ? reply.value : null;
  }

  /** One Agent integrations gesture, then the part as it is after it (null: the host has none). */
  async runIntegrations(run: IntegrationsRun): Promise<IntegrationsState | null> {
    await this.request("cmux.settings.integrations.run", run);
    return this.integrationsState();
  }

  /** Settings > MCP Servers; null when the host has none. */
  async mcpServersState(): Promise<McpServersState | null> {
    const reply = await this.request("cmux.settings.mcp.state", {});
    return reply.ok ? reply.value : null;
  }

  /** One MCP Servers gesture, then the page as it is after it (null: the host has none). */
  async runMcpServers(run: McpServersRun): Promise<McpServersState | null> {
    await this.request("cmux.settings.mcp.run", run);
    return this.mcpServersState();
  }

  /** Settings > Integrations (the integrations hub); null when the host has none. */
  async hubState(): Promise<HubState | null> {
    const reply = await this.request("cmux.settings.hub.state", {});
    return reply.ok ? reply.value : null;
  }

  /** One Integrations gesture, then the card as it is after it (null: the host has none). */
  async runHub(run: HubRun): Promise<HubState | null> {
    await this.request("cmux.settings.hub.run", run);
    return this.hubState();
  }

  /** Settings > Developer (API tokens); null when the host has none. */
  async tokensState(): Promise<DeveloperTokensState | null> {
    const reply = await this.request("cmux.settings.tokens.state", {});
    return reply.ok ? reply.value : null;
  }

  /** One Developer gesture, then the card as it is after it. `created` is the new token, answered once. */
  async runTokens(
    run: DeveloperTokensRun,
  ): Promise<{ ok: boolean; state: DeveloperTokensState | null; created: CreatedToken | null }> {
    const reply = await this.request("cmux.settings.tokens.run", run);
    const created = reply.ok ? (reply.value?.created ?? null) : null;
    const ok = reply.ok && reply.value?.ok !== false;
    const state = await this.tokensState();
    if (reply.ok) return { ok, state, created };
    // Validation and bridge refusals never reach the provider's lastError. Preserve them across
    // the read so the card can explain the failed gesture, even if the host is no longer there.
    return {
      ok: false,
      created: null,
      state: {
        ...(state ?? {
          loading: false,
          problem: "unavailable",
          listError: null,
          platform: null,
          team: null,
          tokens: [],
          canManageTeamTokens: false,
          githubRules: null,
        }),
        error: { action: run.action, code: reply.error.code, message: userMessage(reply.error, SETTINGS_SENTENCES) },
      },
    };
  }

  /** Settings > Automations (Cloud automations); null when the host has none. */
  async autocloudState(): Promise<AutocloudState | null> {
    const reply = await this.request("cmux.settings.autocloud.state", {});
    return reply.ok ? reply.value : null;
  }

  /** One Automations action: the CLI's answer (a preview, a run log, a saved automation and a new
   * webhook's secret, once) and the card as it is after it. A refused call answers `{ok: false}`
   * with the host's words. */
  async runAutocloud(run: AutocloudAction): Promise<{ answer: AutocloudAnswer; state: AutocloudState | null }> {
    const reply = await this.request("cmux.settings.autocloud.run", run);
    const answer: AutocloudAnswer = reply.ok
      ? (reply.value ?? { ok: false })
      : { ok: false, error: { code: "host.refused", message: reply.error.message } };
    return { answer, state: await this.autocloudState() };
  }

  /** Settings > Connections (hosted MCP servers); null when the host has none. */
  async connectionsState(): Promise<ConnectionsState | null> {
    const reply = await this.request("cmux.settings.connections.state", {});
    return reply.ok ? reply.value : null;
  }

  /** One Connections gesture, then the card as it is after it (null: the host has none). */
  async runConnections(run: ConnectionsRun): Promise<ConnectionsState | null> {
    await this.request("cmux.settings.connections.run", run);
    return this.connectionsState();
  }

  /** Settings > Agents > Claude Code & Codex: one `agent-config settings` verb. Answers the
   * host's reply, or `{error}` in plain words when the call failed or the CLI refused (its own
   * message, which never carries a secret value). */
  async runAgentConfig(run: AgentConfigRun): Promise<AgentConfigAnswer | { error: string }> {
    const reply = await this.request("cmux.settings.agentConfig", run);
    if (!reply.ok) return { error: userMessage(reply.error, SETTINGS_SENTENCES) };
    const answer = reply.value ?? { code: "agentConfig", message: "" };
    if ("code" in answer && !("agent" in answer))
      return { error: answer.message || t("settingsWindow.agentConfig.error.notChanged") };
    return answer;
  }

  /** Settings > Agents > Claude Code & Codex > Skills; null when the host has none. */
  async agentSkillsState(): Promise<AgentSkillsState | null> {
    const reply = await this.request("cmux.settings.agentSkills.state", {});
    return reply.ok ? reply.value : null;
  }

  /** One Skills gesture, then the card as it is after it (null: the host has none). */
  async runAgentSkills(run: AgentSkillsRun): Promise<AgentSkillsState | null> {
    const reply = await this.request("cmux.settings.agentSkills.run", run);
    return reply.ok ? reply.value : this.agentSkillsState();
  }

  /** Settings > MCP Servers, Claude Code and Codex; null when the host has none. */
  async agentMcpState(): Promise<AgentMcpState | null> {
    const reply = await this.request("cmux.settings.agentMcp.state", {});
    return reply.ok ? reply.value : null;
  }

  /** One Claude Code / Codex MCP gesture, then the groups as they are after it (null: the host has none). */
  async runAgentMcp(run: AgentMcpRun): Promise<AgentMcpState | null> {
    await this.request("cmux.settings.agentMcp.run", run);
    return this.agentMcpState();
  }

  /** Settings > Agents > Claude Code & Codex > Hooks; null when the host has none. */
  async agentHooksState(): Promise<AgentHooksState | null> {
    const reply = await this.request("cmux.settings.agentHooks.state", {});
    return reply.ok ? reply.value : null;
  }

  /** One Hooks gesture; the host answers with the state after it (a refused gesture: the state as it is). */
  async runAgentHooks(run: AgentHooksRun): Promise<AgentHooksState | null> {
    const reply = await this.request("cmux.settings.agentHooks.run", run);
    return reply.ok ? reply.value : this.agentHooksState();
  }

  /** Reads Settings > Models (a host without it rejects, and the part stays null). */
  async refreshModels(): Promise<boolean> {
    return this.fetchNative(settingsKeys.models);
  }

  /** One Settings > Models gesture, then a fresh read of the part and the host's result. */
  async runModels(run: ModelsRun): Promise<{ failure: string | null; verificationFailed?: boolean }> {
    const reply = await this.request("cmux.settings.models.run", run);
    if (run.action !== "checkClaudeLogin" && run.action !== "checkGoogleLogin" && run.action !== "closeKeyPage")
      await this.refreshModels();
    return reply.ok
      ? { failure: reply.value.failure ?? null, verificationFailed: reply.value.verificationFailed }
      : {
          failure:
            run.action === "signOutClaude" && reply.error.code === "cmux.models.failed"
              ? t("settingsWindow.models.claude.signOutFailed")
              : userMessage(reply.error, SETTINGS_SENTENCES),
        };
  }

  /** Reads the provider's model list without refreshing or changing saved connections. */
  async checkModelsAccess(run: ModelsAccessRun): Promise<ModelsAccessResult> {
    const reply = await this.request("cmux.settings.models.run", run);
    if (!reply.ok) return { failure: userMessage(reply.error, SETTINGS_SENTENCES) };
    if (Array.isArray(reply.value.models)) return { models: reply.value.models };
    return { failure: reply.value.failure ?? t("settingsWindow.models.access.unavailable") };
  }

  /** One Harnesses gesture (Settings > Agents), then a fresh read of the part. */
  async runHarnesses(run: HarnessesRun): Promise<Reply<unknown>> {
    const reply = await this.request("cmux.settings.harnesses.run", run);
    await this.fetchNative(settingsKeys.harnesses);
    return reply;
  }

  /** Settings > Cloud > Cloud Environments: one request of the shared Cloud environment editor. Rejects
   * with the host's `{code, message}`, which the editor maps to its own sentences. */
  async cloudEnvironment<T>(method: CloudEnvironmentMethod, params: Record<string, unknown> = {}): Promise<T> {
    const reply = await this.request("cmux.settings.cloud_environment", { method, params });
    if (!reply.ok) throw reply.error;
    return reply.value as T;
  }

  /** Settings > Accounts > Cloud Environments: the host's state (null when the host has none). */
  async environments(): Promise<CloudEnvironmentsState | null> {
    const reply = await this.request("cmux.settings.environments.state", {});
    return reply.ok ? reply.value : null;
  }

  /** Settings > Cloud > Environment: the vault's entries and grants, null when the host has none. */
  async vault(): Promise<VaultState | null> {
    const reply = await this.request("cmux.settings.vault.state", {});
    return reply.ok ? reply.value : null;
  }

  /** One vault write: the host's answer, or its refusal as `error` (`code` names it). */
  async runVault(run: VaultRun): Promise<VaultRunReply> {
    const reply = await this.request("cmux.settings.vault.run", run);
    return reply.ok ? (reply.value ?? {}) : { error: reply.error.message, code: reply.error.code };
  }

  /** Settings > Agents > Worktree Setup: the session host's projects with their saved recipes,
   * or the host's refusal (a build whose page relay does not reach `project.list`). */
  async worktreeProjects(): Promise<{ projects: WorktreeProject[]; error: string | null; unavailable: boolean }> {
    const reply = await this.request("cmux.settings.worktree.list", { limit: 200 });
    if (!reply.ok)
      return {
        projects: [],
        error: userMessage(reply.error, SETTINGS_SENTENCES),
        unavailable: isUnsupported(reply.error),
      };
    return { projects: readWorktreeProjects(reply.value), error: null, unavailable: false };
  }

  /** Project favicon / GitHub owner avatar / framework glyph for a folder or GitHub `owner/repo`. */
  async projectIcon(params: { path?: string; repo?: string }): Promise<ProjectIcon> {
    if (!params.path && !params.repo) return {};
    const reply = await this.request("cmux.settings.worktree.icon", params);
    if (!reply.ok || !reply.value || typeof reply.value !== "object") return {};
    const { src, glyph } = reply.value as { src?: unknown; glyph?: unknown };
    return {
      ...(typeof src === "string" && src.startsWith("data:image/") ? { src } : {}),
      ...(PROJECT_GLYPHS.includes(glyph as ProjectGlyphName) ? { glyph: glyph as ProjectGlyphName } : {}),
    };
  }

  /** Native macOS folder picker for Settings > Environments (`Add folder…`). */
  async pickWorktreeFolder(): Promise<{ project: WorktreeProject | null; unsupported: boolean }> {
    const reply = await this.request("cmux.settings.worktree.pick_folder", {});
    if (!reply.ok) return { project: null, unsupported: isUnsupported(reply.error) };
    const value = reply.value as { path?: unknown; name?: unknown; repo?: unknown } | null;
    if (!value || typeof value.path !== "string" || !value.path) return { project: null, unsupported: false };
    const name = typeof value.name === "string" && value.name ? value.name : value.path;
    const repo = readWorktreeProjectRepo(value.repo);
    return { project: { path: value.path, name, ...(repo ? { repo } : {}) }, unsupported: false };
  }

  /** Connected GitHub repositories reachable through the cmux GitHub App for Settings > Environments. */
  async worktreeGitHubRepos(
    query?: string,
  ): Promise<{ repos: ConnectedGitHubRepo[]; truncated: boolean; connected: boolean; unsupported: boolean }> {
    const reply = await this.request("cmux.settings.worktree.github_repos", query ? { query } : {});
    if (!reply.ok) {
      return { repos: [], truncated: false, connected: false, unsupported: isUnsupported(reply.error) };
    }
    const value = reply.value as { repos?: unknown; truncated?: unknown; connected?: unknown } | null;
    const raw = Array.isArray(value?.repos) ? value.repos : [];
    const repos: ConnectedGitHubRepo[] = raw.flatMap((entry) => {
      if (!entry || typeof entry !== "object") return [];
      const row = entry as { full_name?: unknown; private?: unknown; default_branch?: unknown };
      if (typeof row.full_name !== "string" || !row.full_name.includes("/")) return [];
      return [
        {
          fullName: row.full_name,
          isPrivate: row.private !== false,
          ...(typeof row.default_branch === "string" && row.default_branch
            ? { defaultBranch: row.default_branch }
            : {}),
        },
      ];
    });
    return {
      repos,
      truncated: value?.truncated === true,
      connected: value?.connected === true,
      unsupported: false,
    };
  }

  /** The recipe a new worktree of the project at `path` gets, and what each source says. */
  async worktreeRecipe(path: string): Promise<{ recipe: ResolvedWorktreeRecipe | null; error: string | null }> {
    const reply = await this.request("cmux.settings.worktree.read", { path });
    if (!reply.ok) return { recipe: null, error: userMessage(reply.error, SETTINGS_SENTENCES) };
    return { recipe: readSetupReply(reply.value)?.recipe ?? null, error: null };
  }

  /** Saves the project's own recipe (null clears it); the host's failure text, else null. */
  async saveWorktreeRecipe(path: string, worktree: WorktreeRecipe | null): Promise<string | null> {
    const reply = await this.request("cmux.settings.worktree.save", {
      path,
      worktree,
      idempotency_key: newIdempotencyKey(),
    });
    return reply.ok ? null : userMessage(reply.error, SETTINGS_SENTENCES);
  }

  /** Settings > Extensions: every installed extension whose manifest declares settings, or the
   * host's refusal (`unavailable` when this build's host cannot reach them). */
  async extensionSettings(): Promise<{ apps: ExtensionSettings[]; error: string | null; unavailable: boolean }> {
    const reply = await this.request("cmux.settings.extensions.list", {});
    if (!reply.ok)
      return { apps: [], error: userMessage(reply.error, SETTINGS_SENTENCES), unavailable: isUnsupported(reply.error) };
    return { apps: readExtensionSettings(reply.value), error: null, unavailable: false };
  }

  /** Runs `listener` each time the installed extensions change: an install, a removal, a hide, or a
   * save of an extension's manifest that the daemon reloaded. */
  onExtensionsChanged(listener: () => void): () => void {
    this.extensionListeners.add(listener);
    return () => this.extensionListeners.delete(listener);
  }

  /** Changes settings of one extension (`null` resets a key): the values it now runs with, or the
   * daemon's refusal text. The running extension hears the change at once. */
  async setExtensionSettings(
    app: string,
    values: Record<string, unknown>,
  ): Promise<{ values: Record<string, unknown> | null; error: string | null }> {
    const reply = await this.request("cmux.settings.extensions.set", {
      app,
      values,
      idempotency_key: newIdempotencyKey(),
    });
    if (!reply.ok) {
      // The daemon's reason is English, for the log; the row shows ours.
      const sentences = { ...SETTINGS_SENTENCES, "cmux.apps.settings.invalid": t("settingsPage.extensions.invalid") };
      return { values: null, error: userMessage(reply.error, sentences) };
    }
    const answered = (reply.value as { values?: unknown } | null)?.values;
    const next = answered && typeof answered === "object" ? (answered as Record<string, unknown>) : null;
    return { values: next, error: null };
  }

  /** One Cloud Environments gesture, then the fresh state; the host's failure text, else null. */
  async runEnvironments(
    run: CloudEnvironmentsRun,
  ): Promise<{ state: CloudEnvironmentsState | null; failed: boolean; unsupported: boolean }> {
    const reply = await this.request("cmux.settings.environments.run", run);
    const state = await this.environments();
    const error = reply.ok ? reply.value?.error : reply.error.message;
    const listUnavailable = "cloud.environment.list is not available yet";
    const unsupported =
      state?.unsupported === true ||
      (run.action === "refresh" &&
        (error === listUnavailable || state?.error === listUnavailable || (!reply.ok && isUnsupported(reply.error))));
    return {
      state,
      unsupported,
      failed: !unsupported && (!reply.ok || Boolean(error || state?.error) || state === null),
    };
  }

  /** The customization being tried on, after running `verb` (Keep, Revert Now); null when none is,
   * or the host has no CLI. A status read is also the look that reverts a try-on whose time is up. */
  async customize(verb: "status" | "keep" | "revert"): Promise<CustomizeTryOn | null> {
    if (verb !== "status") await this.request("cmux.settings.customize.run", { verb });
    const reply = await this.request("cmux.settings.customize.run", { verb: "status" });
    return reply.ok ? (reply.value?.try_on ?? null) : null;
  }

  /** Settings > Accounts > Billing: the plan and this period's meters; the refusal when the host
   * has no Billing part, the switch is off or the read failed. */
  async billingSummary(): Promise<Reply<BillingSummary>> {
    return this.request("cmux.settings.billing.summary", {});
  }

  /** Settings > Models > Included models: the backend's inference status; the refusal where the host has none. */
  async cloudInference(): Promise<Reply<InferenceTiers>> {
    return this.request("cmux.settings.cloud.inference.get", {});
  }

  /** The person's click there: agree, revoke, or the team admin's switch; the status after it. */
  async cloudInferenceSet(change: CloudInferenceChange): Promise<Reply<InferenceTiers>> {
    return this.request("cmux.settings.cloud.inference.set", { change });
  }

  /** Settings > Cloud > Default Machine Size: the active team's Cloud plan limits; null when unavailable. */
  async cloudPlan(): Promise<CloudPlanLimits | null> {
    const reply = await this.request("cmux.settings.cloud.plan.get", {});
    return reply.ok ? reply.value : null;
  }

  /** Settings > Team > Compute: the team's Cloud allotment and the scheduler's proposal; null when
   * the host has no Compute part or the read failed. */
  async allotment(): Promise<AllotmentView | null> {
    const reply = await this.request("cmux.settings.cloud.allotment.get", {});
    return reply.ok ? reply.value : null;
  }

  /** Settings > Team > Compute, an admin's one click: the view after it, or the host's refusal text. */
  async setAllotment(run: AllotmentSet): Promise<{ view: AllotmentView | null; error: string | null }> {
    const reply = await this.request("cmux.settings.cloud.allotment.set", run);
    return reply.ok
      ? { view: reply.value, error: null }
      : { view: null, error: userMessage(reply.error, SETTINGS_SENTENCES) };
  }

  /** Settings > Privacy and Security > Shared Links: this Mac's chat shares; null when the host has
   * no shares part or the read failed. */
  async shares(): Promise<SharesState | null> {
    const reply = await this.request("cmux.settings.shares.list", {});
    return reply.ok ? reply.value : null;
  }

  /** Settings > Sidebar > Archived Workspaces: the archived rows; null when the host has no list or the
   * read failed. */
  async archived(): Promise<ArchivedState | null> {
    const reply = await this.request("cmux.settings.archived.list", {});
    return reply.ok ? reply.value : null;
  }

  /** Opens, restores or deletes one archived row; the refusal's text, else null. */
  async runArchived(run: ArchivedRun): Promise<string | null> {
    const reply = await this.request("cmux.settings.archived.run", run);
    if (!reply.ok) return userMessage(reply.error, SETTINGS_SENTENCES);
    return reply.value?.error ?? null;
  }

  /** Settings > Extensions > Helper Apps: the helpers a person can open; null when the host has no list or
   * the read failed. */
  async helperApps(): Promise<HelperAppsState | null> {
    const reply = await this.request("cmux.settings.helpers.list", {});
    return reply.ok ? reply.value : null;
  }

  /** Opens a helper in a pane, or removes an added one; the refusal's text, else null. */
  async runHelperApp(run: HelperAppsRun): Promise<string | null> {
    const reply = await this.request("cmux.settings.helpers.run", run);
    if (!reply.ok) return userMessage(reply.error, SETTINGS_SENTENCES);
    return reply.value?.error ?? null;
  }

  /** Appearance > Customization Library: one `cmux customize library` verb. Answers the
   * library after it (null when the host has no CLI or did not answer) and the CLI's refusal in its
   * own words (a toggle while a preview is open), else null. */
  async customizeLibrary(run: LibraryRun): Promise<{ library: LibraryListing | null; refusal: string | null }> {
    const reply = await this.request("cmux.settings.customize.library", run);
    // A read the host could not run (no CLI in this build) draws the card's own Unavailable line.
    if (!reply.ok)
      return { library: null, refusal: run.verb === "list" ? null : userMessage(reply.error, SETTINGS_SENTENCES) };
    const answer = reply.value ?? {};
    const refusal = answer.library
      ? null
      : (answer.message ?? (answer.code ? t("settingsPage.customizeLibrary.notChanged") : null));
    return { library: answer.library ?? null, refusal };
  }

  /** Settings > Accounts > Delete Account: the app's dialog, then the deletion and sign-out. The reply's
   * `message` is the refusal in the person's words (`cmux.page.cancelled` when they said no on the dialog). */
  async deleteAccount(confirmation: string): Promise<Reply<{ deleted: boolean }> & { message: string }> {
    const reply = await this.request("cmux.settings.account.delete", { confirmation });
    return { ...reply, message: reply.ok ? "" : userMessage(reply.error, SETTINGS_SENTENCES) };
  }

  /** Settings > Appearance > Looks: one `cmux setup` verb. Answers its JSON, the consent card an
   * install without `yes` answers, or the CLI's refusal in its own words; null when the host has no
   * Looks part or no CLI (a call it could not run), so the card draws nothing. */
  async looks(run: LooksRun): Promise<LooksOutcome | null> {
    const reply = await this.request("cmux.settings.looks", run);
    if (!reply.ok) {
      if (run.verb === "gallery" || run.verb === "preview") return null;
      return { kind: "refusal", code: reply.error.code, message: userMessage(reply.error, SETTINGS_SENTENCES) };
    }
    return readLooksAnswer(reply.value);
  }

  /** Settings > Customize's Standup: every library entry as one line (`cmux customize library
   * standup`); null when the host cannot run it (an older build, no CLI). */
  async customizeStandup(): Promise<Standup | null> {
    const reply = await this.request("cmux.settings.customize.library", { verb: "standup" });
    return reply.ok ? (reply.value?.standup ?? null) : null;
  }

  /** Settings > General > Customize cmux: the checklist and progress, with `has` the connections the
   * page knows of; null when the host has no CLI or did not answer. */
  async customizeChecklist(has: ChecklistFact[]): Promise<Checklist | null> {
    const reply = await this.request("cmux.settings.customize.checklist", { has });
    return reply.ok ? (reply.value?.checklist ?? null) : null;
  }

  /** Personalization > Customization Problems: one `cmux customize doctor` verb (or `doctor-open`,
   * which the host runs). Answers the report after it (null when the host has no CLI, did not answer
   * one, or for `doctor-open`), the CLI's refusal in its own words (an unknown id, a fix it does not
   * offer), else null, and a fix's one line. */
  async customizeDoctor(
    run: DoctorRun,
  ): Promise<{ doctor: DoctorReport | null; refusal: string | null; said: string | null }> {
    const reply = await this.request("cmux.settings.customize.library", run);
    // A host that cannot run the doctor (an older build, no CLI) shows no card and no notice.
    if (!reply.ok)
      return {
        doctor: null,
        refusal: run.verb === "doctor" ? null : userMessage(reply.error, SETTINGS_SENTENCES),
        said: null,
      };
    const answer = reply.value ?? {};
    const refused = answer.code !== undefined || answer.message !== undefined;
    const refusal = refused ? (answer.message ?? t("settingsPage.customizeDoctor.notChanged")) : null;
    const said = answer.fixed?.said ?? (answer.recovered ? answer.recovered.said.join(" ") : null);
    return { doctor: answer.doctor ?? null, refusal, said: said || null };
  }

  /** Settings > Keys: this Mac's keys and the requests waiting for the person; null when the host
   * has no keys part or the read failed. */
  async keys(): Promise<KeysState | null> {
    const reply = await this.request("cmux.settings.keys.list", {});
    return reply.ok ? reply.value : null;
  }

  /** Answers key request `requestID` with `value`, which goes to the host and nowhere else (the
   * store keeps no copy); the host's refusal text, else null. */
  async answerKeyRequest(requestID: string, value: string): Promise<string | null> {
    const reply = await this.request("cmux.settings.keys.answer", { request_id: requestID, value });
    return reply.ok ? null : userMessage(reply.error, SETTINGS_SENTENCES);
  }

  /** Declines key request `requestID`; the host's refusal text, else null. */
  async declineKeyRequest(requestID: string): Promise<string | null> {
    const reply = await this.request("cmux.settings.keys.decline", { request_id: requestID });
    return reply.ok ? null : userMessage(reply.error, SETTINGS_SENTENCES);
  }

  /** Revokes key `id`; the host's refusal text, else null. */
  async revokeKey(id: string): Promise<string | null> {
    const reply = await this.request("cmux.settings.keys.revoke", { id });
    return reply.ok ? null : userMessage(reply.error, SETTINGS_SENTENCES);
  }

  /** Settings > Server > This Mac on Your Tailnet: one `_acpmux/tailnet/<verb>` the app relays; the node's
   * snapshot, or null when acpmux has no tailnet, did not take the person's proof, or the host refused. */
  async tailnet(verb: "state" | "start" | "login" | "logout"): Promise<TailnetState | null> {
    const reply = await this.request(`cmux.settings.tailnet.${verb}`, {});
    return reply.ok ? reply.value : null;
  }

  /** Adds one Cloud machine to the person's tailnet. The key is sent once and the page drops it after this call. */
  async joinTailnetVM(params: SettingsOps["cmux.settings.tailnet.joinVM"][0]): Promise<TailnetVMReply> {
    const reply = await this.request("cmux.settings.tailnet.joinVM", params);
    return reply.ok ? reply.value : { ok: false, error: userMessage(reply.error, SETTINGS_SENTENCES) };
  }

  /** Connects the person's one stable node through one Cloud machine (RFD 0169). The key is sent once. */
  async connectTailnetVM(params: SettingsOps["cmux.settings.tailnet.connectVM"][0]): Promise<TailnetVMReply> {
    const reply = await this.request("cmux.settings.tailnet.connectVM", params);
    return reply.ok ? reply.value : { ok: false, error: userMessage(reply.error, SETTINGS_SENTENCES) };
  }

  /** The policy lines the Connect sheet shows; null when the CLI did not answer them. */
  async tailnetACL(tag?: string): Promise<string | null> {
    const reply = await this.request("cmux.settings.tailnet.acl", tag ? { tag } : {});
    return reply.ok && reply.value.ok && reply.value.acl ? reply.value.acl : null;
  }

  /** Removes one Cloud machine from the person's tailnet. */
  async leaveTailnetVM(vm: string): Promise<TailnetVMReply> {
    const reply = await this.request("cmux.settings.tailnet.leaveVM", { vm });
    return reply.ok ? reply.value : { ok: false, error: userMessage(reply.error, SETTINGS_SENTENCES) };
  }

  /** Revokes each share in `ids` in turn (one for Revoke, every live one for Revoke All); the first
   * refusal's text, else null. Every id is tried even after a refusal, so one stuck share never
   * keeps the rest open. */
  async revokeShares(ids: readonly string[]): Promise<string | null> {
    let error: string | null = null;
    for (const id of ids) {
      const reply = await this.request("cmux.settings.shares.revoke", { share_id: id });
      if (!reply.ok) error ??= userMessage(reply.error, SETTINGS_SENTENCES);
    }
    return error;
  }

  /** One Devices gesture, then a fresh read of the part; answers the host's result (a refusal
   * as its `error` text). Secrets in a relay draft pass through here and are never kept. */
  async runDevices(run: DevicesRun): Promise<DevicesRunResult> {
    const reply = await this.request("cmux.settings.devices.run", run);
    await this.refreshDevices();
    if (!reply.ok) return { error: userMessage(reply.error, SETTINGS_SENTENCES), ok: false };
    return reply.value ?? {};
  }

  /** A wish no setting answers: the Customize chat (`customize.open`, the palette's Customize…)
   * opens with `/customize WORDS` in its composer, so Return sends it and the agent changes cmux
   * while the person watches. */
  async askCmux(words: string): Promise<Reply<unknown>> {
    return this.runAction("customize.open", { draft: `/customize ${words.trim().replace(/\s+/g, " ")}` });
  }

  /** Runs one of the page's catalog actions (`target` is `kind:id`), then re-reads the lists. */
  async runAction(
    action: SettingsPageAction,
    args: Record<string, unknown> = {},
    target?: string,
  ): Promise<Reply<unknown>> {
    const reply = await this.request("cmux.app.action.run", target ? { action, args, target } : { action, args });
    await this.refreshHost();
    return reply;
  }

  /** Who the page's account is: its name, its address and its active team, null before the host
   * sent its accounts. A card stamps what it remembers with the account it was drawn for. */
  cardAccount(): string | null {
    const accounts = this.queryClient.getQueryData<AccountsState>(settingsKeys.accounts);
    if (!accounts) return null;
    const team = accounts.teams?.options.find((option) => option.active)?.id ?? null;
    return JSON.stringify([accounts.cmux.name ?? null, accounts.cmux.detail, team]);
  }

  /** The card's last host answer (`useCardMemory`), undefined before its first. An answer kept for
   * another account (a sign-out, a sign-in or a team switch since) is someone else's: it is dropped,
   * and the card waits for its own read, as on a first visit. */
  recallCard<T>(card: string): T | undefined {
    this.forgetOtherAccounts(this.cardAccount());
    return this.cardMemory.get(card)?.value as T | undefined;
  }

  /** Keeps `value` for `card`, stamped with `account`: the account the card was drawn for, so an
   * answer that lands after a switch is never kept as the new account's. */
  rememberCard(card: string, account: string | null, value: unknown): void {
    const now = this.cardAccount();
    this.forgetOtherAccounts(now);
    if (account === now) this.cardMemory.set(card, { account, value });
  }

  private forgetOtherAccounts(account: string | null): void {
    for (const [card, kept] of this.cardMemory) if (kept.account !== account) this.cardMemory.delete(card);
  }

  dispose(): void {
    this.disposed = true;
    this.cardMemory.clear();
    clearTimeout(this.graceTimer);
    clearTimeout(this.modelsRetryTimer);
    for (const unsubscribe of this.unsubscribers.splice(0)) unsubscribe();
    this.listeners.clear();
    this.commandListeners.clear();
    this.extensionListeners.clear();
    this.queryClient.clear();
  }

  /** The UI state's subscription (the cache has its own; useSettingsState reads both). */
  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  };

  getUi = (): UiState => this.ui;

  /** The cache as the page composes it, read outside React (keyboard commands, tests). */
  cacheView(): CacheView {
    const scopeState = this.queryClient.getQueryState(settingsKeys.scope("user"));
    const hostState = this.queryClient.getQueryState(settingsKeys.host);
    const modelsState = this.queryClient.getQueryState<ModelsData>(settingsKeys.models);
    return {
      scope: this.overlaid(this.queryClient.getQueryData<ScopeData>(settingsKeys.scope("user"))),
      scopeSettled: scopeState !== undefined && scopeState.status !== "pending",
      host: this.queryClient.getQueryData<HostData>(settingsKeys.host),
      hostSettled: hostState !== undefined && hostState.status !== "pending",
      accounts: this.queryClient.getQueryData<AccountsData>(settingsKeys.accounts),
      harnesses: this.queryClient.getQueryData<HarnessesData>(settingsKeys.harnesses),
      devices: this.queryClient.getQueryData<DevicesData>(settingsKeys.devices),
      models: this.queryClient.getQueryData<ModelsData>(settingsKeys.models),
      modelsSettled:
        modelsState !== undefined &&
        modelsState.status !== "pending" &&
        modelsState.fetchStatus !== "fetching" &&
        // An unavailable read the store is still quietly re-reading draws as loading.
        !(
          this.modelsMisses > 0 &&
          this.modelsMisses <= this.modelsRetry.quietReads &&
          this.modelsRetryTimer !== undefined
        ),
      themeColors: this.queryClient.getQueryData<ThemeColorsData>(settingsKeys.themeColors),
    };
  }

  /** The page's state; the same object until the UI state or a cached part changes, so
   * useSyncExternalStore subscribers render only on a real change. */
  getSnapshot = (): SettingsState => {
    const last = this.composed;
    if (last && last.ui === this.ui && !this.cacheChanged) return last.state;
    this.cacheChanged = false;
    const cache = this.cacheView();
    if (
      last &&
      last.ui === this.ui &&
      last.cache.scope === cache.scope &&
      last.cache.scopeSettled === cache.scopeSettled &&
      last.cache.host === cache.host &&
      last.cache.hostSettled === cache.hostSettled &&
      last.cache.accounts === cache.accounts &&
      last.cache.harnesses === cache.harnesses &&
      last.cache.devices === cache.devices &&
      last.cache.models === cache.models &&
      last.cache.modelsSettled === cache.modelsSettled &&
      last.cache.themeColors === cache.themeColors
    )
      return last.state;
    const state = composeState(this.ui, cache);
    this.composed = { ui: this.ui, cache, state };
    return state;
  };

  /** Dispatcher commands (find, back, forward, reset) for the mounted page. */
  onCommand(listener: (command: PageCommand) => void): () => void {
    this.commandListeners.add(listener);
    return () => this.commandListeners.delete(listener);
  }

  set(key: string, value: unknown): Promise<WriteResult> {
    return this.commit({ kind: "set", key, value });
  }

  reset(key: string): Promise<WriteResult> {
    return this.commit({ kind: "reset", key });
  }

  /** One row's write. The new value shows before this returns (synchronously): an Appearance step
   * stages it right after reading its "before" state, ahead of the history read the step waits for,
   * so no control waits on a round trip to move (the Text size rail did, 2026-12-15). */
  private commit(write: Exclude<Write, { kind: "resetAll" }>): Promise<WriteResult> {
    if (!tracksAppearance(write.key)) return this.write(write);
    let staged: Staged | null | undefined;
    return this.trackAppearance(
      [write.key],
      () => this.write(write, staged),
      {},
      () => {
        staged = this.stage(write);
      },
    );
  }

  /**
   * Runs `work` (a write, a host op that sets the background, a theme level) as one step of
   * Appearance's undo stack: the states of `keys` (and the keys their writes also change, and with
   * `themes` the theme levels) are read before and after it, and what changed is recorded, named
   * `label` or by the first change ("Background → Shuffle Paintings"). Other parts of Appearance (the
   * Theme pane's rotation) call it to make their changes undoable too.
   */
  async trackAppearance<T>(
    keys: readonly string[],
    work: () => Promise<T>,
    options: { label?: string; themes?: boolean } = {},
    /** Runs right after the "before" read, before anything is awaited: a write stages its value
     * here, so the page shows it while the step reads the durable history. */
    afterBefore?: () => void,
  ): Promise<T> {
    // A nested step (preset writes, Theme pane rotation) joins the outer one.
    if (this.tracking > 0) return work();
    const linked = withLinked(keys);
    const read = () => [
      ...captureKeys(this.getSnapshot(), linked),
      ...(options.themes ? captureThemes(this.getSnapshot()) : []),
    ];
    // A second fast change of the same row while this row's step is still open takes that step
    // over: it starts from the older step's "before", and the older step records nothing, so
    // one gesture's quick changes are one undo step.
    const id = linked.join("\n");
    const older = this.openSteps.get(id);
    if (older) older.absorbed = true;
    // It also keeps the older step's history head, so the older write's own entry (when it went
    // out before this one overtook it) is part of the step.
    const headRead = older?.head ?? this.durableHead();
    const step: OpenStep = { before: older?.before ?? read(), head: headRead, absorbed: false };
    this.openSteps.set(id, step);
    afterBefore?.();
    let result: T;
    let head: number | null;
    try {
      // Writes made while the head is read (a card's write the shown value set off) are sent
      // after it, so the step's own history entries all come after its head, as when nothing
      // showed early.
      this.headRead = headRead;
      head = await headRead;
      if (this.headRead === headRead) this.headRead = null;
      this.tracking += 1;
      try {
        result = await work();
      } finally {
        this.tracking -= 1;
      }
    } finally {
      if (this.openSteps.get(id) === step) this.openSteps.delete(id);
    }
    if (step.absorbed) return result;
    const changes = diff(step.before, read());
    if (changes.length > 0)
      this.appearance.record({
        label: options.label ?? changeLabel(this.getSnapshot(), changes[0]!.after),
        changes,
        ...(await this.durableSince(head)),
      });
    return result;
  }

  /** The durable history's newest revision before a step, read once when the page has none yet;
   * null for a host without the history. */
  private async durableHead(): Promise<number | null> {
    if (this.durableUnsupported) return null;
    const entries = this.durable ?? (await this.refreshDurableHistory());
    return entries === null ? null : newestRevision(entries);
  }

  /** The person's changes the durable history recorded after `head` (a step's own writes), and its
   * newest revision now. Nothing for a host without the history. */
  private async durableSince(head: number | null): Promise<{ revisions?: number[]; head?: number }> {
    if (head === null) return {};
    const entries = await this.refreshDurableHistory();
    if (entries === null) return {};
    const revisions = entries
      .filter((entry) => entry.revision > head && entry.undoes === null && isPersonOrigin(entry.origin))
      .map((entry) => entry.revision);
    return { revisions, head: newestRevision(entries) };
  }

  /** Reads the daemon's durable settings history through the host (`cmux.settings.history`), for
   * the bar's Undo and Redo. A host without it answers null from then on: the page's own stack
   * stays. A Redo whose undo a newer change came after is dropped. */
  async refreshDurableHistory(): Promise<DurableEntry[] | null> {
    this.durableWanted = true;
    if (this.durableUnsupported) return null;
    const read = ++this.durableReads;
    const reply = await this.request("cmux.settings.history", {});
    if (read !== this.durableReads) return this.durable;
    if (!reply.ok) {
      // Older host (pre settings-history-v1) lacks the op.
      if (errorCode(reply.error) === "unknown_op") {
        this.durableUnsupported = true;
        this.durable = null;
      }
      this.appearance.changed();
      return this.durable;
    }
    this.durable = parseDurableHistory(reply.value);
    const redo = this.appearance.nextRedo;
    if (redo?.redoFrom !== undefined && newestLookRevision(this.durable) > (redo.head ?? 0))
      this.appearance.clearRedo();
    this.appearance.changed();
    return this.durable;
  }

  /** What the bar's Undo takes back, as its button names it; null when nothing. */
  appearanceUndoLabel(): string | null {
    const top = this.appearance.nextUndo;
    const plan = planUndo(top, this.durableUnsupported ? null : this.durable);
    if (!plan) return null;
    return plan.kind === "foreign" ? durableLabel(plan.pick) : (top?.label ?? null);
  }

  /** One write of the durable history through the host, as the person; the scope is read again. */
  private async historyWrite<
    K extends "cmux.settings.undo" | "cmux.settings.restore" | "cmux.settings.reset_group" | "cmux.settings.reset_keys",
  >(
    op: K,
    params: Omit<SettingsOps[K][0], "idempotency_key">,
  ): Promise<{ ok: true; revision: number | null } | { ok: false; error: WireError }> {
    if (!this.ui.connected)
      return { ok: false, error: { code: "cmux.page.unavailable", message: "cmux is not connected" } };
    const reply = await this.request(op, { ...params, idempotency_key: newIdempotencyKey() } as SettingsOps[K][0]);
    await this.refresh();
    if (!reply.ok) return reply;
    const revision = Number(reply.value.history_revision ?? reply.value.revision);
    return { ok: true, revision: Number.isSafeInteger(revision) && revision > 0 ? revision : null };
  }

  /** Records an appearance step its caller applied itself (states it read before and after). */
  recordAppearanceChange(entry: HistoryEntry): boolean {
    return this.appearance.record(entry);
  }

  /** Undo: takes the last change back. It runs on the daemon's durable settings history
   * (settings.undo through the host) whenever that change is in the settings file: the page's own
   * step, or a newer change by an agent, the CLI or a hand edit (that one first). What the file does
   * not hold (a theme level, a workspace's own background) goes back from the page's own stack.
   * False when there was nothing or the owner refused (the step stays where it was). */
  async undoAppearance(): Promise<boolean> {
    const entries = this.durableUnsupported ? null : await this.refreshDurableHistory();
    const plan = planUndo(this.appearance.nextUndo, entries);
    if (!plan) return false;
    if (plan.kind === "memory") return this.undoFromStack();
    if (plan.kind === "foreign") {
      const undone = await this.undoThrough(new Set([plan.pick.revision]), entries!);
      if (undone.first === null) return false;
      this.appearance.pushUndone({
        label: durableLabel(plan.pick),
        changes: [],
        redoFrom: undone.first,
        head: newestRevision(undone.current),
      });
      return true;
    }
    const step = this.appearance.takeUndo()!;
    const { first, ok: undoneOk, current } = await this.undoThrough(new Set(step.entry.revisions), entries!);
    let ok = undoneOk;
    if (first === null) {
      this.appearance.restore("undo", step.entry);
      return false;
    }
    step.entry.redoFrom = first;
    step.entry.head = newestRevision(current);
    const rest = step.apply.filter((state) => state.kind !== "setting");
    if (rest.length > 0) ok = (await this.applyAppearance(rest)) && ok;
    this.appearance.changed();
    return ok;
  }

  /** Takes `targets` back through settings.undo, one per entry: while the next undo is one of them
   * or bookkeeping (a background mode's memory, written beside a pick and again when an undo leaves
   * the mode), so one click takes a whole step, or an agent's change, back. `first`: the first
   * undo's revision, which a Redo restores; null when nothing was undone. */
  private async undoThrough(
    targets: ReadonlySet<number>,
    entries: DurableEntry[],
  ): Promise<{ first: number | null; ok: boolean; current: DurableEntry[] | null }> {
    // Bookkeeping isn't a look: undo takes these entries back (settings.undo restores the whole file),
    // so write them back as they were, as the page's own stack leaves them.
    const kept = [...UNTRACKED_KEYS].map((key) => {
      const row = this.getSnapshot().rows.get(key);
      return { key, customized: row?.customized ?? false, value: row?.value };
    });
    let first: number | null = null;
    let current: DurableEntry[] | null = entries;
    const left = () => {
      const undone = new Set(current?.flatMap((entry) => (entry.undoes === null ? [] : [entry.undoes])) ?? []);
      return [...targets].some((revision) => !undone.has(revision));
    };
    for (let tries = entries.length + 1; tries > 0 && current && left(); tries -= 1) {
      const next = nextDurableUndo(current);
      if (!next || !(targets.has(next.revision) || isBookkeeping(next))) break;
      const reply = await this.historyWrite("cmux.settings.undo", {});
      if (!reply.ok) return { first, ok: false, current };
      first ??= reply.revision;
      current = await this.refreshDurableHistory();
    }
    if (first !== null) {
      for (const was of kept) {
        const row = this.getSnapshot().rows.get(was.key);
        if ((row?.customized ?? false) === was.customized && sameJsonValue(row?.value, was.value)) continue;
        await (was.customized ? this.set(was.key, was.value) : this.reset(was.key));
      }
      current = await this.refreshDurableHistory();
    }
    return { first, ok: true, current };
  }

  /** Redo: puts the last undone step back. A step undone through the durable history comes back
   * with settings.restore of its undo's revision (the file just before that undo); a change made
   * after the undo dropped it. */
  async redoAppearance(): Promise<boolean> {
    const top = this.appearance.nextRedo;
    if (!top) return false;
    if (top.redoFrom === undefined) return this.redoFromStack();
    const entries = await this.refreshDurableHistory();
    if (this.appearance.nextRedo !== top) return false;
    const step = this.appearance.takeRedo()!;
    const reply = await this.historyWrite("cmux.settings.restore", { revision: String(top.redoFrom) });
    if (!reply.ok) {
      this.appearance.restore("redo", step.entry);
      return false;
    }
    const after = await this.refreshDurableHistory();
    step.entry.redoFrom = undefined;
    step.entry.revisions = reply.revision === null ? [] : [reply.revision];
    step.entry.head = newestRevision(after ?? entries);
    const rest = step.apply.filter((state) => state.kind !== "setting");
    const ok = rest.length === 0 || (await this.applyAppearance(rest));
    this.appearance.changed();
    return ok;
  }

  /** Undo from the page's own stack: puts the step's earlier states back with writes of their own. */
  private async undoFromStack(): Promise<boolean> {
    const step = this.appearance.takeUndo();
    if (!step) return false;
    const ok = await this.applyAppearance(step.apply);
    if (!ok) this.appearance.restore("undo", step.entry);
    return ok;
  }

  private async redoFromStack(): Promise<boolean> {
    const step = this.appearance.takeRedo();
    if (!step) return false;
    const ok = await this.applyAppearance(step.apply);
    if (!ok) this.appearance.restore("redo", step.entry);
    return ok;
  }

  /** Remembers every appearance target the first time Appearance shows in this visit, for
   * Restore How It Was. Later calls keep the first snapshot. */
  noteAppearanceOpened(): void {
    // The bar's Undo names the durable history's next change, whoever made it.
    if (!this.durableWanted) void this.refreshDurableHistory();
    const state = this.getSnapshot();
    if (this.appearanceOpened || !state.readable) return;
    this.appearanceOpened = captureAppearance(state);
  }

  /** Whether Restore How It Was would change anything. */
  appearanceChangedSinceOpened(): boolean {
    return (
      this.appearanceOpened !== null && diff(captureAppearance(this.getSnapshot()), this.appearanceOpened).length > 0
    );
  }

  /** Puts every appearance target back as it was when Appearance first showed: one undoable step. */
  async restoreAppearanceOpened(): Promise<boolean> {
    if (!this.appearanceOpened) return false;
    return this.applyAppearanceStep(t("settingsPage.history.restoreOpened"), this.appearanceOpened);
  }

  /** Whether Reset to Defaults would change anything (an appearance key the person set). */
  appearanceCustomized(): boolean {
    const state = this.getSnapshot();
    return appearanceKeys().some((key) => {
      const row = state.rows.get(key);
      return row !== undefined && row.customized && !row.managed;
    });
  }

  /** Resets every appearance key the person set to its shipped default: one undoable step. */
  async resetAppearanceToDefaults(): Promise<boolean> {
    const state = this.getSnapshot();
    const defaults = captureKeys(state, appearanceKeys())
      .filter((target) => target.customized && !state.rows.get(target.key)?.managed)
      .map((target) => ({ ...target, value: state.rows.get(target.key)?.default, customized: false }));
    return this.applyAppearanceStep(t("settingsPage.history.resetDefaults"), defaults);
  }

  /** The keys of `area` the person set (a managed key is not theirs to reset). */
  private areaCustomizedKeys(area: AppearanceArea): string[] {
    const rows = this.getSnapshot().rows;
    return area.keys.filter((key) => {
      const row = rows.get(key);
      return row !== undefined && row.customized && !row.managed;
    });
  }

  /** Whether Reset <area> would change anything. */
  appearanceAreaCustomized(area: AppearanceArea): boolean {
    return this.areaCustomizedKeys(area).length > 0;
  }

  /** Resets the keys of one card (`area`) to their defaults, leaving every other card as it is:
   * one undoable step, "Reset Window Background". */
  async resetAppearanceArea(area: AppearanceArea): Promise<boolean> {
    const keys = this.areaCustomizedKeys(area);
    if (keys.length === 0) return true;
    // One write, so one history entry and one Undo: settings.reset_group where the card is exactly
    // one schema group, else one edit of the card's keys. A host without the durable history resets
    // key by key, as before.
    const group = areaResetGroup(area);
    return this.trackAppearance(
      area.keys,
      async () => {
        if (!this.durableUnsupported) {
          const reply = group
            ? await this.historyWrite("cmux.settings.reset_group", { group })
            : await this.historyWrite("cmux.settings.reset_keys", { keys });
          if (reply.ok || errorCode(reply.error) !== "unknown_op") return reply.ok;
        }
        let ok = true;
        for (const key of keys) ok = (await this.reset(key)).ok && ok;
        return ok;
      },
      { label: t("settingsPage.history.resetArea", localized(area.title)) },
    );
  }

  /** Applies a preset (the window's Opacity and Material, every surface back on the window's
   * opacity) as one undoable step, "Preset → Frosted". */
  async applyAppearancePreset(preset: AppearancePreset): Promise<boolean> {
    const label = t("settingsPage.history.change", t("settingsPage.presets.title"), t(preset.nameKey));
    return this.applyAppearanceStep(label, presetTargets(this.getSnapshot(), preset));
  }

  /** Applies `targets` as one recorded step named `label`; true when the owner took every write. */
  private async applyAppearanceStep(label: string, targets: readonly TargetState[]): Promise<boolean> {
    const state = this.getSnapshot();
    const current = [...captureAppearance(state)];
    const changes = diff(current, [...targets]);
    if (changes.length === 0) return true;
    const head = await this.durableHead();
    const ok = await this.applyAppearance(changes.map((change) => change.after));
    this.appearance.record({ label, changes, ...(await this.durableSince(head)) });
    return ok;
  }

  /** Writes each state (outside the undo stack): a set, a reset or a theme level. */
  private async applyAppearance(states: readonly TargetState[]): Promise<boolean> {
    let ok = true;
    let themes = false;
    for (const state of states) {
      if (state.kind === "theme") {
        themes = true;
        const reply = await this.request("cmux.settings.theme.set", { level: state.level, spec: state.spec });
        ok &&= reply.ok;
      } else if (state.kind === "workspace") {
        const reply = await this.request("cmux.settings.backdrop.workspace.set", {
          workspace: state.workspace,
          ...(state.field === "value"
            ? { value: state.value as string | null }
            : { opacity: state.value as number | null }),
        });
        ok &&= reply.ok;
        for (const listener of this.workspaceListeners) listener(state.workspace);
      } else {
        const result = state.customized
          ? await this.write({ kind: "set", key: state.key, value: state.value })
          : await this.write({ kind: "reset", key: state.key });
        ok &&= result.ok;
      }
    }
    if (themes) await this.refreshHost();
    return ok;
  }

  resetAll(): Promise<WriteResult> {
    return this.write({ kind: "resetAll" });
  }

  /** The host holds one live preview at a time, whatever its key: its latest owner. */
  private previewOwner: object | null = null;

  /** `also` previews more keys with `key` as one preview (the whole-app theme preview). */
  preview(key: string, value: unknown, owner?: object, also?: readonly { key: string; value: unknown }[]): void {
    this.previewOwner = owner ?? {};
    this.setLive({ key, value });
    if (!this.ui.connected) return;
    const params = also?.length ? { key, value, also } : { key, value };
    // One preview at a time on the host: a drag's steps come faster than the host applies a whole
    // look, and a queue of them made the window trail the thumb. The newest step waits; any older
    // waiting one is dropped.
    if (this.previewSending) this.previewWaiting = params;
    else this.sendPreview(params);
  }

  private previewSending = false;
  private previewWaiting: SettingsOps["cmux.settings.preview"][0] | null = null;

  private sendPreview(params: SettingsOps["cmux.settings.preview"][0]): void {
    this.previewSending = true;
    void this.request("cmux.settings.preview", params).then(() => {
      this.previewSending = false;
      const next = this.previewWaiting;
      this.previewWaiting = null;
      if (next && !this.disposed) this.sendPreview(next);
    });
  }

  /** With an `owner`, ends the preview only while that owner's is still the one showing. */
  previewEnd(key: string, owner?: object): void {
    if (owner && this.previewOwner !== owner) return;
    this.previewOwner = null;
    if (this.live?.key === key) this.setLive(null);
    // A step still waiting would show again after the end.
    this.previewWaiting = null;
    void this.request("cmux.settings.preview.end", { key });
  }

  /** The preview showing now, for the page's own pictures (a font row's preview follows a size
   * slider's drag before the release writes it). Kept apart from the state: a drag step re-renders
   * only what reads it. */
  private live: { key: string; value: unknown } | null = null;
  private readonly liveListeners = new Set<() => void>();
  private setLive(next: { key: string; value: unknown } | null): void {
    this.live = next;
    for (const listener of this.liveListeners) listener();
  }
  readonly subscribeLive = (listener: () => void): (() => void) => {
    this.liveListeners.add(listener);
    return () => this.liveListeners.delete(listener);
  };
  /** The previewed value of `key`, or undefined when no preview of it is showing. */
  liveValue(key: string): unknown {
    return this.live?.key === key ? this.live.value : undefined;
  }

  /** Opens cmux.json in the editor (the palette's action). The Swift Settings window is gone (R82). */
  openNative(_target: NativeTarget): void {
    void this.request("cmux.app.action.run", { action: "palette.openCmuxSettingsFile" });
  }

  playSound(name: string): void {
    void this.request("cmux.settings.sound.play", { name });
  }

  /** Custom Sound…: the host asks for an audio file, keeps a copy in cmux's sounds folder and sets
   * it as `key`'s sound. */
  async importSound(key: string): Promise<void> {
    const reply = await this.request("cmux.settings.sound.import", { key });
    if (!reply.ok) this.setError(key, rowError(reply.error));
    else if (reply.value.name !== null) await this.refresh();
  }

  /**
   * Writes the page shows before the owner has them, oldest first (`stage`). They lie over every
   * read of the scope (`cacheView`) until a read that has them lands, so a read that left before a
   * write, or a write's answer that comes back before a newer write's, never draws an older value
   * over the newer one. A refusal takes only its own write off: the rows show the owner's value
   * under any newer write, never a snapshot from before the refused one.
   */
  private staged: Staged[] = [];
  private stagedSeq = 0;
  /** An Appearance step's read of the durable history's head, while it runs (`trackAppearance`). */
  private headRead: Promise<number | null> | null = null;
  /** The staged list as of `stagedVersion`, laid over which read (`overlaid`). */
  private stagedVersion = 0;
  private overlay: {
    base: ScopeData | undefined;
    version: number;
    count: number;
    lastSeq: number;
    scope: ScopeData | undefined;
  } | null = null;
  /** Per key ("*" for Reset All): the tail of its writes to the owner, which go one at a time in
   * the order they were made, so the owner never applies an older value last. */
  private readonly lanes = new Map<string, Promise<void>>();
  /** Per lane: the newest staged write. One that waited behind its lane and is no longer the newest
   * is never sent: the newer one says the same row's last word. */
  private readonly newestInLane = new Map<string, number>();
  /** Appearance steps not recorded yet, by the keys they track (trackAppearance). */
  private readonly openSteps = new Map<string, OpenStep>();

  /** Shows `write` now (synchronously) and returns its handle; null when cmux is not connected. */
  private stage(write: Write): Staged | null {
    if (!this.ui.connected) return null;
    const staged = { seq: ++this.stagedSeq, write };
    this.staged.push(staged);
    this.newestInLane.set(laneOf(write), staged.seq);
    this.stagedChanged();
    return staged;
  }

  private unstage(staged: Staged): void {
    const index = this.staged.indexOf(staged);
    if (index < 0) return;
    this.staged.splice(index, 1);
    this.stagedChanged();
  }

  private stagedChanged(): void {
    this.stagedVersion += 1;
    this.cacheChanged = true;
    this.emit();
  }

  /** The read with every staged write laid over it, the same object while neither changes. */
  private overlaid(base: ScopeData | undefined): ScopeData | undefined {
    const last = this.overlay;
    if (last && last.base === base && last.version === this.stagedVersion) return last.scope;
    const count = this.staged.length;
    const lastSeq = count > 0 ? this.staged[count - 1]!.seq : 0;
    let scope: ScopeData | undefined;
    if (!base || count === 0) {
      scope = base;
    } else if (
      last &&
      last.base === base &&
      last.scope &&
      this.stagedVersion === last.version + 1 &&
      count === last.count + 1 &&
      (last.count === 0 || this.staged[last.count - 1]!.seq === last.lastSeq)
    ) {
      scope = optimistic(last.scope, this.staged[count - 1]!.write);
    } else {
      scope = optimisticAll(
        base,
        this.staged.map((staged) => staged.write),
      );
    }
    this.overlay = { base, version: this.stagedVersion, count, lastSeq, scope };
    return scope;
  }

  /**
   * One write: the scope shows the new value at once (`stage`), the owner gets it in order with
   * the row's other writes, and the staged value stays until a read that has it lands. A refusal
   * takes the staged value off (the row shows the owner's again) and marks the row.
   * Writes are refused here while the owner is unreachable; nothing queues.
   */
  private async write(write: Write, given?: Staged | null): Promise<WriteResult> {
    const staged = given === undefined ? this.stage(write) : given;
    if (!staged) {
      return {
        ok: false,
        error: { code: "cmux.page.unavailable", message: "cmux is not connected" },
      };
    }
    const lane = laneOf(write);
    // A row's write goes after the row's earlier writes and after a Reset All made before it;
    // Reset All goes after every write made before it.
    const turns = lane === "*" ? [...this.lanes.values()] : [this.lanes.get(lane), this.lanes.get("*")];
    let done!: () => void;
    const mine = new Promise<void>((resolve) => (done = resolve));
    this.lanes.set(lane, mine);
    const leave = () => {
      done();
      if (this.lanes.get(lane) === mine) this.lanes.delete(lane);
    };
    // Awaited only when there is something to wait for: the first write goes in this tick.
    const waits = turns.filter((turn): turn is Promise<void> => turn !== undefined);
    if (waits.length > 0) await Promise.all(waits);
    while (this.headRead) await this.headRead;
    if (this.overtaken(staged)) {
      // A newer write of this row (or a Reset All) was made while this one waited: it is the one
      // that goes, and this value would only show again under it.
      leave();
      this.unstage(staged);
      return { ok: true };
    }
    let revision: number | void;
    try {
      revision =
        write.kind === "set"
          ? await this.transport.set(write.key, write.value)
          : await this.transport.reset(write.kind === "reset" ? write.key : "all");
    } catch (error) {
      leave();
      this.unstage(staged);
      const wire = error instanceof TransportError ? error.wire : wireError(error);
      const code = errorCode(wire);
      if (code === "unavailable") this.linkDown();
      else if (code !== "revision_conflict" && write.kind !== "resetAll") this.setError(write.key, rowError(wire));
      return { ok: false, error: wire };
    }
    // The owner has it: the row's next write may go now, while this one's read runs.
    leave();
    // A page closed meanwhile still sent the write (the person made it); nothing is left to show.
    if (this.disposed) return { ok: true };
    await this.readShowing(revision ?? undefined, staged);
    this.unstage(staged);
    if (write.kind !== "resetAll") this.setError(write.key, null);
    return { ok: true };
  }

  /** Waits for a read that shows `revision` (the owner's own change event may have started it).
   * When no read could (the link dropped), the cache keeps the written value as the owner took it. */
  private async readShowing(revision: number | undefined, staged: Staged): Promise<void> {
    const key = settingsKeys.scope("user");
    if (revision === undefined) {
      // No revision to wait for: a read that starts now has the write.
      if (await this.refresh()) return;
    } else {
      const shows = () => (this.queryClient.getQueryData<ScopeData>(key)?.revision ?? 0) >= revision;
      await this.refresh(revision);
      for (let running = this.reading; running && !shows(); running = this.reading) await running;
      if (shows()) return;
    }
    // A newer write of the row bakes in its own value; this older one must not land over it.
    if (this.overtaken(staged)) return;
    const data = this.queryClient.getQueryData<ScopeData>(key);
    if (data) this.queryClient.setQueryData(key, optimistic(data, staged.write));
  }

  /** Whether a newer write of `staged`'s row, or a newer Reset All, was made after it. */
  private overtaken(staged: Staged): boolean {
    const lane = laneOf(staged.write);
    if (this.newestInLane.get(lane) !== staged.seq) return true;
    return lane !== "*" && (this.newestInLane.get("*") ?? 0) > staged.seq;
  }

  private async fetchNative(queryKey: readonly string[]): Promise<boolean> {
    if (this.disposed) return false;
    return this.queryClient.fetchQuery({ queryKey, staleTime: 0 }).then(
      () => true,
      () => false,
    );
  }

  /** One of the host's own reads, for its query; rejects with the host's error. */
  private async native<K extends SettingsOpName>(op: K): Promise<SettingsOps[K][1]> {
    const reply = await this.request(op, {} as SettingsOps[K][0]);
    if (!reply.ok) throw new TransportError(reply.error);
    return reply.value;
  }

  private async request<K extends SettingsOpName>(op: K, params: SettingsOps[K][0]): Promise<Reply<SettingsOps[K][1]>> {
    try {
      return { ok: true, value: await this.client.call<SettingsOps[K][1]>(op, params) };
    } catch (error) {
      return { ok: false, error: wireError(error) };
    }
  }

  private async listen<K extends keyof SettingsStreams>(
    stream: K,
    onEvent: (event: SettingsStreams[K]) => void,
  ): Promise<void> {
    try {
      const unsubscribe = await this.client.subscribe<SettingsStreams[K]>(stream, (event) => {
        if (!this.disposed) onEvent(event);
      });
      if (this.disposed) unsubscribe();
      else this.unsubscribers.push(unsubscribe);
    } catch {
      // A host without this stream: the page still works, it only misses live updates.
    }
  }

  /** A pushed Models state. The host pushes the card's state on any change of it (a Cloud runner's
   * link, the team's keys), and before the card's first acpmux read that state says unavailable
   * without having asked (cmux#74437). Such a push never stands in for a read: seeded into the
   * cache, it made the section's `ensureQueryData` skip the read, so the card showed its error until
   * Try again. A later unavailable push re-reads quietly, as an unavailable read does. */
  private modelsPushed(models: ModelsState): void {
    void this.queryClient.invalidateQueries({ queryKey: settingsKeys.modelHarnesses });
    if (models.personal.available) {
      this.modelsRead(true);
      this.queryClient.setQueryData(settingsKeys.models, models);
      return;
    }
    const state = this.queryClient.getQueryState<ModelsData>(settingsKeys.models);
    // Never read: the section's own read asks the host when it opens.
    if (state?.data === undefined) return;
    // A read in flight or a re-read already scheduled answers for this push. The re-read is scheduled
    // before the write, so the page the write redraws already draws it as loading, not as the error.
    if (state.fetchStatus !== "fetching" && this.modelsRetryTimer === undefined) this.modelsRead(false);
    this.queryClient.setQueryData(settingsKeys.models, models);
  }

  /** One Models read's outcome: an available one ends the re-reads; an unavailable one schedules
   * the next (quietly for the first few, then backing off to ``MODELS_RETRY_MAX_MS``). */
  private modelsRead(available: boolean): void {
    clearTimeout(this.modelsRetryTimer);
    this.modelsRetryTimer = undefined;
    if (available || this.disposed) {
      this.modelsMisses = 0;
      return;
    }
    this.modelsMisses += 1;
    this.modelsRetryTimer = setTimeout(
      () => {
        this.modelsRetryTimer = undefined;
        if (this.disposed) return;
        this.cacheChanged = true;
        void this.fetchNative(settingsKeys.models);
      },
      modelsRetryMs(this.modelsMisses, this.modelsRetry),
    );
  }

  private setError(key: string, error: RowError | null): void {
    if (!error && !this.ui.errors.has(key)) return;
    const errors = new Map(this.ui.errors);
    if (error) errors.set(key, error);
    else errors.delete(key);
    this.updateUi({ errors });
  }

  /** The link dropped: writes stop at once, but the rows keep drawing as live for
   * ``DISCONNECT_GRACE_MS``; only a link still down then greys them out. */
  private linkDown(): void {
    if (!this.ui.connected) return;
    clearTimeout(this.graceTimer);
    this.graceTimer = setTimeout(() => {
      this.graceTimer = undefined;
      if (!this.disposed && !this.ui.connected && this.ui.settling) this.updateUi({ settling: false });
    }, this.disconnectGraceMs);
    this.updateUi({ connected: false, settling: true });
  }

  /** The link is back (`reconnected`: the transport said so, so refusals from before it no longer
   * apply). Nothing is emitted when nothing the page draws changes, so a blip inside the grace
   * re-renders no row. */
  private linkUp(reconnected: boolean): void {
    clearTimeout(this.graceTimer);
    this.graceTimer = undefined;
    const clearErrors = reconnected && this.ui.errors.size > 0;
    if (this.ui.connected && !this.ui.settling && !clearErrors) return;
    this.updateUi({ connected: true, settling: false, ...(clearErrors ? { errors: new Map() } : {}) });
  }

  private updateUi(patch: Partial<UiState>): void {
    this.ui = { ...this.ui, ...patch };
    this.emit();
  }

  private emit(): void {
    for (const listener of this.listeners) listener();
  }
}

/** An Appearance step not recorded yet (SettingsStore.trackAppearance): what its keys showed
 * before it, the durable history's head then, and whether a newer change of its row took it over. */
type OpenStep = { before: Parameters<typeof diff>[0]; head: Promise<number | null>; absorbed: boolean };

/** A write the page shows before the owner has it (SettingsStore.stage). */
type Staged = { seq: number; write: Write };

/** The order a write keeps with others: a row's writes go one at a time; Reset All goes alone. */
function laneOf(write: Write): string {
  return write.kind === "resetAll" ? "*" : write.key;
}

function rowError(error: WireError): RowError {
  const code = errorCode(error);
  return { code, message: errorText(code), detail: error.message };
}

function errorText(code: string): string {
  if (code === "managed") return t("settingsPage.managed");
  if (code === "invalid") return t("settingsPage.invalidValue");
  return t("settingsPage.writeFailed");
}

/** The lock line of a managed row, in the page's language. */
export function managedText(info: ManagedInfo): string {
  return info.team ? t("settingsPage.managedByTeam", info.team) : t("settingsPage.managed");
}

/** The managed info of a row, from cmux.settings.list or the snapshot. */
export function managedOf(state: SettingsState, key: string): ManagedInfo | null {
  return state.rows.get(key)?.managed ?? state.managed.get(key) ?? null;
}

/** The current value of a row, falling back to the schema default before the first list. */
export function valueOf(state: SettingsState, key: string): unknown {
  return valueOfRows(state.rows, key);
}

/** `valueOf` from the rows alone: the owner's value, else the schema's default. The search reads it,
 * so its prepared text and its scoring read the same values. */
export function valueOfRows(rows: SettingsState["rows"], key: string): unknown {
  const row = rows.get(key);
  return row ? row.value : rowsByKey.get(key)?.default;
}

/** The wait before the next Models re-read after `misses` unavailable reads in a row: `delayMs`
 * through the quiet reads, then doubling up to ``MODELS_RETRY_MAX_MS``. */
export function modelsRetryMs(misses: number, retry: ModelsRetry = MODELS_RETRY): number {
  const extra = Math.max(0, misses - retry.quietReads);
  return Math.min(retry.delayMs * 2 ** Math.min(extra, 10), Math.max(retry.delayMs, MODELS_RETRY_MAX_MS));
}

function isOmittedJsonProp(value: unknown): boolean {
  return value === undefined || typeof value === "function" || typeof value === "symbol";
}

function normalizeJsonValue(value: unknown, key: string): unknown {
  if (value === null) return null;
  const t = typeof value;
  if (t !== "object" && t !== "bigint") return value;
  let current = value;
  const toJSON = (current as { toJSON?: unknown }).toJSON;
  if (typeof toJSON === "function") current = toJSON.call(current, key);
  if (typeof current === "object" && current !== null) {
    if (current instanceof Number) return Number(current);
    if (current instanceof String) return String(current);
    if (current instanceof Boolean) return current.valueOf();
  }
  return current;
}

function sameNormalizedJsonValue(a: unknown, b: unknown, inArray: boolean): boolean {
  if (typeof a === "bigint" || typeof b === "bigint") {
    throw new TypeError("Do not know how to serialize a BigInt");
  }
  if (a === b) return true;
  if (!inArray && (isOmittedJsonProp(a) || isOmittedJsonProp(b))) {
    return isOmittedJsonProp(a) && isOmittedJsonProp(b);
  }
  const aNullish = a === null || (typeof a === "number" && !Number.isFinite(a)) || (inArray && isOmittedJsonProp(a));
  const bNullish = b === null || (typeof b === "number" && !Number.isFinite(b)) || (inArray && isOmittedJsonProp(b));
  if (aNullish || bNullish) return aNullish && bNullish;
  if (typeof a !== "object" || typeof b !== "object") return false;
  const aIsArr = Array.isArray(a);
  if (aIsArr !== Array.isArray(b)) return false;
  if (aIsArr) {
    const arrA = a as readonly unknown[];
    const arrB = b as readonly unknown[];
    if (arrA.length !== arrB.length) return false;
    for (let i = 0; i < arrA.length; i += 1) {
      const rawA = arrA[i];
      const rawB = arrB[i];
      if (rawA === rawB && (rawA === null || (typeof rawA !== "object" && typeof rawA !== "bigint"))) continue;
      if (!sameNormalizedJsonValue(normalizeJsonValue(rawA, String(i)), normalizeJsonValue(rawB, String(i)), true)) {
        return false;
      }
    }
    return true;
  }
  const objA = a as Record<string, unknown>;
  const objB = b as Record<string, unknown>;
  let aCount = 0;
  for (const key in objA) {
    if (!Object.hasOwn(objA, key)) continue;
    const rawA = objA[key];
    const tA = typeof rawA;
    if (rawA === null || tA === "string" || tA === "number" || tA === "boolean") {
      aCount += 1;
      if (!Object.hasOwn(objB, key)) return false;
      const rawB = objB[key];
      if (rawA === rawB) continue;
      const vb = normalizeJsonValue(rawB, key);
      if (isOmittedJsonProp(vb) || !sameNormalizedJsonValue(rawA, vb, false)) return false;
      continue;
    }
    const va = normalizeJsonValue(rawA, key);
    if (isOmittedJsonProp(va)) continue;
    aCount += 1;
    if (!Object.hasOwn(objB, key)) return false;
    const vb = normalizeJsonValue(objB[key], key);
    if (isOmittedJsonProp(vb) || !sameNormalizedJsonValue(va, vb, false)) return false;
  }
  let bCount = 0;
  for (const key in objB) {
    if (!Object.hasOwn(objB, key)) continue;
    const rawB = objB[key];
    const tB = typeof rawB;
    if (rawB === null || tB === "string" || tB === "number" || tB === "boolean") {
      bCount += 1;
    } else {
      const vb = normalizeJsonValue(rawB, key);
      if (typeof vb === "bigint") throw new TypeError("Do not know how to serialize a BigInt");
      if (!isOmittedJsonProp(vb)) bCount += 1;
    }
  }
  return aCount === bCount;
}

function sameJsonValue(a: unknown, b: unknown, key = "", inArray = false): boolean {
  if (a === b && (a === null || (typeof a !== "object" && typeof a !== "bigint"))) return true;
  return sameNormalizedJsonValue(normalizeJsonValue(a, key), normalizeJsonValue(b, key), inArray);
}
