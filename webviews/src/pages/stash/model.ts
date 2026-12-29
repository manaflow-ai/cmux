// The Stashed Tabs page's pure presentation: OneTab text parsing, search over the groups, and the
// row texts. No IO; the store (store.ts) owns state and intents. Bun tests drive it directly.
import type {
  StashGroup,
  StashImportGroup,
  StashImportTab,
  StashMember,
  StashRecord,
  StashWorkspaceTab,
} from "./types";
import { sameJson, sameJsonObjectsWithoutKey } from "../../sameJson";

/** Most tabs one imported group takes (`stash.import`); a longer group is split. */
export const MAX_IMPORT_TABS = 1000;
/** Most groups one import takes; the rest are dropped. */
export const MAX_IMPORT_GROUPS = 1000;
const MAX_URL_BYTES = 8192;
const MAX_TITLE_BYTES = 1024;

const COMBINING_MARKS_RE = /\p{M}/gu;

/** Whether `text` encodes to at most `max` UTF-8 bytes (matching TextEncoder including lone surrogates). */
function utf8Fits(text: string, max: number): boolean {
  if (text.length * 3 <= max) return true;
  if (text.length > max) return false;
  let bytes = 0;
  const len = text.length;
  for (let i = 0; i < len; i += 1) {
    const code = text.charCodeAt(i);
    if (code <= 0x7f) {
      bytes += 1;
    } else if (code <= 0x7ff) {
      bytes += 2;
    } else if (code >= 0xd800 && code <= 0xdbff && i + 1 < len) {
      const next = text.charCodeAt(i + 1);
      if (next >= 0xdc00 && next <= 0xdfff) {
        bytes += 4;
        i += 1;
      } else {
        bytes += 3;
      }
    } else {
      bytes += 3;
    }
    if (bytes > max) return false;
  }
  return true;
}

/** `title` cut on a code point boundary to `max` UTF-8 bytes (the daemon refuses longer ones). */
function capped(title: string, max = MAX_TITLE_BYTES): string {
  // Every UTF-16 code unit encodes to at most 3 UTF-8 bytes (surrogate pairs are 2 units -> 4 bytes).
  if (title.length * 3 <= max) return title;
  let bytes = 0;
  const len = title.length;
  let i = 0;
  while (i < len) {
    const code = title.charCodeAt(i);
    let step = 1;
    let charBytes = 3;
    if (code <= 0x7f) {
      charBytes = 1;
    } else if (code <= 0x7ff) {
      charBytes = 2;
    } else if (code >= 0xd800 && code <= 0xdbff && i + 1 < len) {
      const next = title.charCodeAt(i + 1);
      if (next >= 0xdc00 && next <= 0xdfff) {
        charBytes = 4;
        step = 2;
      }
    }
    if (bytes + charBytes > max) return title.slice(0, i);
    bytes += charBytes;
    i += step;
  }
  return title;
}

function tab(line: string): StashImportTab | undefined {
  // `url | ` (an empty title) lost its space to the line trim.
  const text = line.endsWith(" |") ? `${line} ` : line;
  const split = text.indexOf(" | ");
  const url = (split < 0 ? text : text.slice(0, split)).trim();
  if (!url || !utf8Fits(url, MAX_URL_BYTES)) return undefined;
  const title = split < 0 ? "" : capped(text.slice(split + 3).trim());
  return title ? { url, title } : { url };
}

/** OneTab's "Export URLs" text: one `url | title` line per tab, groups separated by blank lines. A
 * line without ` | ` is a bare address. Every non-empty line is kept (the daemon keeps only
 * http(s) pages); sizes are capped to what `stash.import` accepts. */
export function parseOneTab(text: string): StashImportGroup[] {
  const groups: StashImportGroup[] = [];
  let current: StashImportTab[] = [];
  const close = () => {
    for (let start = 0; start < current.length && groups.length < MAX_IMPORT_GROUPS; start += MAX_IMPORT_TABS) {
      groups.push({ tabs: current.slice(start, start + MAX_IMPORT_TABS) });
    }
    current = [];
  };
  const len = text.length;
  let pos = 0;
  while (pos < len && groups.length < MAX_IMPORT_GROUPS) {
    let end = pos;
    while (end < len) {
      const c = text.charCodeAt(end);
      if (c === 10 || c === 13) break;
      end += 1;
    }
    const line = text.slice(pos, end).trim();
    if (end < len) {
      pos = text.charCodeAt(end) === 13 && end + 1 < len && text.charCodeAt(end + 1) === 10 ? end + 2 : end + 1;
    } else {
      pos = len;
    }
    if (!line) {
      if (current.length > 0) close();
      continue;
    }
    const parsed = tab(line);
    if (parsed) current.push(parsed);
  }
  if (current.length > 0 && groups.length < MAX_IMPORT_GROUPS) close();
  return groups;
}

/** A `stash.list` record with its time as a number (`cmux.protocol/2` sends decimals as strings). */
export function normalized(record: StashRecord): StashGroup {
  return { ...record, created_at_ms: Number(record.created_at_ms) };
}

function isAscii(text: string): boolean {
  for (let i = 0; i < text.length; i += 1) {
    if (text.charCodeAt(i) >= 0x80) return false;
  }
  return true;
}

/** Case, diacritic and width insensitive, as the Swift page's `localizedStandardContains`. */
export function fold(text: string): string {
  // ASCII has no NFKD decompositions or combining marks (\p{M}); skip normalization + regex pass.
  if (isAscii(text)) return text.toLocaleLowerCase();
  return text.normalize("NFKD").replace(COMBINING_MARKS_RE, "").toLocaleLowerCase();
}

export function isWorkspace(member: StashMember): boolean {
  return member.kind === "workspace";
}

/** A workspace's tab titles (else its pages' addresses); none for a page. */
export function workspaceTabs(member: StashMember): string[] {
  if (!isWorkspace(member)) return [];
  const tabs = member.tabs;
  if (!tabs || tabs.length === 0) return [];
  const out: string[] = [];
  for (let i = 0; i < tabs.length; i += 1) {
    const entry = tabs[i]!;
    const label = entry.title || entry.url;
    if (label) out.push(label);
  }
  return out;
}

/** The row's title: the page title, else its address; a workspace's name, else `untitled`. */
export function memberTitle(member: StashMember, untitledWorkspace: string): string {
  if (isWorkspace(member)) return member.name || member.title || untitledWorkspace;
  return member.title || member.url || "";
}

/** Fast path for canonical lowercase `http(s)://domain/...` URLs without ports, userinfo, or IPv4/punycode edge cases. */
function plainHttpHost(url: string): string | undefined {
  let start = 0;
  if (url.startsWith("https://")) start = 8;
  else if (url.startsWith("http://")) start = 7;
  else return undefined;
  const len = url.length;
  let end = start;
  let lastLabelStart = start;
  let prevDot = true;
  while (end < len) {
    const c = url.charCodeAt(end);
    if (c === 47 || c === 63 || c === 35) break; // / ? #
    if (c === 46) {
      if (prevDot) return undefined; // leading dot or ".."
      prevDot = true;
      lastLabelStart = end + 1;
    } else if ((c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c === 45) {
      prevDot = false;
    } else {
      return undefined;
    }
    end += 1;
  }
  // Reject empty host, trailing dot, or numeric final label (which WHATWG URL parses as IPv4).
  if (end === start || prevDot) return undefined;
  const lastFirst = url.charCodeAt(lastLabelStart);
  if (lastFirst < 97 || lastFirst > 122) return undefined;
  const host = url.slice(start, end);
  if (host.includes("xn--")) return undefined;
  return host;
}

/** A page's host, shown after its title; nil for a workspace or an address without one. */
export function memberHost(member: StashMember): string | undefined {
  if (isWorkspace(member) || !member.url) return undefined;
  const fast = plainHttpHost(member.url);
  if (fast !== undefined) return fast;
  try {
    return new URL(member.url).host || undefined;
  } catch {
    return undefined;
  }
}

interface MemberFoldCache {
  readonly title: string | undefined;
  readonly url: string | undefined;
  readonly name: string | undefined;
  readonly foldedTitle: string;
  readonly foldedUrl: string;
  readonly foldedName: string;
  readonly haystack: string;
}

interface TabFoldCache {
  readonly title: string | undefined;
  readonly url: string | undefined;
  readonly foldedTitle: string;
  readonly foldedUrl: string;
  readonly haystack: string;
}

interface GroupSearchEntry {
  group: StashGroup;
  name: string | undefined;
  foldedName: string;
  membersRef: readonly StashMember[];
  members: MemberFoldCache[];
}

interface GroupsSearchCache {
  readonly length: number;
  readonly first: StashGroup | undefined;
  readonly last: StashGroup | undefined;
  readonly entries: GroupSearchEntry[];
}

const groupsSearchCache = new WeakMap<readonly StashGroup[], GroupsSearchCache>();
const tabFoldCache = new WeakMap<StashWorkspaceTab, TabFoldCache>();

function buildMemberFold(member: StashMember): MemberFoldCache {
  const foldedTitle = member.title ? fold(member.title) : "";
  const foldedUrl = member.url ? fold(member.url) : "";
  const foldedName = member.name ? fold(member.name) : "";
  return {
    title: member.title,
    url: member.url,
    name: member.name,
    foldedTitle,
    foldedUrl,
    foldedName,
    haystack: `${foldedTitle}\u0000${foldedUrl}\u0000${foldedName}`,
  };
}

function buildGroupSearchEntry(group: StashGroup): GroupSearchEntry {
  const members: MemberFoldCache[] = [];
  for (let i = 0; i < group.members.length; i += 1) {
    members.push(buildMemberFold(group.members[i]!));
  }
  return {
    group,
    name: group.name,
    foldedName: group.name ? fold(group.name) : "",
    membersRef: group.members,
    members,
  };
}

function getGroupsSearchCache(groups: readonly StashGroup[]): GroupsSearchCache {
  const len = groups.length;
  const first = len > 0 ? groups[0] : undefined;
  const last = len > 0 ? groups[len - 1] : undefined;
  const cached = groupsSearchCache.get(groups);
  if (cached !== undefined && cached.length === len && cached.first === first && cached.last === last) {
    return cached;
  }
  const entries: GroupSearchEntry[] = [];
  for (let i = 0; i < len; i += 1) {
    entries.push(buildGroupSearchEntry(groups[i]!));
  }
  const next: GroupsSearchCache = { length: len, first, last, entries };
  groupsSearchCache.set(groups, next);
  return next;
}

function foldedTab(entry: StashWorkspaceTab): TabFoldCache {
  const cached = tabFoldCache.get(entry);
  if (cached !== undefined && cached.title === entry.title && cached.url === entry.url) {
    return cached;
  }
  const foldedTitle = entry.title ? fold(entry.title) : "";
  const foldedUrl = entry.url ? fold(entry.url) : "";
  const next: TabFoldCache = {
    title: entry.title,
    url: entry.url,
    foldedTitle,
    foldedUrl,
    haystack: `${foldedTitle}\u0000${foldedUrl}`,
  };
  tabFoldCache.set(entry, next);
  return next;
}

function memberEntryMatches(base: MemberFoldCache, member: StashMember, needle: string, hasNull: boolean): boolean {
  if (!hasNull) {
    if (base.haystack.includes(needle)) return true;
    const tabs = member.tabs;
    if (tabs) {
      for (let i = 0; i < tabs.length; i += 1) {
        if (foldedTab(tabs[i]!).haystack.includes(needle)) return true;
      }
    }
    return false;
  }
  if (base.foldedTitle.includes(needle)) return true;
  if (base.foldedUrl.includes(needle)) return true;
  if (base.foldedName.includes(needle)) return true;
  const tabs = member.tabs;
  if (tabs) {
    for (let i = 0; i < tabs.length; i += 1) {
      const t = foldedTab(tabs[i]!);
      if (t.foldedTitle.includes(needle) || t.foldedUrl.includes(needle)) return true;
    }
  }
  return false;
}

/** The groups whose members match `query`: a page's title or address, a workspace's name, tab
 * title or address, or the group's name (which keeps all its members). Every group for a blank
 * query. */
export function matchGroups(groups: readonly StashGroup[], query: string): StashGroup[] {
  const needle = fold(query.trim());
  if (!needle) return groups.slice();
  const len = groups.length;
  if (len === 0) return [];
  const hasNull = needle.includes("\u0000");
  const cache = getGroupsSearchCache(groups);
  const entries = cache.entries;
  const out: StashGroup[] = [];
  for (let i = 0; i < len; i += 1) {
    const group = groups[i]!;
    let entry = entries[i]!;
    if (entry.group !== group) {
      entry = buildGroupSearchEntry(group);
      entries[i] = entry;
    }
    if (group.name) {
      if (entry.name !== group.name) {
        entry.name = group.name;
        entry.foldedName = fold(group.name);
      }
      if (entry.foldedName.includes(needle)) {
        out.push(group);
        continue;
      }
    }
    const groupMembers = group.members;
    if (entry.membersRef !== groupMembers || entry.members.length !== groupMembers.length) {
      entry.membersRef = groupMembers;
      entry.members = [];
      for (let j = 0; j < groupMembers.length; j += 1) {
        entry.members.push(buildMemberFold(groupMembers[j]!));
      }
    }
    const cachedMembers = entry.members;
    let members: StashMember[] | undefined;
    for (let j = 0; j < groupMembers.length; j += 1) {
      const member = groupMembers[j]!;
      let mf = cachedMembers[j]!;
      if (mf.title !== member.title || mf.url !== member.url || mf.name !== member.name) {
        mf = buildMemberFold(member);
        cachedMembers[j] = mf;
      }
      if (memberEntryMatches(mf, member, needle, hasNull)) {
        if (members) members.push(member);
        else members = [member];
      }
    }
    if (members !== undefined) out.push({ ...group, members });
  }
  return out;
}

/** Members hidden while their delete waits on the app's Undo toast (`hidden` holds stash ids and
 * `stash/member` keys); groups left with no member drop out. */
export function visibleGroups(groups: readonly StashGroup[], hidden: ReadonlySet<string>): StashGroup[] {
  if (hidden.size === 0) return groups.slice();
  const out: StashGroup[] = [];
  for (let i = 0; i < groups.length; i += 1) {
    const group = groups[i]!;
    if (hidden.has(group.id)) continue;
    const members: StashMember[] = [];
    for (let j = 0; j < group.members.length; j += 1) {
      const member = group.members[j]!;
      if (!hidden.has(memberKey(group.id, member.id))) members.push(member);
    }
    if (members.length > 0) out.push({ ...group, members });
  }
  return out;
}

export function memberKey(stash: string, member: string): string {
  return `${stash}/${member}`;
}

/** Every member of every group. */
export function memberCount(groups: readonly StashGroup[]): number {
  let sum = 0;
  for (let i = 0; i < groups.length; i += 1) sum += groups[i]!.members.length;
  return sum;
}

/**
 * The reply's groups, each member that did not change kept as the object the page already holds
 * (and a group whose every member and field held, as its old object): a reply re-sends every stash,
 * and a memoized row draws again only for the member that changed.
 */
export function keepUnchanged(previous: readonly StashGroup[], next: readonly StashGroup[]): StashGroup[] {
  if (previous.length === 0) return [...next];
  const held = new Map<string, StashGroup>();
  for (let i = 0; i < previous.length; i += 1) {
    const group = previous[i]!;
    held.set(group.id, group);
  }
  const out: StashGroup[] = [];
  for (let i = 0; i < next.length; i += 1) {
    const group = next[i]!;
    const old = held.get(group.id);
    if (!old) {
      out.push(group);
      continue;
    }
    const oldMembers = new Map<string, StashMember>();
    for (let j = 0; j < old.members.length; j += 1) {
      const member = old.members[j]!;
      oldMembers.set(member.id, member);
    }
    let allSameMembers = group.members.length === old.members.length;
    const members: StashMember[] = [];
    for (let j = 0; j < group.members.length; j += 1) {
      const member = group.members[j]!;
      const kept = oldMembers.get(member.id);
      const chosen = kept && sameJson(kept, member) ? kept : member;
      if (allSameMembers && chosen !== old.members[j]) allSameMembers = false;
      members.push(chosen);
    }
    const unchanged = allSameMembers && sameGroupWithoutMembers(old, group);
    out.push(unchanged ? old : { ...group, members });
  }
  return out;
}

/** Compares two StashGroup records ignoring `members`, matching `same({ ...a, members: [] }, { ...b, members: [] })`. */
function sameGroupWithoutMembers(a: StashGroup, b: StashGroup): boolean {
  if (a === b) return true;
  return sameJsonObjectsWithoutKey(
    a as unknown as Record<string, unknown>,
    b as unknown as Record<string, unknown>,
    "members",
  );
}

/** One windowed item: a group's header, or one of its members' rows. */
export type StashItem =
  | { kind: "group"; group: StashGroup; whole: StashGroup }
  | { kind: "row"; group: StashGroup; whole: StashGroup; member: StashMember; row: number };

export interface StashList {
  items: StashItem[];
  /** Member rows among the items: the screen reader's "3 of 1000". */
  rows: number;
  /** An item's key (`stashItemKey`) to its index: a kept row is found without a scan. */
  place: Map<string, number>;
  /** A group by id, whole (not only the members a search shows): Restore All and Delete Group take it. */
  wholes: Map<string, StashGroup>;
}

export function stashItemKey(item: StashItem): string {
  return item.kind === "group" ? `group:${item.group.id}` : memberKey(item.group.id, item.member.id);
}

/** Built once per reply, search or delete, not per render, scroll or focus. */
export function stashList(shown: readonly StashGroup[], groups: readonly StashGroup[]): StashList {
  const wholes = new Map<string, StashGroup>();
  for (let i = 0; i < groups.length; i += 1) {
    const group = groups[i]!;
    wholes.set(group.id, group);
  }
  const items: StashItem[] = [];
  const place = new Map<string, number>();
  let rows = 0;
  const add = (item: StashItem) => {
    place.set(stashItemKey(item), items.length);
    items.push(item);
  };
  for (const group of shown) {
    const whole = wholes.get(group.id) ?? group;
    add({ kind: "group", group, whole });
    for (const member of group.members) add({ kind: "row", group, whole, member, row: rows++ });
  }
  return { items, rows, place, wholes };
}
