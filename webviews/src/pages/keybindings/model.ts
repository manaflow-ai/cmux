import { intl } from "../../ui/intl";
// Pure presentation model of the Keyboard Shortcuts page: sort, search, key filters, conflict
// filter, selection and the Reset rule. The provider owns the table and the conflict facts.
import type { Binding, BindingSource } from "./types";

/** A filter on the keys: rows whose strokes start with (or equal) these strokes. */
export interface KeyFilter {
  key: string;
  exact: boolean;
}

export type BindingFilter = "all" | "modified" | "conflicts";

export interface BindingQuery {
  text: string;
  /** Set by recording or by a conflict marker; it replaces the text match. */
  keyFilter?: KeyFilter;
  conflictsOnly: boolean;
  filter?: BindingFilter;
}

export const SHORTCUT_CATEGORIES = [
  "General & Palette",
  "Tabs & Panes",
  "Agent Chat & Chief",
  "Browser & Terminal",
  "System-Wide",
] as const;

export const OTHER_CATEGORY = "Other";

const RAW_CATEGORY_MAP: Record<string, string> = {
  window: "General & Palette",
  settings: "General & Palette",
  sidebar: "General & Palette",
  remote: "General & Palette",
  tab: "Tabs & Panes",
  pane: "Tabs & Panes",
  workspace: "Tabs & Panes",
  screen: "Tabs & Panes",
  agents: "Agent Chat & Chief",
  notifications: "Agent Chat & Chief",
  cloud: "Agent Chat & Chief",
  browser: "Browser & Terminal",
  terminal: "Browser & Terminal",
  other: OTHER_CATEGORY,
};

const SYSTEM_WIDE_COMMANDS = new Set([
  "showHideAllWindows",
  "palette.startAgentFromAnyApp",
  "palette.captureScreenshotToChat",
  "home.showHideChiefFromAnyApp",
  "macScreen.stopSharing",
]);

const AGENT_CHIEF_COMMANDS = new Set([
  "newCloudWorkspace",
  "newCloudMachine",
  "openTeamPicker",
  "showNotifications",
  "jumpToUnread",
  "jumpToLastPrompt",
  "toggleUnread",
  "markOldestUnreadAndJumpNext",
]);

const BROWSER_TERMINAL_COMMANDS = new Set([
  "openBrowser",
  "toggleTerminalCopyMode",
  "focusTextBoxInput",
  "cycleTextBoxSubmitAction",
  "attachTextBoxFile",
  "insertPath",
  "clearScreenKeepScrollback",
  "hideFind",
  "useSelectionForFind",
  "saveFilePreview",
  "toggleFileEditorWordWrap",
  "openDiffViewer",
  "toggleBrowserDeveloperTools",
  "showBrowserJavaScriptConsole",
  "inspectBrowserElement",
  "toggleBrowserFocusMode",
  "toggleBrowserDesignMode",
  "splitBrowserRight",
  "splitBrowserDown",
  "sendCtrlFToTerminal",
  "pasteLastScreenshot",
]);

const AGENT_CHIEF_PREFIXES = [
  "agentpane",
  "agentchat.",
  "agent.",
  "home.",
  "cloud",
  "palette.newagent",
  "palette.quickagent",
  "palette.forkagent",
  "palette.toggledictation",
  "palette.cloud.",
  "toasts.",
  "feed.",
  "attention.",
];

const BROWSER_TERMINAL_PREFIXES = [
  "browser",
  "terminal",
  "markdown",
  "diffviewer",
  "fileeditor",
  "omnibar.",
  "bookmark.",
  "find",
  "ghostty.",
];

const TABS_PANES_PREFIXES = [
  "tab.",
  "newtab",
  "closetab",
  "closeothertabs",
  "renametab",
  "pane.",
  "split",
  "workspace",
  "space.",
  "surface",
  "newsurface",
  "nextsurface",
  "prevsurface",
  "movesurface",
  "selectsurface",
  "resizepane",
  "focuspane",
  "focusleft",
  "focusright",
  "focusup",
  "focusdown",
  "focuslocation",
  "canvas",
  "togglecanvas",
  "simulator",
  "column.",
  "newcolumn",
  "newrow",
  "newpane",
  "newfloating",
  "togglefloating",
  "togglesplit",
  "equalizesplits",
  "togglequickterminal",
  "triggerflash",
  "reopenclosed",
  "newbrowserworkspace",
  "openfolder",
  "reopenprevioussession",
  "nextsidebartab",
  "prevsidebartab",
  "moveworkspace",
  "selectworkspace",
  "renameworkspace",
  "editworkspace",
  "markworkspace",
  "cycleworkspace",
  "togglechecklist",
  "closeworkspace",
  "savelayouttemplate",
  "newworkspace",
  "groupselectedworkspaces",
  "togglefocusedworkspace",
  "increaseworkspaceterminal",
  "decreaseworkspaceterminal",
  "resetworkspaceterminal",
  "palette.toggletabpin",
  "macscreen.open",
];

const GENERAL_PALETTE_PREFIXES = [
  "palette.",
  "commandpalette",
  "gotoworkspace",
  "settings.",
  "opensettings",
  "keybindings.",
  "customize.",
  "appearance.",
  "sidebar.",
  "togglesidebar",
  "focussidebar",
  "fileexplorer",
  "window.",
  "newwindow",
  "newincognitowindow",
  "closewindow",
  "closeallwindows",
  "zoomwindow",
  "selectnextwindow",
  "selectpreviouswindow",
  "togglefullscreen",
  "quit",
  "app.",
  "globalsearch",
  "search.",
  "hints.",
  "focushistory",
  "reloadconfiguration",
  "history.",
  "presence.",
  "remote.",
];

function buildPrefixBuckets(prefixes: readonly string[]): ReadonlyMap<number, readonly string[]> {
  const buckets = new Map<number, string[]>();
  for (const prefix of prefixes) {
    if (!prefix) continue;
    const code = prefix.charCodeAt(0);
    const list = buckets.get(code);
    if (list) list.push(prefix);
    else buckets.set(code, [prefix]);
  }
  return buckets;
}

const AGENT_CHIEF_BUCKETS = buildPrefixBuckets(AGENT_CHIEF_PREFIXES);
const BROWSER_TERMINAL_BUCKETS = buildPrefixBuckets(BROWSER_TERMINAL_PREFIXES);
const TABS_PANES_BUCKETS = buildPrefixBuckets(TABS_PANES_PREFIXES);
const GENERAL_PALETTE_BUCKETS = buildPrefixBuckets(GENERAL_PALETTE_PREFIXES);

function startsWithAnyBucket(value: string, buckets: ReadonlyMap<number, readonly string[]>): boolean {
  if (!value) return false;
  const list = buckets.get(value.charCodeAt(0));
  if (!list) return false;
  for (let i = 0; i < list.length; i += 1) {
    if (value.startsWith(list[i]!)) return true;
  }
  return false;
}

/** Strips trailing menu ellipsis (`…` or `...`) while keeping internal ranges like `Select Tab 1…9`. */
export function formatCommandTitle(title: string): string {
  return title.replace(/(?:\u2026|\.{3})\s*$/, "").trimEnd();
}

/** Maps a binding to its Settings group title for V2 categorized cards. */
export function shortcutCategory(binding: Pick<Binding, "command" | "source" | "heldElsewhere" | "category">): string {
  if (binding.category) {
    return RAW_CATEGORY_MAP[binding.category.toLowerCase()] ?? binding.category;
  }
  const command = binding.command;
  const lower = command.toLowerCase();
  if (binding.heldElsewhere || SYSTEM_WIDE_COMMANDS.has(command) || lower.includes("fromanyapp")) {
    return "System-Wide";
  }
  if (AGENT_CHIEF_COMMANDS.has(command) || startsWithAnyBucket(lower, AGENT_CHIEF_BUCKETS)) {
    return "Agent Chat & Chief";
  }
  if (BROWSER_TERMINAL_COMMANDS.has(command) || startsWithAnyBucket(lower, BROWSER_TERMINAL_BUCKETS)) {
    return "Browser & Terminal";
  }
  if (startsWithAnyBucket(lower, TABS_PANES_BUCKETS)) {
    return "Tabs & Panes";
  }
  if (startsWithAnyBucket(lower, GENERAL_PALETTE_BUCKETS)) {
    return "General & Palette";
  }
  if (binding.source === "ghostty" || binding.source === "ghostty-fallback") {
    return "Browser & Terminal";
  }
  return OTHER_CATEGORY;
}

export interface RowGroupMeta {
  isFirstInGroup: boolean;
  isLastInGroup: boolean;
  groupTitle?: string;
  groupCount?: number;
  isFirstGroup?: boolean;
}

/** Orders bindings into Settings category groups while preserving sort order within each group. */
export function buildGroupedRows(rows: readonly Binding[]): {
  rows: Binding[];
  meta: RowGroupMeta[];
} {
  const buckets = new Map<string, Binding[]>();
  for (const category of SHORTCUT_CATEGORIES) buckets.set(category, []);
  const extraCategories: string[] = [];

  for (const binding of rows) {
    const category = shortcutCategory(binding);
    let bucket = buckets.get(category);
    if (!bucket) {
      bucket = [];
      buckets.set(category, bucket);
      if (category !== OTHER_CATEGORY) extraCategories.push(category);
    }
    bucket.push(binding);
  }

  const orderedCategories = [...SHORTCUT_CATEGORIES, ...extraCategories, OTHER_CATEGORY];
  const orderedRows: Binding[] = [];
  const meta: RowGroupMeta[] = [];
  let seenGroup = false;

  for (const category of orderedCategories) {
    const items = buckets.get(category);
    if (!items || items.length === 0) continue;
    const isFirstGroup = !seenGroup;
    seenGroup = true;
    items.forEach((binding, index) => {
      orderedRows.push(binding);
      const isFirstInGroup = index === 0;
      const isLastInGroup = index === items.length - 1;
      meta.push(
        isFirstInGroup
          ? {
              isFirstInGroup: true,
              isLastInGroup,
              groupTitle: category,
              groupCount: items.length,
              isFirstGroup,
            }
          : { isFirstInGroup: false, isLastInGroup },
      );
    });
  }

  return { rows: orderedRows, meta };
}

export function isModifiedBinding(binding: Pick<Binding, "source" | "removed">): boolean {
  return binding.source === "user" || binding.removed === true;
}

/** The rows shown when no filter is active: hides replaced defaults whose action already has a row. */
export function visibleBindings(bindings: readonly Binding[]): Binding[] {
  const keyed = new Set<string>();
  for (let i = 0; i < bindings.length; i += 1) {
    const binding = bindings[i]!;
    if (!binding.removed) keyed.add(binding.command);
  }
  const out: Binding[] = [];
  for (let i = 0; i < bindings.length; i += 1) {
    const binding = bindings[i]!;
    if (!(binding.removed && keyed.has(binding.command))) out.push(binding);
  }
  return out;
}

export interface BindingCounts {
  all: number;
  modified: number;
  conflicts: number;
}

export function bindingCounts(bindings: readonly Binding[]): BindingCounts {
  const visible = visibleBindings(bindings);
  let modified = 0;
  let conflicts = 0;
  for (const binding of visible) {
    if (isModifiedBinding(binding)) modified++;
    if (!binding.removed && binding.conflicts.length > 0) conflicts++;
  }
  return { all: visible.length, modified, conflicts };
}

export const SourceLabel: Record<BindingSource | "removed" | "removedByGhostty", string> = {
  default: "keybindings.page.source.default",
  app: "keybindings.page.source.app",
  user: "keybindings.page.source.user",
  removed: "keybindings.page.source.removed",
  removedByGhostty: "keybindings.page.source.removedByGhostty",
  ghostty: "keybindings.page.source.ghostty",
  "ghostty-fallback": "keybindings.page.source.ghosttyDefault",
};

/** A row the page cannot change or remove: a removed default, or a Ghostty keybind (cmux never
 *  writes the Ghostty config; the user edits that file). */
export function isReadOnly(binding: Pick<Binding, "source" | "removed">): boolean {
  return binding.removed === true || binding.source === "ghostty" || binding.source === "ghostty-fallback";
}

/** A row the `when` editor can change: one with keys (an unset row has nothing to scope). */
export function canEditWhen(binding: Pick<Binding, "source" | "removed" | "unset">): boolean {
  return !isReadOnly(binding) && binding.unset !== true;
}

/** One keycap per modifier and one for the key ("⌃⌥↑" -> ⌃ ⌥ ↑), for the recorder's large caps. */
export function strokeCaps(stroke: string): string[] {
  const mods = stroke.match(/^[⌃⌥⇧⌘]*/)?.[0] ?? "";
  const key = stroke.slice(mods.length);
  return [...mods.split(""), ...(key ? [key] : [])];
}

/** A row's identity across re-lists (ids are positions and move when the table changes). */
export function identity(binding: Pick<Binding, "source" | "command" | "key" | "when" | "removed">): string {
  return [binding.removed ? "removed" : binding.source, binding.command, binding.key, binding.when ?? ""].join(
    "\u0000",
  );
}

/** The strokes of a key text, normalized: lower case, one space between strokes. */
export function strokes(key: string): string[] {
  return key.trim().toLowerCase().split(/\s+/).filter(Boolean);
}

/** The strokes of a display text, one keycap chip each. */
export function displayStrokes(display: string): string[] {
  return display.trim().split(/\s+/).filter(Boolean);
}

type BindingSearchEntry = {
  title: string;
  command: string;
  key: string;
  display: string;
  when: string | null | undefined;
  source: BindingSource;
  category: string | undefined;
  heldElsewhere: boolean | undefined;
  titleLower: string;
  formattedTitleLower: string;
  commandLower: string;
  keyLower: string;
  displayLower: string;
  whenLower: string;
  sourceLower: string;
  categoryLower: string;
  keyStrokes?: string[];
};

const bindingSearchCache = new WeakMap<Binding, BindingSearchEntry>();

function bindingSearchEntry(binding: Binding): BindingSearchEntry {
  const cached = bindingSearchCache.get(binding);
  if (
    cached &&
    cached.title === binding.title &&
    cached.command === binding.command &&
    cached.key === binding.key &&
    cached.display === binding.display &&
    cached.when === binding.when &&
    cached.source === binding.source &&
    cached.category === binding.category &&
    cached.heldElsewhere === binding.heldElsewhere
  ) {
    return cached;
  }
  const entry: BindingSearchEntry = {
    title: binding.title,
    command: binding.command,
    key: binding.key,
    display: binding.display,
    when: binding.when,
    source: binding.source,
    category: binding.category,
    heldElsewhere: binding.heldElsewhere,
    titleLower: binding.title.toLowerCase(),
    formattedTitleLower: formatCommandTitle(binding.title).toLowerCase(),
    commandLower: binding.command.toLowerCase(),
    keyLower: binding.key.toLowerCase(),
    displayLower: binding.display.toLowerCase(),
    whenLower: (binding.when ?? "").toLowerCase(),
    sourceLower: binding.source.toLowerCase(),
    categoryLower: shortcutCategory(binding).toLowerCase(),
  };
  bindingSearchCache.set(binding, entry);
  return entry;
}

function strokesMatch(have: readonly string[], want: readonly string[], exact: boolean): boolean {
  if (want.length === 0) return true;
  if (exact ? have.length !== want.length : have.length < want.length) return false;
  for (let i = 0; i < want.length; i += 1) {
    if (have[i] !== want[i]) return false;
  }
  return true;
}

/** Whether `key` starts with every stroke of `prefix` (whole strokes; equal when `exact`). */
export function keyMatches(key: string, filter: KeyFilter): boolean {
  return strokesMatch(strokes(key), strokes(filter.key), Boolean(filter.exact));
}

function entryMatchesNeedle(entry: BindingSearchEntry, needle: string): boolean {
  return (
    entry.titleLower.includes(needle) ||
    entry.formattedTitleLower.includes(needle) ||
    entry.commandLower.includes(needle) ||
    entry.keyLower.includes(needle) ||
    entry.displayLower.includes(needle) ||
    entry.whenLower.includes(needle) ||
    entry.sourceLower.includes(needle) ||
    entry.categoryLower.includes(needle)
  );
}

/** Case-insensitive match on title, command id, key text, display, when clause, source or category. */
export function textMatches(binding: Binding, text: string): boolean {
  const needle = text.trim().toLowerCase();
  if (!needle) return true;
  return entryMatchesNeedle(bindingSearchEntry(binding), needle);
}

const TITLE_COLLATOR = intl.Collator(undefined, { sensitivity: "base" });
const KEY_COLLATOR = intl.Collator();

/** By title, then key; the id breaks ties so the order is stable. */
export function sortBindings(bindings: readonly Binding[]): Binding[] {
  if (bindings.length <= 1) return [...bindings];
  const keyed = bindings.map((binding) => ({ binding, title: formatCommandTitle(binding.title) }));
  keyed.sort(
    (a, b) =>
      TITLE_COLLATOR.compare(a.title, b.title) ||
      KEY_COLLATOR.compare(a.binding.key, b.binding.key) ||
      a.binding.id - b.binding.id,
  );
  return keyed.map((item) => item.binding);
}

export function filterBindings(bindings: readonly Binding[], query: BindingQuery): Binding[] {
  const filter: BindingFilter = query.filter ?? (query.conflictsOnly ? "conflicts" : "all");
  const visible = visibleBindings(bindings);
  const keyFilter = query.keyFilter;
  const wantStrokes = keyFilter ? strokes(keyFilter.key) : undefined;
  const exactKey = Boolean(keyFilter?.exact);
  const needle = keyFilter ? "" : query.text.trim().toLowerCase();
  const out: Binding[] = [];
  for (let i = 0; i < visible.length; i += 1) {
    const binding = visible[i]!;
    if (filter === "conflicts" && (binding.removed || binding.conflicts.length === 0)) continue;
    if (filter === "modified" && !isModifiedBinding(binding)) continue;
    if (wantStrokes) {
      const entry = bindingSearchEntry(binding);
      const have = (entry.keyStrokes ??= strokes(binding.key));
      if (!strokesMatch(have, wantStrokes, exactKey)) continue;
    } else if (needle && !entryMatchesNeedle(bindingSearchEntry(binding), needle)) {
      continue;
    }
    out.push(binding);
  }
  return out;
}

/** The Source column's label key: a removed default says who removed it. */
export function sourceLabel(binding: Pick<Binding, "source" | "removed" | "removedBy">): string {
  if (!binding.removed) return SourceLabel[binding.source];
  return SourceLabel[binding.removedBy === "ghostty" ? "removedByGhostty" : "removed"];
}

/** Reset applies when the command has a user entry or a default a cmux removal took out (a key the
 *  Ghostty config claims comes back only from the Ghostty config). */
export function resettableCommands(bindings: readonly Binding[]): Set<string> {
  const out = new Set<string>();
  for (const binding of bindings) {
    if (binding.source === "user" || (binding.removed && binding.removedBy !== "ghostty")) out.add(binding.command);
  }
  return out;
}

/** The shown rows with each one's identity and place: built once per query or re-read, so a
 *  selection, a key press or a scroll finds its row without a pass over the table. */
export interface RowList {
  rows: readonly Binding[];
  ids: readonly string[];
  /** Row identity to its index in `rows`. */
  index: ReadonlyMap<string, number>;
}

export function rowList(rows: readonly Binding[]): RowList {
  const ids = rows.map(identity);
  return { rows, ids, index: new Map(ids.map((id, at) => [id, at])) };
}

/** The index of `id`'s row, or -1 when it is not shown. */
export function rowIndex(list: RowList, id: string | undefined): number {
  return id === undefined ? -1 : (list.index.get(id) ?? -1);
}

/** The next row identity for Up/Down; from no selection, Down picks the first and Up the last. */
export function moveSelection(list: RowList, selection: string | undefined, offset: number): string | undefined {
  const { ids } = list;
  if (!ids.length) return selection;
  let index = rowIndex(list, selection);
  if (index < 0) index = offset > 0 ? -1 : ids.length;
  return ids[Math.max(0, Math.min(ids.length - 1, index + offset))];
}

/**
 * The re-read table, each entry that did not change kept as the object the page already holds: a
 * re-read sends the whole table, and a memoized row draws again only for the entry that changed.
 *
 * Entries are matched by what they are (`identity`, and the nth of equal ones), not by `id`: ids are
 * positions, so removing one entry moves the id of every later one. The table returned numbers its
 * entries with page ids instead, stable across re-reads (a kept entry keeps its id; a new one gets
 * one never used), and its `conflicts` name those ids. `next` comes in display order (sorted, its
 * wire ids breaking ties), which is kept.
 */
export function keepUnchanged(previous: readonly Binding[], next: readonly Binding[]): Binding[] {
  if (!previous.length) return [...next];
  const names = new Map<string, number>();
  const name = (binding: Binding) => {
    const id = identity(binding);
    const nth = names.get(id) ?? 0;
    names.set(id, nth + 1);
    return `${id}\u0000${nth}`;
  };
  const held = new Map(previous.map((binding) => [name(binding), binding]));
  names.clear();
  const olds = next.map((binding) => held.get(name(binding)));
  // Wire id to page id.
  let fresh = previous.reduce((most, binding) => Math.max(most, binding.id), -1) + 1;
  const ids = new Map(next.map((binding, at) => [binding.id, olds[at]?.id ?? fresh++]));
  return next.map((binding, at) => {
    const paged: Binding = {
      ...binding,
      id: ids.get(binding.id)!,
      conflicts: binding.conflicts.flatMap((id) => (ids.has(id) ? [ids.get(id)!] : [])),
    };
    const old = olds[at];
    return old && sameBinding(old, paged) ? old : paged;
  });
}

function isOmittedJsonProp(value: unknown): boolean {
  return value === undefined || typeof value === "function" || typeof value === "symbol";
}

function normalizeJsonValue(value: unknown, key: string): unknown {
  let current = value;
  if (current !== null && (typeof current === "object" || typeof current === "bigint")) {
    const toJson = (current as { toJSON?: unknown }).toJSON;
    if (typeof toJson === "function") current = toJson.call(current, key);
  }
  if (current !== null && typeof current === "object") {
    const proto = Object.getPrototypeOf(current);
    if (proto !== Object.prototype && proto !== Array.prototype && proto !== null) {
      if (current instanceof Number) return Number(current);
      if (current instanceof String) return String(current);
      if (current instanceof Boolean) return current.valueOf();
    }
  }
  return current;
}

function sameJsonValue(a: unknown, b: unknown, key = ""): boolean {
  return sameNormalizedJsonValue(normalizeJsonValue(a, key), normalizeJsonValue(b, key));
}

function sameNormalizedJsonValue(a: unknown, b: unknown): boolean {
  if (typeof a === "bigint" || typeof b === "bigint") {
    throw new TypeError("Do not know how to serialize a BigInt");
  }
  if (a === b) return true;
  if (a === null || b === null || typeof a !== "object" || typeof b !== "object") {
    const aNullish =
      a === null ||
      a === undefined ||
      typeof a === "function" ||
      typeof a === "symbol" ||
      (typeof a === "number" && !Number.isFinite(a));
    const bNullish =
      b === null ||
      b === undefined ||
      typeof b === "function" ||
      typeof b === "symbol" ||
      (typeof b === "number" && !Number.isFinite(b));
    return aNullish && bNullish;
  }
  const aArr = Array.isArray(a);
  if (aArr !== Array.isArray(b)) return false;
  if (aArr) {
    const left = a as readonly unknown[];
    const right = b as readonly unknown[];
    if (left.length !== right.length) return false;
    for (let i = 0; i < left.length; i += 1) {
      if (!sameJsonValue(left[i], right[i], String(i))) return false;
    }
    return true;
  }
  const left = a as Record<string, unknown>;
  const right = b as Record<string, unknown>;
  let leftDefined = 0;
  for (const key in left) {
    if (!Object.prototype.hasOwnProperty.call(left, key)) continue;
    const lv = normalizeJsonValue(left[key], key);
    if (isOmittedJsonProp(lv)) continue;
    leftDefined += 1;
    if (!Object.prototype.hasOwnProperty.call(right, key)) return false;
    const rv = normalizeJsonValue(right[key], key);
    if (isOmittedJsonProp(rv) || !sameNormalizedJsonValue(lv, rv)) return false;
  }
  let rightDefined = 0;
  for (const key in right) {
    if (!Object.prototype.hasOwnProperty.call(right, key)) continue;
    if (!isOmittedJsonProp(normalizeJsonValue(right[key], key))) rightDefined += 1;
  }
  return leftDefined === rightDefined;
}

function sameBinding(a: Binding, b: Binding): boolean {
  const left = a as unknown as Record<string, unknown>;
  const right = b as unknown as Record<string, unknown>;
  let leftCount = 0;
  for (const key in left) {
    if (!Object.prototype.hasOwnProperty.call(left, key)) continue;
    leftCount += 1;
    if (!Object.prototype.hasOwnProperty.call(right, key)) return false;
    const x = left[key];
    const y = right[key];
    if (x === y) continue;
    if (Array.isArray(x) && Array.isArray(y)) {
      if (x.length !== y.length) return false;
      for (let i = 0; i < x.length; i += 1) {
        if (x[i] !== y[i]) return false;
      }
      continue;
    }
    // `args` (a plain JSON object from the wire).
    if (typeof x !== "object" || typeof y !== "object" || !sameJsonValue(x, y)) return false;
  }
  let rightCount = 0;
  for (const key in right) {
    if (Object.prototype.hasOwnProperty.call(right, key)) rightCount += 1;
  }
  return leftCount === rightCount;
}

/** Keeps a selection whose row is still shown; else nothing is selected. */
export function reconcileSelection(rows: readonly Binding[], selection: string | undefined): string | undefined {
  return selection !== undefined && rows.some((row) => identity(row) === selection) ? selection : undefined;
}

/** A `when` text from the inline editor: blank means no condition. */
export function normalizeWhen(text: string): string | null {
  const trimmed = text.trim();
  return trimmed ? trimmed : null;
}
