// Pure presentation model of the Keyboard Shortcuts page: sort, search, key filters, conflict
// filter, selection and the Reset rule. The provider owns the table and the conflict facts.
import type { Binding, BindingSource } from "./types";
import { sameJson } from "../../sameJson";
import { intl } from "../../ui/intl";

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

function indexPrefixes(prefixes: readonly string[]): ReadonlyMap<number, readonly string[]> {
  const byFirst = new Map<number, string[]>();
  for (let i = 0; i < prefixes.length; i += 1) {
    const prefix = prefixes[i]!;
    const code = prefix.charCodeAt(0);
    let bucket = byFirst.get(code);
    if (!bucket) {
      bucket = [];
      byFirst.set(code, bucket);
    }
    bucket.push(prefix);
  }
  return byFirst;
}

const AGENT_CHIEF_PREFIX_INDEX = indexPrefixes(AGENT_CHIEF_PREFIXES);
const BROWSER_TERMINAL_PREFIX_INDEX = indexPrefixes(BROWSER_TERMINAL_PREFIXES);
const TABS_PANES_PREFIX_INDEX = indexPrefixes(TABS_PANES_PREFIXES);
const GENERAL_PALETTE_PREFIX_INDEX = indexPrefixes(GENERAL_PALETTE_PREFIXES);

function startsWithAny(value: string, byFirst: ReadonlyMap<number, readonly string[]>): boolean {
  if (!value) return false;
  const bucket = byFirst.get(value.charCodeAt(0));
  if (!bucket) return false;
  for (let i = 0; i < bucket.length; i += 1) {
    if (value.startsWith(bucket[i]!)) return true;
  }
  return false;
}

/** Strips trailing menu ellipsis (`…` or `...`) while keeping internal ranges like `Select Tab 1…9`. */
export function formatCommandTitle(title: string): string {
  const len = title.length;
  if (len === 0) return "";
  const last = title.charCodeAt(len - 1);
  // Fast path: printable ASCII other than `.` and whitespace cannot end with `...`, `…`, or trailing space.
  if (last > 0x20 && last !== 0x2e && last < 0x80) return title;
  const trimmed = title.trimEnd();
  if (trimmed.endsWith("\u2026")) return trimmed.slice(0, -1).trimEnd();
  if (trimmed.endsWith("...")) return trimmed.slice(0, -3).trimEnd();
  return trimmed;
}

type CategoryBinding = Pick<Binding, "command" | "source" | "heldElsewhere" | "category">;

interface CategoryCacheEntry {
  readonly category: string | undefined;
  readonly command: string;
  readonly source: BindingSource;
  readonly heldElsewhere: boolean | undefined;
  readonly value: string;
}

const categoryCache = new WeakMap<CategoryBinding, CategoryCacheEntry>();

function computeShortcutCategory(binding: CategoryBinding): string {
  if (binding.category) {
    return RAW_CATEGORY_MAP[binding.category.toLowerCase()] ?? binding.category;
  }
  const command = binding.command;
  const lower = command.toLowerCase();
  if (binding.heldElsewhere || SYSTEM_WIDE_COMMANDS.has(command) || lower.includes("fromanyapp")) {
    return "System-Wide";
  }
  if (AGENT_CHIEF_COMMANDS.has(command) || startsWithAny(lower, AGENT_CHIEF_PREFIX_INDEX)) {
    return "Agent Chat & Chief";
  }
  if (BROWSER_TERMINAL_COMMANDS.has(command) || startsWithAny(lower, BROWSER_TERMINAL_PREFIX_INDEX)) {
    return "Browser & Terminal";
  }
  if (startsWithAny(lower, TABS_PANES_PREFIX_INDEX)) {
    return "Tabs & Panes";
  }
  if (startsWithAny(lower, GENERAL_PALETTE_PREFIX_INDEX)) {
    return "General & Palette";
  }
  if (binding.source === "ghostty" || binding.source === "ghostty-fallback") {
    return "Browser & Terminal";
  }
  return OTHER_CATEGORY;
}

/** Maps a binding to its Settings group title for V2 categorized cards. */
export function shortcutCategory(binding: CategoryBinding): string {
  const cached = categoryCache.get(binding);
  if (
    cached !== undefined &&
    cached.category === binding.category &&
    cached.command === binding.command &&
    cached.source === binding.source &&
    cached.heldElsewhere === binding.heldElsewhere
  ) {
    return cached.value;
  }
  const value = computeShortcutCategory(binding);
  categoryCache.set(binding, {
    category: binding.category,
    command: binding.command,
    source: binding.source,
    heldElsewhere: binding.heldElsewhere,
    value,
  });
  return value;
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
  for (let i = 0; i < SHORTCUT_CATEGORIES.length; i += 1) {
    buckets.set(SHORTCUT_CATEGORIES[i]!, []);
  }
  const extraCategories: string[] = [];

  for (let i = 0; i < rows.length; i += 1) {
    const binding = rows[i]!;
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

  for (let c = 0; c < orderedCategories.length; c += 1) {
    const category = orderedCategories[c]!;
    const items = buckets.get(category);
    if (!items || items.length === 0) continue;
    const isFirstGroup = !seenGroup;
    seenGroup = true;
    const count = items.length;
    for (let index = 0; index < count; index += 1) {
      orderedRows.push(items[index]!);
      const isLastInGroup = index === count - 1;
      meta.push(
        index === 0
          ? {
              isFirstInGroup: true,
              isLastInGroup,
              groupTitle: category,
              groupCount: count,
              isFirstGroup,
            }
          : { isFirstInGroup: false, isLastInGroup },
      );
    }
  }

  return { rows: orderedRows, meta };
}

export function isModifiedBinding(binding: Pick<Binding, "source" | "removed">): boolean {
  return binding.source === "user" || binding.removed === true;
}

/**
 * Returns the commands whose removed defaults should be hidden because an active binding exists for
 * the same command, or `null` when no binding is hidden (zero Set allocation in the common case).
 */
function hiddenRemovedCommands(bindings: readonly Binding[]): Set<string> | null {
  const len = bindings.length;
  let removed: Set<string> | null = null;
  for (let i = 0; i < len; i += 1) {
    const binding = bindings[i]!;
    if (binding.removed) {
      if (removed === null) removed = new Set<string>();
      removed.add(binding.command);
    }
  }
  if (removed === null) return null;
  let hidden: Set<string> | null = null;
  const targetSize = removed.size;
  for (let i = 0; i < len; i += 1) {
    const binding = bindings[i]!;
    if (!binding.removed && removed.has(binding.command)) {
      if (hidden === null) hidden = new Set<string>();
      hidden.add(binding.command);
      if (hidden.size === targetSize) break;
    }
  }
  return hidden;
}

/** The rows shown when no filter is active: hides replaced defaults whose action already has a row. */
export function visibleBindings(bindings: readonly Binding[]): Binding[] {
  const hidden = hiddenRemovedCommands(bindings);
  if (hidden === null) return bindings.slice();
  const out: Binding[] = [];
  for (let i = 0; i < bindings.length; i += 1) {
    const binding = bindings[i]!;
    if (!(binding.removed && hidden.has(binding.command))) out.push(binding);
  }
  return out;
}

export interface BindingCounts {
  all: number;
  modified: number;
  conflicts: number;
}

export function bindingCounts(bindings: readonly Binding[]): BindingCounts {
  const hidden = hiddenRemovedCommands(bindings);
  let all = 0;
  let modified = 0;
  let conflicts = 0;
  for (let i = 0; i < bindings.length; i += 1) {
    const binding = bindings[i]!;
    if (binding.removed && hidden !== null && hidden.has(binding.command)) continue;
    all += 1;
    if (binding.source === "user" || binding.removed === true) modified += 1;
    if (!binding.removed && binding.conflicts.length > 0) conflicts += 1;
  }
  return { all, modified, conflicts };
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
  const out: string[] = [];
  const len = stroke.length;
  let i = 0;
  while (i < len) {
    const c = stroke.charCodeAt(i);
    if (c === 0x2303 || c === 0x2325 || c === 0x21e7 || c === 0x2318) {
      out.push(stroke[i]!);
      i += 1;
    } else {
      break;
    }
  }
  if (i < len) out.push(i === 0 ? stroke : stroke.slice(i));
  return out;
}

/** A row's identity across re-lists (ids are positions and move when the table changes). */
export function identity(binding: Pick<Binding, "source" | "command" | "key" | "when" | "removed">): string {
  return `${binding.removed ? "removed" : binding.source}\u0000${binding.command}\u0000${binding.key}\u0000${binding.when ?? ""}`;
}

function isJsWhitespace(c: number): boolean {
  if (c <= 0x20) return c === 0x20 || (c >= 0x09 && c <= 0x0d);
  if (c < 0xa0) return false;
  return (
    c === 0xa0 ||
    c === 0x1680 ||
    (c >= 0x2000 && c <= 0x200a) ||
    c === 0x2028 ||
    c === 0x2029 ||
    c === 0x202f ||
    c === 0x205f ||
    c === 0x3000 ||
    c === 0xfeff
  );
}

function splitWhitespace(text: string, lowercase: boolean): string[] {
  const len = text.length;
  if (len === 0) return [];
  let out: string[] | undefined;
  let start = -1;
  for (let i = 0; i < len; i += 1) {
    if (isJsWhitespace(text.charCodeAt(i))) {
      if (start >= 0) {
        const slice = text.slice(start, i);
        const token = lowercase ? slice.toLowerCase() : slice;
        if (out) out.push(token);
        else out = [token];
        start = -1;
      }
    } else if (start < 0) {
      start = i;
    }
  }
  if (start >= 0) {
    const slice = start === 0 ? text : text.slice(start);
    const token = lowercase ? slice.toLowerCase() : slice;
    if (out) {
      out.push(token);
      return out;
    }
    return [token];
  }
  return out ?? [];
}

/** The strokes of a key text, normalized: lower case, one space between strokes. */
export function strokes(key: string): string[] {
  return splitWhitespace(key, true);
}

/** The strokes of a display text, one keycap chip each. */
export function displayStrokes(display: string): string[] {
  return splitWhitespace(display, false);
}

function strokesMatch(have: readonly string[], want: readonly string[], exact: boolean): boolean {
  const wantLen = want.length;
  if (wantLen === 0) return true;
  if (exact ? have.length !== wantLen : have.length < wantLen) return false;
  for (let i = 0; i < wantLen; i += 1) {
    if (have[i] !== want[i]) return false;
  }
  return true;
}

/** Whether `key` starts with every stroke of `prefix` (whole strokes; equal when `exact`). */
export function keyMatches(key: string, filter: KeyFilter): boolean {
  const want = strokes(filter.key);
  if (want.length === 0) return true;
  return strokesMatch(strokes(key), want, filter.exact);
}

interface BindingSearchMeta {
  readonly title: string;
  readonly command: string;
  readonly key: string;
  readonly display: string;
  readonly when: string | null;
  readonly source: BindingSource;
  readonly category: string | undefined;
  readonly heldElsewhere: boolean | undefined;
  readonly haystack: string;
  readonly lowerFields: readonly string[];
  keyStrokes: readonly string[] | undefined;
}

const searchMetaCache = new WeakMap<Binding, BindingSearchMeta>();

function searchMetaOf(binding: Binding): BindingSearchMeta {
  const cached = searchMetaCache.get(binding);
  if (
    cached !== undefined &&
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
  const titleLower = binding.title.toLowerCase();
  const cleanTitle = formatCommandTitle(binding.title);
  const cleanTitleLower = cleanTitle === binding.title ? titleLower : cleanTitle.toLowerCase();
  const commandLower = binding.command.toLowerCase();
  const keyLower = binding.key.toLowerCase();
  const displayLower = binding.display.toLowerCase();
  const whenLower = binding.when ? binding.when.toLowerCase() : "";
  const sourceLower = binding.source.toLowerCase();
  const categoryLower = shortcutCategory(binding).toLowerCase();
  const lowerFields = [
    titleLower,
    cleanTitleLower,
    commandLower,
    keyLower,
    displayLower,
    whenLower,
    sourceLower,
    categoryLower,
  ];
  const haystack = `${titleLower}\u0000${cleanTitleLower}\u0000${commandLower}\u0000${keyLower}\u0000${displayLower}\u0000${whenLower}\u0000${sourceLower}\u0000${categoryLower}`;
  const entry: BindingSearchMeta = {
    title: binding.title,
    command: binding.command,
    key: binding.key,
    display: binding.display,
    when: binding.when,
    source: binding.source,
    category: binding.category,
    heldElsewhere: binding.heldElsewhere,
    haystack,
    lowerFields,
    keyStrokes: undefined,
  };
  searchMetaCache.set(binding, entry);
  return entry;
}

function bindingMatchesNeedle(binding: Binding, needle: string, hasNull: boolean): boolean {
  const meta = searchMetaOf(binding);
  if (!hasNull) return meta.haystack.includes(needle);
  const fields = meta.lowerFields;
  for (let i = 0; i < fields.length; i += 1) {
    if (fields[i]!.includes(needle)) return true;
  }
  return false;
}

/** Case-insensitive match on title, command id, key text, display, when clause, source or category. */
export function textMatches(binding: Binding, text: string): boolean {
  const needle = text.trim().toLowerCase();
  if (!needle) return true;
  return bindingMatchesNeedle(binding, needle, needle.includes("\u0000"));
}

/** By title, then key; the id breaks ties so the order is stable. */
export function sortBindings(bindings: readonly Binding[]): Binding[] {
  if (bindings.length <= 1) return bindings.slice();
  const titleCollator = intl.Collator(undefined, { sensitivity: "base" });
  const keyCollator = intl.Collator();
  return bindings.slice().sort((a, b) => {
    const titleA = formatCommandTitle(a.title);
    const titleB = formatCommandTitle(b.title);
    if (titleA !== titleB) {
      const cmp = titleCollator.compare(titleA, titleB);
      if (cmp !== 0) return cmp;
    }
    if (a.key !== b.key) {
      const cmp = keyCollator.compare(a.key, b.key);
      if (cmp !== 0) return cmp;
    }
    return a.id - b.id;
  });
}

interface TableFilterCache {
  readonly length: number;
  readonly first: Binding | undefined;
  readonly last: Binding | undefined;
  readonly visible: readonly Binding[];
  readonly metas: BindingSearchMeta[];
}

const tableFilterCache = new WeakMap<readonly Binding[], TableFilterCache>();

function getTableFilterCache(bindings: readonly Binding[]): TableFilterCache {
  const len = bindings.length;
  const first = len > 0 ? bindings[0] : undefined;
  const last = len > 0 ? bindings[len - 1] : undefined;
  const cached = tableFilterCache.get(bindings);
  if (cached !== undefined && cached.length === len && cached.first === first && cached.last === last) {
    return cached;
  }
  const hidden = hiddenRemovedCommands(bindings);
  let visible: readonly Binding[];
  if (hidden === null) {
    visible = bindings;
  } else {
    const filtered: Binding[] = [];
    for (let i = 0; i < len; i += 1) {
      const binding = bindings[i]!;
      if (!(binding.removed && hidden.has(binding.command))) filtered.push(binding);
    }
    visible = filtered;
  }
  const metas: BindingSearchMeta[] = [];
  for (let i = 0; i < visible.length; i += 1) {
    metas.push(searchMetaOf(visible[i]!));
  }
  const entry: TableFilterCache = { length: len, first, last, visible, metas };
  tableFilterCache.set(bindings, entry);
  return entry;
}

function validMeta(meta: BindingSearchMeta, binding: Binding): BindingSearchMeta {
  if (
    meta.title === binding.title &&
    meta.command === binding.command &&
    meta.key === binding.key &&
    meta.display === binding.display &&
    meta.when === binding.when &&
    meta.source === binding.source &&
    meta.category === binding.category &&
    meta.heldElsewhere === binding.heldElsewhere
  ) {
    return meta;
  }
  return searchMetaOf(binding);
}

export function filterBindings(bindings: readonly Binding[], query: BindingQuery): Binding[] {
  const len = bindings.length;
  if (len === 0) return [];
  const filter: BindingFilter = query.filter ?? (query.conflictsOnly ? "conflicts" : "all");
  const table = getTableFilterCache(bindings);
  const visible = table.visible;
  const metas = table.metas;
  const keyFilter = query.keyFilter;
  const wantStrokes = keyFilter ? strokes(keyFilter.key) : undefined;
  const exactKey = keyFilter?.exact ?? false;
  const needle = keyFilter ? "" : query.text.trim().toLowerCase();
  const hasNull = needle.length > 0 && needle.includes("\u0000");

  const out: Binding[] = [];
  for (let i = 0; i < visible.length; i += 1) {
    const binding = visible[i]!;
    if (filter === "conflicts" && (binding.removed || binding.conflicts.length === 0)) continue;
    if (filter === "modified" && !(binding.source === "user" || binding.removed === true)) continue;
    if (wantStrokes !== undefined) {
      if (wantStrokes.length > 0) {
        const meta = validMeta(metas[i]!, binding);
        if (meta !== metas[i]) metas[i] = meta;
        let have = meta.keyStrokes;
        if (have === undefined) {
          have = strokes(binding.key);
          meta.keyStrokes = have;
        }
        if (!strokesMatch(have, wantStrokes, exactKey)) continue;
      }
    } else if (needle.length > 0) {
      const meta = validMeta(metas[i]!, binding);
      if (meta !== metas[i]) metas[i] = meta;
      if (!hasNull) {
        if (!meta.haystack.includes(needle)) continue;
      } else {
        const fields = meta.lowerFields;
        let matched = false;
        for (let f = 0; f < fields.length; f += 1) {
          if (fields[f]!.includes(needle)) {
            matched = true;
            break;
          }
        }
        if (!matched) continue;
      }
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
  for (let i = 0; i < bindings.length; i += 1) {
    const binding = bindings[i]!;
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
  const ids: string[] = [];
  const index = new Map<string, number>();
  for (let i = 0; i < rows.length; i += 1) {
    const id = identity(rows[i]!);
    ids.push(id);
    index.set(id, i);
  }
  return { rows, ids, index };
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

// Compile-time exhaustiveness guard: adding a field to `Binding` fails to compile here until it is
// also checked in `sameBindingWithMapped`.
const BINDING_FIELDS: Record<keyof Binding, true> = {
  id: true,
  key: true,
  display: true,
  command: true,
  title: true,
  when: true,
  args: true,
  source: true,
  conflicts: true,
  removed: true,
  unset: true,
  removedBy: true,
  heldElsewhere: true,
  takesAll: true,
  category: true,
};
void BINDING_FIELDS;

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
  if (!previous.length) return next.slice();
  const held = new Map<string, Binding>();
  let heldDup: Map<string, Binding[]> | null = null;
  let most = -1;
  for (let i = 0; i < previous.length; i += 1) {
    const binding = previous[i]!;
    const id = identity(binding);
    if (!held.has(id)) {
      held.set(id, binding);
    } else {
      if (heldDup === null) heldDup = new Map<string, Binding[]>();
      let list = heldDup.get(id);
      if (!list) {
        list = [];
        heldDup.set(id, list);
      }
      list.push(binding);
    }
    if (binding.id > most) most = binding.id;
  }

  const nextLen = next.length;
  const olds: (Binding | undefined)[] = [];
  const seenFirst = new Set<string>();
  let seenDup: Map<string, number> | null = null;
  // Wire id to page id.
  let fresh = most + 1;
  const ids = new Map<number, number>();
  for (let i = 0; i < nextLen; i += 1) {
    const binding = next[i]!;
    const id = identity(binding);
    let old: Binding | undefined;
    if (!seenFirst.has(id)) {
      seenFirst.add(id);
      old = held.get(id);
    } else if (heldDup !== null) {
      if (seenDup === null) seenDup = new Map<string, number>();
      const nth = seenDup.get(id) ?? 0;
      seenDup.set(id, nth + 1);
      old = heldDup.get(id)?.[nth];
    }
    olds.push(old);
    ids.set(binding.id, old ? old.id : fresh++);
  }

  const out: Binding[] = [];
  for (let i = 0; i < nextLen; i += 1) {
    const binding = next[i]!;
    const mappedId = ids.get(binding.id)!;
    const old = olds[i];
    if (old !== undefined && sameBindingWithMapped(old, binding, mappedId, ids)) {
      out.push(old);
      continue;
    }
    const rawConflicts = binding.conflicts;
    const conflicts: number[] = [];
    for (let j = 0; j < rawConflicts.length; j += 1) {
      const mapped = ids.get(rawConflicts[j]!);
      if (mapped !== undefined) conflicts.push(mapped);
    }
    out.push({ ...binding, id: mappedId, conflicts });
  }
  return out;
}

function sameOptionalKey(old: Binding, binding: Binding, key: keyof Binding): boolean {
  const a = old[key];
  const b = binding[key];
  if (a !== b) return false;
  if (a !== undefined) return true;
  return Object.prototype.hasOwnProperty.call(old, key) === Object.prototype.hasOwnProperty.call(binding, key);
}

function sameBindingWithMapped(
  old: Binding,
  binding: Binding,
  mappedId: number,
  ids: ReadonlyMap<number, number>,
): boolean {
  if (
    old.id !== mappedId ||
    old.title !== binding.title ||
    old.command !== binding.command ||
    old.key !== binding.key ||
    old.display !== binding.display ||
    old.when !== binding.when ||
    old.source !== binding.source ||
    !sameOptionalKey(old, binding, "removed") ||
    !sameOptionalKey(old, binding, "unset") ||
    !sameOptionalKey(old, binding, "removedBy") ||
    !sameOptionalKey(old, binding, "heldElsewhere") ||
    !sameOptionalKey(old, binding, "takesAll") ||
    !sameOptionalKey(old, binding, "category")
  ) {
    return false;
  }
  if (old.args !== binding.args) {
    if (old.args === undefined || binding.args === undefined || !sameJson(old.args, binding.args)) return false;
  } else if (
    old.args === undefined &&
    Object.prototype.hasOwnProperty.call(old, "args") !== Object.prototype.hasOwnProperty.call(binding, "args")
  ) {
    return false;
  }
  const oldConflicts = old.conflicts;
  const rawConflicts = binding.conflicts;
  let k = 0;
  for (let j = 0; j < rawConflicts.length; j += 1) {
    const mapped = ids.get(rawConflicts[j]!);
    if (mapped !== undefined) {
      if (k >= oldConflicts.length || oldConflicts[k] !== mapped) return false;
      k += 1;
    }
  }
  return k === oldConflicts.length;
}

/** Keeps a selection whose row is still shown; else nothing is selected. */
export function reconcileSelection(rows: readonly Binding[], selection: string | undefined): string | undefined {
  if (selection === undefined) return undefined;
  const i1 = selection.indexOf("\u0000");
  const i2 = i1 >= 0 ? selection.indexOf("\u0000", i1 + 1) : -1;
  const i3 = i2 >= 0 ? selection.indexOf("\u0000", i2 + 1) : -1;
  if (i3 >= 0 && selection.indexOf("\u0000", i3 + 1) < 0) {
    const wantSrc = selection.slice(0, i1);
    const wantCmd = selection.slice(i1 + 1, i2);
    const wantKey = selection.slice(i2 + 1, i3);
    const wantWhen = selection.slice(i3 + 1);
    for (let i = 0; i < rows.length; i += 1) {
      const row = rows[i]!;
      if (
        row.command === wantCmd &&
        row.key === wantKey &&
        (row.removed ? "removed" : row.source) === wantSrc &&
        (row.when ?? "") === wantWhen
      ) {
        return selection;
      }
    }
    return undefined;
  }
  for (let i = 0; i < rows.length; i += 1) {
    if (identity(rows[i]!) === selection) return selection;
  }
  return undefined;
}

/** A `when` text from the inline editor: blank means no condition. */
export function normalizeWhen(text: string): string | null {
  const trimmed = text.trim();
  return trimmed ? trimmed : null;
}
