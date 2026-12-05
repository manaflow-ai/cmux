// The gallery's fixture format, shared by the web gallery and the DEBUG native gallery (cmux-next, CmuxNextGallery). A `<name>.gallery.ts(x)` file beside a component or page default-exports one entry: id, host, coverage, named variants. A variant is plain data of the real structures (AcpmuxSnapshot, markdown file, patch, Swift model JSON), never a component copy. The host feeds it through the app's own input (pane bridge, cmuxPage bridge, Swift model).
//
// Ids are dotted lower kebab case (`agent-pane.transcript`), same in Swift and TypeScript; variant names are lower kebab case (`pending-single`, `9`). The URL names both.
//
// Gallery files import types and pure data helpers only, so test/gallery-coverage.test.ts imports them without a DOM. Component hosts load lazily.
import type { ComponentType } from "react";
import type { DiffCommentRecord, DiffReviewTarget } from "../comments/types";
import type { AcpmuxSnapshot } from "../agent-session/acpmux/model";
import type { AppDetail, Grants, InstalledApp } from "../pages/apps/types";
import type { CloudMachine, CloudSnapshot } from "../pages/cloud/ops";
import type { ReleaseNotes } from "../pages/changelog/types";
import type { PickerSession } from "../pages/icon-picker/host";
import type { EditorFile, ReadOnlyReason } from "../pages/editor/host";
import type { HistoryFilter, HistoryGrouping } from "../pages/history/model";
import type { CookieBackup, HistoryEntry } from "../pages/history/types";
import type { Binding } from "../pages/keybindings/types";
import type { WidthName } from "./env";
import { checkReasons, type Play, type PlayChecks, type PlayTarget } from "./play";
import { armIds, validateExperiments, type Experiment } from "../experiments/experiment";
import { validateTunables, type Tunable } from "../experiments/tunable";
import { optionAccepts, validateOptions, type GalleryOption } from "./options";
import type { MockOptions } from "../pages/settings/mockProvider";
import type { MockEndpoint } from "../pages/settings/mockAgents";
import type { BranchPickerGroup } from "../diff/generated/protocol";
import type { SourceOption } from "../toolbar-model";
import type { CloudEnvironment } from "../pages/cloud/environmentModel";
import type { CloudEnvironmentsState } from "../pages/settings/ops";
import type {
  AccountsState,
  AgentsState,
  ChannelSwitch,
  ChannelsState,
  DevicesState,
  HarnessesState,
  HostLists,
  IntegrationsState,
  KeysState,
  SharesState,
  TailnetState,
  ModelsState,
  LibraryListing,
  HubState,
  DoctorReport,
  AutocloudState,
  ConnectionsState,
  DeveloperTokensState,
} from "../pages/settings/ops";
import type { DoctorTreatment } from "../pages/settings/customizeDoctor";
import type { MockData } from "../pages/passwords/mockProvider";

export type PageFixtureStep = {
  selector: string;
  action: "click" | "input" | "change" | "focus" | "select" | "enter" | "wait";
  value?: string;
};
export type SettingsPageVariant = VariantBase & {
  section: string;
  focus?: string;
  /** The workspace the page was opened for (Change Background…). */
  workspace?: string;
  options?: MockOptions;
  host?: Partial<HostLists>;
  accounts?: AccountsState;
  /** Settings > Projects & Setup: the account's Cloud environments the platform lists. */
  environments?: CloudEnvironment[];
  /** Settings > Cloud > Default Image: the old `cmux.settings.environments.state` the Default Image editor reads. */
  legacyEnvironments?: CloudEnvironmentsState;
  /** The first `reads` legacy refreshes find the list unread (`legacyEnvironments` as given); the next serves `then`. */
  environmentsLate?: { reads: number; then: CloudEnvironmentsState };
  /** Settings > Privacy and Security > Shared Links fixture state; default the mock's shares. */
  sharedLinks?: SharesState;
  library?: LibraryListing;
  /** The CLI refuses every library change with this text (a preview is open). */
  libraryRefusal?: string;
  doctor?: DoctorReport;
  /** Where the doctor's notice draws; default the shipped one (customizeDoctor.ts). */
  doctorTreatment?: DoctorTreatment;
  keys?: KeysState;
  hub?: HubState;
  tokens?: DeveloperTokensState;
  autocloud?: AutocloudState;
  connections?: ConnectionsState;
  /** Id of the Accounts team marked active (Connections shows its owner menu). */
  activeTeam?: string;
  tailnet?: TailnetState | null;
  models?: ModelsState | null;
  modelsLoading?: boolean;
  modelAccessChecking?: boolean;
  agents?: Partial<AgentsState>;
  /** Settings > Agents > Add > Endpoint: the models Fetch Models lists and the hello turn's answer; default three models, passing turn. */
  endpoint?: Partial<MockEndpoint>;
  harnesses?: HarnessesState;
  devices?: DevicesState;
  channels?: ChannelsState | null;
  channelSwitch?: ChannelSwitch | null;
  switchRefusal?: string;
  /** An in-place sign-in's finish never answers, so the card stays on its code. */
  signInHold?: boolean;
  integrations?: IntegrationsState;
  backdropImages?: Record<string, string>;
  loading?: boolean;
  steps?: PageFixtureStep[];
  allThemes?: boolean;
};
export type PasswordsPageVariant = VariantBase & {
  data: MockData;
  loading?: boolean;
  authenticate?: boolean;
  gesture?: boolean;
  confirm?: boolean;
  failure?: { op: string; code: string; message: string };
  steps?: PageFixtureStep[];
};

export type ChipHostFixture = {
  paths?: Record<string, { place: "root" | "outside" | "denied" | "missing"; folder: boolean }>;
  sites?: Record<string, { icon?: string; title?: string }>;
  policy?: {
    outsideRoots?: "confirm" | "text" | "open";
    remoteImages?: "click" | "never" | "always";
    clickFreeImageHosts?: string[];
  };
  images?: Record<string, string | null>;
  media?: Record<string, string>;
  videos?: Record<string, unknown>;
  /** Methods the host refuses (`{ok: false}`), as another machine's host may refuse `media.load` and `video.quickLook`. */
  refused?: string[];
  browsers?: { id: string; name: string; icon?: string }[];
  projectIcons?: Record<string, string>;
  projectGlyphs?: Record<string, string>;
  pullRequests?: Record<string, PullRequestFixture>;
};

export type PullRequestFixture = {
  pullRequest: Record<string, unknown> | null;
  fetchedAt?: number;
  reading?: boolean;
};

export type ExperimentStep = { name: string; run: Play };

/** Frame timings of one arm from a matrix run on a Freestyle VM (scripts/gallery-matrix). */
export type ArmMeasurement = {
  run: string;
  engine: "chromium" | "webkit";
  /** Frames sampled across the script's steps. */
  frames: number;
  /** Frame interval percentiles and maximum, in ms. */
  p50: number;
  p95: number;
  max: number;
  /** Frames over 16.7 ms. */
  over16: number;
  /** Main-thread ms per toggle the arm spent planning motion (largest). */
  planMs?: number;
  settleCount?: number;
  settleP50?: number;
  settleP95?: number;
  settleMax?: number;
  /** The frame strip image, relative to the run's folder. */
  strip?: string;
};

/**
 * An entry's experiment: `definition`'s arms render the same variant side by side in `compare`; `script` drives them all. `setup` runs before step 1 with animations finished. `measurements` are matrix-run numbers per arm, shown in cell captions.
 */
export type GalleryExperiment = {
  definition: Experiment;
  setup?: Play;
  script: ExperimentStep[];
  measurements?: Record<string, ArmMeasurement>;
};

/** Common to every variant. */
type VariantBase = {
  note?: string;
  /** The stage's height in px; else the entry's. */
  height?: number;
  /**
   * Steps driving the mounted page into the variant's state (play.ts), run before the stage is ready, in the shell and the matrix runner.
   */
  play?: Play;
  checks?: PlayChecks;
  /** Title area tone the variant is drawn under, over the env's (env.ts TITLE_AREA_TONES), for variants meaningful under one tone only. */
  titleAreaTone?: import("./env").TitleAreaToneName;
  /** Picture the variant is drawn over when the env sets none (env.ts BACKGROUNDS), or one per scheme. The window turns see-through as over a user picture, for variants meaningful only over one; a stage that painted its own gets neither.
   * `{ dark: "busy", light: "light" }` is the control contrast audit's pairing (test/support/controlContrast.ts): the wallpaper tint is the theme's whatever the picture (ReadabilityOverArtTests), so light text is not held to 4.5:1 over a busy picture. */
  background?: import("./env").GalleryBackground | Record<"dark" | "light", import("./env").GalleryBackground>;
  /** A whole look the variant is drawn under (golden/look.ts): its theme file for the env's scheme, and in the agent pane its settings, stylesheet and composer look. */
  look?: import("./golden/look").GoldenLook;
  /** Font study pairing (fontStudy/candidates.ts) applied before mount like the `fontStudy` URL key (which wins); the mock app's chrome uses it too. */
  fontStudy?: string;
};

export type AgentPaneVariant = VariantBase & {
  composerLook?: import("../agent-session/acpmux/composerLook").ComposerLook;
  ready?: Record<string, unknown>;
  /** Fields over the pushed theme (`applyTheme`, AgentPaneTheme.swift), e.g. a Debug Settings value (`codexToolRuns`). */
  theme?: Record<string, unknown>;
  /** The snapshot the bridge delivers after `ready`. */
  snapshot: AcpmuxSnapshot;
  /** A recorded chat (fixtures/recording.ts): its rows replace the snapshot's, and its harness and family win. */
  recording?: import("./fixtures/recording").Recording;
  mockHarnesses?: unknown[];
  mockHarnessHealth?: Record<string, { auth: "signedIn" | "signedOut" | "unknown"; login?: string }>;
  /** With `ready.transport: "mock"`: how the mock `session/new` goes: after `delayMs` (slow start), refused with `error`; `startMode` makes `_acpmux/start_mode` name the mode the new chat reports. */
  mockStart?: { delayMs?: number; error?: string; startMode?: boolean };
  mockCapabilities?: string[];
  mockTrustPending?: boolean;
  mockSessionAuth?: {
    state: "ready" | "signedOut" | "expired" | "routeAuthNeeded" | "routeUnreachable" | "peerUnreachable" | "unknown";
    source: "peerLink" | "routeProbe" | "turn" | "authCheck" | "none";
    evidenceAt: number | null;
    detail?: string;
    harness: string;
    host: string | null;
    routeId: string | null;
    fromSessionId: string | null;
    login?: { kind: "terminal" | "route"; command?: string; host?: string | null; routeId?: string | null };
    credential?: "login" | "apiKey" | "cmux";
    /** The provider id of a refused API key ("opencode-go"). */
    provider?: string;
  };
  /** Answers for native page methods (`turn.undo`, ...) by name; others answer null. `{ nativeError: {code, userMessage?} }` answers as the app refusing. A function gets the call's params, for answers too large to write out. */
  native?: Record<string, unknown>;
  chipHost?: ChipHostFixture;
  /** Snapshot delivered after a host call, by method: what acpmux would send next (`chat.cancel`: the turn ends, the next queued prompt starts). */
  afterCall?: Record<string, AcpmuxSnapshot>;
  /** Ms a native method's answer waits, by method: a slow call shown in progress (New Worktree's "Creating worktree…"). */
  nativeDelayMs?: Record<string, number>;
  /** The chat's `display` push (AgentPaneDisplaySetting.swift, chatDisplay.ts): `agentPane.display.*` keys and app keys, e.g. `{ "sidebar.minimal": true }`. */
  display?: Record<string, unknown>;
  /** The app's `editedFiles` push (`agentPane.editedFiles.*`, turnChanges/settings.ts), set before the
   *  pane mounts, as the app sends it at start: `{ show: "never" }` draws an edit's plain tool row with
   *  no edited-files card. Absent: the default (the card shows). */
  editedFiles?: Record<string, unknown>;
  /** Claude workflows (default on; false as the `workflowLabs` push sends): transcript card and Session Info panel. */
  workflowLabs?: boolean;
  /** `<html data-*>` attributes set at document start for Debug Settings (AgentPaneTunables `documentAttributes`), by name without `data-`: `{ "needs-you": "off" }`. */
  documentAttributes?: Record<string, string>;
  /** Experiment arms pinned by id (experiments/experiment.ts) before the pane's scripts run, so an arm's look survives default changes. */
  experiments?: Record<string, string>;
  /** Settings > Advanced > Experiments switches turned on by name, as `applyExperiments` sends them (experiments/switches.ts). */
  experimentSwitches?: Record<string, boolean>;
  /** The first chat has Session Info open. It starts closed in every new pane (sessionInfoState.ts); stages drawing it set this. */
  sessionInfoOpen?: boolean;
  /** Mock app tab strip (mock-app.html): other tabs' titles in order; this chat's tab is named by the snapshot's title. */
  windowTabs?: string[];
};

export type MarkdownPageVariant = VariantBase & {
  path: string;
  /** Null: the page opens in its empty state (no file). */
  text: string | null;
  readOnly?: boolean;
  githubRepository?: string;
  /** cmux.json's `markdown` section. */
  settings?: Record<string, unknown>;
  /** The user's markdown/theme.css. */
  themeCSS?: string;
  files?: Record<string, string>;
  find?: string;
  disconnected?: boolean;
};

export type DiffFixtureFile = { path: string; before?: string; after?: string };

export type DiffPageVariant = VariantBase & {
  title?: string;
  layout?: "split" | "unified";
  /** A unified patch (`git diff` output) or files to diff. */
  patch?: string;
  files?: DiffFixtureFile[];
  repoRoot?: string;
  baseRef?: string;
  branchGroups?: BranchPickerGroup[];
  sourceOptions?: SourceOption[];
  fingerprintError?: { code: string; message: string };
  mode?: "loading" | "error";
  openError?: { code: string; message: string };
  comments?: DiffCommentRecord[];
  commentsSend?: boolean;
  commentsReview?: DiffReviewTarget;
  /** The diff chat's review brief the host answers (`cmux.diff.brief`), as `_acpmux/review_brief`; absent, no brief. */
  reviewBrief?: unknown;
  /** Plain English: the sentence the host writes (`cmux.diff.summary`, after `delayMs`) for a hunk whose patch contains each key, or a `summaryCheck` refusal reason. Absent, no summary op. */
  summaries?: { sentences: Record<string, string>; delayMs?: number } | { refused: string };
  /** Experiment arms pinned by id (experiments/experiment.ts) before the page's scripts run, so an arm's look survives default changes. */
  experiments?: Record<string, string>;
};

export type AppsPageVariant = VariantBase & {
  hash?: string;
  mode?: "normal" | "loading" | "error";
  action?: "install";
  error?: { code: string; message: string };
  detailError?: { code: string; message: string };
  data: {
    details: Record<string, AppDetail>;
    installed: Record<string, InstalledApp>;
    grants: Record<string, Grants>;
    /** Owner offers the Examples shelf (developer mode or a `cmux ext dev` app). */
    examples?: boolean;
    /** Package files `cmux.apps.asset.get` serves, by app and path. */
    assets?: Record<string, Record<string, string>>;
  };
};

/** Cloud page on a cmuxPage host serving the Cloud app server's projection. */
export type CloudPageVariant = VariantBase & {
  mode?: "normal" | "loading" | "error";
  action?:
    | "select-machine"
    | "create"
    | "create-at-cap"
    | "get"
    | "ports-pending"
    | "ports-shared"
    | "cleanup-team"
    | "resume";
  error?: { code: string; message: string };
  signedIn?: boolean;
  layout?: "rows" | "cards";
  /** URL fragment, e.g. `#/get`. */
  hash?: string;
  /** Active machine limit when it differs from the sample plan's. */
  maxActive?: number;
  /** Sample forwards for Ports variants (gallery-only). */
  ports?: import("../pages/cloud/ops").PortForward[];
  /** Hold one port action after activation to show the busy state. */
  pendingAction?: "forward" | "close" | "browser" | "share" | "revoke";
  /** Snapshot list fails once; Retry loads the samples. */
  snapshotsFail?: boolean;
  /** Cleanup as `cloud.plan.get` `retention`; absent: server lacks it. */
  retention?: import("../pages/cloud/ops").CloudRetention;
  /** Machines cap (paused count): a create past it is refused with a cap offer. */
  machinesCap?: number;
  /** Running machines the platform calls idle; a create at the running limit pauses one. */
  idle?: string[];
  /** Machine the cap refusal names to free (`details.free_up`). */
  freeUp?: { machine: string; name: string | null; reason: string };
  /** Caller is not a team admin: saving cleanup numbers is refused. */
  retentionForbidden?: boolean;
  /** Team spending cap from `cloud.plan.get`; at the cap a start or create is refused. */
  spendCap?: NonNullable<import("../pages/cloud/ops").CloudPlan["spend_cap"]>;
  /** Member's monthly budget is spent: a start or create is refused. */
  memberBudget?: { spent_usd: number; limit_usd: number };
  /** Plan hours and spend limit (RFD 0081); set, the default-off switch turns on. */
  pool?: import("../pages/cloud/pool").PoolStanding;
  /** Turns the default-off spend-limit switch on without a pool (the usage allowance shows under This month). */
  spendLimitSwitch?: boolean;
  /** Spend limit setter refused: caller is not a team admin. */
  spendLimitForbidden?: boolean;
  /** Latest surge from the list's last page (Machines surge card). */
  surge?: import("../pages/cloud/ops").CloudSurge;
  /** Billing read: latest payment failed (true), or the read fails ("fail"). */
  paymentPastDue?: boolean | "fail";
  /** Usage (`cloud.usage.current`): "fail" fails the read, "hold" keeps it loading; absent: not served. */
  usage?: import("../pages/cloud/ops").CloudUsage | "fail" | "hold";
  /** Plan named by the account panel (`plan_id`) when not the sample's. */
  planId?: string;
  machines: CloudMachine[];
  snapshots: CloudSnapshot[];
};

/** Changelog page on a cmuxPage host serving verified release notes. */
export type ChangelogPageVariant = VariantBase & {
  mode?: "normal" | "loading" | "error";
  error?: { code: string; message: string };
  current?: string;
  notes: ReleaseNotes[];
  /** Route the host opens (`#/?from=<v>&to=<v>`, an update's span). */
  route?: string;
};

/** Icon picker page on a cmuxPage host serving a picker session. */
export type IconPickerPageVariant = VariantBase & {
  session: PickerSession;
  /** Saved picker prefs (Frequently Used, skin tone, symbol rendering). */
  prefs?: unknown;
  assetState?: "loading" | "error";
  /** Host refuses the pick (`finish` rejects): picker stays open and says so. */
  finishState?: "refused";
  query?: string;
  active?: number;
  mode?: "normal" | "empty";
};

/** Code editor page (src/pages/editor) on a cmuxPage host with a fixture file. */
export type EditorPageVariant = VariantBase & {
  path?: string;
  text?: string;
  hash?: string;
  size?: number;
  readOnly?: boolean;
  readOnlyReason?: ReadOnlyReason;
  recoveredText?: string;
  settings?: unknown;
  files?: Record<string, EditorFile>;
  recents?: Array<{ path: string; name?: string; openedAt: number }>;
  /** Leave the first host request pending to show the loading state. */
  loading?: boolean;
  error?: "network" | "permission" | "not-found" | "not-file" | "too-large";
  conflict?: { hash: string; text?: string; deleted?: boolean };
};

/** History page (src/pages/history) on a cmuxPage host with timeline entries. */
export type HistoryPageVariant = VariantBase & {
  entries?: HistoryEntry[];
  /** The app's cookie backups (the Cookie Backups panel). */
  cookieBackups?: CookieBackup[];
  loading?: boolean;
  /** Owner's list incomplete (`pending_kinds`): page shows its still-loading line. */
  pending?: boolean;
  error?: "network" | "permission" | "not-found";
  query?: {
    text?: string;
    filter?: HistoryFilter;
    grouping?: HistoryGrouping;
    selectIndex?: number;
    menuIndex?: number;
    /** Opens the Cookie Backups panel. */
    cookieBackups?: boolean;
  };
};

/** Keyboard shortcuts page (src/pages/keybindings) on a cmuxPage host with bindings. */
export type KeybindingsPageVariant = VariantBase & {
  bindings?: Binding[];
  loading?: boolean;
  error?: "network" | "unsupported" | "not-found";
  query?: { text?: string; conflictsOnly?: boolean; selectIndex?: number; editIndex?: number; record?: boolean };
};

/** React component with props, for components no page host draws. */
export type ComponentVariant<P> = VariantBase & {
  props: P;
  /** Experiment arms pinned by experiment id (experiments/experiment.ts), set before load, so the variant keeps its arm when the default moves. */
  experiments?: Record<string, string>;
  /** Gallery-only answers for the reply chip/preview host calls. */
  chipHost?: ChipHostFixture;
};

/**
 * Native (Swift) view variant: the builder registered under the same id in CmuxNextGallery
 * decodes `fixture`, a repo-relative JSON path (shared with the model's tests) or inline JSON.
 */
export type NativeVariant = VariantBase & { fixture?: string | Record<string, unknown> };

type EntryBase<V> = {
  /** Unique dotted lower kebab case (`area.name`), same id in both hosts. */
  id: string;
  title: string;
  /** Sidebar group. */
  area: string;
  /** Flagged or unshipped surfaces go in the final Experimental sidebar group. */
  experimental?: boolean;
  /**
   * What the entry shows, for the coverage test: `<path under webviews/src>#<ExportName>` (path alone: every export) for web components, `page:<PageDescriptor id>` for pages, `swift:<TypeName>` for native views. A cover may also name another existing file under webviews/src (`path#name`) that the entry exercises; it counts toward no component's coverage.
   */
  covers: string[];
  /** Default stage height in px (else 520). */
  height?: number;
  /** Width presets in px when they differ from the host's. */
  widths?: Partial<Record<WidthName, number>>;
  /** Elements that must not move while a play step acts elsewhere (play.ts). */
  anchors?: PlayTarget[];
  /** Opt into viewer choices tied to a tracker item. */
  checks?: PlayChecks;
  /** Opt into viewer choices tied to a tracker item. */
  pick?: { beadId: string; recommendedId: string };
  /** Experiment arms compared side by side (view `compare`). */
  experiment?: GalleryExperiment;
  /** Values the stage edits live (a curve editor each; experiments/tunable.ts). */
  tunables?: readonly Tunable[];
  /**
   * Header switches (options.ts), each setting one prop of a component entry's variant. The URL keeps only values the viewer changed.
   */
  options?: readonly GalleryOption[];
  /** Extra filter words (synonyms). */
  keywords?: readonly string[];
  variants: Record<string, V>;
};

export type AgentPaneEntry = EntryBase<AgentPaneVariant> & { host: "agent-pane" };
export type MarkdownPageEntry = EntryBase<MarkdownPageVariant> & { host: "markdown-page" };
export type DiffPageEntry = EntryBase<DiffPageVariant> & { host: "diff-page" };
export type AppsPageEntry = EntryBase<AppsPageVariant> & { host: "apps-page" };
export type CloudPageEntry = EntryBase<CloudPageVariant> & { host: "cloud-page" };
export type ChangelogPageEntry = EntryBase<ChangelogPageVariant> & { host: "changelog-page" };
export type IconPickerPageEntry = EntryBase<IconPickerPageVariant> & { host: "icon-picker-page" };
export type EditorPageEntry = EntryBase<EditorPageVariant> & { host: "editor-page" };
export type HistoryPageEntry = EntryBase<HistoryPageVariant> & { host: "history-page" };
export type KeybindingsPageEntry = EntryBase<KeybindingsPageVariant> & { host: "keybindings-page" };
export type ComponentEntry<P = Record<string, unknown>> = EntryBase<ComponentVariant<P>> & {
  host: "component";
  /** The component; loaded only in a stage frame. */
  load: () => Promise<ComponentType<P>>;
  /** Stylesheets the component needs, loaded before it. */
  styles?: () => Promise<unknown>;
  /**
   * Agent pane component: the host loads the pane's strings and stylesheet and applies its theme (AgentPaneTheme via applyAgentTheme).
   */
  pane?: boolean;
};
/** Drawn only by the native gallery; the web gallery lists it with its native snapshots. */
export type NativeEntry = EntryBase<NativeVariant> & { host: "native" };

export type SettingsPageEntry = EntryBase<SettingsPageVariant> & { host: "settings-page" };
export type PasswordsPageEntry = EntryBase<PasswordsPageVariant> & { host: "passwords-page" };
export type GalleryEntry =
  | AgentPaneEntry
  | MarkdownPageEntry
  | DiffPageEntry
  | AppsPageEntry
  | CloudPageEntry
  | ChangelogPageEntry
  | IconPickerPageEntry
  | EditorPageEntry
  | HistoryPageEntry
  | KeybindingsPageEntry
  | SettingsPageEntry
  | PasswordsPageEntry
  | ComponentEntry<any>
  | NativeEntry;
export type HostKind = GalleryEntry["host"];

export {
  settingsPageEntry,
  passwordsPageEntry,
  agentPaneEntry,
  markdownPageEntry,
  diffPageEntry,
  appsPageEntry,
  cloudPageEntry,
  changelogPageEntry,
  iconPickerPageEntry,
  editorPageEntry,
  historyPageEntry,
  keybindingsPageEntry,
  componentEntry,
  nativeEntry,
} from "./entry";

export const DEFAULT_STAGE_HEIGHT = 520;

export function stageHeight(entry: GalleryEntry, variant: string): number {
  return entry.variants[variant]?.height ?? entry.height ?? DEFAULT_STAGE_HEIGHT;
}

export const ENTRY_ID = /^[a-z0-9-]+(\.[a-z0-9-]+)+$/;
export const VARIANT_NAME = /^[a-z0-9]+(-[a-z0-9]+)*$/;

/** Checks entries: unique ids, at least one variant each, URL-safe names. */
export function validateEntries(entries: readonly GalleryEntry[]): string[] {
  const problems: string[] = [];
  const seen = new Set<string>();
  for (const entry of entries) {
    if (!ENTRY_ID.test(entry.id)) problems.push(`${entry.id}: the id must be dotted lower kebab case`);
    if (seen.has(entry.id)) problems.push(`${entry.id}: duplicate id`);
    seen.add(entry.id);
    const variants = Object.keys(entry.variants);
    if (variants.length === 0) problems.push(`${entry.id}: no variants`);
    for (const name of variants)
      if (!VARIANT_NAME.test(name)) problems.push(`${entry.id}#${name}: variant names are lower kebab case`);
    if (entry.pick) {
      if (!/^cx-[a-z0-9.]+$/.test(entry.pick.beadId)) problems.push(`${entry.id}: invalid pick bead id`);
      if (!variants.includes(entry.pick.recommendedId)) problems.push(`${entry.id}: recommended variant is missing`);
    }
    if (entry.covers.length === 0) problems.push(`${entry.id}: covers nothing`);
    if (entry.experiment) {
      const { definition, script, measurements } = entry.experiment;
      for (const problem of validateExperiments([definition])) problems.push(`${entry.id}: ${problem}`);
      if (script.length === 0) problems.push(`${entry.id}: the experiment script has no steps`);
      if (new Set(script.map((step) => step.name)).size !== script.length)
        problems.push(`${entry.id}: experiment step names repeat`);
      for (const arm of Object.keys(measurements ?? {}))
        if (!armIds(definition).includes(arm)) problems.push(`${entry.id}: a measurement names no arm ${arm}`);
    }
    for (const problem of validateTunables(entry.tunables ?? [])) problems.push(`${entry.id}: ${problem}`);
    for (const problem of validateOptions(entry.options ?? [])) problems.push(`${entry.id}: ${problem}`);
    for (const option of entry.options ?? [])
      for (const [name, variant] of Object.entries(entry.variants)) {
        const value = (variant as { props?: Record<string, unknown> }).props?.[option.id];
        if (value === undefined) continue;
        const encoded =
          option.kind === "toggle" ? (value === true ? "on" : value === false ? "off" : undefined) : String(value);
        if (encoded === undefined || !optionAccepts(option, encoded))
          problems.push(`${entry.id}#${name}: prop ${option.id} is not one of the option's values`);
      }
    if (entry.options?.length && entry.host !== "component")
      problems.push(`${entry.id}: options set props, so only component entries take them`);
    for (const problem of checkReasons(entry.checks)) problems.push(`${entry.id}: ${problem}`);
    for (const [name, variant] of Object.entries(entry.variants))
      for (const problem of checkReasons(variant.checks)) problems.push(`${entry.id}#${name}: ${problem}`);
  }
  return problems;
}
