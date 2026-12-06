// Onboarding tool window's page protocol (cmux-page://cmux.onboarding/). The window is native
// (OnboardingWindowController: placement, glass backdrop, close button); all content is this page.
// The host (CmuxNextOnboarding/Page/OnboardingPageProvider.swift) answers `state`, pushes `changed`
// with the whole state after every model change, and runs gestures on OnboardingModel. Page text
// lives in Localizable.xcstrings here; the host sends values, never sentences.
import type { AccountFamily, AccountRowWire, AccountRunParams, AccountRunReply } from "../shared/signIn/accountSignIn";

/** The one tool a window shows; fixed per window. */
export type OnboardingStep = "agents" | "importData" | "computerUse";

/** The footer's filled button label (OnboardingModel.primaryTitle). */
export type PrimaryAction = "continue" | "done" | "detecting" | "findBrowsers" | "import" | "beginImporting";

export interface OnboardingFooter {
  primary: PrimaryAction;
  /** False while browser detection runs (button stays, disabled). */
  primaryEnabled: boolean;
  /** Skip, or Skip Importing on the Keychain explainer. */
  skip: "skip" | "skipImporting";
  /** Back shows over the import explainers (progress bar up). */
  showsBack: boolean;
  backEnabled: boolean;
  /** Bar over the import explainers (0.5 access, 0.75 Keychain); null elsewhere. */
  progress: number | null;
}

/** A host-drawn `data:` PNG. `template`: single-color mark tinted with the text color (agent marks,
 * SF Symbols); else drawn as is (app icons, profile pictures). */
export interface HostImage {
  src: string;
  template: boolean;
}

// MARK: Agents

export type AgentAuth = "signedIn" | "signedOut" | "expired" | "unknown";

/** Install offer for an agent CLI missing from this Mac that cmux can install (Claude Code, Codex); absent if installed. */
export interface AgentInstall {
  state: "idle" | "installing" | "failed" | "installed";
  /** While installing: acpmux's current step (`download`, `verify`, ...). */
  step?: string | null;
  /** When failed: acpmux's own text. */
  message?: string | null;
  /** Vendor install page, for failures or manual install. */
  vendorURL?: string | null;
}

export interface AgentRow {
  id: string;
  name: string;
  auth: AgentAuth;
  /** Sign In shows for every agent not known to be signed in. */
  offersSignIn: boolean;
  icon: HostImage | null;
  install?: AgentInstall;
}

export interface AgentsState {
  rows: AgentRow[];
  /** First read answered (an empty list then means no agents found). */
  loaded: boolean;
  /** Agent whose Sign In ran last; its terminal tab hosts the login. */
  signingIn: string | null;
  signInFailed: boolean;
}

// MARK: Import from Browser

export type ImportDataKind =
  | "bookmarks"
  | "history"
  | "openTabs"
  | "extensions"
  | "cookies"
  | "searchEngines"
  | "passwords";

export interface ImportCounts {
  bookmarks: number;
  history: number;
  openTabs: number;
  /** Extensions read (store ones open their page in the profile, unpacked ones are copied); older hosts omit it. */
  extensions?: number;
  cookies: number;
  passwords: number;
  searchEngines: number;
}

/** A profile row's state in the current or last import (ImportStepModel.RowState). */
export type ImportRowState =
  | { kind: "idle" }
  | { kind: "waiting" }
  | { kind: "importing"; dataKind: ImportDataKind | null; counts: ImportCounts }
  | { kind: "done"; counts: ImportCounts }
  | { kind: "failed"; reason: string };

export type ImportRow =
  | {
      kind: "profile";
      /** BrowserSourceProfile.id */
      id: string;
      browserName: string;
      /** The profile's name under the browser's; null for Safari and one-profile browsers. */
      profileName: string | null;
      icon: HostImage | null;
      avatar: HostImage | null;
      /** macOS blocks it until Full Disk Access: show Open System Settings, not a checkbox. */
      needsFullDiskAccess: boolean;
      checked: boolean;
      state: ImportRowState;
      /** Target cmux profile; null creates its own matching profile. */
      target: string | null;
    }
  | {
      kind: "awaiting";
      /** ImportBrowser raw value: the `import.askAccess` argument. */
      browser: string;
      browserName: string;
      icon: HostImage | null;
    };

export type ImportPhase =
  | "idle"
  | "detecting"
  | "ready"
  | "explainingAccess"
  | "confirmingPasswords"
  | "importing"
  | "finished"
  | "cancelled"
  | "failed";

export interface ImportSummaryState {
  counts: ImportCounts;
  /** Passwords not imported, excluding conflicts, summed over batches. */
  passwordsSkipped: number;
  /** Already saved with a different password: the saved one was kept. */
  passwordsConflicts: number;
  /** A batch could not read its passwords. */
  passwordsNotRead: boolean;
  /** Some profiles failed (the rest imported). */
  someFailed: boolean;
}

export interface ImportState {
  phase: ImportPhase;
  /** The failure's text when `phase` is `failed`. */
  failure: string | null;
  /** Profiles, then browsers awaiting a folder grant, in detection order (Edge first). */
  rows: ImportRow[];
  /** Checkboxes, target menus and Keep in Sync accept clicks. */
  editable: boolean;
  /** cmux profiles a row can target; empty hides the menus. */
  targetChoices: { id: string; name: string }[];
  /** Caller fixed the target (cookie card): no row menus. */
  targetFixed: boolean;
  kindChoices: ImportDataKind[];
  kinds: ImportDataKind[];
  keepsHistoryInSync: boolean;
  offersPasswordCSV: boolean;
  summary: ImportSummaryState | null;
  /** The folder grant explainer, while it shows. */
  access: {
    browserName: string;
    /** `~/Library/Application Support/Google/Chrome` */
    folder: string;
    requesting: boolean;
    notGranted: boolean;
  } | null;
  /** The Keychain explainer, while it shows. */
  consent: {
    /** "Microsoft Edge Safe Storage", one per browser, in list order. */
    keychainItems: string[];
    includesFirefox: boolean;
    authorizing: boolean;
    denied: boolean;
  } | null;
}

// MARK: Computer Use

export type ComputerUsePane = "accessibility" | "screenRecording";

export interface ComputerUseRow {
  pane: ComputerUsePane;
  /** Trailing control: Done with check, Allow (filled if `allowPrimary`), or nothing. */
  control: "done" | "allow" | "allowPrimary" | "hidden";
  icon: HostImage | null;
}

export interface ComputerUseState {
  /** Helper app icon (cmux's own until the helper is found on disk). */
  helperIcon: HostImage | null;
  rows: ComputerUseRow[];
  allGranted: boolean;
  /** Footer line on why Allow cannot help, if so. */
  note: "helperFailed" | "helperVersionMismatch" | "unavailable" | "off" | null;
  /** Restart shows (the helper did not answer). */
  showsRestart: boolean;
  /** A grant landed or the drag panel's back button closed it: count increments, page refocuses its primary control. */
  comebacks: number;
  /** Allow turned on the last grant: done view, window auto-closes. A window opened with all grants on keeps rows and the ready line. */
  finished: boolean;
  /** Screen Recording turned on after Allow here: Screenshots row says macOS asks once more (private window picker "bypass" alert) on first capture. */
  confirmsCapture: boolean;
}

// MARK: Sign-in (logins done right)

/** A provider's standing as the daemon decides it: the page never re-derives installed/ready, only overlays its own moments (installing from `agents`, sign-in progress from shared/signIn/useAccountSignIn.ts). */
export interface SignInReadinessProvider {
  family: AccountFamily;
  state: "notInstalled" | "signInRequired" | "ready";
  /** Ready: the signed-in account. */
  account?: string;
  /** Account label, when the daemon has one. */
  label?: string;
}

export interface SignInReadiness {
  providers: SignInReadinessProvider[];
}

// MARK: The page

export interface OnboardingState {
  step: OnboardingStep;
  footer: OnboardingFooter;
  agents: AgentsState | null;
  importer: ImportState | null;
  computerUse: ComputerUseState | null;
  /** In-place sign-in accounts, same rows Settings reads (`accounts.signInAccounts`); absent from older hosts. */
  signInAccounts?: AccountRowWire[] | null;
  /** Each provider's readiness (GitHub, ChatGPT, Claude); absent from older hosts, then the agents step is unchanged. */
  signInReadiness?: SignInReadiness | null;
}

/** Ops the page calls: [params, result]. Every gesture answers `{}`; the change returns on `cmux.onboarding.changed`. */
export interface OnboardingOps {
  "cmux.onboarding.state": [Record<string, never>, OnboardingState];
  /** Page gained focus (back from Sign In): host rechecks sign-ins. A read, so no click or key needed (the page engine keys its own child window, not the onboarding window). */
  "cmux.onboarding.focused": [Record<string, never>, unknown];
  /** Footer's filled button, or Return (cmux Tools: Turn On, then Done). */
  "cmux.onboarding.next": [Record<string, never>, unknown];
  /** Skip / Skip Importing / Not Now, or Escape (cmux Tools' Not Now answers no). */
  "cmux.onboarding.skip": [Record<string, never>, unknown];
  "cmux.onboarding.back": [Record<string, never>, unknown];
  "cmux.onboarding.agents.signIn": [{ id: string }, unknown];
  "cmux.onboarding.agents.install": [{ id: string }, unknown];
  /** One in-place sign-in gesture: same actions (ACCOUNT_ACTIONS) and replies as `cmux.settings.accounts.run`; unlike other gestures, answers with the daemon's reply. */
  "cmux.onboarding.accounts.run": [AccountRunParams, AccountRunReply];
  "cmux.onboarding.import.toggleProfile": [{ id: string }, unknown];
  "cmux.onboarding.import.toggleKind": [{ kind: ImportDataKind }, unknown];
  "cmux.onboarding.import.toggleKeepInSync": [Record<string, never>, unknown];
  /** `target` null: the row's own new matching profile. */
  "cmux.onboarding.import.setTarget": [{ id: string; target: string | null }, unknown];
  "cmux.onboarding.import.askAccess": [{ browser: string }, unknown];
  "cmux.onboarding.import.openFullDiskAccess": [Record<string, never>, unknown];
  "cmux.onboarding.import.fromFiles": [Record<string, never>, unknown];
  "cmux.onboarding.import.passwordsCSV": [Record<string, never>, unknown];
  "cmux.onboarding.import.skipPasswords": [Record<string, never>, unknown];
  "cmux.onboarding.computerUse.allow": [{ pane: ComputerUsePane }, unknown];
  "cmux.onboarding.computerUse.restart": [Record<string, never>, unknown];
}

export interface OnboardingEvents {
  "cmux.onboarding.changed": OnboardingState;
}

export const OPS = {
  state: "cmux.onboarding.state",
  focused: "cmux.onboarding.focused",
  next: "cmux.onboarding.next",
  skip: "cmux.onboarding.skip",
  back: "cmux.onboarding.back",
  signIn: "cmux.onboarding.agents.signIn",
  install: "cmux.onboarding.agents.install",
  accountsRun: "cmux.onboarding.accounts.run",
  toggleProfile: "cmux.onboarding.import.toggleProfile",
  toggleKind: "cmux.onboarding.import.toggleKind",
  toggleKeepInSync: "cmux.onboarding.import.toggleKeepInSync",
  setTarget: "cmux.onboarding.import.setTarget",
  askAccess: "cmux.onboarding.import.askAccess",
  openFullDiskAccess: "cmux.onboarding.import.openFullDiskAccess",
  fromFiles: "cmux.onboarding.import.fromFiles",
  passwordsCSV: "cmux.onboarding.import.passwordsCSV",
  skipPasswords: "cmux.onboarding.import.skipPasswords",
  allow: "cmux.onboarding.computerUse.allow",
  restart: "cmux.onboarding.computerUse.restart",
  changed: "cmux.onboarding.changed",
} as const satisfies Record<string, keyof OnboardingOps | keyof OnboardingEvents>;
