// The onboarding page's words and keys, as pure functions over the host's state (ops.ts) and the
// page's string table, so tests read them without rendering. Every sentence is a catalog string
// (Localizable.xcstrings, the Swift steps' keys and translations); the host sends values only.
import type { Strings } from "../shared/i18n";
import type {
  AgentAuth,
  AgentRow,
  ComputerUseState,
  ImportCounts,
  ImportDataKind,
  ImportRow,
  ImportState,
  ImportSummaryState,
  OnboardingFooter,
  OnboardingState,
  OnboardingStep,
  PrimaryAction,
} from "./ops";
import { intl } from "../../ui/intl";

const KIND_KEYS: Record<ImportDataKind, string> = {
  bookmarks: "onboarding.kind.bookmarks",
  history: "onboarding.kind.history",
  openTabs: "onboarding.kind.openTabs",
  extensions: "onboarding.kind.extensions",
  cookies: "onboarding.kind.signIns",
  searchEngines: "onboarding.kind.searchEngine",
  passwords: "onboarding.kind.passwords",
};

/** A kind's checkbox label (Sign-ins for cookies). */
export function kindLabel(strings: Strings, kind: ImportDataKind): string {
  return strings.t(KIND_KEYS[kind]);
}

/** A count in the page's language ("8,311"). */
export function formatCount(strings: Strings, value: number): string {
  try {
    return intl.NumberFormat(strings.language).format(value);
  } catch {
    return intl.NumberFormat("en").format(value);
  }
}

const CONJUNCTION_LIST_OPTS: Intl.ListFormatOptions = { type: "conjunction" };

export function listOf(names: string[], language: string): string {
  try {
    return intl.ListFormat(language, CONJUNCTION_LIST_OPTS).format(names);
  } catch {
    return intl.ListFormat("en", CONJUNCTION_LIST_OPTS).format(names);
  }
}

/** The counted kinds, in the order the line names them; the search engine follows without a count. */
const COUNTED: readonly (keyof ImportCounts & ImportDataKind)[] = [
  "bookmarks",
  "history",
  "openTabs",
  "extensions",
  "cookies",
  "passwords",
];

/** "Bookmarks 204 · History 8,311 · Search Engine": what came over, empty when nothing did. */
export function countsLine(strings: Strings, counts: ImportCounts | null | undefined): string {
  if (counts == null) return "";
  const parts: string[] = [];
  for (let i = 0; i < COUNTED.length; i += 1) {
    const kind = COUNTED[i]!;
    const count = counts[kind] ?? 0;
    if (count > 0) parts.push(`${kindLabel(strings, kind)} ${formatCount(strings, count)}`);
  }
  // One default engine per profile: its name alone says it came over.
  if ((counts.searchEngines ?? 0) > 0) parts.push(kindLabel(strings, "searchEngines"));
  return parts.join(" · ");
}

/** The checked browsers in list order, each with how many of its profiles are checked. */
export function checkedBrowsers(importer: {
  rows: readonly { kind: string; browserName: string; checked?: boolean; needsFullDiskAccess?: boolean }[];
}): { name: string; count: number }[] {
  const browsers = new Map<string, { name: string; count: number }>();
  const out: { name: string; count: number }[] = [];
  const rows = importer.rows;
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    if (row.kind !== "profile" || !row.checked || row.needsFullDiskAccess) continue;
    const browser = browsers.get(row.browserName);
    if (browser) {
      browser.count += 1;
    } else {
      const entry = { name: row.browserName, count: 1 };
      browsers.set(row.browserName, entry);
      out.push(entry);
    }
  }
  return out;
}

export function importProfileLabel(row: { browserName: string; profileName?: string | null }): string {
  return row.profileName ? `${row.browserName} · ${row.profileName}` : row.browserName;
}

export function browserWithProfiles(strings: Strings, browser: string, count: number): string {
  return count > 1
    ? strings.format("onboarding.import.browserWithProfiles", browser, formatCount(strings, count))
    : browser;
}

/** Quotation marks per language (CLDR's quotationStart and quotationEnd, as Foundation's Locale). */
const QUOTES: Record<string, readonly [string, string]> = {
  ar: ["”", "“"],
  bs: ["„", "“"],
  de: ["„", "“"],
  es: ["«", "»"],
  fr: ["«", "»"],
  it: ["«", "»"],
  ja: ["「", "」"],
  nb: ["«", "»"],
  pl: ["„", "”"],
  ru: ["«", "»"],
  uk: ["«", "»"],
  "zh-Hant": ["「", "」"],
};

const DEFAULT_QUOTES: readonly [string, string] = ["“", "”"];

export function quotationMarks(language: string): readonly [string, string] {
  const direct = QUOTES[language];
  if (direct !== undefined) return direct;
  const dash = language.indexOf("-");
  const base = dash < 0 ? language : language.slice(0, dash);
  return QUOTES[base] ?? DEFAULT_QUOTES;
}

/** “Microsoft Edge Safe Storage” and “Google Chrome Safe Storage”, in the language's quotation
 * marks and list style. */
export function quotedList(items: readonly string[], language: string): string {
  const [open, close] = quotationMarks(language);
  const quoted: string[] = [];
  for (let i = 0; i < items.length; i += 1) quoted.push(`${open}${items[i]!}${close}`);
  try {
    return intl.ListFormat(language, CONJUNCTION_LIST_OPTS).format(quoted);
  } catch {
    return intl.ListFormat("en", CONJUNCTION_LIST_OPTS).format(quoted);
  }
}

/** The Keychain explainer's one line: the items macOS asks about; Firefox alone asks for none. */
export function keychainLine(strings: Strings, keychainItems: readonly string[], includesFirefox: boolean): string {
  if (keychainItems.length === 0) return strings.t("onboarding.passwords.firefoxOnly");
  const line = strings.format("onboarding.unlock.line", quotedList(keychainItems, strings.language));
  return includesFirefox ? `${line} ${strings.t("onboarding.passwords.firefoxPrimary")}` : line;
}

const PRIMARY_KEYS: Record<PrimaryAction, string> = {
  continue: "onboarding.button.continue",
  done: "onboarding.button.done",
  detecting: "onboarding.import.detecting",
  findBrowsers: "onboarding.import.findBrowsers",
  import: "onboarding.button.import",
  beginImporting: "onboarding.button.beginImporting",
};

/** The footer's filled button. */
export function primaryLabel(strings: Strings, primary: PrimaryAction): string {
  return strings.t(PRIMARY_KEYS[primary] ?? PRIMARY_KEYS.continue);
}

const IMPORT_PRIMARY_ACTIONS: readonly PrimaryAction[] = [
  "findBrowsers",
  "detecting",
  "import",
  "beginImporting",
  "continue",
  "done",
];

/** The labels the filled button can take on a step, so its width is the widest one's and never
 * moves as the label changes (Agents only says Continue; Import walks through the rest). */
export function primaryLabels(strings: Strings, step: OnboardingStep): string[] {
  if (step !== "importData") return [strings.t(PRIMARY_KEYS.continue)];
  const out: string[] = [];
  for (let i = 0; i < IMPORT_PRIMARY_ACTIONS.length; i += 1) {
    out.push(strings.t(PRIMARY_KEYS[IMPORT_PRIMARY_ACTIONS[i]!]));
  }
  return out;
}

export function skipLabel(strings: Strings, skip: OnboardingFooter["skip"]): string {
  return strings.t(skip === "skipImporting" ? "onboarding.button.skipImporting" : "onboarding.button.skip");
}

/** Skip's labels on a step: Import also says Skip Importing over the Keychain explainer. */
export function skipLabels(strings: Strings, step: OnboardingStep): string[] {
  return step === "importData"
    ? [strings.t("onboarding.button.skip"), strings.t("onboarding.button.skipImporting")]
    : [strings.t("onboarding.button.skip")];
}

const AUTH_KEYS: Record<AgentAuth, string> = {
  signedIn: "onboarding.agents.auth.signedIn",
  signedOut: "onboarding.agents.auth.signedOut",
  expired: "onboarding.agents.auth.expired",
  unknown: "onboarding.agents.auth.unknown",
};

/** The line under an agent's name: its install while one runs or failed, else its sign-in. */
export function agentDetail(strings: Strings, row: AgentRow): string {
  const install = row.install;
  if (install != null && install.state !== "installed") {
    if (install.state === "installing") {
      const step = install.step ?? "";
      return step ? `${strings.t("onboarding.agents.installing")} ${step}` : strings.t("onboarding.agents.installing");
    }
    if (install.state === "failed")
      return install.message
        ? strings.format("onboarding.agents.installFailed", install.message)
        : strings.t("onboarding.agents.notInstalled");
    return strings.t("onboarding.agents.notInstalled");
  }
  // Installed, but acpmux could not check it: what went wrong is its status (the row stays, with its Sign In).
  if (row.problem) return row.problem;
  return strings.t(AUTH_KEYS[row.auth] ?? AUTH_KEYS.unknown);
}

/** The line under the agent list, or null for none. */
export function agentsStatus(strings: Strings, agents: OnboardingState["agents"]): string | null {
  if (agents?.signInFailed) return strings.t("onboarding.agents.signIn.failed");
  if (agents == null || !agents.loaded) return strings.t("onboarding.agents.checking");
  // None found: say where to add one, so the person is not left at a dead end.
  if (agents.rows.length === 0)
    return `${strings.t("onboarding.agents.none")} ${strings.t("onboarding.agents.none.next")}`;
  if (agents.signingIn != null) return strings.t("onboarding.agents.signIn.running");
  return null;
}

/** A row's trailing words: Waiting, the running counts (or the kind being read), what came over,
 * or Couldn’t read (its reason the tooltip). */
export function importRowDetail(strings: Strings, row: ImportRow): { text: string; tooltip: string | null } {
  if (row.kind !== "profile") return { text: "", tooltip: null };
  const state = row.state;
  switch (state.kind) {
    case "waiting":
      return { text: strings.t("onboarding.import.waiting"), tooltip: null };
    case "importing": {
      const running = countsLine(strings, state.counts);
      return { text: running || (state.dataKind == null ? "" : kindLabel(strings, state.dataKind)), tooltip: null };
    }
    case "done":
      return { text: countsLine(strings, state.counts), tooltip: null };
    case "failed":
      return { text: strings.t("onboarding.import.rowFailed"), tooltip: state.reason ?? null };
    default:
      return { text: "", tooltip: null };
  }
}

export function importHasWarnings(summary: ImportSummaryState | null | undefined): boolean {
  return Boolean(
    summary &&
    (summary.someFailed ||
      summary.cookiesNotRead ||
      summary.passwordsNotRead ||
      summary.passwordsSkipped > 0 ||
      summary.passwordsConflicts > 0),
  );
}

export function finishedImportStatus(strings: Strings, summary: ImportSummaryState | null | undefined): string {
  const counts = countsLine(strings, summary?.counts);
  const result = counts
    ? strings.format("onboarding.import.imported", counts)
    : strings.t("onboarding.import.noDataImported");
  if (summary == null) return result;
  const parts = [result];
  if (summary.passwordsSkipped > 0)
    parts.push(strings.format("onboarding.import.passwordsSkipped", formatCount(strings, summary.passwordsSkipped)));
  if (summary.passwordsConflicts > 0)
    parts.push(
      strings.format("onboarding.import.passwordsConflicts", formatCount(strings, summary.passwordsConflicts)),
    );
  if (summary.passwordsNotRead) parts.push(strings.t("onboarding.import.passwordsNotRead"));
  if (summary.cookiesNotRead) parts.push(strings.t("onboarding.import.cookiesNotRead"));
  if (summary.someFailed) parts.push(strings.t("onboarding.import.someFailed"));
  return parts.join(" ");
}

/** The line under the import list (empty while it says nothing). */
export function importStatus(strings: Strings, importer: ImportState): string {
  switch (importer.phase) {
    case "idle":
      return strings.t("onboarding.import.notSearched");
    case "detecting":
      return strings.t("onboarding.import.detecting");
    case "importing":
    case "confirmingPasswords":
    case "explainingAccess":
      return "";
    case "finished":
      return finishedImportStatus(strings, importer.summary);
    case "failed":
      return importer.failure ?? "";
    default:
      return importer.rows.length === 0 ? strings.t("onboarding.import.none") : "";
  }
}

/** The Computer Use footer's line on why Allow cannot help, or null. */
export function computerUseNote(strings: Strings, note: ComputerUseState["note"], appName = "cmux"): string | null {
  switch (note) {
    case "helperFailed":
      return strings.t("onboarding.computerUse.helper.failed");
    case "helperVersionMismatch":
      return strings.format("onboarding.computerUse.helper.versionMismatch", appName);
    case "unavailable":
      return strings.format("onboarding.computerUse.helper.unavailable", appName);
    case "off":
      return strings.t("onboarding.computerUse.off");
    default:
      return null;
  }
}

export function computerUseName(strings: Strings, pane: string): string {
  return strings.t(
    pane === "accessibility" ? "onboarding.computerUse.accessibility" : "onboarding.computerUse.screenshots",
  );
}

export function computerUseLine(strings: Strings, pane: string): string {
  return strings.t(
    pane === "accessibility" ? "onboarding.computerUse.accessibility.line" : "onboarding.computerUse.screenshots.line",
  );
}

/** The Screenshots row's note after Screen Recording was allowed here (`confirmsCapture`): macOS asks
 * once more the first time the helper captures. Null for any other row or state. */
export function computerUseCaptureNote(
  strings: Strings,
  pane: string,
  confirmsCapture: boolean,
): { confirm: string; detail: string } | null {
  if (pane !== "screenRecording" || !confirmsCapture) return null;
  return {
    confirm: strings.t("onboarding.computerUse.screenshots.confirm"),
    detail: strings.t("onboarding.computerUse.screenshots.confirmDetail"),
  };
}

/** The window's title for the Window menu and VoiceOver. */
export function windowTitle(strings: Strings, state: OnboardingState | null): string {
  if (state?.step === "importData") return strings.t("onboarding.import.title2");
  if (state?.step === "computerUse") return strings.t("onboarding.computerUse.title");
  if (state?.step === "makeItYours") return strings.t("onboarding.makeItYours.title");
  return strings.t("onboarding.agents.title");
}

// MARK: Keys

/** What a key press asks for: Return the footer's filled button, Escape Skip / Not Now. */
export type KeyIntent = "next" | "skip" | null;

export interface KeyLike {
  key: string;
  repeat?: boolean;
  isComposing?: boolean;
  keyCode?: number;
  defaultPrevented?: boolean;
  metaKey?: boolean;
  ctrlKey?: boolean;
  altKey?: boolean;
  shiftKey?: boolean;
  target?: unknown;
}

const NON_TEXT_INPUT_TYPES = new Set([
  "checkbox",
  "radio",
  "button",
  "submit",
  "reset",
  "range",
  "color",
  "file",
  "hidden",
  "image",
]);

/** A text field or contenteditable target that owns text editing shortcuts (such as Cmd+Z). */
export function isTextInput(target: unknown): boolean {
  const element = target as {
    closest?: (selector: string) => unknown;
    isContentEditable?: boolean;
    tagName?: string;
    type?: string;
  } | null;
  if (!element || typeof element.closest !== "function") return false;
  if (element.isContentEditable) return true;
  const tag = (element.tagName ?? "").toLowerCase();
  if (tag === "textarea") return true;
  if (tag === "input" && !NON_TEXT_INPUT_TYPES.has((element.type || "text").toLowerCase())) return true;
  return Boolean(element.closest('[contenteditable]:not([contenteditable="false"])'));
}

const RETURN_PASSTHROUGH_INPUT_TYPES = new Set(["checkbox", "radio", "button", "submit", "reset"]);

/** A target that keeps Return for itself: a text field, a focused button or link (Return presses
 * it, as Space does), an open menu or popup, or a select. */
function ownsReturn(target: unknown): boolean {
  const element = target as {
    closest?: (selector: string) => unknown;
    isContentEditable?: boolean;
    tagName?: string;
    type?: string;
  } | null;
  if (!element || typeof element.closest !== "function") return false;
  if (isTextInput(element)) return true;
  const tag = (element.tagName ?? "").toLowerCase();
  if (tag === "select") return true;
  if (tag === "input" && !RETURN_PASSTHROUGH_INPUT_TYPES.has((element.type || "text").toLowerCase())) return true;
  return Boolean(
    element.closest(
      'button, a[href], [role="button"], [role="link"], [role="menu"], [role="listbox"], [role="dialog"], [role="alertdialog"], .ui-popup, [aria-haspopup][aria-expanded="true"]',
    ),
  );
}

/** A popup or menu open over the page keeps Escape for itself. */
function ownsEscape(target: unknown): boolean {
  const element = target as { closest?: (selector: string) => unknown } | null;
  if (!element || typeof element.closest !== "function") return false;
  return Boolean(element.closest('[role="menu"], [role="listbox"], [role="dialog"], [role="alertdialog"], .ui-popup'));
}

/** Return or Enter goes to the footer's filled button when it is enabled; Escape skips. Never on a
 * repeat, a modifier, an IME composition, a press something else took, or a control that owns it. */
export function keyIntent(event: KeyLike, footer: OnboardingFooter | null): KeyIntent {
  if (event.repeat || event.isComposing || event.keyCode === 229 || event.defaultPrevented) return null;
  if (event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return null;
  if (event.key === "Enter") {
    if (ownsReturn(event.target)) return null;
    return footer?.primaryEnabled ? "next" : null;
  }
  if (event.key === "Escape") return ownsEscape(event.target) ? null : "skip";
  return null;
}
