// The Stashed Tabs page's pure presentation: OneTab text parsing, search over the groups, and the
// row texts. No IO; the store (store.ts) owns state and intents. Bun tests drive it directly.
import type { StashGroup, StashImportGroup, StashImportTab, StashMember, StashRecord } from "./types";

/** Most tabs one imported group takes (`stash.import`); a longer group is split. */
export const MAX_IMPORT_TABS = 1000;
/** Most groups one import takes; the rest are dropped. */
export const MAX_IMPORT_GROUPS = 1000;
const MAX_URL_BYTES = 8192;
const MAX_TITLE_BYTES = 1024;

const LINE_SPLIT_RE = /\r\n|\r|\n/;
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
    for (let start = 0; start < current.length; start += MAX_IMPORT_TABS)
      groups.push({ tabs: current.slice(start, start + MAX_IMPORT_TABS) });
    current = [];
  };
  for (const raw of text.split(LINE_SPLIT_RE)) {
    const line = raw.trim();
    if (!line) {
      close();
      continue;
    }
    const parsed = tab(line);
    if (parsed) current.push(parsed);
  }
  close();
  return groups.slice(0, MAX_IMPORT_GROUPS);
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
  return (member.tabs ?? []).flatMap((tab) => (tab.title ? [tab.title] : tab.url ? [tab.url] : []));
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

function memberMatches(member: StashMember, needle: string): boolean {
  if (member.title && fold(member.title).includes(needle)) return true;
  if (member.url && fold(member.url).includes(needle)) return true;
  if (member.name && fold(member.name).includes(needle)) return true;
  const tabs = member.tabs;
  if (tabs) {
    for (let i = 0; i < tabs.length; i += 1) {
      const t = tabs[i]!;
      if (t.title && fold(t.title).includes(needle)) return true;
      if (t.url && fold(t.url).includes(needle)) return true;
    }
  }
  return false;
}

/** The groups whose members match `query`: a page's title or address, a workspace's name, tab
 * title or address, or the group's name (which keeps all its members). Every group for a blank
 * query. */
export function matchGroups(groups: readonly StashGroup[], query: string): StashGroup[] {
  const needle = fold(query.trim());
  if (!needle) return [...groups];
  const out: StashGroup[] = [];
  for (let i = 0; i < groups.length; i += 1) {
    const group = groups[i]!;
    if (group.name && fold(group.name).includes(needle)) {
      out.push(group);
      continue;
    }
    const members: StashMember[] = [];
    for (let j = 0; j < group.members.length; j += 1) {
      const member = group.members[j]!;
      if (memberMatches(member, needle)) members.push(member);
    }
    if (members.length > 0) out.push({ ...group, members });
  }
  return out;
}

/** Members hidden while their delete waits on the app's Undo toast (`hidden` holds stash ids and
 * `stash/member` keys); groups left with no member drop out. */
export function visibleGroups(groups: readonly StashGroup[], hidden: ReadonlySet<string>): StashGroup[] {
  if (hidden.size === 0) return [...groups];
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
  return groups.reduce((sum, group) => sum + group.members.length, 0);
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
      const chosen = kept && sameJsonValue(kept, member) ? kept : member;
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
  const objA = a as unknown as Record<string, unknown>;
  const objB = b as unknown as Record<string, unknown>;
  let aCount = 0;
  for (const key in objA) {
    if (!Object.hasOwn(objA, key) || key === "members") continue;
    const va = normalizeJsonValue(objA[key], key);
    if (isOmittedJsonProp(va)) continue;
    aCount += 1;
    if (!Object.hasOwn(objB, key)) return false;
    const vb = normalizeJsonValue(objB[key], key);
    if (isOmittedJsonProp(vb) || !sameNormalizedJsonValue(va, vb, false)) return false;
  }
  let bCount = 0;
  for (const key in objB) {
    if (!Object.hasOwn(objB, key) || key === "members") continue;
    const vb = normalizeJsonValue(objB[key], key);
    if (typeof vb === "bigint") throw new TypeError("Do not know how to serialize a BigInt");
    if (!isOmittedJsonProp(vb)) bCount += 1;
  }
  return aCount === bCount;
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

function isOmittedJsonProp(value: unknown): boolean {
  return value === undefined || typeof value === "function" || typeof value === "symbol";
}

function normalizeJsonValue(value: unknown, key: string): unknown {
  if (value === null) return null;
  const t = typeof value;
  if (t !== "object" && t !== "bigint") return value;
  let current = value;
  const toJSON = (current as { toJSON?: unknown }).toJSON;
  if (typeof toJSON === "function") current = toJSON.call(current, key);
  if (typeof current === "object" && current !== null) {
    if (current instanceof Number) return Number(current);
    if (current instanceof String) return String(current);
    if (current instanceof Boolean) return current.valueOf();
  }
  return current;
}

function sameNormalizedJsonValue(a: unknown, b: unknown, inArray: boolean): boolean {
  if (typeof a === "bigint" || typeof b === "bigint") {
    throw new TypeError("Do not know how to serialize a BigInt");
  }
  if (a === b) return true;
  if (!inArray && (isOmittedJsonProp(a) || isOmittedJsonProp(b))) {
    return isOmittedJsonProp(a) && isOmittedJsonProp(b);
  }
  const aNullish = a === null || (typeof a === "number" && !Number.isFinite(a)) || (inArray && isOmittedJsonProp(a));
  const bNullish = b === null || (typeof b === "number" && !Number.isFinite(b)) || (inArray && isOmittedJsonProp(b));
  if (aNullish || bNullish) return aNullish && bNullish;
  if (typeof a !== "object" || typeof b !== "object") return false;
  const aIsArr = Array.isArray(a);
  if (aIsArr !== Array.isArray(b)) return false;
  if (aIsArr) {
    const arrA = a as readonly unknown[];
    const arrB = b as readonly unknown[];
    if (arrA.length !== arrB.length) return false;
    for (let i = 0; i < arrA.length; i += 1) {
      const rawA = arrA[i];
      const rawB = arrB[i];
      if (rawA === rawB && (rawA === null || (typeof rawA !== "object" && typeof rawA !== "bigint"))) continue;
      if (!sameNormalizedJsonValue(normalizeJsonValue(rawA, String(i)), normalizeJsonValue(rawB, String(i)), true)) {
        return false;
      }
    }
    return true;
  }
  const objA = a as Record<string, unknown>;
  const objB = b as Record<string, unknown>;
  let aCount = 0;
  for (const key in objA) {
    if (!Object.hasOwn(objA, key)) continue;
    const rawA = objA[key];
    const tA = typeof rawA;
    if (rawA === null || tA === "string" || tA === "number" || tA === "boolean") {
      aCount += 1;
      if (!Object.hasOwn(objB, key)) return false;
      const rawB = objB[key];
      if (rawA === rawB) continue;
      const vb = normalizeJsonValue(rawB, key);
      if (isOmittedJsonProp(vb) || !sameNormalizedJsonValue(rawA, vb, false)) return false;
      continue;
    }
    const va = normalizeJsonValue(rawA, key);
    if (isOmittedJsonProp(va)) continue;
    aCount += 1;
    if (!Object.hasOwn(objB, key)) return false;
    const vb = normalizeJsonValue(objB[key], key);
    if (isOmittedJsonProp(vb) || !sameNormalizedJsonValue(va, vb, false)) return false;
  }
  let bCount = 0;
  for (const key in objB) {
    if (!Object.hasOwn(objB, key)) continue;
    const rawB = objB[key];
    const tB = typeof rawB;
    if (rawB === null || tB === "string" || tB === "number" || tB === "boolean") {
      bCount += 1;
    } else {
      const vb = normalizeJsonValue(rawB, key);
      if (typeof vb === "bigint") throw new TypeError("Do not know how to serialize a BigInt");
      if (!isOmittedJsonProp(vb)) bCount += 1;
    }
  }
  return aCount === bCount;
}

function sameJsonValue(a: unknown, b: unknown, key = "", inArray = false): boolean {
  if (a === b && (a === null || (typeof a !== "object" && typeof a !== "bigint"))) return true;
  return sameNormalizedJsonValue(normalizeJsonValue(a, key), normalizeJsonValue(b, key), inArray);
}
