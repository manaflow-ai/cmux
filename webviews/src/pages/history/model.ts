// Pure presentation model of the History page (plans/cmux-next/react-pages.md 2.4): filter chips,
// grouping, row text, row menus, selection. The provider filters entries (kinds, search tokens,
// range); the page groups and presents them. Behavior matches the Swift page it replaces
// (CmuxNextHistory/HistoryPageModel.swift, HistoryQuery.swift HistoryGrouping, HistoryPageRow.swift).
import type { HistoryActor, HistoryEntry, HistoryKind, HistoryRange } from "./types";
import { intl } from "../../ui/intl";

export type HistoryFilter = "all" | "pages" | "locations" | "commands" | "agents" | "closed";

export const HISTORY_FILTERS: readonly HistoryFilter[] = ["all", "pages", "locations", "commands", "agents", "closed"];

export type HistoryGrouping = "day" | "workspace" | "machine";

export const HISTORY_GROUPINGS: readonly HistoryGrouping[] = ["day", "workspace", "machine"];

/** The Swift page loads at most this many entries. */
export const PAGE_LIMIT = 1000;

/**
 * The kinds a chip shows (empty: every kind). Clear History clears exactly these kinds under every
 * chip: the daemon owns each kind, the location trail included (cx-hnmbt.12).
 */
export function filterKinds(filter: HistoryFilter): HistoryKind[] {
  switch (filter) {
    case "all":
      return [];
    case "pages":
      return ["page"];
    case "locations":
      return ["location"];
    case "commands":
      return ["command"];
    case "agents":
      return ["agent"];
    case "closed":
      return ["closed"];
  }
}

export interface HistoryGroup {
  id: string;
  /** The local day's start for `day`, else the newest entry's time. */
  at_ms: number;
  /** The workspace or machine name; absent for `day` and for entries without one. */
  name?: string;
  entries: HistoryEntry[];
}

/** Start of the local day that contains `ms`. */
export function localDayStart(ms: number): number {
  const date = new Date(ms);
  return new Date(date.getFullYear(), date.getMonth(), date.getDate()).getTime();
}

/**
 * Groups entries (already newest first), keeping their order inside each group; groups are
 * ordered by their newest entry.
 */
export function groupEntries(entries: readonly HistoryEntry[], grouping: HistoryGrouping): HistoryGroup[] {
  if (entries.length === 0) return [];
  if (grouping === "day") {
    const groups = new Map<number, HistoryGroup>();
    // Cache the current local day window [dayStart, nextDayStart) — DST-safe via local midnight
    // boundaries — so consecutive entries on the same day avoid allocating Date objects.
    let cachedStart = Number.NaN;
    let cachedEnd = Number.NaN;
    let cachedGroup: HistoryGroup | undefined;
    for (let i = 0; i < entries.length; i += 1) {
      const entry = entries[i]!;
      const ms = entry.at_ms;
      if (ms >= cachedStart && ms < cachedEnd && cachedGroup) {
        cachedGroup.entries.push(entry);
        continue;
      }
      const date = new Date(ms);
      const year = date.getFullYear();
      const month = date.getMonth();
      const day = date.getDate();
      const start = new Date(year, month, day).getTime();
      const end = new Date(year, month, day + 1).getTime();
      let group = groups.get(start);
      if (!group) {
        group = { id: `day:${start}`, at_ms: start, name: undefined, entries: [] };
        groups.set(start, group);
      }
      group.entries.push(entry);
      if (Number.isFinite(start) && Number.isFinite(end) && end > start) {
        cachedStart = start;
        cachedEnd = end;
        cachedGroup = group;
      } else {
        cachedStart = Number.NaN;
        cachedEnd = Number.NaN;
        cachedGroup = undefined;
      }
    }
    return [...groups.values()];
  }
  const groups = new Map<string, HistoryGroup>();
  const prefix = grouping === "workspace" ? "workspace:" : "machine:";
  for (let i = 0; i < entries.length; i += 1) {
    const entry = entries[i]!;
    const name = (grouping === "workspace" ? entry.workspace : entry.machine) || undefined;
    const key = name ? `${prefix}${name}` : prefix;
    let group = groups.get(key);
    if (!group) {
      group = { id: key, at_ms: entry.at_ms, name, entries: [] };
      groups.set(key, group);
    }
    group.entries.push(entry);
  }
  return [...groups.values()];
}

/**
 * The reply's entries, each one that did not change kept as the object the page already holds: a
 * reply re-sends the whole list, and a memoized row draws again only for the entry that changed.
 */
export function keepUnchanged(previous: readonly HistoryEntry[], next: readonly HistoryEntry[]): HistoryEntry[] {
  if (previous.length === 0) return [...next];
  const held = new Map<string, HistoryEntry>();
  for (let i = 0; i < previous.length; i += 1) {
    const entry = previous[i]!;
    held.set(entry.id, entry);
  }
  const out: HistoryEntry[] = [];
  for (let i = 0; i < next.length; i += 1) {
    const entry = next[i]!;
    const old = held.get(entry.id);
    out.push(old && sameEntry(old, entry) ? old : entry);
  }
  return out;
}

function sameEntry(a: HistoryEntry, b: HistoryEntry): boolean {
  const left = a as unknown as Record<string, unknown>;
  const right = b as unknown as Record<string, unknown>;
  let leftCount = 0;
  for (const key in left) {
    if (!Object.prototype.hasOwnProperty.call(left, key)) continue;
    leftCount += 1;
    if (!Object.prototype.hasOwnProperty.call(right, key) || left[key] !== right[key]) return false;
  }
  let rightCount = 0;
  for (const key in right) {
    if (Object.prototype.hasOwnProperty.call(right, key)) rightCount += 1;
  }
  return leftCount === rightCount;
}

/** One windowed item: a group's header, or an entry's row (`row` is its place among all entries). */
export type ListItem = { kind: "group"; group: HistoryGroup } | { kind: "row"; entry: HistoryEntry; row: number };

export interface ListModel {
  items: ListItem[];
  entries: HistoryEntry[];
  /** Entry id to its item and row index: a selection or a key press finds its row without a scan. */
  place: Map<string, { item: number; row: number }>;
}

/** Built once per reply or grouping, not per render, selection or key press. */
export function listModel(groups: readonly HistoryGroup[]): ListModel {
  const items: ListItem[] = [];
  const entries: HistoryEntry[] = [];
  const place = new Map<string, { item: number; row: number }>();
  for (const group of groups) {
    items.push({ kind: "group", group });
    for (const entry of group.entries) {
      place.set(entry.id, { item: items.length, row: entries.length });
      items.push({ kind: "row", entry, row: entries.length });
      entries.push(entry);
    }
  }
  return { items, entries, place };
}

/** The entry `offset` rows from the selection (Swift `moveSelection`), by the index map. */
export function moved(list: ListModel, selection: string | undefined, offset: number): string | undefined {
  const { entries } = list;
  if (!entries.length) return selection;
  const row = selection === undefined ? undefined : list.place.get(selection)?.row;
  const index = row ?? (offset > 0 ? -1 : entries.length);
  return entries[Math.max(0, Math.min(entries.length - 1, index + offset))]!.id;
}

/** The entry Return opens: the selection, else the first row. */
export function target(list: ListModel, selection: string | undefined): HistoryEntry | undefined {
  const row = selection === undefined ? undefined : list.place.get(selection)?.row;
  return list.entries[row ?? 0];
}

/** "detail · machine", or undefined when the entry has neither. */
export function rowDetail(entry: HistoryEntry): string | undefined {
  const { detail, machine } = entry;
  if (detail && machine) return `${detail} · ${machine}`;
  return detail || machine || undefined;
}

export type RowBadge = "offline" | "current" | "running";

export function rowBadge(entry: HistoryEntry): RowBadge | undefined {
  if (!entry.available) return "offline";
  if (entry.kind === "location" && entry.current) return "current";
  if (entry.kind === "agent" && entry.running) return "running";
  return undefined;
}

export type MenuAction =
  | { kind: "open"; label: string; newTab: boolean }
  | { kind: "copy"; label: string; text: string }
  | { kind: "removeSite"; label: string }
  | { kind: "remove"; label: string };

export interface MenuItem {
  action: MenuAction;
  destructive: boolean;
  separatorBefore: boolean;
}

/** String keys of the History table (CmuxNextHistory/Resources/Localizable.xcstrings). */
export const MenuLabel = {
  open: "menu.open",
  openInNewTab: "menu.openInNewTab",
  copyURL: "menu.copyURL",
  removeSite: "menu.removeSite",
  goTo: "menu.goTo",
  reopen: "menu.reopen",
  resume: "menu.resume",
  copySessionID: "menu.copySessionID",
  runAgain: "menu.runAgain",
  copyCommand: "menu.copyCommand",
  remove: "menu.remove",
} as const;

/** The row's context menu, by kind (Swift `HistoryPageMenu`). Labels are string keys. */
export function menuItems(entry: HistoryEntry): MenuItem[] {
  const items: MenuItem[] = [];
  const add = (action: MenuAction, destructive = false, separatorBefore = false) =>
    items.push({ action, destructive, separatorBefore });
  switch (entry.kind) {
    case "page":
      add({ kind: "open", label: MenuLabel.open, newTab: false });
      add({ kind: "open", label: MenuLabel.openInNewTab, newTab: true });
      if (entry.url) add({ kind: "copy", label: MenuLabel.copyURL, text: entry.url });
      add({ kind: "removeSite", label: MenuLabel.removeSite }, true, true);
      break;
    case "location":
      add({ kind: "open", label: MenuLabel.goTo, newTab: false });
      break;
    case "closed":
      add({ kind: "open", label: MenuLabel.reopen, newTab: false });
      if (entry.url) add({ kind: "copy", label: MenuLabel.copyURL, text: entry.url });
      break;
    case "agent":
      add({ kind: "open", label: MenuLabel.resume, newTab: false });
      if (entry.session_id) add({ kind: "copy", label: MenuLabel.copySessionID, text: entry.session_id });
      break;
    case "command":
      if (entry.command) {
        add({ kind: "open", label: MenuLabel.runAgain, newTab: false });
        add({ kind: "copy", label: MenuLabel.copyCommand, text: entry.command });
      }
      break;
  }
  add({ kind: "remove", label: MenuLabel.remove }, true);
  return items;
}

// Punycode-safe fast path for clean ASCII http(s) hostnames without allocating `new URL()`.
const FAST_SITE_HOST_RE =
  /^https?:\/\/((?:localhost|(?!xn--)[a-z0-9-]+(?:\.(?!xn--)[a-z0-9-]+)*\.(?!xn--)[a-z][a-z0-9-]*))(?::(\d{1,5}))?(?:[/?#]|$)/i;

/** The host of a page entry's URL, for "Remove All from This Site". */
export function siteHost(entry: HistoryEntry): string | undefined {
  if (entry.kind !== "page" || !entry.url) return undefined;
  const fast = FAST_SITE_HOST_RE.exec(entry.url);
  if (fast && (fast[2] === undefined || Number(fast[2]) <= 65_535)) return fast[1]!.toLowerCase();
  try {
    return new URL(entry.url).hostname || undefined;
  } catch {
    return undefined;
  }
}

/** After a reload: a selection whose entry is gone moves to the first entry. */
export function reconcileSelection(
  entries: readonly HistoryEntry[],
  selection: string | undefined,
): string | undefined {
  if (selection === undefined) return undefined;
  for (let i = 0; i < entries.length; i += 1) {
    if (entries[i]!.id === selection) return selection;
  }
  return entries[0]?.id;
}

/** Whether the row's primary action can run (Swift: restore refused while the machine is offline). */
export function canOpen(entry: HistoryEntry): boolean {
  return entry.available && (entry.kind !== "command" || !!entry.command);
}

export const FilterLabel: Record<HistoryFilter, string> = {
  all: "filter.all",
  pages: "filter.pages",
  locations: "filter.locations",
  commands: "filter.commands",
  agents: "filter.agents",
  closed: "filter.closed",
};

export const GroupingLabel: Record<HistoryGrouping, string> = {
  day: "group.day",
  workspace: "group.workspace",
  machine: "group.machine",
};

export const ActorLabel: Record<HistoryActor, string> = {
  mine: "actor.mine",
  agents: "actor.agents",
  all: "actor.all",
};

export const RangeLabel: Record<HistoryRange, string> = {
  hour: "range.hour",
  today: "range.today",
  week: "range.week",
  month: "range.month",
  all: "range.all",
};

export const BadgeLabel: Record<RowBadge, string> = {
  offline: "row.offline",
  current: "row.current",
  running: "row.running",
};

/**
 * A group header: relative day ("Today", "Yesterday") or the full date for `day`; the name, else
 * "No Workspace" / "This Mac".
 */
export function groupTitle(
  group: HistoryGroup,
  grouping: HistoryGrouping,
  t: (key: string) => string,
  language: string,
  nowMs: number,
): string {
  if (grouping === "workspace") return group.name ?? t("group.noWorkspace");
  if (grouping === "machine") return group.name ?? t("group.thisMac");
  const days = Math.round((localDayStart(nowMs) - group.at_ms) / 86_400_000);
  if (days === 0 || days === 1) {
    const text = intl.RelativeTimeFormat(language, { numeric: "auto" }).format(-days, "day");
    return text.charAt(0).toLocaleUpperCase(language) + text.slice(1);
  }
  return intl.DateTimeFormat(language, { dateStyle: "full" }).format(group.at_ms);
}

export function rowTime(entry: HistoryEntry, language: string): string {
  return intl.DateTimeFormat(language, { timeStyle: "short" }).format(entry.at_ms);
}
