// The pure model of the path picker (PathPicker.tsx): which rows a folder level shows, in which
// order, the breadcrumb, and what a key does. The app's palette folder and file picker follows the
// same rules (plans/cmux-next/diff-host.md, "Empty state"), so this file is its reference.
import { fuzzyFilter } from "./fuzzy";
import { isMarkdownName, type PickerEntry, type PickerMode } from "./ops";
import { intl } from "../ui/intl";

export interface PickerRow extends PickerEntry {
  recent: boolean;
}

/** Rows to render at most; the rest are reached by typing. */
export const PICKER_ROW_LIMIT = 300;

function stripTrailingSlashes(path: string): string {
  let end = path.length;
  while (end > 0 && path.charCodeAt(end - 1) === 47) end -= 1;
  return end === path.length ? path : path.slice(0, end);
}

/**
 * The rows of one level: folders (and markdown files in file mode), recent ones first, then
 * folders before files, then by name; then the fuzzy query filters and ranks them.
 */
function matchesFuzzySubseq(wanted: string, ascii: boolean, name: string): boolean {
  const lower = name.toLowerCase();
  let from = 0;
  if (ascii) {
    for (let i = 0; i < wanted.length; i += 1) {
      const idx = lower.indexOf(wanted[i]!, from);
      if (idx < 0) return false;
      from = idx + 1;
    }
    return true;
  }
  for (const ch of wanted) {
    const idx = lower.indexOf(ch, from);
    if (idx < 0) return false;
    from = idx + 1;
  }
  return true;
}

function isAscii(value: string): boolean {
  for (let i = 0; i < value.length; i += 1) {
    if (value.charCodeAt(i) >= 128) return false;
  }
  return true;
}

export function pickerRows(
  entries: readonly PickerEntry[],
  query: string,
  mode: PickerMode,
  recent: ReadonlySet<string>,
): PickerRow[] {
  const allowDot = query.charCodeAt(0) === 46;
  const anyFile = mode === "anyFile";
  const mdFile = mode === "file";
  const hasRecent = recent.size > 0;
  const wanted = query ? query.toLowerCase() : "";
  const wantedAscii = wanted ? isAscii(wanted) : true;
  const rows: PickerRow[] = [];
  for (let i = 0; i < entries.length; i += 1) {
    const entry = entries[i]!;
    if (!allowDot && entry.name.charCodeAt(0) === 46) continue;
    if (entry.kind !== "dir" && !anyFile && !(mdFile && isMarkdownName(entry.name))) continue;
    if (wanted && !matchesFuzzySubseq(wanted, wantedAscii, entry.name)) continue;
    rows.push({ ...entry, recent: hasRecent && recent.has(entry.path) });
  }
  if (rows.length > 1) {
    const collator = intl.Collator(undefined, { numeric: true, sensitivity: "base" });
    rows.sort(
      (a, b) =>
        (b.recent ? 1 : 0) - (a.recent ? 1 : 0) ||
        (b.kind === "dir" ? 1 : 0) - (a.kind === "dir" ? 1 : 0) ||
        collator.compare(a.name, b.name),
    );
  }
  return fuzzyFilter(rows, query, (row) => row.name);
}

/** The recent paths a picker sorts first: each item, and for files also its folder. */
export function recentPathSet(paths: readonly string[], mode: PickerMode): Set<string> {
  const set = new Set<string>();
  const includeParent = mode !== "folder";
  for (let i = 0; i < paths.length; i += 1) {
    const path = paths[i]!;
    set.add(path);
    if (includeParent) set.add(parentPath(path) ?? path);
  }
  return set;
}

/** The folder above `path`, or null at `/`. */
export function parentPath(path: string): string | null {
  if (path === "/" || path === "") return null;
  const trimmed = stripTrailingSlashes(path);
  const index = trimmed.lastIndexOf("/");
  return index <= 0 ? "/" : trimmed.slice(0, index);
}

export interface Crumb {
  label: string;
  path: string;
}

function appendCrumbs(crumbs: Crumb[], source: string, startIndex: number, initial: string): Crumb[] {
  let current = initial;
  let pos = startIndex;
  const len = source.length;
  while (pos < len) {
    while (pos < len && source.charCodeAt(pos) === 47) pos += 1;
    if (pos >= len) break;
    const slash = source.indexOf("/", pos);
    const end = slash < 0 ? len : slash;
    const part = source.slice(pos, end);
    current = `${current}/${part}`;
    crumbs.push({ label: part, path: current });
    pos = end + 1;
  }
  return crumbs;
}

/** The breadcrumb of `path`: `~` and the folders below home, or `/` and every folder. */
export function breadcrumb(path: string, home: string | null): Crumb[] {
  const base = home ? stripTrailingSlashes(home) : null;
  if (base && (path === base || (path.startsWith(base) && path.charCodeAt(base.length) === 47))) {
    return appendCrumbs([{ label: "~", path: base }], path, base.length, base);
  }
  return appendCrumbs([{ label: "/", path: "/" }], path, 0, "");
}

// The key table lives with the drill-down widget (ui/drillKeys.ts); the palette picker reads it here.
export {
  drillKeyAction as pickerKeyAction,
  type DrillAction as PickerAction,
  type DrillKey as PickerKey,
} from "../ui/drillKeys";

/** Whether a query is a path: it starts with `/` or `~/` (path mode). `~` alone is text. */
export function isPathQuery(query: string): boolean {
  return query.startsWith("/") || query.startsWith("~/");
}

export interface PathQuery {
  /** The folder part as typed, up to and with its last `/` (`~/fun/`). */
  typed: string;
  /** The folder to list (`~/` is home). */
  dir: string;
  /** The segment after the last `/`, being typed (`cm`). */
  rest: string;
}

/**
 * A path query split into the folder to list and the segment being typed: `~/fun/cm` lists
 * `<home>/fun` and completes `cm`; `/` lists the root. `~/` before any listing named home is
 * `"~"`, which the host resolves (`cmux.picker.list {path: "~"}`). Null when not a path.
 */
export function pathQuery(query: string, home: string | null): PathQuery | null {
  if (!isPathQuery(query)) return null;
  const cut = query.lastIndexOf("/");
  const typed = query.slice(0, cut + 1);
  const rest = query.slice(cut + 1);
  const base = home !== null ? stripTrailingSlashes(home) : "~";
  const head = typed.slice(0, -1);
  const dir = head.charCodeAt(0) === 126 ? `${base}${head.slice(1)}` : head;
  return { typed, dir: dir === "" ? "/" : stripTrailingSlashes(dir) || "/", rest };
}

/**
 * The entries of a path query's folder that complete its segment: a case-insensitive prefix, in
 * the listing's order (folders first, Finder order); dot entries only for a segment starting `.`.
 */
export function pathCompletions(rows: readonly PickerRow[], rest: string): PickerRow[] {
  const allowDot = rest.charCodeAt(0) === 46;
  const wanted = rest.toLowerCase();
  const out: PickerRow[] = [];
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    if (!allowDot && row.name.charCodeAt(0) === 46) continue;
    if (wanted.length === 0 || row.name.toLowerCase().startsWith(wanted)) out.push(row);
  }
  return out;
}

/** The query after completing `row` in path mode: a folder ends in `/`, so its entries follow. */
export function completedQuery(path: PathQuery, row: PickerEntry): string {
  return `${path.typed}${row.name}${row.kind === "dir" ? "/" : ""}`;
}

/** The path query that shows folder `path` (home written as `~`), ending in `/`. */
export function folderQuery(path: string, home: string | null): string {
  const base = home ? stripTrailingSlashes(home) : null;
  if (base && (path === base || (path.startsWith(base) && path.charCodeAt(base.length) === 47)))
    return `~${path.slice(base.length)}/`;
  return path === "/" ? "/" : `${path}/`;
}

/** The kinds of place `cmux.picker.locations` answers, in its order (R89 Locations). */
export type PickerPlaceKind = "workspace" | "home" | "desktop" | "documents" | "downloads" | "iCloudDrive" | "pinned";

export interface PickerPlace {
  kind: PickerPlaceKind;
  path: string;
}

const PLACE_KINDS = new Set<string>([
  "workspace",
  "home",
  "desktop",
  "documents",
  "downloads",
  "iCloudDrive",
  "pinned",
]);

/**
 * The places of a `cmux.picker.locations` answer (`{locations: [{kind, path}]}`), in the host's
 * order, each folder once; malformed rows are dropped.
 */
export function parsePickerPlaces(value: unknown): PickerPlace[] {
  const rows = (value as { locations?: unknown } | null)?.locations;
  if (!Array.isArray(rows)) return [];
  const seen = new Set<string>();
  const out: PickerPlace[] = [];
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i] as Partial<PickerPlace> | null;
    if (!row || typeof row.path !== "string" || row.path === "" || !PLACE_KINDS.has(String(row.kind))) continue;
    const path = row.path.length > 1 ? stripTrailingSlashes(row.path) : row.path;
    if (seen.has(path)) continue;
    seen.add(path);
    out.push({ kind: row.kind as PickerPlaceKind, path });
  }
  return out;
}

/** The standard places under `home` (the fallback when the host answers no locations). */
export function standardPlaces(home: string | null): PickerPlace[] {
  if (!home) return [];
  const base = stripTrailingSlashes(home);
  return [
    { kind: "home", path: base },
    { kind: "desktop", path: `${base}/Desktop` },
    { kind: "documents", path: `${base}/Documents` },
    { kind: "downloads", path: `${base}/Downloads` },
  ];
}
