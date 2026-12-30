// Pure helpers of the Passwords page: search, sort and grouping by site. No state, no I/O.
import { foldFind } from "../../find/fold";
import { intl } from "../../ui/intl";
import type { PasswordException, SavedPasskey, SavedPassword } from "./types";

export type SortMode = "site" | "recent" | "mostUsed";
const DOTTED_I_RE = /i\u0307/g;
const WS_SPLIT_RE = /\s+/;
const WWW_PREFIX_RE = /^www\./;
const FIRST_ALNUM_RE = /[\p{L}\p{N}]/u;
const EMPTY_TOKENS: string[] = [];
const SITE_COLLATOR_OPTS: Intl.CollatorOptions = { sensitivity: "base" };
const ALWAYS_STOP = () => true;

export interface SiteGroup {
  site: string;
  rows: SavedPassword[];
}

/**
 * The shared find fold, and a decomposed `I` + U+0307 (the letters `İ` lowercases to) folds to `i`
 * too: a query typed either way matches both. This page has no match offsets, so the shorter
 * string is safe.
 */
function fold(text: string): string {
  const folded = foldFind(text);
  return folded.includes("\u0307") ? folded.replace(DOTTED_I_RE, "i") : folded;
}

/** Folded tokens of a query; every token must match. */
export function tokens(text: string): string[] {
  if (!text) return EMPTY_TOKENS;
  const folded = fold(text).trim();
  return folded ? folded.split(WS_SPLIT_RE) : EMPTY_TOKENS;
}

function haystackMatches(haystack: string, query: readonly string[]): boolean {
  for (let i = 0; i < query.length; i += 1) {
    if (!haystack.includes(query[i]!)) return false;
  }
  return true;
}

const passwordHaystackCache = new WeakMap<
  SavedPassword,
  { site: string; username: string; url: string; text: string }
>();
const passkeyHaystackCache = new WeakMap<
  SavedPasskey,
  { rpId: string; userName: string; userDisplayName: string; text: string }
>();
const exceptionHaystackCache = new WeakMap<PasswordException, { site: string; text: string }>();

function passwordHaystack(row: SavedPassword): string {
  const cached = passwordHaystackCache.get(row);
  if (cached && cached.site === row.site && cached.username === row.username && cached.url === row.url) {
    return cached.text;
  }
  const text = fold(`${row.site} ${row.username} ${row.url}`);
  passwordHaystackCache.set(row, { site: row.site, username: row.username, url: row.url, text });
  return text;
}

function passkeyHaystack(row: SavedPasskey): string {
  const cached = passkeyHaystackCache.get(row);
  if (
    cached &&
    cached.rpId === row.rp_id &&
    cached.userName === row.user_name &&
    cached.userDisplayName === row.user_display_name
  ) {
    return cached.text;
  }
  const text = fold(`${row.rp_id} ${row.user_name} ${row.user_display_name}`);
  passkeyHaystackCache.set(row, {
    rpId: row.rp_id,
    userName: row.user_name,
    userDisplayName: row.user_display_name,
    text,
  });
  return text;
}

function exceptionHaystack(row: PasswordException): string {
  const cached = exceptionHaystackCache.get(row);
  if (cached && cached.site === row.site) return cached.text;
  const text = fold(row.site);
  exceptionHaystackCache.set(row, { site: row.site, text });
  return text;
}

export function filterPasswords(rows: SavedPassword[], text: string): SavedPassword[] {
  const query = tokens(text);
  if (query.length === 0) return [...rows];
  const out: SavedPassword[] = [];
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    if (haystackMatches(passwordHaystack(row), query)) out.push(row);
  }
  return out;
}

export function filterPasskeys(rows: SavedPasskey[], text: string): SavedPasskey[] {
  const query = tokens(text);
  if (query.length === 0) return [...rows];
  const out: SavedPasskey[] = [];
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    if (haystackMatches(passkeyHaystack(row), query)) out.push(row);
  }
  return out;
}

export function filterExceptions(rows: PasswordException[], text: string): PasswordException[] {
  const query = tokens(text);
  if (query.length === 0) return [...rows];
  const out: PasswordException[] = [];
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    if (haystackMatches(exceptionHaystack(row), query)) out.push(row);
  }
  return out;
}

const siteCollator = () => intl.Collator(undefined, SITE_COLLATOR_OPTS);

/**
 * Sign-ins grouped by site. `site` orders groups by name and rows by username; `recent` and
 * `mostUsed` order groups by their best row, so the site used last (or most) comes first.
 */
export function groupBySite(rows: SavedPassword[], sort: SortMode): SiteGroup[] {
  const groups = new Map<string, SavedPassword[]>();
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    const list = groups.get(row.site);
    if (list) list.push(row);
    else groups.set(row.site, [row]);
  }
  const bySite = siteCollator();
  const out: SiteGroup[] = [];
  if (sort === "site") {
    const byId = intl.Collator();
    for (const [site, list] of groups) {
      if (list.length > 1) list.sort((a, b) => bySite.compare(a.username, b.username) || byId.compare(a.id, b.id));
      out.push({ site, rows: list });
    }
    if (out.length > 1) out.sort((a, b) => bySite.compare(a.site, b.site));
    return out;
  }
  const score = (row: SavedPassword) => (sort === "recent" ? (row.last_used ?? -1) : row.times_used);
  for (const [site, list] of groups) {
    if (list.length > 1) list.sort((a, b) => score(b) - score(a) || bySite.compare(a.username, b.username));
    out.push({ site, rows: list });
  }
  if (out.length > 1) {
    out.sort((a, b) => {
      const bestA = a.rows[0] ? score(a.rows[0]) : -1;
      const bestB = b.rows[0] ? score(b.rows[0]) : -1;
      return bestB - bestA || bySite.compare(a.site, b.site);
    });
  }
  return out;
}

export function sortPasskeys(rows: SavedPasskey[]): SavedPasskey[] {
  const out = rows.slice();
  if (out.length <= 1) return out;
  const bySite = siteCollator();
  return out.sort((a, b) => bySite.compare(a.rp_id, b.rp_id) || bySite.compare(a.user_name, b.user_name));
}

export function sortExceptions(rows: PasswordException[]): PasswordException[] {
  const out = rows.slice();
  if (out.length <= 1) return out;
  const bySite = siteCollator();
  return out.sort((a, b) => bySite.compare(a.site, b.site));
}

/** The first letter of a site for its badge ("github.com" -> "G"). */
export function siteInitial(site: string): string {
  const name = site.replace(WWW_PREFIX_RE, "");
  return (name.match(FIRST_ALNUM_RE)?.[0] ?? "?").toUpperCase();
}

/**
 * The reply's rows, each one that did not change kept as the object the page already holds: a reply
 * re-sends every list, and a memoized row draws again only for the row that changed.
 */
export function keepUnchanged<T extends { id: string }>(previous: readonly T[], next: readonly T[]): T[] {
  if (!previous.length) return [...next];
  const held = new Map<string, T>();
  for (let i = 0; i < previous.length; i += 1) {
    const row = previous[i]!;
    held.set(row.id, row);
  }
  const out: T[] = [];
  for (let i = 0; i < next.length; i += 1) {
    const row = next[i]!;
    const old = held.get(row.id);
    out.push(old && sameRow(old, row) ? old : row);
  }
  return out;
}

function sameRow<T extends object>(a: T, b: T): boolean {
  const left = a as Record<string, unknown>;
  const right = b as Record<string, unknown>;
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

/** One windowed item of the saved logins: a site's header, or one of its logins. */
export type LoginItem =
  | { kind: "site"; site: string }
  | { kind: "login"; site: string; row: SavedPassword; last: boolean; position: number };

/** A windowed section's items, and an item's key to its index (a kept row is found without a scan). */
export interface Windowed<T> {
  items: T[];
  keys: string[];
  place: Map<string, number>;
  /** The rows among the items: the screen reader's "3 of 1000". */
  rows: number;
  /** Whether an item holds tab stops (a row's buttons; a site's header holds none). */
  stop: (index: number) => boolean;
  /** The first and the last item that holds tab stops, or -1: where Tab and Shift-Tab enter the list. */
  firstStop: number;
  lastStop: number;
}

function windowed<T>(
  items: T[],
  key: (item: T) => string,
  rows: number,
  stop: (item: T) => boolean = ALWAYS_STOP,
): Windowed<T> {
  const keys: string[] = [];
  const place = new Map<string, number>();
  for (let i = 0; i < items.length; i += 1) {
    const itemKey = key(items[i]!);
    keys.push(itemKey);
    place.set(itemKey, i);
  }
  const holds = (index: number) => index >= 0 && index < items.length && stop(items[index]!);
  let firstStop = 0;
  while (firstStop < items.length && !holds(firstStop)) firstStop++;
  let lastStop = items.length - 1;
  while (lastStop >= 0 && !holds(lastStop)) lastStop--;
  return {
    items,
    keys,
    place,
    rows,
    stop: holds,
    firstStop: firstStop < items.length ? firstStop : -1,
    lastStop,
  };
}

/**
 * The item nearest `from` in the `step` direction (1 or -1) that holds tab stops, or -1: where native
 * Tab or Shift-Tab goes from the focused item. A site's header sits between two logins at most, so
 * this looks at two items, never the list.
 */
export function neighbourStop<T>(list: Windowed<T>, from: number, step: 1 | -1): number {
  for (let index = from + step; index >= 0 && index < list.items.length; index += step)
    if (list.stop(index)) return index;
  return -1;
}

/** Built once per reply, search or sort, not per render, scroll or focus. */
export function loginList(groups: readonly SiteGroup[]): Windowed<LoginItem> {
  const items: LoginItem[] = [];
  let position = 0;
  for (let i = 0; i < groups.length; i += 1) {
    const group = groups[i]!;
    items.push({ kind: "site", site: group.site });
    const rows = group.rows;
    const lastIndex = rows.length - 1;
    for (let j = 0; j < rows.length; j += 1) {
      items.push({ kind: "login", site: group.site, row: rows[j]!, last: j === lastIndex, position: ++position });
    }
  }
  return windowed(
    items,
    (item) => (item.kind === "site" ? `site:${item.site}` : `login:${item.row.id}`),
    position,
    (item) => item.kind === "login",
  );
}

export function rowList<T extends { id: string }>(rows: T[], prefix: string): Windowed<T> {
  return windowed(rows, (row) => `${prefix}:${row.id}`, rows.length);
}
