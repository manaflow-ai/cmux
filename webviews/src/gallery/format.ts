// The gallery's fixture format: ONE format for both hosts (the web gallery here, the DEBUG native
// gallery in cmux-next, CmuxNextGallery). A `<name>.gallery.ts(x)` file next to a component or
// page exports one entry by default: an id, which host draws it, what it covers and its named
// variants. A variant is plain data of the real structures (an AcpmuxSnapshot, a markdown file, a
// patch, a Swift model's JSON), never a copy of the component: the host feeds it through the
// input the app uses (the pane bridge, the cmuxPage bridge, the Swift view's model), so the real
// code renders it.
//
// Ids are dotted lower kebab case (`agent-pane.transcript`, `home.list-row`), the same in Swift
// and TypeScript; variant names are lower kebab case (`pending-single`, `9`). The URL names both.
//
// Gallery files import types only (and pure data helpers), so a test can import every one of them
// without a DOM (test/gallery-coverage.test.ts). A component host loads its component lazily.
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
import type {
  AccountsState,
  AgentsState,
  ChannelSwitch,
  ChannelsState,
  CloudEnvironmentsState,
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

/** Initial gestures use the real controls, so local forms remain interactive. */
export type PageFixtureStep = {
  selector: string;
  action: "click" | "input" | "change" | "focus" | "select" | "enter" | "wait";
  value?: string;
};
export type SettingsPageVariant = VariantBase & {
  section: string;
  focus?: string;
  /** The workspace the page was opened for (Change Background… on a workspace). */
  workspace?: string;
  options?: MockOptions;
  host?: Partial<HostLists>;
  accounts?: AccountsState;
  /** Settings > Accounts > Cloud Environments fixture state. */
  environments?: CloudEnvironmentsState;
  /** The first READS environment refreshes find the list not read yet (`environments` as given, e.g. not available:
   * signed in a moment ago); the next one serves THEN. */
  environmentsLate?: { reads: number; then: CloudEnvironmentsState };
  /** Settings > Privacy and Security > Shared Links fixture state; default the mock's shares. */
  sharedLinks?: SharesState;
  /** Appearance > Customization Library fixture state; default the mock's few entries. */
  library?: LibraryListing;
  /** The CLI refuses every library change with this text (a preview is open). */
  libraryRefusal?: string;
  /** Personalization > Customization Problems: `cmux customize doctor`'s report; default none. */
  doctor?: DoctorReport;
  /** Where the doctor's one-line notice draws; default the shipped one (customizeDoctor.ts). */
  doctorTreatment?: DoctorTreatment;
  /** Settings > Keys fixture state (requests and keys); default the mock's. */
  keys?: KeysState;
  /** Settings > Integrations fixture state; default the mock's (a waiting Stripe refund). */
  hub?: HubState;
  /** Settings > Developer fixture state; default the mock's (two personal tokens). */
  tokens?: DeveloperTokensState;
  /** Settings > Automations fixture state; default the mock's (three automations, one failed run). */
  autocloud?: AutocloudState;
  /** Settings > Connections fixture state; default the mock's (Linear and Sentry connected). */
  connections?: ConnectionsState;
  /** The id of the Accounts team to mark active (Settings > Connections shows its owner menu). */
  activeTeam?: string;
  /** Settings > Server > This Mac on Your Tailnet fixture state (null: no tailnet); default signed out. */
  tailnet?: TailnetState | null;
  /** Settings > Models fixture state (null: a host without the part); default the mock's Mac logins. */
  models?: ModelsState | null;
  /** Hold the connection list in flight while the Cloud page draws its loading rows. */
  modelsLoading?: boolean;
  /** Hold a provider check while its form draws the checking state. */
  modelAccessChecking?: boolean;
  /** Settings > Agents over the mock's harness list (`manages: false`: an older acpmux). */
  agents?: Partial<AgentsState>;
  /** Settings > Agents > Add > Endpoint: what the endpoint lists for Fetch Models and the hello
   * turn's answer; default three models and a passing turn. */
  endpoint?: Partial<MockEndpoint>;
  /** Settings > Agents > Harnesses; default the mock's four. */
  harnesses?: HarnessesState;
  /** Settings > Devices; default the mock's (this Mac, two other devices, two relays). */
  devices?: DevicesState;
  /** Settings > Updates' Channels card (null: no updater); default the mock's tracks. */
  channels?: ChannelsState | null;
  /** The Channels card's way back to the picked channel; default none. */
  channelSwitch?: ChannelSwitch | null;
  /** The host's refusal of every Switch; default none (Switch runs). */
  switchRefusal?: string;
  /** An in-place sign-in's finish never answers, so the card stays on its code (logins done right). */
  signInHold?: boolean;
  /** Settings > Agents > Agent integrations; default the mock's four (focus `agents.integrations` opens it). */
  integrations?: IntegrationsState;
  /** Public-safe thumbnail data URLs for native-origin backdrop images. */
  backdropImages?: Record<string, string>;
  loading?: boolean;
  steps?: PageFixtureStep[];
  /** Publish every bundled theme and its colors (the app does); default the mock's six. */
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

/** Public-safe answers for the agent pane's link/image/browser host calls. */
export type ChipHostFixture = {
  paths?: Record<string, { place: "root" | "outside" | "denied" | "missing"; folder: boolean }>;
  sites?: Record<string, { icon?: string; title?: string }>;
  policy?: {
    outsideRoots?: "confirm" | "text" | "open";
    remoteImages?: "click" | "never" | "always";
    clickFreeImageHosts?: string[];
  };
  images?: Record<string, string | null>;
  /** `media.load` answers: the URL the player plays for each path. */
  media?: Record<string, string>;
  /** `video.info` answers: a video's length, size and poster for each path (composer/videoAttachments.ts). */
  videos?: Record<string, unknown>;
  /** Methods the host refuses (`{ok: false}`), as a chat on another machine's host may refuse
   *  `media.load` and `video.quickLook`. */
  refused?: string[];
  browsers?: { id: string; name: string; icon?: string }[];
  /** `project.icon` answers: a project folder's favicon as a data URL (projectIcon.ts). */
  projectIcons?: Record<string, string>;
  /** `project.icon` answers' `glyph`: a project folder's language or framework (projectIcon.ts). */
  projectGlyphs?: Record<string, string>;
  /** `pr.inspect` answers, by pull request address: the pull request card's own fixture. */
  pullRequests?: Record<string, PullRequestFixture>;
};

/** One `pr.inspect` answer: what the host has for a pull request, and how old it is. */
export type PullRequestFixture = {
  pullRequest: Record<string, unknown> | null;
  /** Seconds since 1970; left out when the host has never had an answer. */
  fetchedAt?: number;
  reading?: boolean;
};

/** One step of an experiment's scripted interaction (the compare view replays them in sync). */
export type ExperimentStep = { name: string; run: Play };

/** Frame timings of one arm, from a matrix run on a Freestyle VM (scripts/gallery-matrix). */
export type ArmMeasurement = {
  /** The matrix run's name (its index is at :18796/matrix/<run>/). */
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
  /** Main-thread time the arm spent planning its motion, in ms per toggle (largest). */
  planMs?: number;
  /** Action-to-settled samples across clicks, keys and press-drag pointer steps. */
  settleCount?: number;
  settleP50?: number;
  settleP95?: number;
  settleMax?: number;
  /** The frame strip image, relative to the run's folder. */
  strip?: string;
};

/**
 * An entry's experiment: the arms of `definition` render the same variant side by side in the
 * `compare` view, and `script` drives them all at once. `setup` runs before step 1 with every
 * animation finished at once (the starting state). `measurements` are the numbers a matrix run
 * measured for each arm, shown in the cell captions.
 */
export type GalleryExperiment = {
  definition: Experiment;
  setup?: Play;
  script: ExperimentStep[];
  measurements?: Record<string, ArmMeasurement>;
};

/** Common to every variant. */
type VariantBase = {
  /** One line for the stage header: what the variant shows. */
  note?: string;
  /** The stage's height in px; else the entry's. */
  height?: number;
  /**
   * Steps that drive the mounted page into the variant's state (play.ts): an open menu, a typed
   * prompt. They run before the stage is ready, in the shell and in the matrix runner alike.
   */
  play?: Play;
  /** Variant-specific play thresholds, merged over the entry defaults. */
  checks?: PlayChecks;
  /** The title area tone the variant is drawn under, over the env's (env.ts TITLE_AREA_TONES): for
   * a variant that only means something under one tone (a folder tab's join under Subtle Tone). */
  titleAreaTone?: import("./env").TitleAreaToneName;
  /** The picture the variant is drawn over when the env sets none (env.ts BACKGROUNDS), or one per scheme: the window
   * turns see-through as over the user's picture in the app (the theme's tint over it, the pane's inks fit for it), for
   * a variant that only means something over a picture. A stage that painted its own picture got neither.
   * `{ dark: "busy", light: "light" }` is the control contrast audit's pairing (test/support/controlContrast.ts): the
   * wallpaper tint is the theme's whatever the picture (ReadabilityOverArtTests), so a light theme's text is not held
   * to 4.5:1 over a busy picture. */
  background?: import("./env").GalleryBackground | Record<"dark" | "light", import("./env").GalleryBackground>;
  /** A whole look the variant is drawn under (golden/look.ts): its theme file for the env's scheme
   * over the env's theme, and, in the agent pane, its settings, stylesheet and composer look. */
  look?: import("./golden/look").GoldenLook;
  /** A font study pairing (fontStudy/candidates.ts) the variant is drawn in, applied before the page
   * mounts as the `fontStudy` URL key is (which wins over it); the mock app draws its chrome in it too. */
  fontStudy?: string;
};

/** The whole agent pane (AcpmuxApp) on the pane bridge, as the app hosts it. */
export type AgentPaneVariant = VariantBase & {
  /** The composer's initial look, before the pane mounts; absent uses the app's default. */
  composerLook?: import("../agent-session/acpmux/composerLook").ComposerLook;
  /** Fields of the `ready` answer the app sends (newTab, draft, newSession, machineName, ...). */
  ready?: Record<string, unknown>;
  /** Fields over the theme the app pushes (`applyTheme`, AgentPaneTheme.swift), such as a Debug
   *  Settings value it carries (`codexToolRuns`). */
  theme?: Record<string, unknown>;
  /** The snapshot the bridge delivers after `ready`. */
  snapshot: AcpmuxSnapshot;
  /** A recorded chat (fixtures/recording.ts): its rows, as the pane's client makes them, replace the
   *  snapshot's, and the snapshot's harness and family become the recording's. */
  recording?: import("./fixtures/recording").Recording;
  /** With `ready.transport: "mock"`: the harnesses the mock daemon lists (`[]`: none installed). */
  mockHarnesses?: unknown[];
  /** Mock-daemon health rows by harness id. Absent keeps its signed-in default. */
  mockHarnessHealth?: Record<string, { auth: "signedIn" | "signedOut" | "unknown"; login?: string }>;
  /** With `ready.transport: "mock"`: how the mock daemon's `session/new` goes: after `delayMs`
   *  (an agent slow to start), refused with `error` (one that fails to); `startMode` has its
   *  `_acpmux/start_mode` name the mode the new chat then reports, as acpmux does. */
  mockStart?: { delayMs?: number; error?: string; startMode?: boolean };
  /** With `ready.transport: "mock"`: the capability ids the mock daemon's `initialize` names. */
  mockCapabilities?: string[];
  /** With `ready.transport: "mock"`: `session/new` refuses with `trust.pending` until a folder is trusted. */
  mockTrustPending?: boolean;
  /** Mock-daemon selected-session auth reply. Expiry is session-scoped, never a harness health row. */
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
    /** Whose credential refused the chat, as acpmux names it. */
    credential?: "login" | "apiKey" | "cmux";
    /** The provider id of a refused API key ("opencode-go"). */
    provider?: string;
  };
  /** Answers for native page methods (`turn.undo`, ...) by name; any other method answers null.
   * `{ nativeError: {code, userMessage?} }` answers as the app refusing the call. A function is
   * called with the call's params for its answer (one too large to write out, made when asked). */
  native?: Record<string, unknown>;
  /** Gallery-only answers for the reply chips and preview card's host calls. */
  chipHost?: ChipHostFixture;
  /** The snapshot the bridge delivers after the pane makes a host call, by method: what acpmux
   *  would send next (`chat.cancel`: the turn ends and the next queued prompt starts). */
  afterCall?: Record<string, AcpmuxSnapshot>;
  /** Milliseconds a native method's answer waits, by method: a slow host call the pane shows as
   *  in progress (New Worktree's "Creating worktree…"). */
  nativeDelayMs?: Record<string, number>;
  /** The chat's `display` push (AgentPaneDisplaySetting.swift, chatDisplay.ts): `agentPane.display.*`
   *  keys and the app keys the chat follows, such as Minimal Mode (`{ "sidebar.minimal": true }`). */
  display?: Record<string, unknown>;
  /** The app's `editedFiles` push (`agentPane.editedFiles.*`, turnChanges/settings.ts), set before the
   *  pane mounts, as the app sends it at start: `{ show: "never" }` draws an edit's plain tool row with
   *  no edited-files card. Absent: the default (the card shows). */
  editedFiles?: Record<string, unknown>;
  /** Claude workflows (on by default; false as the app's `workflowLabs` push would send it turns
   *  them off): a Claude workflow's transcript card and its Session Info panel. */
  workflowLabs?: boolean;
  /** `<html data-*>` attributes the app sets at document start for Debug Settings choices
   *  (AgentPaneTunables `documentAttributes`), by name without `data-`: `{ "needs-you": "off" }`. */
  documentAttributes?: Record<string, string>;
  /** Experiment arms the variant pins, by experiment id (experiments/experiment.ts), set before the
   *  pane's scripts run: a variant about one arm's look keeps it when the default moves. */
  experiments?: Record<string, string>;
  /** Settings > Advanced > Experiments switches the variant turns on, by name (`{ foldSummaryCounts:
   *  true }`), as the app's `applyExperiments` push sends them (experiments/switches.ts). */
  experimentSwitches?: Record<string, boolean>;
  /** The pane's first chat has Session Info open, as a person who opened it there has it. Session
   *  Info starts closed in every new pane (sessionInfoState.ts); a stage that draws it set this. */
  sessionInfoOpen?: boolean;
  /** The mock app's tab strip (mock-app.html): other tabs' titles beside this chat's, in order; the
   * chat's own tab is the one named by the snapshot's title. */
  windowTabs?: string[];
};

/** The markdown editor page (src/pages/markdown) on an in-page cmuxPage host. */
export type MarkdownPageVariant = VariantBase & {
  path: string;
  /** Null: the page opens in its empty state (no file). */
  text: string | null;
  readOnly?: boolean;
  /** Gallery-only GitHub `origin` repository used for bare issue references. */
  githubRepository?: string;
  /** cmux.json's `markdown` section. */
  settings?: Record<string, unknown>;
  /** The user's markdown/theme.css. */
  themeCSS?: string;
  /** Other files links may name (and the empty state's recents). */
  files?: Record<string, string>;
  /** Opens find (the `find` page command, Cmd-F) with this query once the document shows. */
  find?: string;
  /** The link to cmux stays down: every config read fails as the bridge does. */
  disconnected?: boolean;
};

/** One file of a diff fixture: the text before (absent for a new file) and after (absent when deleted). */
export type DiffFixtureFile = { path: string; before?: string; after?: string };

/** The diff viewer page (src/pages/diff) on an in-page cmuxPage host serving fixed patches. */
export type DiffPageVariant = VariantBase & {
  title?: string;
  layout?: "split" | "unified";
  /** A unified patch (`git diff` output) or files to diff. */
  patch?: string;
  files?: DiffFixtureFile[];
  repoRoot?: string;
  baseRef?: string;
  /** Branch and commit lists served by the in-page diff host. */
  branchGroups?: BranchPickerGroup[];
  sourceOptions?: SourceOption[];
  /** A machine error while the loaded diff remains visible. */
  fingerprintError?: { code: string; message: string };
  /** The first diff never arrives (`loading`), or opening it fails with `openError` (`error`). */
  mode?: "loading" | "error";
  openError?: { code: string; message: string };
  /** Saved review comments the in-page host lists (`comments.list`). */
  comments?: DiffCommentRecord[];
  /** The host sends comments to the diff's chat (Send to agent). */
  commentsSend?: boolean;
  /** A review worktree's pull request (`comments.list`'s `review`): the section posts to it. */
  commentsReview?: DiffReviewTarget;
  /** The diff's chat's review brief the in-page host answers (`cmux.diff.brief`), as acpmux's
   * `_acpmux/review_brief` answers it; absent, the host serves no brief. */
  reviewBrief?: unknown;
  /** Plain English: the sentence the in-page host writes for a hunk whose patch contains each
   * key (`cmux.diff.summary`, after `summaryDelayMs`), or a refusal reason `summaryCheck` answers.
   * Absent, the host serves no summary op. */
  summaries?: { sentences: Record<string, string>; delayMs?: number } | { refused: string };
  /** Experiment arms the variant pins, by experiment id (experiments/experiment.ts), set before the
   *  page's scripts run: a variant about one arm's look keeps it when the default moves. */
  experiments?: Record<string, string>;
};

/** The App Store page on an in-page cmuxPage host serving its supervisor projection. */
export type AppsPageVariant = VariantBase & {
  hash?: string;
  mode?: "normal" | "loading" | "error";
  action?: "install";
  error?: { code: string; message: string };
  /** One transient detail failure after the catalog has loaded, for recovery-state coverage. */
  detailError?: { code: string; message: string };
  data: {
    details: Record<string, AppDetail>;
    installed: Record<string, InstalledApp>;
    grants: Record<string, Grants>;
    /** The owner offers the Examples shelf (developer mode, or a `cmux ext dev` app). */
    examples?: boolean;
    /** Package files `cmux.apps.asset.get` serves (screenshots, icon images), by app and path. */
    assets?: Record<string, Record<string, string>>;
  };
};

/** The Cloud page on an in-page cmuxPage host serving the Cloud app server's projection. */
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
  /** The page's URL fragment, e.g. `#/get` for the storefront. */
  hash?: string;
  /** The plan's active machine limit, when the variant needs another than the sample plan's. */
  maxActive?: number;
  /** Sample forwards shown by Ports variants (gallery-only). */
  ports?: import("../pages/cloud/ops").PortForward[];
  /** Hold one port action after its control is activated to show the busy boundary. */
  pendingAction?: "forward" | "close" | "browser" | "share" | "revoke";
  /** The create sheet's snapshot list fails once (its Retry then loads the sample snapshots). */
  snapshotsFail?: boolean;
  /** Automatic cleanup as `cloud.plan.get` answers it (`retention`); absent: a server without it. */
  retention?: import("../pages/cloud/ops").CloudRetention;
  /** The plan's machines cap (paused ones count): a create past it is refused with a cap offer. */
  machinesCap?: number;
  /** The running machines the platform calls idle: a create at the running limit pauses one. */
  idle?: string[];
  /** The machine the cap refusal names to free (`details.free_up`). */
  freeUp?: { machine: string; name: string | null; reason: string };
  /** The caller is not a team admin: saving the team's cleanup numbers is refused. */
  retentionForbidden?: boolean;
  /** The team's spending cap as `cloud.plan.get` answers it; at the cap a start or create is refused. */
  spendCap?: NonNullable<import("../pages/cloud/ops").CloudPlan["spend_cap"]>;
  /** The member's own monthly budget is spent: a start or create is refused. */
  memberBudget?: { spent_usd: number; limit_usd: number };
  /** The plan's hours and spend limit (RFD 0081); set, the variant turns the default-off switch on. */
  pool?: import("../pages/cloud/pool").PoolStanding;
  /** The spend limit's setter is refused: the caller is not a team admin. */
  spendLimitForbidden?: boolean;
  /** The latest surge the list's last page reports (the surge card on Machines). */
  surge?: import("../pages/cloud/ops").CloudSurge;
  /** The app's billing read: the latest payment failed (true), or the read fails ("fail"). */
  paymentPastDue?: boolean | "fail";
  /** This month's usage (`cloud.usage.current`); "fail" fails the read, "hold" keeps it loading; absent: not served. */
  usage?: import("../pages/cloud/ops").CloudUsage | "fail" | "hold";
  /** The plan the account panel names (`cloud.plan.get` `plan_id`), when not the sample plan's. */
  planId?: string;
  machines: CloudMachine[];
  snapshots: CloudSnapshot[];
};

/** The changelog page on an in-page cmuxPage host serving verified release notes. */
export type ChangelogPageVariant = VariantBase & {
  mode?: "normal" | "loading" | "error";
  error?: { code: string; message: string };
  current?: string;
  notes: ReleaseNotes[];
  /** The page route the host opens it on (`#/?from=<v>&to=<v>`, an update's span). */
  route?: string;
};

/** The icon picker page on an in-page cmuxPage host serving a picker session. */
export type IconPickerPageVariant = VariantBase & {
  session: PickerSession;
  /** Saved picker prefs (Frequently Used, skin tone, symbol rendering) the host loads. */
  prefs?: unknown;
  assetState?: "loading" | "error";
  /** The host refuses the pick (`finish` rejects): the picker stays open and says so. */
  finishState?: "refused";
  query?: string;
  active?: number;
  mode?: "normal" | "empty";
};

/** The code editor page (src/pages/editor) on a cmuxPage host with a fixture file. */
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
  /** Leave the first host request pending so the page's loading state remains visible. */
  loading?: boolean;
  error?: "network" | "permission" | "not-found" | "not-file" | "too-large";
  conflict?: { hash: string; text?: string; deleted?: boolean };
};

/** The history page (src/pages/history) on a cmuxPage host with timeline entries. */
export type HistoryPageVariant = VariantBase & {
  entries?: HistoryEntry[];
  /** The app's cookie backups (the Cookie Backups panel). */
  cookieBackups?: CookieBackup[];
  loading?: boolean;
  /** The owner's list is not complete yet (`pending_kinds`): the page shows its still-loading line. */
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

/** The keyboard shortcuts page (src/pages/keybindings) on a cmuxPage host with bindings. */
export type KeybindingsPageVariant = VariantBase & {
  bindings?: Binding[];
  loading?: boolean;
  error?: "network" | "unsupported" | "not-found";
  query?: { text?: string; conflictsOnly?: boolean; selectIndex?: number; editIndex?: number; record?: boolean };
};

/** A React component with props, for components no page host draws on its own. */
export type ComponentVariant<P> = VariantBase & {
  props: P;
  /** Experiment arms the variant pins, by experiment id (experiments/experiment.ts), set before the
   *  component loads: a variant about one arm's look keeps it when the default moves. */
  experiments?: Record<string, string>;
  /** Gallery-only answers for the component's reply chip/preview host calls. */
  chipHost?: ChipHostFixture;
};

/**
 * A native (Swift) view's variant: the view builder registered under the same id in
 * CmuxNextGallery decodes `fixture`. `fixture` is a repo-relative path of a JSON file of the
 * Swift model (a shared fixture both hosts and the model's tests read), or inline JSON.
 */
export type NativeVariant = VariantBase & { fixture?: string | Record<string, unknown> };

type EntryBase<V> = {
  /** Unique, dotted lower kebab case (`area.name`); the same id in both hosts. */
  id: string;
  title: string;
  /** Sidebar group. */
  area: string;
  /** Flagged or unshipped surfaces live in the final Experimental sidebar group. */
  experimental?: boolean;
  /**
   * What the entry shows, for the coverage test: `<path under webviews/src>#<ExportName>` (or the
   * path alone for every export of a file) for web components, `page:<PageDescriptor id>` for
   * pages, `swift:<TypeName>` for native views. A cover may also name another source file under
   * webviews/src (`path#name` for a name it holds) that the entry exercises; it must exist, and it
   * counts toward no component's coverage.
   */
  covers: string[];
  /** Default stage height in px (else 520). */
  height?: number;
  /** The width presets in px, when the entry's own differ from the host's. */
  widths?: Partial<Record<WidthName, number>>;
  /** Elements that must not move while a play step acts on something else (play.ts). */
  anchors?: PlayTarget[];
  /** Looser play checks than the strict defaults, each with its written reason. */
  checks?: PlayChecks;
  /** Opt into viewer choices tied to a tracker item. */
  pick?: { beadId: string; recommendedId: string };
  /** Arms of an experiment to compare side by side (view `compare`). */
  experiment?: GalleryExperiment;
  /** Values the stage edits live (a curve editor each; experiments/tunable.ts). */
  tunables?: readonly Tunable[];
  /**
   * Switches the header shows (options.ts): each sets one prop of a component entry's variant
   * (a layout, a platform frame, a count). The URL keeps only the values the viewer changed.
   */
  options?: readonly GalleryOption[];
  /** Extra words the gallery's filter matches (synonyms a person may type). */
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
   * An agent pane component: the host loads the pane's strings and stylesheet and applies its
   * theme (AgentPaneTheme through applyAgentTheme), as the pane has them around it.
   */
  pane?: boolean;
};
/** Drawn only by the native gallery; the web gallery lists it and shows its native snapshots. */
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

/** Checks a set of entries: unique ids, at least one variant each, names the URL can carry. */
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
