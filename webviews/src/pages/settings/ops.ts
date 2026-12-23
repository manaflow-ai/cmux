// Settings page contract: `cmux.settings/1` pane-protocol ops (plans/cmux-next/settings-react.md,
// pane-protocol.md "Pages"). Until the router reaches the daemon, the app's page bridge relays
// data ops to the daemon's v2 `settings.<verb>`: it moves `idempotency_key` into the v2 envelope,
// stamps origin `user`, and prefixes error codes with `cmux.` (`settings.managed` ->
// `cmux.settings.managed`). Native ops (live preview, sound) are served by the app.
// Hand-written until the cmux-pane-protocol schemars macro generates the client.

import type { AcpmuxUsageLimits } from "../../agent-session/acpmux/model";
import type { InferenceTiers } from "../../agent-session/acpmux/inferenceConsent";
import type { GhosttyTheme } from "../../theme/ghosttyTheme";
import type { WorktreeRecipe } from "../../worktreeRecipe";
import type { AccountRowWire, SignInFinishWire, SignInStartWire, SignInFamily } from "../shared/signIn/accountSignIn";
import { OWNER_SENTENCE } from "../shared/userMessage";

/** A museum search result (cmux.settings.art.search); thumbnail at `museum/<key>`. */
export type MuseumArtResult = {
  key: string;
  title: string;
  artist: string;
  date: string;
  source: string;
  page: string;
};

/** A workspace's own background (null follows appearance.background). */
/** A theme level of the active window: its space (`room`) or its workspace. A terminal has no level
 * of its own; it takes its workspace's theme. */
export type ThemeLevel = "room" | "workspace";

export type WorkspaceBackground = { workspace: string; title: string; value: string | null; opacity?: number | null };

export type ManagedInfo = { source: string; reason: string; team?: string | null };

/** One `cmux.settings.list` row: schema row plus what applies now. */
export type ListRow = {
  key: string;
  /** Raw user preference; null when unset, so an explicit default differs from absence. */
  stored?: unknown;
  value: unknown;
  default: unknown;
  customized: boolean;
  managed: ManagedInfo | null;
  /** Keeps refused entries and administrator provenance for the list editor. */
  folders?: Array<{ path: string; managed: boolean; reason: string | null }>;
  user_roots?: string[];
};

export type Diagnostic = { path: string | string[]; message: string; kind?: string };

/**
 * A note at a row, not a problem (#44894): where its value comes from or why it does not draw.
 * `setByThemeFile`/`overThemeFile` name `themes/<name>.json`; `plainBackgrounds` marks window
 * background rows while Plain Backgrounds is on.
 */
export type RowNoteData = { path: string; kind: string; file?: string };

/** `recent_fonts`: families written lately to any font setting, newest first (RecentFonts.swift).
 * `ui_font_families`: all installed families for the App Font row (`domain:ui_font_family`);
 * `font_families` holds only fixed-pitch ones. */
export type Domains = {
  themes: string[];
  font_families: string[];
  ui_font_families: string[];
  sounds: string[];
  recent_fonts: string[];
};

/** Published value domains; `null` when the app never published one. */
export type PublishedDomains = { [K in keyof Domains]: string[] | null };

export type SnapshotResult = {
  revision: number;
  schema_hash: string;
  effective: Record<string, unknown>;
  managed: Record<string, ManagedInfo>;
  diagnostics: Diagnostic[];
  /** Row notes; absent from an older host. */
  notes?: RowNoteData[];
  domains?: Partial<PublishedDomains> | null;
};

/** A Ghostty config key, keybind action or unreadable line cmux does not apply (R92). */
export type GhosttyDiagnostic = {
  kind: "key" | "keybind-action" | "invalid";
  name: string;
  file: string | null;
  line: number | null;
  reason: "superseded" | "not-applicable" | "later" | null;
  replacement: string | null;
};

/** A color the Ghostty config sets itself; no theme changes it (config applies over theme). */
export type ThemeOverride = {
  key: string;
  /** The file, with `~` for home. */
  file: string;
  /** The 1-based line of the assignment in effect. */
  line: number;
};

/** One space or machine row (`cmux.settings.host.lists`). `icon` is the wire icon: emoji, symbol or stored asset. */
export type HostListRow = {
  id: string;
  title: string;
  subtitle: string | null;
  icon?: string | null;
  active: boolean;
  /** A machine's current color (`#RRGGBB`: the person's pick, else automatic). */
  color?: string;
  /** Key of a machine's pick in `appearance.machineColors` (name, trimmed, lowercased). */
  color_key?: string;
  /**
   * A Cloud machine the signed-in caller owns: its "Dedicated agent machine" switch (acpmux vmHost),
   * once the machine answered. Absent on other machines. `busy`: a set is running or the machine
   * is unreachable; the switch is disabled.
   */
  vm_host?: { on: boolean; busy: boolean; error: string | null };
  /**
   * A Remote machine's AutoCloud enrollment (`_acpmux/autocloud_enroll`) as its acpmux reports it
   * (`_acpmux/peers` health `autoCloud`). Read-only; absent until it answered or if too old.
   */
  autocloud?: MachineAutoCloud;
};

/** A machine's AutoCloud enrollment as the host sends it (acpmux `autoCloud`, v1). */
export type MachineAutoCloud = {
  /** Enrolled there. */
  on: boolean;
  /** The machine's AutoCloud report could not be read. */
  error: string | null;
  /** Taking AutoCloud work now: enrolled, owner idle, within hours. */
  accepting?: boolean;
  /** The owner is idle on it now (host-presence). */
  owner_idle?: boolean;
  /** Who may use it: team ids (empty: owner only), harnesses (empty: any), local hours. */
  policy?: {
    teams: string[];
    agents: string[];
    hours: { from: number; to: number } | null;
  };
  /** What it can run: `macos`, `xcode`, `ios-simulator`, `gpu-metal`, `linux`, `gpu-nvidia`, an arch. */
  caps?: string[];
};

/** One browser profile row. */
export type BrowserProfile = {
  id: string;
  name: string;
  color: string | null;
  icon: string | null;
  is_default: boolean;
  source: string | null;
};

/** One row of Settings > Devices. */
export type DeviceRow = {
  id: string;
  title: string;
  subtitle: string;
  detail: string | null;
  /** connected, offline, pending or error. */
  state: string;
  removable: boolean;
  /** A paired client machine's Full-access setting; absent without one. */
  full_access?: boolean;
  /** What turning Full access on allows, beside the switch. */
  full_access_help?: string;
};

/** A menu tree entry: a row key, `-` separator, or submenu (app's `folder:<name>`, or the person's `group:<id>` with title). */
export type MenuNode = string | { key: string; title?: string; items: MenuNode[] };

/** A right-click menu's arrangement (Swift `ContextMenuLayout`): the tree plus hidden rows (kept in place). */
export type MenuLayout = { items: MenuNode[]; hidden: string[] };

/** A row a menu can place: action, submenu, or folder (`folder:<name>`). */
export type MenuRow = {
  key: string;
  title: string;
  kind: "item" | "submenu" | "folder";
  /** SF Symbol shown from `cmux-page://cmux.settings/symbol/<name>`; null for none. */
  symbol: string | null;
  /** Folder key the app generates the row in; null for top level. */
  home: string | null;
};

/** One right-click menu in Settings > Menus. */
export type ContextMenuState = {
  id: string;
  title: string;
  /** workspace, tabs, terminal, browser or other: the list's grouping. */
  area: string;
  customized: boolean;
  rows: MenuRow[];
  /** The app's own arrangement (what Reset draws). */
  generated: MenuLayout;
  /** The arrangement drawn now: every row once, hidden ones in place. */
  layout: MenuLayout;
};

/** Settings > Menus as the app serves it (`context_menus` in host lists). */
export type ContextMenusHostState = { show_customize_item: boolean; menus: ContextMenuState[] };

/** Settings > Devices as the app serves it (`devices` in host lists), all text localized. */
export type DevicesHostState = {
  title: string;
  help: string;
  empty: string;
  add_title: string;
  remove_title: string;
  remove_confirm_title: string;
  remove_help: string;
  full_access_title: string;
  activity_title: string;
  error: string | null;
  rows: DeviceRow[];
  activity: Array<{ time: string; what: string; subject: string }>;
};

/** A consent this joined Mac keeps (acpmux machine consent); `signedInMachines` lets the person's other signed-in Macs open workspaces here. */
export type JoinConsentSurface = "screen" | "control" | "signedInMachines";

/** This Mac joined to a team via the one-line join: consent switches, all off until turned on. */
export type DevicesJoinState = {
  title: string;
  /** "Joined to <team> as <name>". */
  joined: string;
  help: string;
  error: string | null;
  /** A consent write is in flight; switches disabled until it ends. */
  busy: boolean;
  /** acpmux's record is known; otherwise switches are disabled (an unconfirmed off). */
  known: boolean;
  /** Label of the action that turns every switch off while the record is unknown; null when known. */
  revoke_all: string | null;
  /** Each switch; `keywords` are extra Settings search terms (page language and English). */
  switches: Array<{ surface: JoinConsentSurface; title: string; help: string; keywords?: string[]; on: boolean }>;
};

/** Lists the host shows beside schema rows; `rooms` is null when spaces are unsupported. */
/** A browser.siteEngines site that opens in WebKit (host `browser_webkit_sites`). */
export type WebKitRuleSite = { site: string; built_in: boolean };

export type HostLists = {
  /** Existing Debug preference, forwarded unchanged for the picker placement fallback. */
  harness_placement?: string;
  /** App is a DEV build: shows the Development category. */
  dev_build?: boolean;
  rooms: HostListRow[] | null;
  machines: HostListRow[];
  browser_profiles: BrowserProfile[];
  profile_colors: Array<{ name: string; swatch: string; fill: string }>;
  /** Settings > Browser > Sites Moved to WebKit: the browser.siteEngines sites the router sends to
   * WebKit, listed read-only above the person's own; `built_in` marks a default. */
  browser_webkit_sites?: WebKitRuleSite[];
  /**
   * Theme levels of the active window (`room`, `workspace`) with each theme; a level's
   * theme overrides appearance.theme there (P4). `config` is the Ghostty config's own theme colors,
   * sent while appearance.theme is unset (preview of "Use Ghostty Config"). App theme is
   * appearance.appTheme.
   */
  theme?: {
    levels: ThemeLevel[];
    current: Partial<Record<ThemeLevel, string | null>>;
    config?: GhosttyTheme | null;
    /** The Mac's own light/dark (side of a pair terminals use). The page's prefers-color-scheme
     * is its window's, set by a light or dark App Theme. */
    system_scheme?: "light" | "dark";
  };
  terminal?: { ghostty_config: string; shell_integration: string | null };
  /** R92: Ghostty lines cmux does not apply (socket `ghostty.diagnostics`). */
  ghostty_diagnostics?: GhosttyDiagnostic[] | null;
  /** Theme section notice: colors the Ghostty config sets itself, which no theme changes. */
  theme_overrides?: ThemeOverride[];
  settings_file?: string | null;
  /** Computer Use Setup (Agents): helper grants; null while unknown. */
  computer_use?: ComputerUseState | null;
  /** Settings > iPhone Use: the saved iPhone approvals; null or absent until the app sends them. */
  iphone_use?: IPhoneUseState | null;
  /** Settings > Mobile: iPhone host status, space and phones; text localized by host. */
  iphone?: IPhoneHostState | null;
  /** Settings > Mobile: the macOS grants the iPhone needs, given up front on this Mac; text localized by host. */
  phone_access?: PhoneAccessState | null;
  /** Settings > Server: per-server status, version, Restart Recommended, socket, tailnet address; host-localized. */
  server?: ServerHostState | null;
  /** Settings > Devices (plans/cmux-next/add-device-DESIGN.md): every device, app-localized text. */
  devices?: DevicesHostState | null;
  /** Settings > Devices: this joined Mac's Screen sharing and Control consent (labs.machineJoin); null unless joined. */
  devices_join?: DevicesJoinState | null;
  /** Settings › Import suggestion cards, host-localized (ui/ImportCards.tsx parses it). */
  import_suggestions?: unknown;
  /** Updates > Web UI: web UI served between app updates; null unless the bundle takes them (NIGHTLY). */
  web_updates?: WebUpdatesState | null;
  /** Updates > App Update: status, download progress, buttons; host-localized. */
  app_update?: AppUpdateState | null;
  /** Settings > Menus: each right-click menu's rows and the person's arrangement. */
  context_menus?: ContextMenusHostState;
  /**
   * Wallpaper choices; thumbnails at `backdrop/<id>` on the page's origin. Each has a picker
   * collection (`darkArt`, `museumIcons`, `calm`, `dore`, `yours`, `apple`, `video`) and localized
   * title. `video: true` is a moving wallpaper; a macOS still (`apple`) says whether macOS
   * downloaded the full picture.
   */
  backdrops?: Array<{
    id: string;
    title: string;
    attribution: string;
    collection?: string;
    collection_title?: string;
    video?: boolean;
    live?: boolean;
    downloaded?: boolean;
    /** macOS dynamic wallpaper (frames by sun or clock): Switch Automatically's Sun. */
    dynamic?: boolean;
  }>;
  /** Slider position of an unset number row when the app resolves it (theme window opacity). */
  derived?: Record<string, number>;
};

/** Settings > Server (plans/cmux-next/server-updates-DESIGN.md section 10): one row per server heard from. */
export type ServerHostState = {
  title: string;
  /** Shown while `servers` is empty. */
  empty: string;
  socket_title: string;
  tailnet_title: string;
  copy_title: string;
  pair_title: string;
  servers: Array<{
    id: string;
    /** `cmux-tui` or `acpmux`. */
    kind: string;
    /** The paired host's name; null for this Mac. */
    host: string | null;
    /** "cmux-tui", or "cmux-tui on cmux-mini". */
    name: string;
    running: boolean;
    status: string;
    /** "Version 0.67.0 · Build abc1234 · Protocol 12". */
    version_line: string;
    /** Present when a restart would enable new features; button opens the host's confirm. */
    restart: { title: string; help: string; button: string } | null;
    /** This Mac's control socket (the local server only). */
    socket: string | null;
    /** This Mac's Tailscale address (the local server only). */
    tailnet: string | null;
  }>;
};

/**
 * Mobile page's iPhone card: the iPhone host the app runs while `mobile.allowIPhoneConnections`
 * is on and an account is signed in. Text host-localized.
 */
export type IPhoneHostState = {
  title: string;
  allowed: boolean;
  status_title: string;
  status: string;
  /** Sign In button title while status says to sign in; null/absent otherwise. */
  sign_in?: string | null;
  /** With `sign_in`: what it signs in to ("Signs in to cmux.com"), the line under the button. */
  sign_in_backend?: string | null;
  /** `off`, `unavailable`, `connecting`, `online` or `waiting`. */
  phase: string;
  account_title: string;
  /** "Registered as <email>": account phones must sign in with; null when signed out. */
  account: string | null;
  space_title: string;
  /** Team the Mac is listed in (or personal space); null when signed out. */
  space: string | null;
  how_title: string;
  how: string;
  phones_title: string;
  phones_empty: string;
  /**
   * The account's phones (with live link if connected), then live links of phones not in the list.
   * `transport` (`webrtc`, `wireguard`) and `path` (`direct`, `relay`, `turn`) are read-only;
   * only a `removable` row has Remove.
   */
  phones: Array<{
    id: string;
    title: string;
    subtitle: string;
    connected: boolean;
    removable: boolean;
    transport: string | null;
    path: string | null;
  }>;
  /** Why the list failed to load or a removal failed; null on success. */
  phones_error: string | null;
  remove_title: string;
  remove_help: string;
  /** With phase `removed` (owner removed this Mac): button that allows connections again. */
  allow_again_title?: string;
  /** Phones asking to pair, oldest first; Allow/Don't Allow are the person's own gesture. */
  pending_title?: string;
  pending?: Array<{ id: string; title: string; subtitle: string }>;
  pair_allow_title?: string;
  pair_deny_title?: string;
  /** "Blocked requests: N" after Don't Allow quieted prompts (or too many asked); null when none. */
  blocked?: string | null;
  blocked_help?: string;
  /** Starting cmux from a phone (mobile.startFromPhone) and what a sleeping Mac means; absent from older apps. */
  standby?: IPhoneStandbyState;
};

/**
 * Settings > Mobile's "Allow Everything Your iPhone Needs" (`PhoneAccessPageRoute.json` in the app): the
 * Files & Folders grants the phone's folder browser, uploads and previews need, read without prompting.
 */
export type PhoneAccessState = {
  title: string;
  help: string;
  rows: PhoneAccessRow[];
};

export type PhoneAccessRow = {
  /** The grant's wire name (`desktop_folder`, `documents_folder`, ...): `cmux.settings.phone_access.grant`'s `kind`. */
  kind: string;
  title: string;
  /** Why the phone needs it. */
  detail: string;
  /** `granted`, `denied`, `not_determined` or `unknown` (macOS cannot be asked: check System Settings). */
  status: string;
  status_text: string;
  /** `ask` raises macOS's prompt on this Mac; `open_settings` opens Files & Folders; null once granted. */
  action: "ask" | "open_settings" | null;
  action_title: string | null;
};

/** `IPhoneHostStandby.page` in the app: the Mobile card's standby and sleep lines. */
export type IPhoneStandbyState = {
  title: string;
  /** Where starting cmux from a phone stands while the setting applies, else null. */
  line: string | null;
  /** `on`, `needs_approval`, `failed` (cmux keeps trying) or `unsupported` (this build can't) while the setting applies; null otherwise. */
  state: string | null;
  sleep_title: string;
  /** What a sleeping Mac means for phones, with Wake for network access as the Mac reads it; null while phones may not connect. */
  sleep: string | null;
};

/** `ComputerUseSetup.Phase` in the app. */
export type ComputerUsePhase =
  | "disabled_by_policy"
  | "off"
  | "unavailable"
  | "starting"
  | "failed"
  | "ready"
  | "version_mismatch";

/**
 * Updates > App Update (UpdaterService): what the update does now, asked or not (background
 * download and failure show here; the sidebar shows only the staged update's Restart to Update).
 * `progress` is 0...1, null while unmeasured, absent with no bar. Text is the host's.
 */
export type AppUpdateState = {
  title: string;
  phase: string;
  status: string;
  detail: string | null;
  progress?: number | null;
  actions: { id: AppUpdateAction; title: string; prominent: boolean }[];
  /** Read-only lines under status: Last Updated and Next Check, host's label and value. */
  schedule?: { id: string; label: string; value: string }[];
  /** "What's in this build" while an update waits: PRs since the installed build, including skipped
   * nightlies, by area (host's BuildPullRequests). No area means "Other", last; `title` and `other`
   * are host words. Absent with none. */
  prs?: {
    title: string;
    other: string;
    groups: {
      area?: string | null;
      items: { pr: number; title: string; author?: string | null; url: string; build: string }[];
    }[];
    /** CI and tooling-only PRs, counted and not listed. */
    internalCount: number;
  } | null;
};

/**
 * Updates > App Update's Go Back to Previous Build (`cmux.settings.app_update.previous`, read when
 * the card shows): newest kept build by number, day and commit, and why rollback refuses it
 * (null: it would run). Text is the host's; null when nothing is kept.
 */
export type PreviousBuild = {
  build: string;
  version: string;
  date: string | null;
  commit: string | null;
  commit_url: string | null;
  title: string;
  action: string;
  detail: string;
  build_label: string;
  refusal: string | null;
};

/**
 * Updates > App Update's Switch to cmux Classic (`cmux.settings.app_update.classic`, read when the card shows):
 * cmux NEXT took Classic's place, and this row puts Classic's last release back. Text is the host's;
 * `refusal` is why it would not run (null: it would). Null when this app did not replace Classic.
 */
export type ClassicSwitch = {
  version: string;
  title: string;
  detail: string;
  action: string;
  refusal: string | null;
};

/** A button of the App Update card (Swift `SettingsUpdateAction`). */
export type AppUpdateAction = "check" | "update" | "cancel_download" | "retry" | "install";

/** A kept web update: its commit and landing time (unix seconds). */
export type WebUpdateVersion = { commit: string; committed_at: number };

/**
 * Updates > Web UI (app's WebUpdates): `served` is what pages serve now (null: built-in), `active`
 * what is served from the next safe point, `pending` what that point swaps in, `refusal` why the
 * newest update was not taken.
 */
export type WebUpdatesState = {
  channel: "every-merge" | "nightly" | "off";
  phase: "idle" | "checking" | "downloading" | "failed";
  served: WebUpdateVersion | null;
  active: WebUpdateVersion | null;
  previous: WebUpdateVersion | null;
  pending: "update" | "bundled" | null;
  last_check: number | null;
  refusal: "app_too_old" | "not_newer" | "untrusted" | "damaged" | "offline" | null;
};

/** Computer Use card state: grants of the helper that runs (or would run). */
export type ComputerUseState = {
  phase: ComputerUsePhase;
  accessibility: boolean | null;
  screen_recording: boolean | null;
  /** Helper app's name; null when this build has no signed helper. */
  helper: string | null;
  /** Legacy Computer Use is off: its helper can't verify this cmux build (not team-signed). */
  host_unverified?: boolean;
  /** Driver "upstream" chosen but no upstream helper in this build: legacy helper runs. */
  upstream_fallback?: boolean;
  /** Engine version line ("cmux Computer Use 1.0"), host-localized; absent while unknown. */
  engine?: string | null;
  /** Worker process: `running` (with pid), `starting`, `stopped` or `failed`; absent while unknown. */
  worker?: { state: "running" | "starting" | "stopped" | "failed"; pid?: number | null } | null;
  /** Saved per-app answers (Approved apps): "Always allow" or "Never", newest first. */
  approvals?: ComputerUseApproval[];
  /** Running apps, offered by the Denied Apps editor's Add menu. */
  running_apps?: Array<{ id: string; name: string }>;
};

/** A saved Computer Use answer for an app (`computerUse.approval.*` actions change it). */
export type ComputerUseApproval = { app_id: string; name: string; decision: "always" | "never" };

/** The iPhone Use card's state from the app (plans/cmux-next/iphone-use.md); the mode is the
 * schema row `iphoneUse.mode`. */
export type IPhoneUseState = {
  /** Saved answers for the iPhones agents asked to use. */
  approvals?: IPhoneUseApproval[];
  /** The Bluetooth status line: the connected iPhone and its one next step, or Ready; null before the first read. */
  status?: IPhoneUseStatus | null;
};

/** A saved iPhone Use answer for a phone; `phone.approval.forget` (args `{phone}`) removes it.
 * `phone_id` is the phone's id (`dev:<udid>`), `name` its display name. */
export type IPhoneUseStatus = {
  phone_name: string | null;
  line: string;
  ready: boolean;
  allow_bluetooth: boolean;
  /** cmux is reading Allow Bluetooth's answer (a few seconds): the row shows progress; absent from an older app. */
  busy?: boolean;
  /** The whole setup as a checklist, in order (host-localized); absent from an older app. */
  steps?: IPhoneUseStep[];
  /** Cable and Bluetooth, which one the phone uses and why; null before Cable's checks are read, absent from an older app. */
  connection?: IPhoneUseConnection | null;
  /** The live screen's Camera grant (the Computer Use helper's); null when no helper answered, absent from an older app. */
  camera?: IPhoneUseCamera | null;
};
/** The Camera row, shown in Cable: the grant as read and the one button, both host-localized. `button` runs
 * `phone.allowCamera` (the person's own click): `allow` asks macOS once, `open_settings` opens Privacy & Security >
 * Camera. `busy`: macOS's dialog is open. */
export type IPhoneUseCamera = {
  state: "granted" | "not_determined" | "denied" | "restricted" | "unavailable";
  title: string;
  line: string;
  ready: boolean;
  busy: boolean;
  button: "allow" | "open_settings" | null;
  button_title: string | null;
};
/** The connection the status phone uses (setting `iphoneUse.connection`): `line` says which and why (host-localized). */
export type IPhoneUseConnection = {
  preference: "automatic" | "cable" | "bluetooth";
  active: "cable" | "bluetooth";
  reason: "chosen" | "cable_ready" | "cable_step" | "cable_checking" | "cable_not_available";
  line: string;
  /** Cable then Bluetooth: what each needs; Cable carries its checklist, Bluetooth's is the status's `steps`. */
  options: IPhoneUseConnectionOption[];
};
export type IPhoneUseConnectionOption = {
  id: "cable" | "bluetooth";
  title: string;
  needs: string;
  active: boolean;
  ready: boolean;
  steps?: IPhoneUseStep[];
};
/** One setup step: done, the one to do now (current), still to come (todo), or one cmux can't read (unknown). */
export type IPhoneUseStep = {
  id: string;
  state: "done" | "current" | "todo" | "unknown";
  title: string;
  detail: string;
};
export type IPhoneUseApproval = { phone_id: string; name: string; decision: "always" | "never" | "deny" };

/** A button of the Accounts part; host-localized. */
export type AccountsButton = {
  id: string;
  title: string;
  disabled: boolean;
  help: string | null;
  destructive: boolean;
};

/** A provider row of the Accounts part (`cmux.settings.accounts.state`). */
export type AccountsRow = {
  provider: string;
  name: string;
  detail: string | null;
  status: string;
  statusKind: "success" | "attention" | "neutral" | "quiet";
  busy: boolean;
  buttons: AccountsButton[];
  note: string | null;
  outcome: { kind: "success" | "neutral" | "danger" | "attention"; text: string } | null;
  paste: { title: string; body: string; placeholder: string; buttons: AccountsButton[] } | null;
};

/**
 * The account's teams, active one marked (`active`). Team-scoped features follow it; null when
 * signed out or teamless.
 */
export type AccountsTeams = {
  title: string;
  help: string;
  options: Array<{ id: string; name: string; active: boolean }>;
  /** Switching off: managed device, or a switch being saved. */
  disabled: boolean;
  note: string | null;
  error: string | null;
};

/**
 * cmux's own account row. Button ids run as actions: `cmux.signIn`, `cmux.cancelSignIn`,
 * `cmux.continueInBrowser`, `cmux.switchAccount`, `cmux.signOut`.
 */
export type AccountsCmux = {
  title: string;
  /** The signed-in user's display name (e.g. "Austin Wang"), or null when signed out / unset. */
  name?: string | null;
  detail: string | null;
  /** The signed-in user's profile picture as an inline `data:image/...` URL, once loaded. */
  avatar?: string | null;
  /** Up to two initials for the signed-in user's fallback avatar circle, or null when signed out. */
  initials?: string | null;
  status: string;
  statusKind: "success" | "attention" | "neutral" | "quiet";
  busy: boolean;
  buttons: AccountsButton[];
  note: string | null;
  error: string | null;
  /** Signed out: what Sign In signs in to ("Signs in to cmux.com"), the line under the buttons. */
  signInBackend?: string | null;
};

/** Inline team name form (New Team, Rename Team); the field starts at `value`. */
export type AccountsTeamForm = {
  kind: "create" | "rename";
  title: string;
  help: string;
  value: string;
  placeholder: string;
  maxLength: number;
  submit: string;
  cancel: string;
  error: string | null;
  busy: boolean;
};

/** The open team's details. Admins get `buttons` (`team.rename`, `team.delete`); members `readOnly`. */
export type AccountsTeamDetails = {
  loading: string | null;
  error: string | null;
  facts: Array<{ label: string; value: string }>;
  membersTitle: string;
  /** `avatar` is an inline `data:image/...` URL once loaded; `initials` its fallback (older hosts send neither). */
  members: Array<{
    id: string;
    name: string;
    detail: string | null;
    role: string;
    you: string | null;
    avatar?: string | null;
    initials?: string | null;
  }>;
  /** Pending invitations; null unless admin. */
  invitationsTitle: string | null;
  invitations: Array<{ id: string; email: string; role: string; expires: string | null }> | null;
  noInvitations: string | null;
  buttons: AccountsButton[];
  readOnly: string | null;
  rename: AccountsTeamForm | null;
  confirm: { text: string; confirm: string; cancel: string; error: string | null; busy: boolean } | null;
};

/** One team with the person's role; `toggle` runs `team.details`. */
export type AccountsTeamRow = {
  id: string;
  name: string;
  role: string;
  roleKind: "admin" | "member" | "unknown";
  active: string | null;
  open: boolean;
  toggle: AccountsButton;
  detail: AccountsTeamDetails | null;
};

/**
 * The account's teams with roles, the open team's details, and create/rename/delete forms.
 * Gestures run as `team.<gesture>`: `details`, `new`, `create` (`name`), `rename`, `saveName`
 * (`team`, `name`), `delete`, `confirmDelete`, `cancel`. Null when signed out.
 */
export type AccountsTeamList = {
  title: string;
  newTeam: AccountsButton;
  rows: AccountsTeamRow[];
  empty: string | null;
  create: AccountsTeamForm | null;
  notice: { kind: "success" | "neutral" | "danger" | "attention"; text: string } | null;
  /** Invitations to the person; null when there are none. */
  received: AccountsReceivedInvitations | null;
};

/** An invitation to the person: `accept`/`decline` run `team.accept`/`team.decline` with its id as `team`. */
export type AccountsReceivedInvitation = {
  id: string;
  team: string;
  detail: string;
  expires: string | null;
  accept: AccountsButton;
  decline: AccountsButton;
};

/** Invitations to the person's verified emails. */
export type AccountsReceivedInvitations = {
  title: string;
  rows: AccountsReceivedInvitation[];
  error: string | null;
};

/** The Accounts part as drawn by the host (texts localized by the app). */
export type GitHubConnectionState = {
  title: string;
  detail: string;
  busy: boolean;
  connect: string;
  disconnect: string;
  /** Reconfigure's title; absent from an older host. */
  reconfigure?: string;
  confirm: string;
  cancel: string;
  refresh: string;
  canConnect: boolean;
  connections: Array<{
    id: string;
    account: string;
    /** Canonical installation/account key (`github:installation:<id>`) when reported by the host. */
    accountKey?: string | null;
    status: string;
    permissions: string[];
    canDisconnect: boolean;
    /** An active connection: Reconfigure opens its installation's GitHub page. */
    canReconfigure?: boolean;
    /** The installation is active (not pending, suspended or failed); absent from an older host. */
    active?: boolean;
  }>;
  /**
   * One row per GitHub identity (github.com and the login, any case): the App's installation and gh's
   * login for the same account joined by the host (GitHubConnections+Identities.swift). Absent from an
   * older host, which sends the two lists apart.
   */
  identities?: GitHubIdentity[];
  /** Sign In button title while signed out of cmux; null or absent otherwise. */
  signIn?: string | null;
  /** Optional personal GitHub CLI login shown below the App connection. */
  cliSignIn?: string;
  cliSignInDetail?: string;
  /** With `signIn`: the line under the button ("Signs in to cmux.com"). */
  signInBackend?: string | null;
};

/** One GitHub identity and what it grants: gh's login on this Mac (`cli`), the cmux GitHub App (`app`). */
export type GitHubIdentity = {
  /** `github.com/<login>`, lowercased. */
  id: string;
  login: string;
  /** gh's active login, signed in. */
  default: boolean;
  cli: AccountRowWire | null;
  app: GitHubConnectionState["connections"][number] | null;
};

/** One agent's team key: never the key, only whether set and its summary. */
export type TeamAgentKeyRow = {
  agent: "claude" | "codex";
  name: string;
  set: boolean;
  status: string;
  /** Kind, last four characters (admins only), when changed; null when unset. */
  detail: string | null;
  error: string | null;
  notice: string | null;
};

/**
 * Settings > Accounts > Team agent keys: the active team's shared Claude and Codex keys, used by
 * the team's Cloud machines instead of members' own. Gestures: `agentKeySave` (`provider` = agent,
 * `name` = kind, `secret` = pasted key, sent once and cleared), `agentKeyRemove` (`provider`),
 * `agentKeyRefresh`. Admins (`canManage`) change keys; members read `note`.
 */
export type TeamAgentKeysState = {
  title: string;
  detail: string;
  /** Signed out, personal team, or read-only member copy; null otherwise. */
  note: string | null;
  signIn: string | null;
  /** With `signIn`: the line under the button ("Signs in to cmux.com"). */
  signInBackend?: string | null;
  busy: boolean;
  canManage: boolean;
  error: string | null;
  refresh: string;
  labels: {
    add: string;
    replace: string;
    remove: string;
    confirmRemove: string;
    cancel: string;
    save: string;
    kind: string;
    secret: string;
    placeholder: string;
  };
  kinds: Array<{ id: "api_key" | "oauth"; title: string }>;
  agents: TeamAgentKeyRow[];
};

/** A member's Chief tier (Settings > Team > Compute). */
export type ChiefTier = "standard" | "plus" | "max";

/**
 * The team's monthly Cloud allotment (Settings > Team > Compute). Micros are millionths of a US
 * dollar. Each seat includes $25/month pooled usage; `commit_micros` is extra pooled usage the
 * admin commits to in $25 steps at 20% off. Field names are the wire's.
 */
export interface TeamAllotment {
  commit_micros: number;
  mode: "ask" | "auto";
  auto_max_micros: number | null;
  tiers: Record<string, ChiefTier>;
  snoozed_until: number | null;
  changed_at: number;
  changed_by: string;
  /** Seconds a person's machine stays ready after a reply before it may pause. Absent: deployment default. */
  person_hold_seconds?: number;
}

/** Hold choices for a team's people's machines, in seconds. */
export type PersonHoldSeconds = 300 | 900 | 1800;

/** One member's Cloud use this month and the last 14 days. `spare_micros` is warm-spare time, the platform's cost, shown as $0. */
export interface MemberUse {
  member: string;
  tier: ChiefTier;
  month_micros: number;
  usd14_micros: number;
  active_days14: number;
  share_micros: number;
  rank: number;
  over_share14: number;
  plan_limit_ms14: number;
  spare_micros: number;
}

/** Why the scheduler proposes what it proposes. */
export type AllotmentReason =
  | { kind: "unused"; members: string[] }
  | { kind: "over"; member: string; count: number }
  | { kind: "runaway"; member: string; rate_micros_h: number }
  | { kind: "tier"; member: string; to: ChiefTier; costs_micros: number };

/** The scheduler's proposal: `position` and the commit it would set (`to_commit_micros`).
 * `allot_micros` = included + tier credits + commit. The allotment never refuses members. */
export interface AllotmentDecision {
  allot_micros: number;
  forecast_micros: number;
  position: "down" | "hold" | "up";
  to_commit_micros: number;
  reasons: AllotmentReason[];
  members: MemberUse[];
  order: string[];
  apply: boolean;
}

/** One meter of `cmux billing usage --json` (cmux-tui cli/billing_usage.rs): used of the plan's
 * limit, with what is left and the bar's fraction already worked out there. `ai_models`: this
 * month's use of the AI models the plan includes, in plan credits (USD from a router before
 * credits), from the model router's `/v1/inference/included`. */
export interface BillingMeter {
  id: "machine_hours" | "machines_running" | "memory" | "saved_machines" | "spend_past_plan" | "ai_models";
  unit: "hours" | "machines" | "gib" | "usd" | "credits";
  used: number;
  /** null: no limit on this plan, or none reported. */
  limit: number | null;
  left: number | null;
  /** 0 to 1; null with no limit. */
  fraction: number | null;
  state: "ok" | "near" | "over" | "no_limit";
}

/** Answer of `cmux.settings.billing.summary`: Settings > Accounts > Billing,
 * the CLI's summary passed through. The page renders it and computes nothing. */
export interface BillingSummary {
  plan_id: string;
  plan_name: string;
  has_plan: boolean;
  upgrade_plan: string | null;
  /** Unix milliseconds. */
  period_end_ms: number | null;
  meters: BillingMeter[];
  payment: { attached: boolean; brand: string | null; last4: string | null } | null;
  test_mode: boolean;
  /** Reads that failed: "usage", "machines", "models". */
  missing: string[];
  /** The account's model quotas, credits and packs (`GET /v1/account/usage`); absent where the backend has none. */
  account_usage?: AccountUsage | null;
}

/** Mirrors cloud-ts/packages/protocol/src/ext/pricing.ts (`AccountUsage`, `UsageBar`, `CreditBalance`, `CreditPack`). */
export type AccountCreditKind = "inference" | "machine_minutes";
export interface AccountCreditWallet {
  kind?: AccountCreditKind;
  balance: number;
  granted?: number;
  spent?: number;
  expires_at?: number | null;
}
export interface AccountCredits {
  balance: number;
  can_buy?: boolean;
  expires_at?: number | null;
}
export interface AccountUsageBar {
  kind:
    | "inference_zdr"
    | "inference_retained"
    | "machine_minutes"
    | "machines"
    | "saved_machines"
    | "size"
    | "spend_cap";
  scope: "person" | "team";
  unit: "usd" | "minutes" | "machines";
  used: number;
  limit: number;
  /** A team admin's view of one member's own quota: whose bar this is. Absent: the reader's own, or the team's. */
  member?: { id: string; name: string };
  /** A rolling window's length; absent: the month. */
  window_hours?: number;
  /** Unix milliseconds; null for a rolling window. */
  resets_at: number | null;
}
export interface AccountUsage {
  version: string;
  plan: {
    id: string | null;
    label: string | null;
    price_usd: number | null;
    upgrade_to: string | null;
    /** The price is per seat (cmux NEXT Team). */
    per_seat?: boolean;
  };
  /** A per-seat plan's seats. `can_manage`: the reader may add or remove one (a team admin). */
  seats?: { used: number; total: number; can_manage?: boolean } | null;
  bars: AccountUsageBar[];
  /** Top-up credits for model usage (with `machine_credits`), or, on a backend with one balance, for machine time
   * and model usage alike. An older backend answers one wallet per kind; the page then shows their sum. */
  credits: AccountCredits | AccountCreditWallet[];
  /** Machine minutes bought apart from model usage, in vCPU-minutes; absent where the backend has one balance. */
  machine_credits?: { minutes: number; can_buy?: boolean; expires_at?: number | null } | null;
  /** How much of the team's credits the reader may draw, where the team sets a limit per member. */
  credit_draw?: { used: number; limit: number | null } | null;
  retained: {
    available: boolean;
    providers: string[];
    agreed_at: number | null;
    team_required: boolean;
    team_enabled: boolean;
    can_manage_team: boolean;
    active: boolean;
  };
  retained_multiplier: number | null;
  estimated_prompts: { zdr: number | null; retained: number | null };
  auto_top_up: {
    available: boolean;
    enabled: boolean;
    cap_usd: number;
    default_cap_usd: number;
    max_cap_usd: number;
    used_usd: number;
  };
  /** `kind` and `minutes`: a pack of machine minutes, where the backend sells them apart; `grants`: the credits
   * the pack adds where that is more than the cents paid. */
  packs: {
    id: string;
    price_usd: number;
    credits: number;
    grants?: number;
    kind?: AccountCreditKind;
    minutes?: number;
  }[];
  can_grant: boolean;
}

/** Answer of `cmux.settings.cloud.allotment.get` and `.set`; `allotment` is null until an admin sets one. */
export interface AllotmentView {
  allotment: TeamAllotment | null;
  decision: AllotmentDecision;
  hard_cap_micros: number | null;
  as_of: number;
  /** Member id to display name; a missing member shows by id. */
  names?: Record<string, string>;
}

export type AllotmentPosition = AllotmentDecision["position"];

/** What Settings > Models > Included models can change (`cmux.settings.cloud.inference.set`). */
export type CloudInferenceChange = "agree" | "revoke" | "team:on" | "team:off";

/** Answer of `cmux.settings.cloud.plan.get`: active team's Cloud plan limits for Default Machine Size. */
export type CloudPlanLimits = {
  plan_id: string | null;
  max_cpu?: number | null;
  memory_options_mb?: number[];
  locked_memory_options_mb?: number[];
};

/** One Compute card gesture: up/down apply the decision's `to_commit_micros`; `hold` snoozes proposals 14 days; `auto` sets the mode. */
/** No `action`: only the mode changes (Auto switch); commit and snooze are kept, like cloud.allotment.set. */
/** `person_hold_seconds`: the team's hold; null clears it. */
export type AllotmentSet = {
  action?: AllotmentPosition;
  auto?: boolean;
  person_hold_seconds?: PersonHoldSeconds | null;
};

/** How a Settings > Models connection pays for a model (cmux-tui/docs/model-connections.md). */
export type ModelConnectionKind =
  | "codex-login"
  | "claude-login"
  | "native-login"
  | "subscription"
  | "chatgpt-plan"
  | "claude-token"
  | "grok-plan"
  | "copilot-plan"
  | "kimi-plan"
  | "api-key"
  | "endpoint";

/** A model provider a connection pays (product names). */
export type ModelProvider = "openai" | "anthropic" | "openrouter" | "google" | "vertex-express" | "xai";

/** One of the person's connections (acpmux `_acpmux/connections`), in thread-use order. */
export type ModelConnection = {
  /** The acpmux connection id. Endpoints use their provider field as harness profile id. */
  id: string;
  /** Identity of this saved route, even if its ID is reused. */
  credentialInstance?: string | null;
  /** Revision of the saved API-key reference used for Cloud consent. */
  keyRevision?: string | null;
  kind: ModelConnectionKind;
  provider: string;
  families: string[];
  label: string;
  /** Shown on this local page only. */
  email: string | null;
  plan: string | null;
  signedIn: boolean;
  signInReason?: "keychain_other_build" | null;
  /** Routing switch: a disabled connection serves no thread. */
  enabled: boolean;
  defaultFor: string[];
  /** False: only this Mac's chats can use it (a Mac login Cloud threads cannot reach). */
  servesCloud: boolean;
  /** Eligible even if Cloud use is turned off for this connection. */
  canServeCloud?: boolean;
  cloudFamilies?: string[];
  launchHarness?: string | null;
  /** acpmux: it runs Particle's inference (`byo_endpoint::is_particle`); hidden while Particle's release gate is closed. */
  particle?: boolean;
  /** True for a saved key checkable against its provider's standard endpoint. */
  canCheckAccess?: boolean;
  /** Unix seconds for a Claude token captured on this Mac. */
  expiresAt?: number | null;
  /** Non-secret editing fields for a locally owned endpoint profile. */
  endpoint?: {
    kind: "anthropic-endpoint" | "openai-endpoint";
    preset?: string;
    baseUrl: string;
    models: string[];
    revision: string;
  } | null;
  /** The host can replace this key without changing the connection's identity. */
  canReplaceKey?: boolean;
};

export type ClaudeLogin = {
  environment?: string | null;
  phase: "idle" | "preparing" | "approving" | "code" | "cancelling" | "connected" | "disabled" | "failed";
  error: string | null;
  apiKey?: boolean;
  signedIn?: boolean | null;
  machineName?: string | null;
  machine?: string | null;
  recoverySession?: string | null;
  completion?: string | null;
};

/** Settings > Models (`cmux.settings.models.state`): personal and organization connections, members policy, and any ChatGPT sign-in in flight. */
export type ModelsState = {
  /** Older hosts omit the route tools. */
  connectionTools?: boolean;
  cloudHarnesses?: string[];
  cloudSubscriptionHarnesses?: string[];
  cloudEndpointRunnersPending?: boolean;
  cloudRunnersOffline?: boolean;
  cloudSubscriptionRunnersPending?: boolean;
  claudeCodeAvailable?: boolean | null;
  cloudClaudeApprovalBusy?: boolean;
  /** `available`: false when this Mac's daemon does not list connections. */
  personal: { connections: ModelConnection[]; spread: boolean; available: boolean };
  organization: {
    team: { id: string; name: string } | null;
    canEdit: boolean;
    keys: { agent: "claude" | "codex"; set: boolean; last4: string | null }[];
  };
  /** Null without a team. */
  members: { ownConnections: boolean; chooseRunout: boolean; canEdit: boolean } | null;
  /** `attempt`: a Continue with ChatGPT sign-in awaiting the browser; `error`: last failure code (`access_denied`, `no_chatgpt_account`, ...). */
  chatgpt: {
    attempt: string | null;
    error: string | null;
    target?: string | null;
    actual?: string | null;
    expected?: string | null;
  };
  chatgptDevice?: ChatGPTDeviceState;
  deviceProvider?: ModelDeviceProvider;
  deviceRegion?: string | null;
  deviceTarget?: string | null;
  claudeLogin?: ClaudeLogin;
  cloudClaudeLogin?: ClaudeLogin;
  cloudAntigravityLogin?: ClaudeLogin;
  cloudGeminiLogin?: ClaudeLogin;
  /** Connect Claude's one-click run (`connectClaudeToken`): the app runs `claude setup-token`, opens the sign-in page in cmux's browser and saves the printed token, which the page never sees.
   * `attempt`: run in flight; `phase`: where it is; `error`: last failure, host-worded. Older hosts omit it. */
  claudeToken?: ClaudeTokenState;
};

/** Where Connect Claude's run is: opening the sign-in page, waiting on the person, saving the token. */
export type ClaudeTokenPhase = "starting" | "signing_in" | "saving";
/** `saved`: last run ended with its token saved (Cancel ends with neither it nor an error); older hosts omit it. */
export type ClaudeTokenState = {
  attempt: string | null;
  phase: ClaudeTokenPhase | null;
  error: string | null;
  saved?: boolean;
};

export type ModelDeviceProvider = "chatgpt" | "grok" | "copilot" | "kimi" | "openrouter";

export type ChatGPTDeviceState =
  | { phase: "idle" | "starting" | "cancelling" }
  | { phase: "waiting"; userCode: string; verificationURL: string; expiresAt: number }
  | { phase: "connected"; id: string }
  | { phase: "failed"; error: string; actual?: string; expected?: string };

/** One Settings > Models gesture. `addKey`, `addClaudeToken`, `orgKey` carry a pasted secret once; the app moves it to the Keychain and gives acpmux or the team only a reference.
 * `connectClaudeToken` is the one click (`claudeToken`); `cancelClaudeToken` stops it.
 * `claudeSetupToken` does the same on a host that has it, else opens a terminal tab running `claude setup-token`. */
export type ModelsRun =
  | { action: "order"; ids: string[] }
  | { action: "spread"; on: boolean }
  | { action: "enable"; id: string; on: boolean }
  | { action: "rename"; id: string; instance: string | null; name: string }
  | { action: "remove"; id: string; instance: string | null }
  | { action: "connectChatGPT"; id?: string; servesCloud?: boolean }
  | { action: "cancelChatGPT" }
  | {
      action: "connectChatGPTDevice";
      provider?: ModelDeviceProvider;
      id?: string;
      openBrowser?: boolean;
      region?: string;
      servesCloud?: boolean;
    }
  | { action: "openChatGPTDevice" }
  | { action: "connectClaudeToken"; label?: string }
  | { action: "cancelClaudeToken" }
  | { action: "claudeSetupToken" }
  | { action: "addClaudeToken"; token: string; label?: string; replacement?: { id: string; instance: string } }
  | { action: "closeKeyPage"; url: string }
  | { action: "checkClaudeLogin"; cloud: boolean; machine?: string; environment?: string; machineName?: string }
  | { action: "cancelClaudeLogin"; cloud: boolean; machine?: string; recoverySession?: string }
  | { action: "signOutClaude"; cloud: boolean; machine?: string }
  | {
      action: "connectClaude";
      recoverySession?: string;
      cloud?: boolean;
      replace?: string;
      machine?: string;
      environment?: string;
      machineName?: string;
    }
  | { action: "finishClaudeLogin"; cloud: boolean; code: string; machine?: string; recoverySession?: string }
  | {
      action: "checkGoogleLogin";
      agent: "antigravity" | "gemini";
      machine?: string;
      environment?: string;
      machineName?: string;
    }
  | {
      action: "connectGoogleLogin";
      agent: "antigravity" | "gemini";
      machine?: string;
      environment?: string;
      machineName?: string;
    }
  | { action: "finishGoogleLogin"; agent: "antigravity" | "gemini"; code: string; machine?: string }
  | { action: "cancelGoogleLogin"; agent: "antigravity" | "gemini"; machine?: string }
  | { action: "signOutGoogleLogin"; agent: "antigravity" | "gemini"; machine?: string }
  | { action: "cancelChatGPTDevice" }
  | { action: "setCloud"; id: string; instance: string; keyRevision: string; on: boolean }
  | {
      action: "addKey";
      provider: ModelProvider;
      key: string;
      label?: string;
      verifyAccess?: boolean;
      servesCloud?: boolean;
      replace?: string;
      replaceInstance?: string;
    }
  | { action: "orgKey"; agent: "claude" | "codex"; key: string | null }
  | { action: "members"; ownConnections?: boolean; chooseRunout?: boolean }
  | ModelsAccessRun;

export type ModelsAccessRun = { action: "checkAccess" } & (
  | { id: string }
  | { provider: ModelProvider; key: string }
  | { baseUrl: string; key?: string }
);

export type ModelsAccessResult = { models: string[] } | { failure: string };

export type AccountsState = {
  github?: GitHubConnectionState;
  /** Older hosts omit it. */
  agentKeys?: TeamAgentKeysState | null;
  teams: AccountsTeams | null;
  /** Older hosts omit it. */
  teamList?: AccountsTeamList | null;
  refresh: string;
  refreshing: boolean;
  /** cmux's own account: sign in, switch, sign out. */
  cmux: AccountsCmux;
  groups: Array<{ id: string; title: string; rows: AccountsRow[] }>;
  /** The daemon's sign-in accounts (`account.list` rows: GitHub, ChatGPT, Claude, several each).
   * Only from a host that signs in in place (shared/signIn/accountSignIn.ts); else the page keeps terminal sign-in. */
  signInAccounts?: AccountRowWire[] | null;
};

/**
 * One Accounts gesture; `secret` only for the paste form's save and send, `team` for selectTeam and
 * `team.*`, `name` for team create or rename.
 */
export type AccountsRun = {
  action: string;
  provider?: string;
  account?: string;
  secret?: string;
  team?: string;
  name?: string;
  /** In-place sign-in gestures (ACCOUNT_ACTIONS): login, pasted code, new account's family. */
  loginId?: string;
  code?: string;
  family?: SignInFamily;
};

/** Answer of `cmux.settings.accounts.run`. A sign-in gesture adds `signIn` (start), `finished` (finish), `reason` (refusal, SignInFailure). */
export type AccountsRunReply = {
  error?: string;
  signIn?: SignInStartWire;
  finished?: SignInFinishWire;
  reason?: string;
};

/** One Settings > Agents row: an acpmux harness (never its command line or env). */
export type AgentHarnessRow = {
  id: string;
  name: string;
  /** `acp`, `claude-stdio` or `terminal`. */
  kind: string;
  /** `builtIn`, `user`, `managed`, `cmuxJson`, `acpx` or `registry`. */
  source: string;
  removable: boolean;
  default: boolean;
  family?: string;
  icon?: string;
  /** Icon acpmux resolved (`_acpmux/harnesses` `iconSpec`; shared/harnessIcons.ts). */
  iconSpec?: unknown;
  unavailable?: string;
  probeError?: string;
  sourcePath?: string;
  /** acpmux: it runs Particle's inference (`byo_endpoint::is_particle`); hidden while Particle's release gate is closed. */
  particle?: boolean;
};

export type AgentDoctorStep = {
  name: string;
  ok?: boolean;
  status?: "pass" | "warn" | "fail" | "skip";
  detail?: string;
  fix?: string;
};
export type AgentDoctorResult = { running?: boolean; ok?: boolean; steps?: AgentDoctorStep[] };

export type AgentRegistryAgent = {
  id: string;
  name: string;
  description?: string;
  version?: string;
  website?: string;
  /** How it can start here: `path`, `npx`, `uvx` or `none`. */
  launch: string;
  installed?: boolean;
  /** The harness it already is, when added. */
  harnessId?: string;
};

/** Settings > Agents (`cmux.settings.agents.state`). */
export type AgentsState = {
  /** `loading`, `ready` or `unreachable` (no daemon answered; `message` says why). */
  status: string;
  message?: string;
  /** False for an acpmux without add, remove and doctor: the page shows the CLI. */
  manages: boolean;
  harnesses: AgentHarnessRow[];
  doctor: Record<string, AgentDoctorResult>;
  registry?: { agents: AgentRegistryAgent[] };
  /** The last removal, for Undo. */
  removed?: { id: string; backup: string };
};

/** One Settings > Agents gesture (`cmux.settings.agents.run`). */
export type AgentsRun =
  | AgentsSymbolRun
  | { action: "refresh" }
  | { action: "registry"; refresh?: boolean }
  | {
      action: "add";
      registry?: string;
      id?: string;
      displayName?: string;
      command?: string;
      args?: string[];
      protocol?: "acp" | "terminal";
      envKeys?: string[];
    }
  | { action: "remove"; id: string; endpointRevision?: string }
  | { action: "restore"; backup?: string }
  | { action: "doctor"; id: string; noPrompt?: boolean }
  /** A user profile's icon: a typed value, an image's base64 bytes, or Automatic (`clear`). */
  | { action: "icon"; id: string; icon?: string; data?: string; ext?: "png" | "svg"; clear?: true };
/** Template PNG of an SF Symbol a harness icon names, as a `data:` URL (`{src}`). */
export type AgentsSymbolRun = { action: "symbol"; name: string };
/** One acpmux harness of Settings > Agents > Harnesses (`cmux.settings.harnesses.state`). */
export type HarnessRow = {
  id: string;
  /** A profile file's display name; null names it by id. */
  name: string | null;
  kind: "acp" | "claude-stdio" | "terminal" | string;
  /** managed, user-file, cmux-json (profile files), registry, path or config. */
  source: string;
  /** Why it cannot start, in acpmux's own text. */
  problem: string | null;
  /** From `_acpmux/harness/health` (absent from an older daemon): installed and newest versions. */
  version?: string | null;
  /** Where acpmux found its program, and the npm package or Homebrew formula behind it; rows sharing one are one install with one update card. */
  path?: string | null;
  package?: string | null;
  latest?: string | null;
  outdated?: boolean;
  /** Only from evidence (a profile's check or a probe's sign-in error). */
  auth?: "signedIn" | "signedOut" | "expired" | "unknown";
  /** How to update; `elevated`: needs sudo, so the page shows `command` and never runs it. */
  update?: { command: string; elevated: boolean } | null;
  /** The update owner runs this channel (npm, Bun or native); without it Update is not offered. */
  ownerUpdate?: boolean;
  /** Older than the oldest version cmux runs (acpmux `harness_health/minimum.rs` `updateNeeded`): the
   * one record every Update prompt reads. `outdated` (a newer release exists) is no reason to ask. */
  updateNeeded?: boolean;
  /** acpmux auto-updates when a check finds it outdated (on unless turned off). */
  autoUpdate?: boolean;
  /** What auto-update last did for it. */
  lastAutoUpdate?: { ok: boolean; detail: string } | null;
  /** When acpmux last checked it (ms since epoch); the card shows the newest as "Checked 5m ago". */
  checkedAt?: number | null;
};

/** A prompt cache miss (acpmux `claude_stdio/prompt_cache.rs` `cacheMiss`): likely cause and time (unix ms). Unknown causes read as unknown. */
export type AccountCacheMiss = { cause: string; at: number };

/** One provider account routing may use (acpmux `_acpmux/accounts`): the CLI's own login (`builtin`) or one in a shadow home. Folders arrive under `~`; actions name the id only. */
export type ProviderAccount = {
  id: string;
  family: "codex" | "claude" | string;
  name: string;
  /** Its own login folder; null is the CLI default (`defaultHome`). */
  home: string | null;
  defaultHome?: string | null;
  /** The folder whose settings and chats a shadow home shares. */
  shadowOf: string | null;
  signedIn: boolean;
  plan: string | null;
  /** Shown on this local Settings page only. */
  email: string | null;
  /** Routing may move chats onto it. */
  enabled: boolean;
  builtin: boolean;
  /** New chats of its family run on it. */
  default?: boolean;
  /** An API-key account: no login folder, sign-in or sign-out. */
  key?: boolean;
  /** Plan 5-hour and weekly limits read when Settings opens (acpmux `_acpmux/account/usage`, the chat's `usageLimits` shape); null/absent if none read. Claude Code reports limits only during a turn, so Claude's are the newest its chats saved; a Codex keychain login is not asked.
   * `lastCacheMiss`: newest prompt cache miss of a Claude account's chats and likely cause (acpmux `hub/account_usage.rs`). */
  usage?: (AcpmuxUsageLimits & { lastCacheMiss?: AccountCacheMiss }) | null;
};

/** The Harnesses part: acpmux's harnesses (host reads `_acpmux/harnesses`). */
export type HarnessesState = {
  loading: boolean;
  /** `unavailable`: no acpmux in this app; `unreachable`: its daemon did not answer. */
  problem: "unavailable" | "unreachable" | null;
  harnesses: HarnessRow[];
  /** acpmux's provider accounts; null or absent without `_acpmux/accounts`. */
  accounts?: ProviderAccount[] | null;
  /** Plan usage read for sign-ins that are no listed account (Antigravity's own login), by connection id. */
  nativeUsage?: Record<string, AcpmuxUsageLimits | null> | null;
  /** Receipts and terminal observations from the captured update owner. */
  jobs?: Array<{
    machine: string;
    session: string;
    cli: string;
    profiles: string[];
    terminal?: string;
    intent_key?: string;
    can_resume?: boolean;
    /** Nothing runs for it (or owner cannot tell): Dismiss stops it blocking another update. */
    can_dismiss?: boolean;
    state: "created" | "pending" | "exited" | "unknown";
    exit_code?: number;
    signal?: number;
    /** With `exited`: owner saw the end but no process result; settled, never a success. */
    outcome?: "unknown";
  }>;
};

/** One Harnesses gesture: Sign in and Check open a terminal tab with `harness login`; Update (one `id`) and Update all start owner-bound native terminal jobs.
 * `focus`: Settings came forward, so account sign-ins or sign-outs typed in a terminal tab are read back. */
export type HarnessesRun = {
  action:
    | "refresh"
    | "focus"
    | "signIn"
    | "check"
    | "registry"
    | "update"
    | "updateAll"
    | "autoUpdate"
    | "resumeUpdate"
    | "dismissUpdate"
    | "accountEnable"
    | "accountAdd"
    | "accountSignIn"
    | "accountSignOut"
    | "accountRename"
    | "accountDefault"
    | "accountRemove";
  id?: string;
  /** With every account gesture but `accountAdd`: a listed account id. */
  account?: string;
  /** With `accountAdd`: provider family (`codex`, `claude`) for a new account; `github` (way `new` only) types `gh auth login` into a terminal tab, the fallback for a daemon without `_acpmux/account/sign_in`. */
  family?: string;
  /** With `accountAdd`: `new` signs in a login folder of its own, `key` adds an API key. */
  way?: "new" | "key";
  /** With `accountAdd` and `accountRename`: its name. */
  name?: string;
  /** With `accountAdd` `key`: the key's reference (`keychain:NAME`, `env:VAR`, `file:/path`), never a key. */
  secret?: string;
  /** With `resumeUpdate` and `dismissUpdate`: the retained intent key, not a new operation id. */
  intent?: string;
  /** With `autoUpdate` (`id`) and `accountEnable` (`account`): turn on or off. */
  on?: boolean;
  /** With `refresh`: the daemon rechecks every harness (after an update). */
  recheck?: boolean;
};

/** Settings > Accounts > Cloud Environments (`cmux.settings.environments.state`, plans/cmux-next/cloud-environments-DESIGN.md): the team's environments on the cmux-next Cloud path.
 * `status` is CloudDO's, localized by the page; `error` texts come from the host. */
export type CloudEnvironmentStatus = "unbuilt" | "building" | "ready" | "stale" | "failed";
/** A plain variable (baked into the snapshot) or a secret (vault item name; value never enters the snapshot), per CloudDO's `CloudEnvironmentVariable`. */
export type CloudEnvironmentVariable = { name: string; value: string } | { name: string; secret: string };
export type CloudEnvironmentRow = {
  id: string;
  name: string;
  repo: string | null;
  setup_script: string;
  /** Absent from a host that predates variables. */
  env?: CloudEnvironmentVariable[];
  status: CloudEnvironmentStatus | string;
  /** Last failed build's message and log tail; null otherwise. */
  error: string | null;
  log_tail: string | null;
};
export type CloudEnvironmentsState = {
  /** False on the classic Cloud path or signed out: the card explains instead of listing. */
  available: boolean;
  /** The server does not serve environments. Older hosts omit this. */
  unsupported?: boolean;
  loading: boolean;
  environments: CloudEnvironmentRow[];
  error: string | null;
};
/** One Cloud Environments gesture: Refresh, Save (create, or edit with `id`), Build, Delete. */
export type CloudEnvironmentsRun =
  | { action: "refresh" }
  | {
      action: "save";
      id?: string;
      /** Required to create; an edit sends it only when renamed. */
      name?: string;
      repo?: string;
      setup_script?: string;
      /** The whole list; absent leaves it as it is. */
      env?: CloudEnvironmentVariable[];
    }
  | { action: "build"; id: string }
  | { action: "delete"; id: string };
/** Settings > Cloud > Cloud Environments (`cmux.settings.cloud_environment`): one request of the shared
 * Cloud environment editor, the composer's (pages/cloud/environmentModel.ts `EnvironmentClient`). The app
 * forwards it to the platform's `/v1/cloud-environments` for the signed-in account; the answer is the
 * platform's (secret values never included), a refusal the editor's codes (`cloud_disabled` while Cloud is off
 * or signed out). `update` and `create` take only the person's own click or key. */
export type CloudEnvironmentMethod =
  | "cloud.environment.list"
  | "cloud.environment.get"
  | "cloud.environment.update"
  | "cloud.environment.create"
  | "cloud.environment.derive";
export type CloudEnvironmentCall = { method: CloudEnvironmentMethod; params: Record<string, unknown> };

/** Settings > Cloud > Environment (RFD 0222 (c)1, `cmux.settings.vault.state`): the person's vault through
 * the daemon's `vault-env`. `proxy` entries reach agents as a placeholder the egress proxy fills in only
 * for `allowedHosts`; `env` entries are plain environment variables. No answer ever carries a value. */
export type VaultDelivery = "proxy" | "env";
export type VaultEntry = {
  name: string;
  revision: number;
  /** Milliseconds since 1970. */
  updatedAt: number;
  delivery: VaultDelivery;
  allowedHosts: string[];
};
/** One machine's access: a joined Mac or a Cloud machine; `entries` absent means all of them;
 * `expiresAt` 0 means revoked (milliseconds otherwise). */
export type VaultGrant = {
  kind: "joined" | "cloud";
  id: string;
  entries?: string[];
  expiresAt: number;
  grantedAt: number;
};
export type VaultState = {
  /** False while Cloud is off or signed out: the card explains. */
  available: boolean;
  /** The daemon lacks `vault-env-v1`: the card hides itself. */
  unsupported: boolean;
  entries: VaultEntry[];
  grants: VaultGrant[];
  /** The last read's failure (the daemon's message and `error_code`). */
  error?: string;
  code?: string;
  /** Only the grants read failed: the entries still show, the grants list says it couldn't load. */
  grantsCode?: string;
};
/** One vault write; the person's own click or key only. `set` carries the value once. */
export type VaultRun =
  | { action: "set"; params: { name: string; value: string; delivery?: VaultDelivery; allowedHosts?: string[] } }
  | { action: "policy"; params: { name: string; delivery?: VaultDelivery; allowedHosts?: string[] } }
  | { action: "rm"; params: { name: string } };
export type VaultRunReply = {
  result?: { name?: string; revision?: number; warning?: string };
  error?: string;
  code?: string;
};

/** Settings > Server > This Mac on Your Tailnet: acpmux's embedded tailnet node as `_acpmux/tailnet/*` answers (cmux-tui acpmux tailnet/embedded.rs `Snapshot::to_json`), relayed unchanged on the person connection. */
export type TailnetState = {
  /** `stopped`, `starting`, `needs_login`, `needs_machine_auth`, `running`, `error`; other backend states show as signed out. */
  state: string;
  /** Sign-in page while `needs_login`; sent only to the person's own connection. */
  browse_to_url?: string;
  /** This Mac's MagicDNS name while running. */
  dns_name?: string;
  ips?: string[];
  /** acpmux's own text for the last failure. */
  error?: string;
};

/** Result of adding or removing one Cloud machine on the tailnet. Never returns the auth key. */
export type TailnetVMReply = {
  ok: boolean;
  vm?: string;
  node?: { dnsName?: string; ips?: string[]; tags?: string[]; online?: boolean };
  errorCode?: "missing_vm" | "missing_key" | "cli_unavailable";
  error?: string;
};

/** `cmux vm tailnet acl --json`: the policy lines the Connect sheet shows (cmux-tailnet-join `acl_snippet`). */
export type TailnetACLReply = {
  ok: boolean;
  tag?: string;
  acl?: string;
  errorCode?: "cli_unavailable" | "acl_unavailable";
  error?: string;
};

/** One entry of the customize library (`cmux --json customize library`; cmux-customize
 * `library.rs` `Listed`): something the person applied, kept as a layer they turn on and off. */
export type LibraryEntry = {
  /** 1 is the top: it wins over every entry below it. */
  position: number;
  name: string;
  on: boolean;
  /** `ask`, `profile`, `try-on`, `by hand` or `import`. */
  source: string;
  /** The words that asked for it, oldest first. */
  words: string[];
  description: string;
  /** At-a-glance look: colors and keys it sets (no capture). */
  thumbnail: { swatches: string[]; keys: string[] };
  settings: string[];
  files: string[];
  added_ms: number | null;
  /** Keys and files an enabled higher entry also sets, so this value is unused. */
  overridden: string[];
  /** The unmerged PR behind a `pr-N` entry (`cmux customize use pr:N`; cmux-customize `library/code.rs` `CodeLayer`). Absent otherwise. */
  code?: LibraryCode;
};

/** Code outside this build as a library entry (cmux-customize `CodeLayer`): PR, branch, commit, local folder or fork. While on and the highest such entry, its web part is served; the rest needs a build. */
export type LibraryCode = {
  /** Code origin; absent for a PR (older entries; the wire skips `pr`). */
  kind?: "pr" | "branch" | "sha" | "dir" | "fork";
  /** Branch, full commit, folder path or `OWNER/REPO@REF`; absent for a PR. */
  source?: string;
  /** `owner/name`. */
  repo: string;
  /** The pull request; 0 for every other kind. */
  pr: number;
  title: string;
  /** The PR head the layer was built from. */
  head: string;
  /** The commit CI merged the head onto. */
  base: string;
  /** Published web bundle key; absent when the PR changes no web bundle (the CLI then refuses to turn it on). */
  web?: string;
  abi?: number;
  /** What the layer cannot carry, one line each: "needs a build: ...". */
  needs_build?: string[];
  /** Last refresh's verdict: `in your build`, `no longer applies: ...`, `newer head ...`. */
  note?: string;
};

/** One standup entry (`cmux customize library standup`): state, last word and link, all worded by the CLI. */
export type StandupLine = {
  name: string;
  /** `pr`, `branch`, `sha`, `dir`, `fork`, `setup` or `recipe`. */
  kind: string;
  on: boolean;
  title: string;
  status: string;
  link?: string;
};

/** Standup report: code, then repos, then recipes; `text` is the Markdown to copy. */
export type Standup = { lines: StandupLine[]; on: number; text: string };

/** Enabled entries set the same key or file; the highest one's value wins. */
export type LibraryConflict = { kind: string; key: string; winner: string; losers: string[] };

/** The library, top first. */
export type LibraryListing = { entries: LibraryEntry[]; conflicts: LibraryConflict[] };

/** A library verb the page runs. `order` takes `position` (`top`, `bottom` or a number from 1). `doctor` verbs: `cmux customize doctor` (read), `doctor fix ID KIND`, `doctor dismiss ID`; `doctor-open` is run by the host, revealing the finding's `path`. */
export type LibraryRun =
  | { verb: "list" }
  | { verb: "standup" }
  | { verb: "on" | "off" | "remove"; name: string }
  | { verb: "order"; name: string; position: string }
  | DoctorRun;

/** A customize doctor verb: params are exactly `{verb, id?, fix?}`. */
export type DoctorRun =
  | { verb: "doctor" }
  | { verb: "doctor-fix"; id: string; fix: DoctorFixKind }
  | { verb: "doctor-dismiss" | "doctor-open"; id: string }
  | { verb: "doctor-recover" };

/** A CLI-run fix (`open` has none: the host opens the path). `restore` reinstates the last loadable version of a broken file, moving the broken text aside first. */
export type DoctorFixKind = "off" | "remove" | "restore";

/** The report's way back (`cmux customize doctor recover`): layers turned off, whether the web-dev overlay goes off, the generation restored; `said` is the plan in one sentence. */
export type DoctorRecover = {
  layers: string[];
  overlay: boolean;
  generation: number | null;
  generation_label: string | null;
  said: string;
};

/** What `doctor recover` did; `said` is one line per change. */
export type DoctorRecovered = {
  turned_off: string[];
  overlay_off: boolean;
  restored: number | null;
  kept_as: number | null;
  said: string[];
};

/** What a finding is about (cmux-customize `library/doctor.rs`). */
export type DoctorFindingKind =
  | "layer-on"
  | "web-dev-overlay"
  | "broken"
  | "ignored"
  | "shadowed"
  | "leftover"
  | "unknown-key"
  | "wrong-folder"
  | "old-build"
  | "override";

/** One fix of a finding; the first is the main one; every `remove` has `confirm: true`. */
export type DoctorFix = { kind: "open" | DoctorFixKind | (string & {}); label: string; confirm: boolean };

/** One errant file, key or layer affecting the person's customizations. */
export type DoctorFinding = {
  id: string;
  kind: DoctorFindingKind | (string & {});
  /** `warning` changes what the person sees now; `info` does not. */
  level: "warning" | "info" | (string & {});
  title: string;
  detail: string;
  place: string;
  path: string | null;
  line: number | null;
  fixes: DoctorFix[];
  fingerprint: string;
  /** Hidden until it changes: listed muted, excluded from `line` and `announce`. */
  dismissed: boolean;
};

/** `cmux --json customize doctor`'s `doctor`: `line` is null when nothing is left to say. */
export type DoctorReport = {
  findings: DoctorFinding[];
  line: string | null;
  announce: string | null;
  /** Null or absent (older CLI) when nothing to recover. */
  recover?: DoctorRecover | null;
};

/** Result of `doctor fix`: `kept` is the copy a remove keeps; `said` is the CLI's line. */
export type DoctorFixed = { id: string; kind: DoctorFixKind; kept: string | null; said: string };

/** `cmux --json customize library …` as the host answers: a listing (`library`), what a change did, `doctor` (and `fixed` for a fix), or the CLI's error envelope (`code`, `message`) on refusal. */
export type LibraryAnswer = {
  library?: LibraryListing;
  /** `standup`: every entry as one line (`cmux customize library standup`). */
  standup?: Standup;
  doctor?: DoctorReport;
  fixed?: DoctorFixed;
  recovered?: DoctorRecovered;
  generation?: unknown;
  code?: string;
  message?: string;
};

/** One installed setup, a layer of the stack (`cmux --json setup gallery` `stack`, top first). `catalog: false`: from a repo the gallery does not list. */
export type LookLayer = {
  id: string;
  name: string;
  on: boolean;
  /** 1 is the top: wins where two enabled looks set the same thing. */
  position: number;
  /** Source repo (`github.com/OWNER/NAME`) or folder. */
  source: string;
  commit: string;
  catalog: boolean;
};

/** One look of the reviewed catalog (cmux-customize `setup/looks.json`). */
export type Look = {
  id: string;
  name: string;
  tagline: string;
  repo: string;
  tags: string[];
  /** Two or three plain words that sum it up ("Dark", "Compact"); absent from older CLIs. */
  traits?: string[];
  /** Its `stack` row when installed, else null. */
  installed: LookLayer | null;
};

/** `cmux --json setup gallery`: catalog plus installed setups, top first (no network). */
export type LooksGallery = { looks: Look[]; stack: LookLayer[] };

/** `cmux --json setup preview ID --scheme S`: the look's golden-sample image, fetched once and cached by the CLI. */
export type LookPreview = { id: string; scheme: "light" | "dark"; path: string; dataUrl: string; cached: boolean };

/** What an install would change: `details` of `setup.needs_consent` (cmux-tui `cli/setup/repo.rs` `card`, cmux-customize `setup.rs` `Plan`). All text comes from the look's repo, so draw it as text only. */
export type LookConsentCard = {
  setup: {
    id: string;
    name: string;
    description?: string;
    version?: string;
    /** The theme file it selects (`appearance.themeFile`). */
    theme?: string;
    settings: Array<{ key: string; value: unknown; replaces?: unknown }>;
    /** `part`: settings, keybindings, themes, views, styles, automations. */
    files: Array<{ path: string; part: string; replaces: boolean }>;
    /** Shortcuts it adds (merged into the person's). */
    keybindings: number;
    actions: Array<{ name: string; kind: string; runs: string; replaces: boolean }>;
    extensions: string[];
    requires?: string;
    /** The app its views install as, in a layer of its own. */
    layer?: string;
  };
  source: { reference: string; repository?: string | null; commit: string; page?: string | null; local: boolean };
  reviewed: boolean;
  /** `scopes` null: the extension's own card shows them. */
  extensions: Array<{ reference: string; app?: string | null; installed: boolean; scopes: string[] | null }>;
  undo: string;
};

/** One `cmux setup` verb the Looks card runs (`cmux.settings.looks`). `install` without `yes` returns the consent card; with `yes` it installs the `REPO@COMMIT` the card pinned. `order` sends every installed id, top first. */
export type LooksRun =
  | { verb: "gallery" }
  | { verb: "preview"; id: string; scheme: "light" | "dark" }
  | { verb: "install"; reference: string; yes?: boolean }
  | { verb: "remove" | "on" | "off"; id: string }
  | { verb: "order"; ids: string[] };

/** A connection the page reports to the checklist (`cmux customize checklist --has NAME`): steps Rust cannot read from a file. */
export type ChecklistFact = "models" | "mcp" | "github" | "phone";

/** One Customize cmux checklist step (cmux-customize `checklist.rs` `StepState`). `route` is the Settings route (`/settings/CATEGORY?focus=card.ID`) where it is done. */
export type ChecklistStep = {
  id: string;
  title: { key: string; text: string };
  detail: { key: string; text: string };
  route: string;
  done: boolean;
  /** `setting`: a setting, binding or library entry says so; `connected`: a page-reported fact; `checked`: by hand. Null while not done. */
  done_by: "setting" | "connected" | "checked" | null;
};

/** The Customize cmux checklist and progress (`cmux --json customize checklist`). */
export type Checklist = {
  /** `customize.checklist.enabled`; false once dismissed. */
  enabled: boolean;
  done: number;
  total: number;
  /** The first step not done; null when every one is. */
  next: string | null;
  steps: ChecklistStep[];
};

/** A customization being tried on (`cmux customize try`; cmux-customize `try_on.rs`): applied now, reverts to generation `revert_to` at `expires_ms` unless kept. */
export type CustomizeTryOn = {
  generation: number;
  revert_to: number | null;
  started_ms: number;
  expires_ms: number;
  /** What is tried on, in one line (profile or request). */
  label: string;
  origin: string;
};

/** `cmux --json customize status|keep|revert` as the host answers: status carries `try_on`; a refusal is the CLI's error envelope (`code`, `message`). */
export type CustomizeAnswer = { try_on?: CustomizeTryOn | null; code?: string; message?: string };

/** Settings > Privacy and Security > Shared Links (`cmux.settings.shares.list`): this Mac's daemon's chat shares per `agent-session-share-list` (cmux-tui server/agent_session_shares.rs), plus tab titles by surface number. Times are epoch ms. */
export type ShareGuestWire = {
  guest_id: string;
  name: string;
  joined_at: number;
  /** `active`, `kicked` or `left`. */
  state: string;
  account?: string;
  role?: string;
};
export type ShareInviteeWire = { account: string; role: string; invited_at: number; state: string };
export type ShareWire = {
  share_id: string;
  /** `provisioning`, `active`, `revoked`, `expired` or `closed`. */
  state: string;
  session: string;
  surface: number;
  created_at: number;
  expires_at: number;
  uses_left: number;
  invite_url?: string | null;
  guests: ShareGuestWire[];
  invitees?: ShareInviteeWire[];
};
export type SharesState = {
  /** False when this Mac's daemon is not connected; the card says so. */
  available: boolean;
  shares?: ShareWire[];
  /** Tab title by surface number; absent for a chat with no open tab. */
  titles?: Record<string, string>;
};

/** Settings > Sidebar > Archived Workspaces (`cmux.settings.archived.list`, cmux#51635): archived workspaces and link, tab or app rows, in sidebar order. The sidebar draws none; this card opens, restores or deletes them. */
export type ArchivedEntryWire = {
  /** `workspace`, or `item` for a link, tab or app row. */
  kind: "workspace" | "item";
  /** The workspace id, or the sidebar item's id. */
  id: string;
  title: string;
  /** The group it sits in; null when loose. */
  group: string | null;
  /** The computer it is on; null for an item. */
  machine: string | null;
};
export type ArchivedState = {
  /** False before a window's sidebar is up; the card says so. */
  available: boolean;
  rows?: ArchivedEntryWire[];
};
export type ArchivedAction = "open" | "restore" | "delete";
/** Settings > Extensions > Helper Apps (`cmux.settings.helpers.list`): the helpers a person opens in a pane, the sample helper cmux carries first, then each one they added. */
export type HelperAppWire = {
  /** `cmux.sample` for the sample; an added helper's id (`TEAM.identifier`, or `local:` and its path). */
  id: string;
  name: string;
  path: string;
  /** The sample, which comes with cmux: Open only, no Remove. */
  bundled: boolean;
  /** The counts its open tabs show, added (PROTOCOL.md, "Notifications and badges"); 0 or absent: none. */
  badge?: number;
  /** Found in the helpers folder and not added yet (`folder:NAME`): Open asks on cmux's card; nothing to remove. */
  inFolder?: boolean;
};
export type HelperAppsState = {
  /** False when the app's control router is not up; the card says so. */
  available: boolean;
  helpers?: HelperAppWire[];
};
export type HelperAppsAction = "open" | "remove";
/** `folder` (Show Helpers Folder) shows the helpers folder in Finder; it names no helper. */
export type HelperAppsRun = { action: HelperAppsAction; id: string } | { action: "folder" };
export type ArchivedRun = { action: ArchivedAction; kind: ArchivedEntryWire["kind"]; id: string };

/** Settings > Keys (`cmux.settings.keys.list`): `cmux keys ls --json` output (cmux-tui cli/key_broker.rs) plus pending `cmux keys request`s. Never carries a value. Times are RFC 3339 UTC. Older records may lack newer fields, so each is optional and read defensively (keys.ts). */
export type KeyUseWire = { target: string; last_used_at?: string | null; count?: number };
export type KeyRecordWire = {
  id: string;
  /** Display label; older records have none (keys.ts falls back to name, bucket or id). */
  label?: string | null;
  /** Local keys only: the `[A-Z_][A-Z0-9_]*` name agents use. */
  name?: string | null;
  /** `local` or `cloudflare`. */
  provider?: string;
  /** `secret` or `r2`. */
  kind?: string;
  /** `stdin`, `generated`, `person` or `cloudflare`. */
  source?: string;
  bucket?: string | null;
  purpose?: string | null;
  /** The sites the key may be sent to; empty: any. */
  hosts?: string[];
  /** Where copies were written (`gh-secret:owner/repo:NAME`, `file:/path`). */
  stores?: string[];
  uses?: KeyUseWire[];
  /** Who stored or minted it (`CLAUDE_CODE_SESSION_ID=…`, `user=leo`). */
  by?: string | null;
  asked_by?: string | null;
  created_at?: string | null;
  expires_at?: string | null;
  /** `live`, `expired` or `revoked`. */
  state?: string;
};
/** One pending `keys.request`; kept in app memory only. */
export type KeyRequestWire = {
  id: string;
  name: string;
  purpose: string;
  hosts: string[];
  /** Requester as the CLI names it (`CLAUDE_CODE_SESSION_ID=…`). */
  requester: string;
  asked_at: string;
};
export type KeysState = {
  /** False when this build's `cmux` could not list keys; the card says so. */
  available?: boolean;
  requests: KeyRequestWire[];
  keys: KeyRecordWire[];
};

/** Settings > Devices (`cmux.settings.devices.state`): this Mac and other devices on the device hub, Mac Screen access, relays, access history. The host sends localized text; the page draws it and forwards gestures (`cmux.settings.devices.run`). */
export type DevicesTone = "success" | "attention" | "danger" | "neutral";
export type DevicesScope = "none" | "ask" | "view" | "full";
export type DevicesState = {
  /** Device hub is configured in this build (deviceHub.url set). */
  available: boolean;
  /** Connection line under the header: "Connected", "Connecting…", "Not signed in", "Off" … */
  status: { text: string; tone: DevicesTone };
  /** Button title when this Mac removed itself from the hub and may sign in again; else null. */
  signIn: string | null;
  /** The last failure, localized; null when none. */
  error: string | null;
  labels: DevicesLabels;
  thisDevice: DevicesDevice | null;
  others: DevicesDevice[];
  /** "Allow Mac Screen on this Mac"; null until registered. */
  /** `agentsMayShare`: account's "My agents can turn screen sharing and control on my machines". */
  sharing: { on: boolean; busy: boolean; permissions: DevicesPermission[]; agentsMayShare: boolean } | null;
  relays: DevicesRelay[];
  /** Newest first. */
  history: DevicesHistoryRow[];
};
export type DevicesPermissionId = "screenRecording" | "accessibility";
export type DevicesPermission = { id: DevicesPermissionId; title: string; detail: string; granted: boolean };
export type DevicesDevice = {
  id: string;
  name: string;
  /** Localized platform: "Mac", "iPhone". */
  platform: string;
  /** Display fingerprint ("1A2B 3C4D …"), null when unknown. */
  fingerprint: string | null;
  /** Full lowercase hex SHA-256 of the signing key, for tooltip and Copy. */
  fingerprintFull: string | null;
  online: boolean;
  /** "Online", "Offline · seen 5 minutes ago". */
  presence: string;
  thisDevice: boolean;
  /** Whether it shares its Mac Screen, with a localized note ("Shares Mac Screen"). */
  sharesText: string | null;
  /** This device's Mac Screen access to THIS Mac; null for this device. */
  access: DevicesScope | null;
  /** Compact Mac Screen action; absent for phones and older hosts. */
  screenAction?: { kind: "view" | "share"; title: string; disabled?: boolean } | null;
  /** Removal confirmation texts for this row. */
  removeConfirm: { title: string; body: string; confirm: string };
  /** Device kind (`macbook`, `mac-mini`, `iphone`: cmux-device-kind) from its hub record; null or absent draws the generic glyph. */
  kind?: string | null;
};
export type DevicesRelayMode = "shared_secret" | "static";
export type DevicesRelay = {
  id: string;
  name: string;
  urls: string[];
  mode: DevicesRelayMode;
  /** Localized mode: "Shared secret", "Username and password". */
  modeText: string;
  enabled: boolean;
  priority: number;
  /** This Mac holds the relay's secret. */
  hasSecret: boolean;
  checking: boolean;
  /** The last Check Relay result, null when never checked. */
  check: { tone: DevicesTone; text: string } | null;
};
export type DevicesHistoryRow = {
  id: string;
  /** Localized date and time. */
  time: string;
  /** Raw audit event (shared, unshared, requested, approved, denied, started, ended, permission_changed, device_added, device_removed) for styling, plus localized pill text. */
  event: string;
  eventText: string;
  tone: DevicesTone;
  /** Viewer device name (or "—"). */
  device: string;
  /** Host device name (or "—"). */
  host: string;
  /** Localized scope ("View only", "Full control", "—"). */
  scope: string;
  detail: string;
  /** "22m 27s" or "". */
  duration: string;
};
export type DevicesLabels = {
  thisDeviceSection: string;
  thisDeviceBadge: string;
  othersSection: string;
  noOthers: string;
  fingerprint: string;
  rename: string;
  renameTitle: string;
  nameField: string;
  save: string;
  cancel: string;
  remove: string;
  access: string;
  accessOptions: Array<{ value: DevicesScope; title: string }>;
  sharingSection: string;
  sharingToggle: string;
  sharingDetail: string;
  agentsToggle: string;
  agentsDetail: string;
  openSettings: string;
  allowed: string;
  relaysSection: string;
  relaysEmpty: string;
  relaysHelp: string;
  addRelay: string;
  editRelay: string;
  deleteRelay: string;
  deleteRelayTitle: string;
  deleteRelayBody: string;
  checkRelay: string;
  relayOff: string;
  relayName: string;
  relayURLs: string;
  relayURLsHelp: string;
  relayMode: string;
  modeOptions: Array<{ value: DevicesRelayMode; title: string }>;
  relaySecret: string;
  relaySecretKeep: string;
  relayUsername: string;
  relayPassword: string;
  relayEnabled: string;
  relayPriority: string;
  relayPriorityHelp: string;
  historySection: string;
  historyEmpty: string;
  historyColumns: {
    time: string;
    event: string;
    device: string;
    host: string;
    scope: string;
    detail: string;
    duration: string;
  };
  refresh: string;
  /** The Copy button beside a fingerprint. */
  copy: string;
};
export type DevicesRelayDraft = {
  /** Absent for a new relay. */
  id?: string;
  name: string;
  urls: string[];
  mode: DevicesRelayMode;
  /** shared_secret mode; empty/absent on edit keeps the saved secret. */
  secret?: string;
  /** static mode; both empty/absent on edit keep the saved credentials. */
  username?: string;
  password?: string;
  enabled: boolean;
  priority: number;
};
export type DevicesRun =
  | { action: "refresh" }
  | { action: "openScreen"; id: string }
  | { action: "shareThisMac"; id: string }
  | { action: "signIn" }
  | { action: "rename"; id: string; name: string }
  | { action: "remove"; id: string }
  | { action: "setAccess"; id: string; scope: DevicesScope }
  | { action: "setSharing"; on: boolean }
  | { action: "setAgentsMayShare"; on: boolean }
  | { action: "openPermission"; id: DevicesPermissionId }
  | { action: "saveRelay"; relay: DevicesRelayDraft }
  | { action: "checkRelay"; id?: string; relay?: DevicesRelayDraft }
  | { action: "deleteRelay"; id: string };
/** `error`: localized failure shown near the control; `text`: result line (Check Relay). */
export type DevicesRunResult = { error?: string; text?: string; ok?: boolean };
/** One coding agent's hooks per `cmux agent hook status` (Settings > Agents > Agent integrations). `conflict`: a file cmux did not create blocks install; `unavailable`: file unreadable. */
export type IntegrationRow = {
  id: string;
  path: string;
  state: "installed" | "partial" | "absent" | "conflict" | "unavailable";
  /** For `conflict` / `unavailable`: what is in the way. */
  reason: "symlink" | "not_a_file" | "not_a_directory" | "not_owned" | "unreadable" | null;
  /** The CLI's own (English) text for a conflict. */
  detail: string | null;
  /** The CLI's refusal of this row's last gesture, in its words. */
  error: string | null;
  /** When the CLI gave no words: `noAnswer` (no answer) or `notFinished` (failed without reason); the page shows localized text. Absent from older hosts. */
  errorKind?: "noAnswer" | "notFinished" | null;
};

/** One agent of Settings > Agents > Agents on This Mac: whether it gets cmux's MCP server when cmux starts it (`cmux setup mcp`). Name is never translated. */
export type AgentToolsCardRow = {
  id: string;
  name: string;
  /** `terminals`: started in cmux, gets its tools; `ready`: not (`agents.cmuxMcp` is off). */
  state: "ready" | "terminals" | "failed";
  /** Line removing a `cmux` entry in the agent's settings that runs `cmux mcp serve`, used outside cmux (not this build's manual line); null or absent for none. Runs only on the person's click. */
  leftover?: string | null;
};

/** Agents on This Mac (`SettingsAgentTools.state`). */
export type AgentToolsCardState = {
  /** The first read answered (empty list then means none found). */
  loaded: boolean;
  /** Turn On (shown while `agents.cmuxMcp` is off) runs. */
  applying: boolean;
  /** The answer could not be saved. */
  failed: boolean;
  /** `agents.cmuxMcp` now (`on` unless turned off). Absent from older hosts. */
  choice?: "on" | "off";
  rows: AgentToolsCardRow[];
  /** Lines the person runs to use cmux's tools in agents started elsewhere (cmux never runs them). Absent from older hosts. */
  manual?: string[];
  /** Why the last Remove kept the entry (settings cmux could not restore), in the CLI's words; null or absent otherwise. */
  note?: string | null;
};

/** One Agents on This Mac gesture; `turnOn` and `removeLeftover` run only on a click. */
export type AgentToolsCardRun = { action: "refresh" | "turnOn" } | { action: "removeLeftover"; id: string };

/** Agent integrations part (`SettingsAgentIntegrations.state`). */
export type IntegrationsState = {
  loading: boolean;
  /** `unavailable`: no cmux CLI in this build; `failed`: status did not answer. */
  problem: "unavailable" | "failed" | null;
  /** Command to run by hand (`cmux agent hook install`); a row appends its id. */
  command: string;
  providers: IntegrationRow[];
};

/** One saved MCP server (Settings > MCP Servers; optchat-chief `settings_row`). Never a secret. */
export type McpServerRow = {
  name: string;
  /** `remote`: a URL; `local`: a command on this Mac. */
  kind: "remote" | "local";
  address: string;
  /** The publisher's domain, or `local`. */
  publisher: string;
  /** Address is exactly the one cmux knows for that service. */
  verified: boolean;
  state: "connected" | "signInNeeded" | "failed" | "unknown";
  /** Why the last connect failed, in the server's words. */
  problem: string | null;
  /** Who has it, as the person chose on the connect card. */
  scope: "chat" | "chief" | "allChiefs" | "agents" | "everywhere";
  tools: number;
  /** A sign-in awaits the person; `page` is its sign-in page. */
  signingIn: boolean;
  page: string | null;
  /** The last gesture's refusal ("" when it gave no words). */
  error: string | null;
};

/** Settings > MCP Servers (`SettingsMcpServers.state`). */
export type McpServersState = {
  loading: boolean;
  /** `unavailable`: no Chief helper in this build; `failed`: list unanswered. */
  problem: "unavailable" | "failed" | null;
  servers: McpServerRow[];
};

/** One MCP Servers gesture; sign in and remove run only on a click. */
export type McpServersRun = { action: "refresh" } | { action: "signin" | "remove"; name: string };

/** A linked hub account from `cmux hub overview --json` (cmux-tui cli/hub.rs `connection_view`); labels are the CLI's. Never a key. */
export type HubConnection = {
  id: string;
  provider: string;
  account?: string;
  providerLabel: string;
  /** "Stripe · Acme". */
  title: string;
  /** "Test mode" / "Live mode"; null when the provider has no mode (GitHub). */
  modeLabel: string | null;
  sharingLabel: string;
  /** The hub's raw `private` / `team`. */
  sharing?: string;
  statusLabel: string;
  healthy: boolean;
  /** Set when the provider stopped honouring it (`needs_reauth`): "key" takes a new pasted key, "link" links again. */
  reconnect?: "key" | "link" | null;
  canRemove: boolean;
};

/** A hub call (`call_view`); `line` is the hub's pinned summary, what a person approves. */
export type HubCall = {
  id: string;
  status: string;
  line: string;
  statusLabel: string;
  amountText: string | null;
  actionLabel: string;
  requestedByText: string;
  /** Set while the call waits for an answer. */
  approvalId: string | null;
  expiresText: string | null;
  policyText: string | null;
  errorText?: string;
};

/** A rule (`rule_view`): `text` is the whole rule in one sentence. */
export type HubRule = {
  id: string;
  text: string;
  ownerLabel: string;
  canRemove: boolean;
  /** Written by an approval's Don't ask again. */
  remembered: boolean;
};

/** One audit row (`audit_view`). */
export type HubAuditRow = {
  seq: number;
  eventLabel: string;
  line: string;
  whenText: string;
  tone: "good" | "warn" | "plain";
};

/** `cmux hub overview --json`: the card's view model, or the CLI's refusal. `available: false` means no hub yet (calm, not a failure). */
export type HubOverview =
  | {
      ok: true;
      available: boolean;
      message?: string;
      paused: boolean;
      pausedText?: string;
      connections: HubConnection[];
      hasStripe: boolean;
      hasGithub?: boolean;
      approvals: HubCall[];
      rules: HubRule[];
      audit: HubAuditRow[];
      next?: number | null;
    }
  | { ok: false; error: { code: string; message: string } };

/** Settings > Integrations (`SettingsIntegrationsHub.state`). */
export type HubState = {
  loading: boolean;
  /** `unavailable`: no bundled cmux CLI; `failed`: overview unanswered (error in `overview`). */
  problem: "unavailable" | "failed" | null;
  overview: HubOverview | null;
  /** The last gesture's refusal, in the hub's or CLI's words, shown as is. */
  error: { action: string; code: string; message: string } | null;
  /** The call the last approval answer ran. */
  lastCall: HubCall | null;
};

/** A new rule's fields (the CLI's `rule add` flags); amounts in minor units. */
export type HubRuleFields = {
  /** The rule's action (`stripe.refund.create`, `github.*`); not `action`, the gesture's name. */
  ruleAction: string;
  effect: "allow" | "ask" | "block";
  owner?: "user" | "team";
  agent?: string;
  amountLte?: string;
  amountGt?: string;
  currency?: string;
  repo?: string;
};

/** One Integrations gesture; all but refresh run only on a click. */
export type HubRun =
  | { action: "refresh" }
  | { action: "link"; provider: "stripe"; key: string; sharing?: "private" | "team" }
  | { action: "link"; provider: "github"; sharing?: "private" | "team" }
  | { action: "remove" | "removeRule" | "deny"; id: string }
  | { action: "approve"; id: string; remember?: boolean }
  | { action: "pause"; paused: boolean }
  | ({ action: "addRule" } & HubRuleFields);

/** An API token scope (cmux platform `/v1/tokens`): exactly these three. A token never reads the vault. */
export type TokenScope = "machines" | "chats" | "usage";

/** An API token as `cmux token list --json` passes the platform's `TokenView`. Never the secret. */
export type ApiToken = {
  id: string;
  name: string;
  /** `cmux_pat_AbCd…wXyZ`. */
  display: string;
  scopes: TokenScope[];
  /** `team`: a team service token, not tied to a person. */
  owner: "me" | "team";
  source: "personal" | "service" | "github";
  createdBy: string;
  createdByName?: string;
  createdAt: string;
  /** ISO, or null when it never expires. */
  expiresAt: string | null;
  lastUsedAt: string | null;
  spendCapUsd: number | null;
  /** `owner/name`, for a token a GitHub Actions run exchanged. */
  repository?: string;
};

/** A repository whose GitHub Actions runs may exchange their OIDC token for a one-hour cmux token. */
export type GithubTokenRule = {
  id: string;
  repository: string;
  ref?: string;
  environment?: string;
  scopes: TokenScope[];
  spendCapUsd: number | null;
  createdAt: string;
  createdBy: string;
  lastUsedAt: string | null;
};

/** Settings > Developer (`SettingsDeveloperTokens.state`). */
export type DeveloperTokensState = {
  loading: boolean;
  /** `unavailable`: no bundled cmux CLI; `failed`: list unanswered (words in `listError`). */
  problem: "unavailable" | "failed" | null;
  listError: { code: string; message: string } | null;
  /** Platform origin the list read (for the curl example); null if the CLI named none. */
  platform: string | null;
  /** The team the list read (`team_…`), for the workflow snippet. */
  team: string | null;
  tokens: ApiToken[];
  canManageTeamTokens: boolean;
  /** GitHub Actions rules; null if the person cannot manage them or they were not read. */
  githubRules: GithubTokenRule[] | null;
  /** The last gesture's refusal, in the platform's or CLI's words. */
  error: { action: string; code: string; message: string } | null;
};

/** A new token's fields (the CLI's `token create` flags). `expiresInDays` null never expires. */
export type TokenFields = {
  name: string;
  scopes: TokenScope[];
  expiresInDays: number | null;
  spendCapUsd?: number | null;
  owner: "me" | "team";
};

/** A repository rule's fields (`token github allow`). */
export type GithubRuleFields = {
  repository: string;
  ref?: string;
  environment?: string;
  scopes: TokenScope[];
};

/** One Developer gesture; all but refresh run only on a click. */
export type DeveloperTokensRun =
  | { action: "refresh" }
  | ({ action: "create" } & TokenFields)
  | { action: "revoke" | "removeRepository"; id: string }
  | ({ action: "allowRepository" } & GithubRuleFields);

/** `create`'s answer: the new token, once. The host keeps no copy; the page holds it until Done. */
export type CreatedToken = { token: string; tokenInfo: Pick<ApiToken, "scopes"> | null };

/** A label for one choice in the automation form (the CLI's catalog). */
export type AutocloudChoice = { value: string; label: string };

/** A condition over the event JSON: `path` is dot-separated (`workflow_run.pull_requests.0.number`). */
export type AutocloudCondition = { path: string; op: string; value?: string | string[] };

/** An automation (cmux-tui cli/autocloud.rs `check_spec`): the form edits it, the CLI checks it. The trigger union stays open; types the platform adds later pass through. */
export type AutocloudSpec = {
  name: string;
  trigger:
    | { type: "github"; events: string[]; repository: string }
    | { type: "webhook" }
    | { type: "schedule"; cron: string; timeZone?: string }
    | ({ type: string } & Record<string, unknown>);
  conditions: AutocloudCondition[];
  action: {
    type?: "start_agent";
    repo: string;
    ref: string;
    harness: string;
    model?: string;
    prompt: string;
    postBack?: "comment" | "none";
    openPr?: boolean;
  };
  guardrails: { cooldownSeconds?: number; maxRunsPerDay?: number; maxConcurrent?: number; maxMinutesPerRun?: number };
};

/** One run (`run_view`): every label is the CLI's. */
export type AutocloudRun = {
  id: string | null;
  status: string;
  statusLabel: string;
  tone: "good" | "warn" | "bad" | "plain";
  eventText: string;
  whenText: string | null;
  minutesText: string | null;
  machine?: string | null;
  links: Array<{ label: string; url: string }>;
  matchedText?: string | null;
  errorText?: string | null;
};

/** One automation (`automation_view`); `spec` seeds the edit form. */
export type AutocloudAutomation = {
  id: string;
  name: string;
  enabled: boolean;
  revision: number;
  triggerType: string | null;
  triggerText: string;
  conditionsText: string | null;
  actionText: string;
  lastRun: AutocloudRun | null;
  lastRunText: string;
  webhookUrl: string | null;
  spec: AutocloudSpec;
};

/** A gallery template: a whole spec to start from. */
export type AutocloudTemplate = { id: string; title: string; summary: string; spec: AutocloudSpec };

export type AutocloudCatalog = {
  triggerTypes: AutocloudChoice[];
  githubEvents: AutocloudChoice[];
  ops: AutocloudChoice[];
  harnesses: AutocloudChoice[];
  samples: AutocloudChoice[];
};

/** `cmux autocloud overview --json`, or the CLI's refusal. `available: false` means no automations yet (calm, not a failure). */
export type AutocloudOverview =
  | {
      ok: true;
      available: boolean;
      message?: string;
      platform?: string;
      team?: string;
      automations: AutocloudAutomation[];
      templates: AutocloudTemplate[];
      catalog: AutocloudCatalog;
    }
  | { ok: false; error: { code: string; message: string } };

/** Settings > Automations (`SettingsAutomationsCloud.state`). */
export type AutocloudState = {
  loading: boolean;
  problem: "unavailable" | "failed" | null;
  overview: AutocloudOverview | null;
  /** The last edit's refusal, in the platform's or CLI's words. */
  error: { action: string; code: string; message: string } | null;
};

/** `cmux autocloud preview`: rendered ref and prompt, and each condition against the sample. */
export type AutocloudPreview = {
  ok: true;
  sample: string;
  ref: string;
  prompt: string;
  missing: string[];
  missingText: string | null;
  conditions: Array<{ text: string; holds: boolean; actualText: string }>;
  matches: boolean;
  matchText: string;
};

/** One Automations action; create, update, toggle and remove run only on a click. */
export type AutocloudAction =
  | { action: "refresh" }
  | { action: "preview"; spec: AutocloudSpec; sample?: string }
  | { action: "runs" | "remove"; id: string }
  | { action: "create"; spec: AutocloudSpec }
  | { action: "update"; id: string; spec: AutocloudSpec }
  | { action: "toggle"; id: string; enabled: boolean };

/** The CLI's answer to an action: a preview, a run log, the saved automation (new webhook secret, once), or a refusal. */
export type AutocloudAnswer = {
  ok: boolean;
  error?: { code: string; message: string };
  runs?: AutocloudRun[];
  automation?: AutocloudAutomation;
  secret?: string;
  secretText?: string;
} & Partial<Omit<AutocloudPreview, "ok">>;

/** A catalog server in Settings > Integrations > Connections, from `cmux mcp-servers catalog --json` (cmux-tui cli/mcp_servers.rs `entry_view`); labels are the CLI's. Never a key. */
export type ConnectionEntry = {
  name: string;
  title: string;
  /** One line about what it gives an agent. */
  line: string;
  auth: "dcr" | "client" | "key" | "none";
  rank: number;
  category: string | null;
  docsUrl: string | null;
  available: boolean;
  /** The row's one button: Connect, Connected (with tools), Reconnect, Enable, or why it cannot. */
  state: "connect" | "connected" | "reconnect" | "enable" | "unavailable";
  /** "Connected · 12 tools", "Sign in again", or why unavailable; null for plain Connect. */
  statusLabel: string | null;
  buttonLabel: string | null;
  /** Key-auth server not yet connected: Connect takes one pasted key. */
  keyField: boolean;
  connectionId: string | null;
  owner: "me" | "team" | null;
  ownerLabel: string | null;
  toolCount: number | null;
  toolsLabel: string | null;
  /** When the sign-in lapses (RFC 3339, `connection.expiresAt`); null/absent if unknown. Reconnect is offered a few days before. */
  expiresAt?: string | null;
  /** Provider signs in only back to this Mac (Vercel): the CLI listens on 127.0.0.1 while Connect waits (cmux-tui cli/mcp_loopback.rs). */
  loopback: boolean;
  /** Slack or Google before its client is registered: listed only with labs.connectionsUpcoming on. */
  upcoming: boolean;
};

/** `cmux mcp-servers catalog --json`, or the CLI's refusal. `available: false` means no catalog yet (calm, not a failure). */
export type ConnectionsCatalog =
  | { ok: true; available: boolean; message?: string; connected: number; entries: ConnectionEntry[] }
  | { ok: false; error: { code: string; message: string } };

/** Settings > Integrations > Connections (`SettingsConnections.state`). */
export type ConnectionsState = {
  loading: boolean;
  /** `unavailable`: no bundled cmux CLI; `failed`: catalog unanswered (error in `catalog`). */
  problem: "unavailable" | "failed" | null;
  catalog: ConnectionsCatalog | null;
  /** The last gesture's refusal, in the platform's or CLI's words. */
  error: { action: string; code: string; message: string } | null;
  /** Server whose sign-in page Connect last opened, until it shows connected. */
  pending: string | null;
};

/** One Connections gesture; all but refresh run only on a click. */
export type ConnectionsRun =
  | { action: "refresh" }
  | { action: "connect"; name: string; owner: "me" | "team"; team?: string; key?: string }
  | { action: "reconnect" | "remove" | "enable"; id: string };

/** A coding agent whose settings Settings > Agents > Claude Code & Codex shows. */
export type AgentConfigAgent = "claude" | "codex";

/** A config file the agent reads (`cmux agent-config settings get`): scope (`managed`, `user`, `project`, `local`, `profile:NAME`), whether it exists, key count. */
export type AgentConfigFile = {
  scope: string;
  label: string;
  path: string;
  exists: boolean;
  writable: boolean;
  keys: number;
  error: string | null;
};

/** One effective leaf setting; `display` is short and masked for secrets (`masked`). */
export type AgentConfigEntry = {
  key: string;
  display: string;
  scope: string;
  path: string;
  overridden: { scope: string; display: string }[];
  masked: boolean;
  curated: boolean;
};

/** A setting the card edits: `choice` offers only `choices`; for `text` they are suggestions. `value`/`scope` are null when unset (agent default applies). */
export type AgentConfigCurated = {
  key: string;
  title: string;
  kind: "text" | "choice";
  choices: string[];
  value: string | null;
  scope: string | null;
  writableScopes: string[];
};

/** `cmux --json agent-config settings get --agent A`: the agent's settings as it sees them. */
export type AgentConfigState = {
  agent: AgentConfigAgent;
  files: AgentConfigFile[];
  entries: AgentConfigEntry[];
  curated: AgentConfigCurated[];
  /** Codex's NAME.config.toml files; older cmux omits it for Claude Code. */
  profiles?: { name: string; path: string; keys: number }[];
  notes: string[];
  keysOnDisk: number;
  keysShown: number;
};

/** `set`/`unset` answer: the file written and its backup. */
export type AgentConfigChange = {
  ok: true;
  agent: AgentConfigAgent;
  key: string;
  scope: string;
  path: string;
  backup: string | null;
};

/** One settings call. `get` only reads; `set`, `unset` and `open` (a path from a fresh `get`'s `files`) run only on a click. */
export type AgentConfigRun = {
  verb: "get" | "set" | "unset" | "open";
  agent: AgentConfigAgent;
  key?: string;
  value?: string;
  scope?: string;
  path?: string;
};

/** The host's answer: the state, a change, `{ok}` for open, `{enabled: false}` while `labs.agentCustomization` is off, or the CLI's refusal envelope. */
export type AgentConfigAnswer =
  | AgentConfigState
  | AgentConfigChange
  | { ok: true }
  | { enabled: false }
  | { code: string; message: string };

/** A skill or slash command an agent loads (`cmux agent-config skills list --json`). */
export type AgentSkillRow = {
  agent: "claude" | "codex";
  kind: "skill" | "command";
  scope: "user" | "project" | "plugin" | "system" | "admin";
  /** What the person types after `/` (Claude Code) or `$` (Codex). */
  name: string;
  description: string;
  /** The SKILL.md or command file: what Edit opens. */
  path: string;
  /** `plugin@marketplace` for a plugin's. */
  plugin?: string;
  enabled: boolean;
  /** Claude Code's `skillOverrides` value, if set. */
  override?: string;
  /** The agent's settings file the switch writes; absent: no switch for it. */
  switchFile?: string;
};

/** Settings > Agents > Claude Code & Codex > Skills (`SettingsAgentSkills.state`); Labs `labs.agentCustomization`. */
export type AgentSkillsState =
  | { enabled: false }
  | {
      enabled: true;
      loading: boolean;
      /** `unavailable`: no bundled CLI; `failed`: list unanswered. */
      problem: "unavailable" | "failed" | null;
      skills: AgentSkillRow[];
      /** Files an agent skips, in its own words. */
      problems: Array<{ agent: "claude" | "codex"; path: string; message: string }>;
      /** `files` (cmux read the folders) or `app-server` (Codex's own list). */
      sources: { claude: string; codex: string } | null;
      elapsedMs: number | null;
      /** The CLI's refusal of the last switch ("" if no words); `path` is `new-command` for a refused New Command. */
      refusal: { path: string; message: string } | null;
      /** The command New Command last saved: invocation and file. */
      added?: { agent: "claude" | "codex" | "cmux"; invocation: string; path: string } | null;
    };

/** One Skills gesture; on and off run only on a click. */
export type AgentSkillsRun =
  | { action: "refresh" }
  | { action: "open" | "reveal"; path: string }
  | { action: "on" | "off"; path: string; agent: "claude" | "codex" }
  /** New Command (`cmux agent-config commands add NAME --prompt TEXT --agent A`): a saved prompt in the
   * agent's own folder, or cmux's (`cmux`, in every chat's `/` menu); only on a click. */
  | { action: "add"; agent: "claude" | "codex" | "cmux"; name: string; prompt: string; description?: string };

/** An MCP server Claude Code or Codex starts, from their config files (`cmux agent-config mcp list --json`, cmux-agent-customize `mcp.rs`). Never a secret: env and header values are names only. */
export type AgentMcpServer = {
  agent: "claude" | "codex";
  name: string;
  /** `user`: every folder; `local`: Claude, this folder only; `project`: the folder's file; `plugin`: Codex plugin's. */
  scope: "user" | "local" | "project" | "plugin";
  transport: "stdio" | "http" | "sse";
  command: string | null;
  /** Arguments, a secret-looking flag's value masked. */
  args: string[];
  /** The URL without its password. */
  url: string | null;
  /** Whether the agent starts it (in the shown folder, for Claude's per-folder switches). */
  enabled: boolean;
  /** Claude project servers: approved, or awaiting the person in Claude. */
  approval?: "approved" | "pending";
  env: string[];
  headers: string[];
  file: string;
  plugin?: string;
  /** Another scope's server of the same name runs instead. */
  shadowed: boolean;
  removable: boolean;
};

/** Settings > MCP Servers, Claude Code and Codex (`SettingsAgentMcpServers.state`); `enabled` false while Labs `labs.agentCustomization` is off, with nothing else. */
export type AgentMcpState = {
  enabled: boolean;
  loading?: boolean;
  /** `unavailable`: no bundled cmux CLI; `failed`: list unanswered. */
  problem?: "unavailable" | "failed" | null;
  /** Folder for Claude's per-folder switches and project files. */
  project?: string;
  servers: AgentMcpServer[];
  problems?: { agent: string; why: string }[];
  /** The last edit's refusal, for row `agent:scope:name`. */
  error?: { key: string; why: string } | null;
  /** Last list: click to rows, and the CLI's share (ms). */
  listMs?: number | null;
  cliMs?: number | null;
};

/** One Claude Code / Codex MCP gesture; all but refresh run only on a click. */
export type AgentMcpRun =
  | { action: "refresh" | "pickFolder" }
  | {
      action: "enable" | "disable" | "remove";
      agent: AgentMcpServer["agent"];
      name: string;
      scope: AgentMcpServer["scope"];
    }
  | {
      action: "add";
      agent: AgentMcpServer["agent"];
      name: string;
      scope: "user" | "local" | "project";
      command?: string;
      args?: string[];
      url?: string;
      transport?: "http" | "sse";
      /** `KEY=VALUE` lines. */
      env?: string[];
      headers?: string[];
    };

/** A Claude Code or Codex hook handler (`cmux --json agent-config hooks list`, cmux-agent-customize hooks.rs `HookEntry`). */
export type AgentHookRow = {
  /** Stable across Turn Off / Turn On; the CLI's row handle. */
  id: string;
  agent: "claude" | "codex";
  /** `user` (~/.claude/settings.json, ~/.codex/hooks.json), `user-local`, `user-config`, `project`, `project-local` or `plugin`. */
  scope: string;
  file: string;
  event: string;
  matcher: string | null;
  type: string;
  command: string;
  timeout: number | null;
  enabled: boolean;
  /** `cmux` (read-only), `plugin` (read-only) or `user`. */
  owner: "user" | "cmux" | "plugin";
  read_only: boolean;
  /** Codex: `trusted`, `untrusted`, `modified` or `unsupported` (only trusted hooks run). */
  trust?: string;
  /** Codex: the hooks.state key holding its trust and on/off. */
  state_key?: string;
  plugin?: string;
};

/** One config file the hooks list read. */
export type AgentHookFile = {
  agent: "claude" | "codex";
  scope: string;
  path: string;
  exists: boolean;
  hooks: number;
  error?: string;
  disable_all_hooks?: boolean;
};

/** `cmux --json agent-config hooks list`. */
export type AgentHooksListing = {
  hooks: AgentHookRow[];
  files: AgentHookFile[];
  counts: { claude: number; codex: number };
  codex_hooks_feature: boolean | null;
  disabled_store?: string;
  elapsed_micros: number;
};

/** Settings > Agents > Claude Code & Codex > Hooks (`SettingsAgentHooks.state`); `available` is Labs `labs.agentCustomization`. */
export type AgentHooksState =
  | { available: false }
  | { available: true; listing: AgentHooksListing | null; error: string | null };

/** One Hooks gesture; all but refresh run only on a click. */
export type AgentHooksRun =
  | { action: "refresh" }
  | { action: "enable" | "disable" | "remove"; id: string }
  | {
      action: "add";
      agent: "claude" | "codex";
      event: string;
      command: string;
      matcher?: string;
      timeout?: number;
      scope?: "user" | "user-local";
    };

/** One Agent integrations gesture; each runs only on a click. */
export type IntegrationsRun = { action: "refresh" } | { action: "install" | "repair" | "remove"; id: string };

/** v2 mutation result; `revision` is a decimal string. */
export type MutationResult = { value: { keys: string[] }; revision: string; replayed: boolean };
/** A durable settings history write: carries the daemon's `history_revision` (what settings.restore takes) beside the host's load revision. */
export type HistoryMutationResult = MutationResult & { history_revision?: string };

type Mutation<P> = P & { idempotency_key: string; if_revision?: string };

/** A build on a channel's track (Settings > Updates, Channels). Every text and link is the host's. */
export type ChannelBuild = {
  build: string;
  version: string;
  date: string;
  commit: string | null;
  commit_url: string | null;
  /** GitHub compare from the installed build's commit; null for that build or an unknown commit. */
  compare_url: string | null;
  health: "promoted" | "held" | "pulled" | "pending";
  health_title: string | null;
  pulled_reason: string | null;
  /** This Mac runs it ("You Are Here"). */
  installed: boolean;
  /** This Mac kept a copy for rollback. */
  kept: boolean;
  /** Row offers Switch (`cmux.settings.channels.switch_build`): any build except installed and pulled, on a feed-following app. Absent from older hosts. */
  switch?: boolean;
  /** PRs in this build, from its signed notes; older hosts send at most 8, no titles. */
  prs: { number: number; url: string; title?: string }[];
  /** PR list toggle ("PRs (42)"); null if notes are not loaded, absent from older hosts (row shows bare numbers). */
  prs_label?: string | null;
};

/** One release channel's recent builds, newest first. */
export type ChannelTrack = {
  ring: "stable" | "nightly" | "canary" | "dev";
  title: string;
  followed: boolean;
  release_url: string | null;
  /** The empty track's line; null when it has builds. */
  empty: string | null;
  builds: ChannelBuild[];
};

/** The way back to a slower channel: Go Back into the build this Mac kept (`build`, `action`), or just a line that the running build stays (both null). */
export type ChannelSwitch = {
  ring: ChannelTrack["ring"];
  build: string | null;
  action: string | null;
  detail: string;
};

/**
 * Settings > Updates' other machines, one line each; `updates` is the id each Update button sends (`cmux.settings.channels.update_machine`), null for none. Apps with no button send neither `updates` nor `updateLabel`.
 */
export type ChannelMachines = { title: string; lines: string[]; updates?: (string | null)[]; updateLabel?: string };

/**
 * A running Switch or Go Back (`cmux.settings.channels.switch.changed`): `build` it restarts into (Go Back: the kept build), `label` the host's stage text ("Downloading… 42%"), `fraction` 0..1 while downloading, else null.
 */
export type ChannelsProgress = { build: string; label: string; fraction: number | null };

/** Settings > Updates' Channels card (`cmux.settings.channels.state`). */
export type ChannelsState = {
  title: string;
  installed: string;
  switch: ChannelSwitch | null;
  labels: {
    you_are_here: string;
    following: string;
    kept: string;
    compare: string;
    commit: string;
    release: string;
    /** The rows' Switch button; absent from older hosts. */
    switch?: string;
  };
  tracks: ChannelTrack[];
  /** The local acpmux daemon: its build, and whether it is current or restarting. */
  daemon?: { title: string; value: string } | null;
  /** Machines the app updates that cannot update in place or failed, one line each. */
  machines?: ChannelMachines | null;
  /** The switch running when the card reads; null/absent: none (older hosts). */
  progress?: ChannelsProgress | null;
};

/** Every op the page calls: params and result. */
export type SettingsOps = {
  "cmux.settings.list": [{ section?: string }, ListRow[]];
  "cmux.settings.snapshot": [Record<string, never>, SnapshotResult];
  "cmux.settings.set": [Mutation<{ key: string; value: unknown }>, MutationResult];
  "cmux.settings.reset": [Mutation<{ key: string }>, MutationResult];
  "cmux.settings.reset_all": [Mutation<object>, MutationResult];
  /** The daemon's durable settings history (settings-history-v1), newest first, forwarded by durableHistory.ts; absent from older hosts. */
  "cmux.settings.history": [Record<string, never>, { entries: unknown[] }];
  /** settings.undo as the person: reverts the newest change of any writer. */
  "cmux.settings.undo": [Mutation<object>, HistoryMutationResult];
  /** settings.restore as the person: the file just before the change that produced `revision`. */
  "cmux.settings.restore": [Mutation<{ revision: string }>, HistoryMutationResult];
  /** settings.reset_group as the person: a section or `section.group` to defaults. */
  "cmux.settings.reset_group": [Mutation<{ group: string }>, HistoryMutationResult];
  /** One settings.edit of resets (a card that is not one schema group): one history entry. */
  "cmux.settings.reset_keys": [Mutation<{ keys: string[] }>, HistoryMutationResult];
  /** Native: spaces, machines and browser profiles from the app's live stores. */
  "cmux.settings.host.lists": [Record<string, never>, HostLists];
  /** Native: each channel's recent builds, read on demand (Settings > Updates). */
  "cmux.settings.channels.state": [{ ring?: string }, ChannelsState];
  /** Native: Go Back: restarts once into a kept slower-channel build (person's gesture only). */
  "cmux.settings.channels.go_back": [{ ring: string; build: string }, Record<string, never>];
  "cmux.settings.channels.update_machine": [{ id: string }, Record<string, never>];
  /** Native: a row's Switch: restarts once into that build, downloading first unless kept (person's gesture only). */
  "cmux.settings.channels.switch_build": [{ build: string }, Record<string, never>];
  /** Native: Settings > Mobile's Remove: the phone leaves the account's devices (person's gesture only). */
  "cmux.settings.mobile.remove_phone": [{ id: string }, Record<string, never>];
  /** Native: Settings > Devices' Remove: the device leaves every store that lets it in (the person's gesture only). */
  "cmux.settings.devices.remove": [{ id: string }, { error?: string }];
  /** Native: Settings > Devices' Full access switch on a paired client (person's gesture only). */
  "cmux.settings.devices.full_access": [{ id: string; on: boolean }, { error?: string }];
  /** Native: Settings > Machines' "Dedicated agent machine" switch on a Cloud machine (on: person's gesture only). */
  "cmux.settings.machines.vm_host": [{ id: string; on: boolean }, { error?: string }];
  /** Native: Settings > Devices' consent switch of this joined Mac (Screen sharing, Control, Your other Macs); on: person's gesture only. */
  "cmux.settings.devices.join_consent": [{ surface: JoinConsentSurface; on: boolean }, { error?: string }];
  /** Native: Settings > Mobile's Allow or Open System Settings on one grant the iPhone needs (person's gesture only). */
  "cmux.settings.phone_access.grant": [{ kind: string }, Record<string, never>];
  /** Native: allow iPhone connections again after the owner removed this Mac (person's gesture only). */
  "cmux.settings.mobile.allow_again": [Record<string, never>, Record<string, never>];
  /** Native: Settings > Server's Restart…: opens the host's confirm, never restarts itself (person's gesture only). */
  "cmux.settings.server.restart": [{ kind: string; host?: string | null }, Record<string, never>];
  /** Native: Settings > Server's Pair: opens the pairing card (person's gesture only). */
  "cmux.settings.server.pair": [Record<string, never>, Record<string, never>];
  /** A phone's pairing request: Allow or Don't Allow (person's gesture only). */
  "cmux.settings.mobile.answer_pair": [{ id: string; allow: boolean }, Record<string, never>];
  /** Native: Updates > App Update's buttons (Restart to Update only on the person's click); host lists follow. */
  "cmux.settings.app_update.run": [{ action: AppUpdateAction }, Record<string, never>];
  /** Native: Go Back to Previous Build row, read on demand (null: nothing kept). */
  "cmux.settings.app_update.previous": [Record<string, never>, PreviousBuild | null];
  /** Native: Go Back: restarts once into the kept build via the one rollback path (person's gesture only). */
  "cmux.settings.app_update.rollback": [{ build: string }, Record<string, never>];
  /** Native: Switch to cmux Classic row, read on demand (null: this app did not replace Classic). */
  "cmux.settings.app_update.classic": [Record<string, never>, ClassicSwitch | null];
  /** Native: Switch to Classic: asks in a native dialog, then replaces the app and quits (person's gesture only). */
  "cmux.settings.app_update.switch_classic": [Record<string, never>, { cancelled?: boolean }];
  /** Native: Updates > Web UI's Check Now (updates.web.check); host lists follow. */
  "cmux.settings.web_updates.check": [Record<string, never>, Record<string, never>];
  /** Native: Updates > Web UI's Roll Back (updates.web.rollback), from the next safe point. */
  "cmux.settings.web_updates.rollback": [Record<string, never>, Record<string, never>];
  /** Native: General > Language's Relaunch: relaunches so menus take app.language (person's gesture only). */
  "cmux.settings.language.relaunch": [Record<string, never>, Record<string, never>];
  /** Native: Settings > Menus saves a menu's arrangement; null (Reset) removes it (person's gesture only). */
  "cmux.settings.context_menus.set": [{ menu: string; layout: MenuLayout | null }, Record<string, never>];
  /** Native: Settings > Menus toggles Customize Menu… at the end of every menu. */
  "cmux.settings.context_menus.show_item": [{ show: boolean }, Record<string, never>];
  /** Native: the Accounts part (providers, linked accounts, forms). */
  "cmux.settings.accounts.state": [Record<string, never>, AccountsState];
  /** Native: one Accounts gesture; a failed Keychain save answers its message. */
  "cmux.settings.accounts.run": [AccountsRun, AccountsRunReply];
  /** Native: Settings > Agents: harnesses acpmux knows and the last doctor answers. */
  "cmux.settings.agents.state": [Record<string, never>, AgentsState];
  /** Native: one Agents gesture; a daemon refusal rejects with `cmux.agents.<code>` and its text. */
  "cmux.settings.agents.run": [AgentsRun, unknown];
  /** Native: Settings > Models: the person's and organization's connections (model-connections.md). */
  "cmux.settings.models.state": [Record<string, never>, ModelsState];
  /** Native: one Models gesture; a refusal rejects with the host's text. */
  "cmux.settings.models.run": [ModelsRun, Partial<{ models: string[]; failure: string; verificationFailed: boolean }>];
  /** Native: acpmux's harnesses (Settings > Agents). */
  "cmux.settings.harnesses.state": [Record<string, never>, HarnessesState];
  /** Native: one Harnesses gesture (sign-in terminal tab, or refresh). */
  "cmux.settings.harnesses.run": [HarnessesRun, unknown];
  /** Native: Settings > Accounts > Cloud Environments (CloudDO via the Cloud app server). */
  "cmux.settings.environments.state": [Record<string, never>, CloudEnvironmentsState];
  /** Native: one Cloud Environments gesture; Build and Delete ask natively first; a failure answers `error`. */
  "cmux.settings.environments.run": [CloudEnvironmentsRun, { error?: string | null }];
  /** Native: Settings > Cloud > Environment, the person's vault (`vault-env` on the local daemon). */
  "cmux.settings.vault.state": [Record<string, never>, VaultState];
  /** Native: one vault write (set, policy, rm); a refusal answers `error` and `code`. */
  "cmux.settings.vault.run": [VaultRun, VaultRunReply];
  /** Native: Settings > Cloud > Cloud Environments, one editor request (`CloudEnvironmentCall`). */
  "cmux.settings.cloud_environment": [CloudEnvironmentCall, unknown];
  /** Native: this Mac's tailnet node; null when acpmux has no tailnet or did not take the person's proof. */
  "cmux.settings.tailnet.state": [Record<string, never>, TailnetState | null];
  /** Native, person's click: starts the node; a saved login resumes, else `needs_login`. */
  "cmux.settings.tailnet.start": [Record<string, never>, TailnetState | null];
  /** Native, person's click: fresh sign-in page for a running, signed-out node. */
  "cmux.settings.tailnet.login": [Record<string, never>, TailnetState | null];
  /** Native, person's click: signs the node out and closes its listeners. */
  "cmux.settings.tailnet.logout": [Record<string, never>, TailnetState | null];
  /** Native: joins one Cloud machine with a key supplied via stdin for this gesture only. */
  "cmux.settings.tailnet.joinVM": [
    {
      vm: string;
      key: string;
      oauth?: boolean;
      loginServer?: string;
      hostname?: string;
      tags?: string[];
      ssh?: boolean;
      ephemeral?: boolean;
      servePorts?: string[];
      /** "Allow plain HTTP" ticked for an http:// login server (`--allow-http`). */
      allowHttp?: boolean;
      switch?: boolean;
    },
    TailnetVMReply,
  ];
  /** Native: RFD 0169's one stable node, `cmux vm tailnet connect VM --key-stdin` (Tailscale SSH on,
   * never ephemeral, named `hostname` or YOU-cmux, kept in the person's vault). */
  "cmux.settings.tailnet.connectVM": [
    {
      vm: string;
      key: string;
      oauth?: boolean;
      loginServer?: string;
      hostname?: string;
      tags?: string[];
      allowHttp?: boolean;
      switch?: boolean;
    },
    TailnetVMReply,
  ];
  /** Native, a read: the policy lines for `tag` (default tag:cmux), as `cmux vm tailnet acl` prints them. */
  "cmux.settings.tailnet.acl": [{ tag?: string }, TailnetACLReply];
  /** Native: removes one Cloud machine from the person's tailnet. */
  "cmux.settings.tailnet.leaveVM": [{ vm: string }, TailnetVMReply];
  /** Native: one `cmux customize` verb via the bundled CLI, for the try-on bar. */
  "cmux.settings.customize.run": [{ verb: "status" | "keep" | "revert" }, CustomizeAnswer];
  /** Settings > Team > Compute: team Cloud allotment, usage, and scheduler proposal
   * (`cloud.allotment.get`). Only the mock provider serves it today. */
  /** Settings > Accounts > Billing: the plan and this period's meters,
   * `cmux billing usage --json` passed through. Refused while the switch is off or signed out. */
  "cmux.settings.billing.summary": [Record<string, never>, BillingSummary];
  "cmux.settings.cloud.allotment.get": [Record<string, never>, AllotmentView];
  /** Settings > Team > Compute, an admin's click: scale down, hold, scale up, or Auto
   * (`cloud.allotment.set`); answers the resulting view. */
  "cmux.settings.cloud.allotment.set": [AllotmentSet, AllotmentView];
  /** Settings > Cloud > Default Machine Size: the active team's Cloud plan limits. */
  "cmux.settings.cloud.plan.get": [Record<string, never>, CloudPlanLimits];
  /** Settings > Models > Included models: the backend's inference status (`GET /v1/model-route/inference`,
   * cloud-ts protocol ext/model-route.ts `InferenceStatus`) passed through. Refused where the host has no such
   * part: the section then draws nothing. */
  "cmux.settings.cloud.inference.get": [Record<string, never>, InferenceTiers];
  /** The person's click on that section: agree to or revoke shared-data mode, or (a team admin) allow or forbid
   * it for the team (`PUT /v1/model-route/retention`); answers the status after it. The host runs it only on a
   * click in Settings. */
  "cmux.settings.cloud.inference.set": [{ change: CloudInferenceChange }, InferenceTiers];
  /** Native: this Mac's chat shares (Settings > Privacy and Security > Shared Links). */
  "cmux.settings.shares.list": [Record<string, never>, SharesState];
  /** Native: the share stops and its guests leave at once; a daemon refusal rejects. */
  "cmux.settings.shares.revoke": [{ share_id: string }, unknown];
  /** Native: archived workspaces and links (Settings > Sidebar > Archived Workspaces). */
  "cmux.settings.archived.list": [Record<string, never>, ArchivedState];
  /** Native: open, restore (unarchive) or delete (close) a listed row; `error` is a refusal. */
  "cmux.settings.archived.run": [ArchivedRun, { error?: string }];
  /** Native: the helpers a person opens in a pane (Settings > Extensions > Helper Apps). */
  "cmux.settings.helpers.list": [Record<string, never>, HelperAppsState];
  /** Native: open one in a new tab of the focused pane (`remoteLayer.open {helper}`) or remove an added one; `error` is a refusal. */
  "cmux.settings.helpers.run": [HelperAppsRun, { error?: string; path?: string }];
  /** Native: one `cmux customize library` verb via the bundled CLI (Appearance > Customization
   * Library). Changes run only on the person's click or key. */
  "cmux.settings.customize.library": [LibraryRun, LibraryAnswer];
  /** Native: one `cmux setup` verb via the bundled CLI (Settings > Appearance > Looks): its JSON or
   * error envelope (`code`, `message`, `details`). install, remove, on, off, order run only on the
   * person's click or key. */
  "cmux.settings.looks": [LooksRun, unknown];
  /** Settings > Accounts > Delete Account: deletes the signed-in cmux account (cmux.com's `DELETE /api/account`)
   * after this Mac's own dialog, then signs out. `confirmation` is the word the person typed; the app refuses
   * any other, and any call the person did not approve on the dialog. */
  "cmux.settings.account.delete": [{ confirmation: string }, { deleted: boolean }];
  /** Native: read-only Customize cmux checklist via the bundled CLI (`cmux --json customize checklist
   * --has NAME...`; Settings > General). */
  "cmux.settings.customize.checklist": [
    { has: ChecklistFact[] },
    { checklist?: Checklist; code?: string; message?: string },
  ];
  /** Native: Settings > Keys: this Mac's keys (`cmux keys ls`, never a value) and waiting requests. */
  "cmux.settings.keys.list": [Record<string, never>, KeysState];
  /** Native, person's click: the value goes to `cmux keys put` via stdin only and the waiting
   * `cmux keys request` is answered; a refusal rejects and the request stays. */
  "cmux.settings.keys.answer": [{ request_id: string; value: string }, { stored: boolean; name?: string }];
  /** Native, person's click: the agent's request ends as declined. */
  "cmux.settings.keys.decline": [{ request_id: string }, unknown];
  /** Native, person's click: a local key's value is deleted (record stays, revoked); a provider
   * key is deleted at the provider. */
  "cmux.settings.keys.revoke": [{ id: string }, unknown];
  /** Native: Settings > Agents > Worktree Setup & Settings > Environments: session host's `project.list`,
   * `git.worktree.setup`, (on click) `project.update` field `worktree`, project/GitHub icon lookup,
   * native macOS folder picker, and connected GitHub repositories list. */
  "cmux.settings.worktree.list": [{ limit?: number }, unknown];
  "cmux.settings.worktree.read": [{ path: string }, unknown];
  "cmux.settings.worktree.save": [Mutation<{ path: string; worktree: WorktreeRecipe | null }>, unknown];
  "cmux.settings.worktree.icon": [{ path?: string; repo?: string }, { src?: string; glyph?: string }];
  "cmux.settings.worktree.pick_folder": [Record<string, never>, unknown];
  "cmux.settings.worktree.github_repos": [{ query?: string }, unknown];
  /** Native: Settings > Extensions: daemon `apps.settings.list` and (on click or key)
   * `apps.settings.set {app, values}`. A `null` value resets the setting; the daemon refuses
   * values the manifest disallows (`cmux.apps.settings.invalid`). */
  "cmux.settings.extensions.list": [Record<string, never>, unknown];
  "cmux.settings.extensions.set": [Mutation<{ app: string; values: Record<string, unknown> }>, unknown];
  /** Native: Settings > Devices; rejects `cmux.page.unavailable` when the host has no device hub. */
  "cmux.settings.devices.state": [Record<string, never>, DevicesState];
  /** Native: one Devices gesture; failure answers localized text in `error`. */
  "cmux.settings.devices.run": [DevicesRun, DevicesRunResult];
  /** Native: the coding-agent hooks `cmux agent hook status` reports (Settings > Agents). */
  "cmux.settings.integrations.state": [Record<string, never>, IntegrationsState];
  /** Native: one Agent integrations gesture (`agent hook install|uninstall <id>`, or refresh). */
  "cmux.settings.integrations.run": [IntegrationsRun, unknown];
  /** Native: coding agents and whether their configs hold cmux's MCP server (Settings > Agents). */
  "cmux.settings.agentTools.state": [Record<string, never>, AgentToolsCardState];
  /** Native: Turn On (`agents.cmuxMcp`), Remove an old cmux entry (`cmux setup mcp --remove ID`) or refresh. */
  "cmux.settings.agentTools.run": [AgentToolsCardRun, AgentToolsCardState];
  /** Native: the person's saved MCP servers (Settings > MCP Servers). */
  "cmux.settings.mcp.state": [Record<string, never>, McpServersState];
  /** Native: one MCP Servers gesture (`optchat-chief integrations --json signin|remove`, or refresh). */
  "cmux.settings.mcp.run": [McpServersRun, unknown];
  /** Native: Settings > Integrations hub as shaped by bundled `cmux hub overview --json`. */
  "cmux.settings.hub.state": [Record<string, never>, HubState];
  /** Native: one Integrations gesture (`cmux hub link|remove|rule|pause`, or an approval answered on click). */
  "cmux.settings.hub.run": [HubRun, unknown];
  /** Native: Settings > Developer API tokens, read by bundled `cmux token list --json`. */
  "cmux.settings.tokens.state": [Record<string, never>, DeveloperTokensState];
  /** Native: one Developer gesture (`cmux token create|revoke|github allow|github remove`); `create` answers the token once. */
  "cmux.settings.tokens.run": [DeveloperTokensRun, { ok?: boolean; created?: CreatedToken }];
  "cmux.settings.autocloud.state": [Record<string, never>, AutocloudState];
  "cmux.settings.autocloud.run": [AutocloudAction, AutocloudAnswer];
  /** Native: Settings > Integrations > Connections: hosted MCP catalog from `cmux mcp-servers catalog --json`. */
  "cmux.settings.connections.state": [Record<string, never>, ConnectionsState];
  /** Native: one Connections gesture (`cmux mcp-servers connect|reconnect|remove|enable`, or refresh). */
  "cmux.settings.connections.run": [ConnectionsRun, unknown];
  /** Native: Settings > Agents > Claude Code & Codex: one `cmux --json agent-config settings` verb
   * via the bundled CLI; `{enabled: false}` while labs.agentCustomization is off. */
  "cmux.settings.agentConfig": [AgentConfigRun, AgentConfigAnswer];
  /** Native: Claude Code and Codex skills and slash commands (Settings > Agents, `labs.agentCustomization`). */
  "cmux.settings.agentSkills.state": [Record<string, never>, AgentSkillsState];
  /** Native: one Skills gesture (`cmux agent-config skills on|off FILE`, open, reveal, or refresh). */
  "cmux.settings.agentSkills.run": [AgentSkillsRun, AgentSkillsState];
  /** Native: MCP servers Claude Code and Codex start, from their own files (`labs.agentCustomization`). */
  "cmux.settings.agentMcp.state": [Record<string, never>, AgentMcpState];
  /** Native: one Claude Code / Codex MCP gesture (`cmux agent-config mcp enable|disable|remove|add`, folder pick or refresh). */
  "cmux.settings.agentMcp.run": [AgentMcpRun, unknown];
  /** Native: every Claude Code and Codex hook (`labs.agentCustomization`; `cmux agent-config hooks list`). */
  "cmux.settings.agentHooks.state": [Record<string, never>, AgentHooksState];
  /** Native: one Hooks gesture (`cmux agent-config hooks enable|disable|remove|add`, or refresh); returns the new state. */
  "cmux.settings.agentHooks.run": [AgentHooksRun, AgentHooksState];
  /** Native: set the theme of one level of the active window; `spec` null uses the Ghostty config. */
  "cmux.settings.theme.set": [{ level: string; spec: string | null }, unknown];
  /** Native: colors of every published theme, for the preview and picker swatches. */
  "cmux.settings.theme.colors": [Record<string, never>, { themes: GhosttyTheme[] }];
  /** Native: write `base` plus its saved edits as Ghostty theme file `name` (person only). */
  "cmux.settings.theme.save": [{ name: string; base: string; replace: boolean }, { name?: string }];
  /** Native: copy a picked theme file into the Ghostty themes; `token` retries a name in use. */
  "cmux.settings.theme.import": [{ token?: string; replace?: boolean }, { name?: string }];
  /** Let Themes Set Colors: the host comments out `theme_overrides` lines and reloads the config. */
  "cmux.settings.theme.overrides.release": [Record<string, never>, { files: number }];
  /** Native: open the first `theme_overrides` line's file in cmux's editor, at that line. */
  "cmux.settings.theme.overrides.open": [Record<string, never>, unknown];
  /** Native, person only: open the active theme file (`appearance.themeFile`) in the default editor;
   * with none, bundled `cmux theme export --save my-look --use` makes one from the current look. */
  "cmux.settings.theme.file.open": [Record<string, never>, unknown];
  /** Native: whether typed text is a theme spec Ghostty accepts (a pair, a path). */
  "cmux.settings.theme.accepts": [{ text: string }, { accepts: boolean }];
  /** Native: cmux picker chooses folders for a folder list row; the host writes them. */
  "cmux.settings.folders.add": [{ key: string }, { added: string[] }];
  /** cmux image picker; the host copies it to the backgrounds folder and sets it. */
  "cmux.settings.backdrop.choose_image": [Record<string, never>, { id: string | null }];
  /** Native: download an https image or movie and set it like a picked file; errors carry the
   * cmux.settings.backdrop.* refusal codes. */
  "cmux.settings.backdrop.image.link": [{ url: string }, { id: string }];
  /** Native: delete one of the person's own background images; the bytes the rest take. */
  "cmux.settings.backdrop.image.remove": [{ id: string }, { bytes: number }];
  /** Native: show one of the person's images, or the backgrounds folder, in Finder. */
  "cmux.settings.backdrop.image.reveal": [{ id?: string }, Record<string, never>];
  /** Native: bytes the person's background images take. */
  "cmux.settings.backdrop.image.usage": [Record<string, never>, { bytes: number; folder?: string }];
  "cmux.settings.backdrop.image.folder": [Record<string, never>, { id: string | null }];
  /** Native: the moving wallpaper that is the macOS screen saver; id null if not an aerial,
   * `pending` until macOS downloads it. Writes nothing. */
  "cmux.settings.backdrop.image.screen_saver": [Record<string, never>, { id: string | null; pending: boolean }];
  /** Native: opens System Settings' Wallpaper pane, where macOS downloads wallpapers. */
  "cmux.settings.backdrop.wallpaper_settings": [Record<string, never>, Record<string, never>];
  /** Native: a workspace's own background (cx-t2x.5); `value` null follows appearance.background. */
  "cmux.settings.backdrop.workspace": [{ workspace: string }, WorkspaceBackground];
  /** Native: save a workspace's own background; null follows appearance.background. */
  "cmux.settings.backdrop.workspace.set": [
    { workspace: string; value?: string | null; opacity?: number | null },
    unknown,
  ];
  /** Native: show `value` in that workspace's windows unsaved; `end` drops the preview. */
  "cmux.settings.backdrop.workspace.preview": [
    { workspace: string; value?: string | null; opacity?: number | null; end?: boolean },
    unknown,
  ];
  /** Browse More Art: public-domain works in open museum collections matching `query`. */
  "cmux.settings.art.search": [{ query: string }, { results: MuseumArtResult[] }];
  /** Downloads work `key` into the backgrounds folder and sets it as background. */
  "cmux.settings.art.use": [{ key: string }, { id: string }];
  /** Native: buttons at the end of a section (registry titles, localized by the app). */
  "cmux.settings.section.actions": [{ section: string }, Array<{ id: string; title: string; enabled: boolean }>];
  /** Native: show the settings file in Finder. */
  "cmux.settings.file.reveal": [Record<string, never>, unknown];
  /** Native: show `value` live during a gesture; never written. `also` previews more keys
   * as one preview (whole-app theme preview). */
  "cmux.settings.preview": [
    { key: string; value: unknown; also?: readonly { key: string; value: unknown }[] },
    unknown,
  ];
  /** Native: drop the live preview of `key`. */
  "cmux.settings.preview.end": [{ key: string }, unknown];
  /** Native: play a notification sound. */
  "cmux.settings.sound.play": [{ name: string }, unknown];
  /** Custom Sound…: host's open panel; the picked file is copied into cmux's sounds folder and
   * set as `key`. `name` is null if the person left the panel. */
  "cmux.settings.sound.import": [{ key: string }, { name: string | null }];
  /** Native: a catalog action, run with origin user (react-pages.md 1.3). */
  "cmux.app.action.run": [{ action: string; args?: Record<string, unknown>; target?: string }, unknown];
  /** Native: write text to the pasteboard (react-pages.md 1.3). */
  "cmux.app.clipboard.write": [{ text: string }, unknown];
};

export type SettingsOpName = keyof SettingsOps;

/** Streams the page subscribes to. */
export type SettingsStreams = {
  "cmux.settings.changed": { revision: number; keys: string[]; origin?: string };
  /** The Accounts part changed (event carries the new state). */
  "cmux.settings.accounts.changed": AccountsState;
  /** Settings > Agents changed (event carries the new state); host watches acpmux only
   * while a page subscribes. */
  "cmux.settings.agents.changed": AgentsState;
  /** The Harnesses part changed (event carries the new state). */
  "cmux.settings.harnesses.changed": HarnessesState;
  /** A helper's badge changed: the helpers' counts by path (the Helper Apps card reads its list again). */
  "cmux.settings.helpers.changed": Record<string, number>;
  /** The Devices part changed (event carries the new state). */
  "cmux.settings.devices.changed": DevicesState;
  /** Settings > Models changed (connection, order, ChatGPT sign-in finishing). */
  "cmux.settings.models.changed": ModelsState;
  /** A key request arrived or ended (page re-reads `cmux.settings.keys.list`). */
  "cmux.settings.keys.changed": { revision: number };
  /** An extension was installed, removed, hidden or reloaded after a save: page re-reads
   * `cmux.settings.extensions.list` (no values in the event). */
  "cmux.settings.extensions.changed": null;
  /** The host lists changed (event carries the new lists). */
  "cmux.settings.host.changed": HostLists;
  /** Settings > Updates' other-machines row changed (new value; null: none to list). */
  "cmux.settings.channels.machines.changed": ChannelsState["machines"];
  /** A Switch or Go Back reached its next stage (null: none runs, ended or refused). */
  "cmux.settings.channels.switch.changed": ChannelsProgress | null;
  /** The page bridge's link to the daemon (one stream for every page). */
  "cmux.page.connection": { connected: boolean };
  /** Commands from the app's key dispatcher (page handles no Cmd or Ctrl chords). */
  "cmux.page.command": { command: "find" | "focusSearch" | "back" | "forward" | "reset" };
};

/**
 * Page client (react-pages.md 1.1, `webviews/src/pages/shared/pageClient.ts`): a call rejects
 * with `code`, `message` and optional `details` (the protocol's ProtocolError). Any object of
 * this shape works, so the page needn't import the adapter.
 */
export interface SettingsClient {
  call<R>(op: string, params: unknown, opts?: { signal?: AbortSignal }): Promise<R>;
  subscribe<E>(stream: string, onEvent: (data: E, seq: number) => void): Promise<() => void>;
}

export type WireError = { code: string; message: string; details?: Record<string, unknown> };

/** Codes the page acts on, namespace stripped (`cmux.settings.managed` -> `managed`). */
export type ErrorCode =
  | "managed"
  | "invalid"
  | "removed"
  | "agent_refused"
  | "revision_conflict"
  | "idempotency_conflict"
  | "unavailable"
  | string;

const unavailableCodes = new Set(["cmux.protocol.closed", "cmux.page.unavailable", "cmux.protocol.auth_refused"]);

/** Host-worded refusals: the updater's (Go Back, Switch, Update) and person-only actions' (RefusalStrings). Other failures show the plain sentence. */
export const SETTINGS_SENTENCES = {
  "cmux.page.refused": OWNER_SENTENCE,
  "cmux.app.user_only": OWNER_SENTENCE,
  // Pasted key refused by the provider (acpmux `connections/key.check`).
  "cmux.models.key_rejected": OWNER_SENTENCE,
} as const;

/** Rejected call's error as a plain record; `message` is for logs, the page shows `userMessage(error)`. */
export function wireError(error: unknown): WireError {
  if (typeof error === "object" && error !== null && typeof (error as WireError).code === "string") {
    const { code, message, details } = error as WireError;
    return { code, message: typeof message === "string" ? message : code, details };
  }
  return { code: "cmux.page.unavailable", message: String(error) };
}

/** Strips namespace; transport loss -> `unavailable`. */
export function errorCode(error: WireError): ErrorCode {
  if (unavailableCodes.has(error.code)) return "unavailable";
  if (error.code === "cmux.revision.conflict") return "revision_conflict";
  if (error.code === "cmux.idempotency.conflict") return "idempotency_conflict";
  const dot = error.code.lastIndexOf(".");
  return dot === -1 ? error.code : error.code.slice(dot + 1);
}

/** Only catalog actions Settings may run via `cmux.app.action.run`; the page bridge and mock refuse all others. */
export const settingsPageActions = [
  "palette.openCmuxSettingsFile",
  "palette.openGhosttySettings",
  "openSettings",
  "browserProfile.new",
  "server.addServer",
  "device.add",
  "remote.newGroup",
  "browserProfile.rename",
  "browserProfile.setColor",
  "browserProfile.clearColor",
  "browserProfile.setIcon",
  "browserProfile.clearIcon",
  "browserProfile.manageExtensions",
  "browserProfile.delete",
  "browserProfile.clearBrowsingData",
  "reloadConfiguration",
  "palette.computerUse.setup",
  "palette.computerUse.restart",
  "palette.computerUse.accessibility",
  "palette.computerUse.screenRecording",
  // Settings > Computer Use > Saved Approvals: forget or change an app's answer (args `{app_id}`, `{app_id, decision}`), run via the worker's approvals control message.
  "computerUse.approval.forget",
  "computerUse.approval.set",
  // Settings > iPhone Use > Saved iPhone Approvals: forget a phone's answer (args `{phone}`).
  "phone.approval.forget",
  // Settings > iPhone Use: Allow Bluetooth asks for the one Bluetooth permission (args `{}`).
  "phone.allowBluetooth",
  // Settings > iPhone Use > Cable: Allow Camera or Open Camera Settings for the live screen (args `{}`; the person's own click).
  "phone.allowCamera",
  "import.card",
  "importFromBrowser",
  // Settings > Mobile Sign In, from the iPhone card (msg 3790).
  "palette.auth.signIn",
  // Settings > Accounts > Billing: Manage Billing (portal) and Choose Plan / Upgrade (checkout).
  "billing.openPortal",
  "palette.pro.upgrade",
  // A search no setting matches: opens the Customize chat with the words.
  "customize.open",
] as const;

export type SettingsPageAction = (typeof settingsPageActions)[number];

/** v2 revisions: decimal strings in mutation results, numbers in reads. */
export function revisionNumber(value: unknown): number {
  const number = typeof value === "string" ? Number(value) : typeof value === "number" ? value : Number.NaN;
  return Number.isFinite(number) ? number : 0;
}

/** Fresh key per user write; the v2 owner replays retried keys. */
export function newIdempotencyKey(): string {
  return `settings-page-${crypto.randomUUID()}`;
}
