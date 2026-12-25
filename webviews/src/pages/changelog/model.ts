// One release as the page shows it (cx-urd.61): changes grouped New / Improved / Fixed / Security,
// then the raw commit subjects. The notes carry up to three sources, best first: the release's What's
// New document, the human highlights, the short summary lines. Pure: no DOM, no state.
//
// No picture, clip or before/after pair leaves this file (Lucas, 2026-12-08): the notes may carry
// media, but every item is built without it, so the page, its designs and the update popover show
// none, also for notes written later. With no media there is no hero either (pickHero).
import type {
  ChangeItem,
  Highlight,
  IndexEntry,
  LocalizedText,
  ReleaseNotes,
  WhatsNewCategory,
  WhatsNewEntry,
} from "./types";
import { subjectArea, type AreaKey } from "./areas";
import type { UpdateHighlightItem, UpdateHighlights } from "./updateHighlights";
import {
  openParens,
  plainLine,
  readableChange,
  revertedSubject,
  shortTitle,
  tidyTitle,
  titleTail,
  withoutWorkCodes,
} from "./readableChange";
import { intl } from "../../ui/intl";

export const CATEGORY_ORDER: readonly WhatsNewCategory[] = ["new", "improved", "fixed", "security"];

export interface MediaRef {
  /** Per color scheme; a highlight's single picture serves both. */
  light: string;
  dark: string;
  alt: string;
  video: boolean;
  /** The same view before the change, when the highlight carries a before/after pair; the
      main picture is then the after. Only the What's New page shows it (ReleaseParts Media). */
  before?: { src: string; alt: string };
}

export interface ReleaseItem {
  id: string;
  category: WhatsNewCategory;
  title: string;
  summary: string;
  media?: MediaRef;
  /** An allow-listed action id the page may ask the host to run, and its label (none: "Try it"). */
  action?: { id: string; title?: string };
  /** Optional GitHub pull request URL for the shared PR chip. */
  pr?: string;
  docs?: string;
}

/** A change with the app area its subject names (areas.ts), none when it names no area. */
export interface AreaChange extends ChangeItem {
  area?: AreaKey;
}

export interface ReleaseView {
  hero?: ReleaseItem;
  groups: { category: WhatsNewCategory; items: ReleaseItem[] }[];
  /** Every change a person would notice (readable titles, each pull request once), listed by area. */
  changes: AreaChange[];
  /** How many changes were left out of `changes` as internal work (CI, tests, perf measurement). */
  internalChanges: number;
  /** Those changes, readable, each pull request once: "Under the hood". */
  underTheHood: ChangeItem[];
  /** Every change the release lists (hero and groups), for counts. */
  count: number;
}

const QUOTE_EDGE_RE = /^["'“‘«]+|["'”’»]+$/gu;
const TRAIL_PUNCT_RE = /[.!…\s]+$/u;
const TRAIL_SPACE_DOT_RE = /[\s.]+$/u;
const ENTRY_NON_ALNUM_RE = /[^a-z0-9]+/g;
const ENTRY_EDGE_DASH_RE = /^-|-$/g;
const APPLE_BRAND_RE = /^(?:macOS|iOS|iPadOS|iCloud|iPhone|iPad)\b/u;
const LOWER_OR_PUNCT_RE = /^[\p{Ll}\p{N}()[\]]/u;
const SENTENCE_END_RE = /[.!?。！？]$/u;
const WHITESPACE_RUN_RE = /\s+/u;
const WHITESPACE_GLOBAL_RE = /\s+/gu;
const SINGLE_WHITESPACE_RE = /\s/u;
const JOIN_PREFIX_RE = /^(?:\(|(?:so|because|while)\b)/iu;
const FIXED_KIND_RE =
  /^(?:fix|fixes|fixed|repair|stop|stops)\b|\b(?:no longer|never|again|instead of|at once|not|(?:has|have|shows?|draws?|gets?) no)\b/iu;
const NEW_KIND_RE = /^(?:add|adds|new|introduce|support|show|shows|star|let|lets|now|you can)\b/iu;
const ARTICLE_RE = /^(?:the|a|an)\s+/u;
const MACHINE_ID_RE = /^(?:summary|appcast)-\d+$/;
const UPPER_LETTER_RE = /\p{Lu}/u;
const BARE_SUBJECT_RE = /\s*\(#\d+\)\s*$/u;
const SMART_QUOTE_RE = /[\u2018\u2019]/gu;
const ISO_DATE_RE = /^(\d{4})-(\d{2})-(\d{2})$/;

function isAscii(text: string): boolean {
  for (let i = 0; i < text.length; i += 1) {
    if (text.charCodeAt(i) >= 128) return false;
  }
  return true;
}

function isAsciiSpace(code: number): boolean {
  return code === 32 || (code >= 9 && code <= 13);
}

/** The text for `language` (exact, then without region or script), else English. */
export function localized(text: LocalizedText | undefined, language: string): string {
  if (!text) return "";
  const exact = text[language];
  if (exact) return exact;
  let dash = language.lastIndexOf("-");
  while (dash > 0) {
    const value = text[language.slice(0, dash)];
    if (value) return value;
    dash = language.lastIndexOf("-", dash - 1);
  }
  if (text.en !== undefined) return text.en;
  for (const key in text) {
    if (Object.prototype.hasOwnProperty.call(text, key)) {
      return text[key] ?? "";
    }
  }
  return "";
}

function summaryKey(text: string): string {
  return text.trim().replace(QUOTE_EDGE_RE, "").replace(TRAIL_PUNCT_RE, "").toLowerCase();
}

/** The summary, or "" when it only repeats the title: a digest built from summary lines
    carries each line as both (scripts/cmux-next/release-notes.py). */
export function distinctSummary(title: string, summary: string): string {
  if (!summary) return "";
  return summaryKey(summary) === summaryKey(title) ? "" : summary;
}

/** A What's New entry as a row. Its `media` stays out: the changelog shows no pictures. */
function fromEntry(entry: WhatsNewEntry, language: string): ReleaseItem {
  const title = localized(entry.title, language);
  return {
    id: entry.id,
    category: entry.category,
    title,
    summary: distinctSummary(title, localized(entry.summary, language)),
    action: entry.tryIt?.action ? { id: entry.tryIt.action } : undefined,
    pr: entry.pr,
    docs: entry.docs,
  };
}

/** A highlight file's id as scripts/whats-new/digest.py writes it: lower case, other runs as "-".
    An id with no letter or digit to keep stays as it is, so two such ids never collide. */
function entryId(id: string): string {
  const normalized = id.toLowerCase().replace(ENTRY_NON_ALNUM_RE, "-").replace(ENTRY_EDGE_DASH_RE, "");
  return normalized || id;
}

/** A highlight file as a row. Its `media` stays out: the changelog shows no pictures. */
function fromHighlight(highlight: Highlight): ReleaseItem {
  return {
    id: highlight.id,
    category: highlight.category ?? "new",
    title: highlight.title,
    summary: highlight.body,
    action: highlight.action ? { id: highlight.action.id, title: highlight.action.title } : undefined,
  };
}

function summaryCategory(group: string): WhatsNewCategory {
  if (group === "fixed") return "fixed";
  if (group === "new") return "new";
  if (group === "security") return "security";
  return "improved";
}

/** The lead change: the first New with media, else any item with media. A change without a
    picture stays a row: a paragraph-long headline would outweigh the list (2026-10-12 review). */
function pickHero(items: ReleaseItem[]): ReleaseItem | undefined {
  let firstWithMedia: ReleaseItem | undefined;
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    if (!item.media) continue;
    if (item.category === "new") return item;
    if (!firstWithMedia) firstWithMedia = item;
  }
  return firstWithMedia;
}

type ReadableChangeResult = ReturnType<typeof readableChange>;
type ReadableChangeMemo = Map<string, ReadableChangeResult>;

function readChangeCached(title: string, memo: ReadableChangeMemo | undefined): ReadableChangeResult {
  if (!memo) return readableChange(title);
  let hit = memo.get(title);
  if (!hit) {
    hit = readableChange(title);
    memo.set(title, hit);
  }
  return hit;
}

type WholeChangeCandidate = { title: string; stem: string };
type WholeChangesCache = {
  changes: ChangeItem[];
  memo: ReadableChangeMemo;
  list: WholeChangeCandidate[] | undefined;
};

function findWholeChange(cache: WholeChangesCache, stem: string): string | undefined {
  let list = cache.list;
  if (!list) {
    list = [];
    const changes = cache.changes;
    for (let i = 0; i < changes.length; i += 1) {
      const title = readChangeCached(changes[i]!.title, cache.memo).title;
      if (!title.endsWith("…")) {
        list.push({ title, stem: stemOf(title) });
      }
    }
    cache.list = list;
  }
  for (let i = 0; i < list.length; i += 1) {
    const entry = list[i]!;
    if (entry.title.length > stem.length && entry.stem.startsWith(stem)) {
      return entry.title;
    }
  }
  return undefined;
}

/** The item as a person reads it, or undefined for internal work. A machine-made line (a summary
    line, or a digest entry made from one) gets the commit rules; a human-written title only loses
    bead ids and the product's own label. A title an older pipeline cut with "…" is made whole from
    the line it came from; a summary that repeats the title becomes the whole title; a long title
    with no summary ends at its first clause and the rest becomes the summary only when the rest
    reads as a sentence of its own.

    Leo 2026-11-02, on a What's New page of rows like "Fixes and improvements / This build brings
    fixes and improvements.", "Start the Native link in ad hoc builds / And name the check that
    refuses it" and "P0 RESIZE F1 part 1 of 2 / Closing a pane no longer …": "the 0 information
    density one". Every row says what changed: no filler row or line (GENERIC), no work-stream
    codes (WORK_CODES), no line that is a piece of its title (isFragment) or the title again. */
function readableItem(
  item: ReleaseItem,
  wholeCache: WholeChangesCache | undefined,
  machine: boolean,
): ReleaseItem | undefined {
  const memo = wholeCache?.memo;
  const clean = (text: string) => (machine ? readChangeCached(text, memo).title : tidyTitle(text));
  let rawTitle = withoutWorkCodes(item.title);
  let rawSummary = item.summary.includes("\n") ? item.summary : withoutWorkCodes(item.summary);
  if (rawSummary && GENERIC_LINE.test(rawSummary.trim())) rawSummary = "";
  // A title that was only codes ("P0 RESIZE F1 part 1 of 2") or filler: its summary says the change.
  if ((!rawTitle || GENERIC_LINE.test(rawTitle)) && rawSummary && !rawSummary.includes("\n")) {
    rawTitle = rawSummary.replace(TRAIL_SPACE_DOT_RE, "");
    rawSummary = "";
  }
  if (!rawTitle || GENERIC_LINE.test(rawTitle)) return undefined;
  let full: string;
  if (machine) {
    const read = readChangeCached(rawTitle, memo);
    if (read.internal) return undefined;
    full = read.title;
  } else {
    full = tidyTitle(rawTitle);
  }
  let itemSummary = rawSummary;
  // An older pipeline cut a long title inside its parentheses and made the rest the summary
  // ("Routing follow-ups (trim recovered route" / "Prepared presets only, cap before split)."),
  // or at its first clause ("Bound the Feed" / "Its connect reads, Cloud chats and chat replay."):
  // the two read as the one line they were.
  const tail = itemSummary.trim();
  if (tail && !tail.includes("\n") && openParens(full) > 0 && openParens(`${full} ${tail}`) === 0) {
    full = `${full}, ${uncapitalized(tail).replace(TRAIL_SPACE_DOT_RE, "")}`;
    itemSummary = "";
  } else if (
    machine &&
    tail &&
    !tail.includes("\n") &&
    isFragment(tail) &&
    // A line that says the title again is not its rest ("When you close a pane" / "When you close a
    // pane, its terminal keeps running…"): the echo rule below makes it the title.
    !echoKey(tail).startsWith(echoKey(full))
  ) {
    full = joinFragment(full, withoutWorkCodes(tail.replace(REF_TAIL, "")));
    itemSummary = "";
  }
  const stem = stemOf(full);
  const line = itemSummary && !itemSummary.includes("\n") ? clean(itemSummary) : "";
  // The summary repeats the title, maybe cut with "…" itself: the line the entry was made from.
  let echoes = false;
  let lineEcho: string | undefined;
  let fullEcho: string | undefined;
  if (line) {
    lineEcho = echoKey(line);
    fullEcho = echoKey(full);
    echoes = lineEcho.startsWith(fullEcho) || fullEcho.startsWith(lineEcho);
  }
  const lineWhole = echoes && !line.endsWith("…");
  if (full.endsWith("…")) {
    const whole = lineWhole ? line : wholeCache ? findWholeChange(wholeCache, stem) : undefined;
    full = whole ?? full.slice(0, -1).trim();
    // The cut title may have dropped the words that mark the line internal ("… the Chief Dock squash").
    if (machine && readChangeCached(full, memo).internal) return undefined;
  } else if (lineWhole && lineEcho!.length > fullEcho!.length) {
    // "The host pressure warning is off by default" / "Host pressure warning is off by default;
    // turn it on from the Command Palette.": the summary is the whole line; it is the title.
    full = line.replace(TRAIL_SPACE_DOT_RE, "");
  }
  let summary = echoes ? "" : itemSummary;
  let title = full;
  const short = shortTitle(full);
  if (short && short !== full && !distinctSummary(full, summary)) {
    const rest = capitalized(titleTail(full, short));
    if (!isFragment(rest)) {
      title = short;
      summary = rest;
    }
  }
  const category = machine && item.category === "improved" ? rowKind(title) : item.category;
  return { ...item, category, title, summary: distinctSummary(title, summary) };
}

/** The filler a build with nothing to say published (release-notes.py GENERIC_ENTRY and the PR
    description fallback): "Fixes and improvements", "This build brings fixes and improvements. …". */
const GENERIC_LINE =
  /^(?:fixes and improvements|this build brings fixes and improvements\b.*|maintenance and fixes)[.!]?$/iu;
/** Whether a line is only the filler a build with nothing to say published (GENERIC_LINE). */
export function isFiller(text: string): boolean {
  return GENERIC_LINE.test(text.trim());
}
/** A pull request or bead reference at the end of a cut summary. */
const REF_TAIL = /\s*\((?:[\w-]*#\d+|cx-[\w.]+)\)\s*$/u;
/** Words that only continue a sentence: a line that starts with one is the rest of its title. */
const JOINER =
  /^(?:and|or|but|nor|so|its|their|his|her|which|that|who|whose|with|without|because|while|even|then|to|for|from|in|on|of|by|plus|via|after|before|when|if|unless|until|as|also|than|into|at)\b/iu;

function hasFewerThanFourWords(t: string): boolean {
  if (!isAscii(t)) return t.split(WHITESPACE_RUN_RE).length < 4;
  // `t` is already trimmed and non-empty, so it has at least 1 word.
  let words = 1;
  let inSpace = false;
  for (let i = 0; i < t.length; i += 1) {
    if (isAsciiSpace(t.charCodeAt(i))) {
      inSpace = true;
    } else if (inSpace) {
      inSpace = false;
      words += 1;
      if (words >= 4) return false;
    }
  }
  return true;
}

/** Whether `text` is a piece of a sentence rather than one: it starts lowercase, with a digit, a
    parenthesis or a joining word ("And name the check that refuses it", "(alternates) to Cloud",
    "8 under the run", "Its connect reads, …"), leaves a parenthesis unbalanced, or is under four
    words with no closing period ("Size and scale"). */
export function isFragment(text: string): boolean {
  const t = text.trim();
  if (!t) return false;
  if (APPLE_BRAND_RE.test(t)) return false;
  const first = t.charCodeAt(0);
  if (first < 128) {
    if (
      (first >= 97 && first <= 122) ||
      (first >= 48 && first <= 57) ||
      first === 40 ||
      first === 41 ||
      first === 91 ||
      first === 93
    ) {
      return true;
    }
  } else if (LOWER_OR_PUNCT_RE.test(t)) {
    return true;
  }
  if (JOINER.test(t)) return true;
  let depth = 0;
  for (let i = 0; i < t.length; i += 1) {
    const c = t.charCodeAt(i);
    if (c === 40 /* ( */) depth++;
    else if (c === 41 /* ) */ && --depth < 0) return true;
  }
  if (depth !== 0) return true;
  return hasFewerThanFourWords(t) && !SENTENCE_END_RE.test(t);
}

/** The title with the piece of it its summary carried put back: "Bound the Feed" and "Its connect
    reads, Cloud chats and chat replay." read "Bound the Feed, its connect reads, Cloud chats and
    chat replay"; a piece that opens a parenthesis follows a space. */
function joinFragment(title: string, piece: string): string {
  const rest = piece.trim().replace(TRAIL_SPACE_DOT_RE, "");
  if (!rest) return title;
  // short_title cuts at "," or ";", or before " (", " so ", " because " or " while ".
  return JOIN_PREFIX_RE.test(rest) ? `${title} ${uncapitalized(rest)}` : `${title}, ${uncapitalized(rest)}`;
}

/** The kind a machine line shows when the pipeline called it only "improved": a line that says what
    no longer goes wrong is Fixed, one that adds something is New, so the rows do not all carry the
    same arrow (Leo 2026-11-02: every row had the same icon). */
export function rowKind(title: string): WhatsNewCategory {
  if (FIXED_KIND_RE.test(title)) return "fixed";
  if (NEW_KIND_RE.test(title)) return "new";
  return "improved";
}

/** A line as two lines compare when one repeats the other: case and a leading article aside. */
export function echoKey(text: string): string {
  return stemOf(text).replace(ARTICLE_RE, "");
}

function collectReadableUpdateItems(items: UpdateHighlightItem[], seen: Set<string>): UpdateHighlightItem[] {
  const out: UpdateHighlightItem[] = [];
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    const machine = MACHINE_ID_RE.test(item.id);
    const readable = readableItem(
      { id: item.id, category: item.category, title: item.title, summary: item.summary ?? "" },
      undefined,
      machine,
    );
    if (!readable) continue;
    const key = titleKey(readable.title);
    if (!key || seen.has(key)) continue;
    seen.add(key);
    // The host's picture stays out too: the popover shows no pictures, as the page does.
    out.push({ ...item, title: readable.title, summary: readable.summary || null, media: null });
  }
  return out;
}

/** The update card's and popup's items (`UpdateHighlights`, at most three) as the page reads them:
    notes published before the readable rules (#21873) carry digest titles cut with "…",
    work-stream lines and titles repeated as their description. A summary or appcast line is
    machine-made; a What's New entry or highlight with its own id is a person's. */
export function readableUpdateItems(items: UpdateHighlightItem[]): UpdateHighlightItem[] {
  return collectReadableUpdateItems(items, new Set<string>());
}

/** The whole update as the card and popover read it: `items` and every change after them (`rest`)
    through the same rules, so no internal or cut line reaches the popover's list or the card's
    summary (review of #22099). A change in `rest` that repeats one shown above drops; `moreCount`
    keeps counting the changes the host did not send. */
export function readableUpdate(data: UpdateHighlights): UpdateHighlights {
  const seen = new Set<string>();
  const items = collectReadableUpdateItems(data.items, seen);
  if (!data.rest) return { ...data, items };
  const rest = collectReadableUpdateItems(data.rest, seen);
  return { ...data, items, rest, moreCount: Math.max(0, data.moreCount - (data.rest.length - rest.length)) };
}

function stemOf(text: string): string {
  return text.replace(TRAIL_PUNCT_RE, "").toLowerCase();
}

function capitalized(text: string): string {
  return text.charAt(0).toUpperCase() + text.slice(1);
}

/** "Prepared presets only" reads "prepared presets only"; a word with more capitals ("PR", "iOS") stays. */
function uncapitalized(text: string): string {
  const spaceIdx = text.search(SINGLE_WHITESPACE_RE);
  const word = spaceIdx < 0 ? text : text.slice(0, spaceIdx);
  return UPPER_LETTER_RE.test(word.slice(1)) ? text : text.charAt(0).toLowerCase() + text.slice(1);
}

/** A subject without its "(#123)": how a revert names the change it undoes. */
function bareSubject(text: string): string {
  return text.replace(BARE_SUBJECT_RE, "").trim();
}

/** The changes a person would notice, readable and each pull request (or title) once, and the
    internal ones left out (`hidden`, `internal` of them). A pull request reads as its human commit
    when it has one; a change reverted in the same span, and its revert, are left out. */
export function readableChanges<T extends ChangeItem>(
  items: T[],
  memo?: ReadableChangeMemo,
): { changes: T[]; internal: number; hidden: T[] } {
  const reverted = new Set<string>();
  const isRevert = new Uint8Array(items.length);
  for (let i = 0; i < items.length; i += 1) {
    const subject = revertedSubject(items[i]!.title);
    if (subject) {
      isRevert[i] = 1;
      reverted.add(bareSubject(subject));
    }
  }
  const hasReverted = reverted.size > 0;
  const rows: { key: string; item: T; internal: boolean }[] = [];
  const byKey = new Map<string, number>();
  for (let i = 0; i < items.length; i += 1) {
    if (isRevert[i]) continue;
    const item = items[i]!;
    if (hasReverted && reverted.has(bareSubject(item.title))) continue;
    const readable = readChangeCached(item.title, memo);
    const key = item.pr !== undefined ? `#${item.pr}` : readable.title.toLowerCase();
    // The notes mark a commit that touches only CI or tooling files internal, whatever its subject.
    const internal = readable.internal || item.internal === true;
    const row = {
      key,
      item: {
        ...item,
        title: readable.title,
        description: item.description ? distinctSummary(readable.title, item.description) : item.description,
      },
      internal,
    };
    const at = byKey.get(key);
    if (at === undefined) {
      byKey.set(key, rows.length);
      rows.push(row);
    } else if (rows[at]!.internal && !row.internal) rows[at] = row;
  }
  const changes: T[] = [];
  const hidden: T[] = [];
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    if (row.internal) hidden.push(row.item);
    else changes.push(row.item);
  }
  return { changes, internal: hidden.length, hidden };
}

/** The changes of `items` for the page: by area, internal work apart. */
function pageChanges(
  items: ChangeItem[],
  memo?: ReadableChangeMemo,
): Pick<ReleaseView, "changes" | "internalChanges" | "underTheHood"> {
  const withArea: AreaChange[] = [];
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    withArea.push({ ...item, area: subjectArea(item.title) });
  }
  const { changes, internal, hidden } = readableChanges(withArea, memo);
  return { changes, internalChanges: internal, underTheHood: hidden };
}

function groupByCategory(
  items: ReleaseItem[],
  hero: ReleaseItem | undefined,
): { category: WhatsNewCategory; items: ReleaseItem[] }[] {
  const buckets: Record<WhatsNewCategory, ReleaseItem[]> = {
    new: [],
    improved: [],
    fixed: [],
    security: [],
  };
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    if (item === hero) continue;
    buckets[item.category].push(item);
  }
  const groups: { category: WhatsNewCategory; items: ReleaseItem[] }[] = [];
  for (let i = 0; i < CATEGORY_ORDER.length; i += 1) {
    const category = CATEGORY_ORDER[i]!;
    const bucket = buckets[category];
    if (bucket.length > 0) groups.push({ category, items: bucket });
  }
  return groups;
}

export function releaseView(notes: ReleaseNotes, language: string): ReleaseView {
  // The reviewed document first, then the highlights it does not carry (a nightly digest drops
  // an entry the validator refuses), then the summary lines no highlight already says. Each as a
  // person reads it; internal work is left out.
  const raw = changeItems(notes);
  // A change the notes mark internal (release-notes.py tooling_only, backend plumbing) stays out of
  // the curated rows too, even from a digest or summary line published before that flag.
  // Precompute exact keys and every space-delimited prefix so `k === key || k.startsWith(key + " ")`
  // is an O(1) lookup per machine item.
  const memo: ReadableChangeMemo = new Map();
  const internalMatches = new Set<string>();
  for (let i = 0; i < raw.length; i += 1) {
    const c = raw[i]!;
    if (!c.internal) continue;
    const k = titleKey(plainLine(readChangeCached(c.title, memo).title) || c.title);
    internalMatches.add(k);
    for (let sp = k.indexOf(" "); sp >= 0; sp = k.indexOf(" ", sp + 1)) {
      internalMatches.add(k.slice(0, sp));
    }
  }
  const wholeCache: WholeChangesCache = { changes: raw, memo, list: undefined };
  const items: ReleaseItem[] = [];
  const ids = new Set<string>();
  const seen = new Set<string>();
  // Ids compare as digest.py writes them, so a highlight file and its digest entry are one change
  // even when the entry's title is in another language.
  const add = (item: ReleaseItem, byId: boolean, machine: boolean) => {
    const normalizedId = entryId(item.id);
    if (byId && ids.has(normalizedId)) return;
    const readable = readableItem(item, wholeCache, machine);
    if (!readable) return;
    const key = titleKey(readable.title);
    if (seen.has(key) || (machine && internalMatches.has(key))) return;
    ids.add(normalizedId);
    seen.add(key);
    items.push(readable);
  };
  // A digest the pipeline made from summary lines names its entries "summary-N".
  const entries = notes.whatsNew?.entries;
  if (entries) {
    for (let i = 0; i < entries.length; i += 1) {
      const entry = entries[i]!;
      add(fromEntry(entry, language), false, entry.id.startsWith("summary-"));
    }
  }
  for (let i = 0; i < notes.highlights.length; i += 1) {
    add(fromHighlight(notes.highlights[i]!), true, false);
  }
  const summaryLines = notes.summary;
  if (summaryLines) {
    for (let index = 0; index < summaryLines.length; index += 1) {
      const line = summaryLines[index]!;
      add(
        {
          id: `summary-${index}`,
          category: summaryCategory(line.group),
          title: line.title,
          summary: line.description ?? "",
        },
        true,
        true,
      );
    }
  }
  uniqueIds(items, (item, n) => `${item.id}~${n}`);
  const hero = pickHero(items);
  const groups = groupByCategory(items, hero);
  return { hero, groups, ...pageChanges(raw, memo), count: items.length };
}

/** The notes' structured changes, else one item per commit subject (no PR without the provider). */
export function changeItems(notes: ReleaseNotes): ChangeItem[] {
  return notes.items?.length ? notes.items : notes.changes.map((title) => ({ title }));
}

/** Several builds read as one (an update's span, or one day of nightlies): one hero, every human
    change once (deduplicated by title), every commit once. `notes` newest first. */
export function mergedView(notes: ReleaseNotes[], language: string): ReleaseView {
  const views = notes.map((n) => releaseView(n, language));
  const items: ReleaseItem[] = [];
  const builds = new Map<ReleaseItem, string>();
  const seen = new Set<string>();
  const add = (item: ReleaseItem | undefined, build: string) => {
    if (!item) return;
    const key = titleKey(item.title);
    if (!key || seen.has(key)) return;
    seen.add(key);
    builds.set(item, build);
    items.push(item);
  };
  for (let index = 0; index < views.length; index += 1) {
    const view = views[index]!;
    const build = notes[index]!.build;
    add(view.hero, build);
    for (let g = 0; g < view.groups.length; g += 1) {
      const groupItems = view.groups[g]!.items;
      for (let j = 0; j < groupItems.length; j += 1) {
        add(groupItems[j], build);
      }
    }
  }
  // Ids are per build: a digest names its entries "summary-0", "summary-1", … in every nightly, so
  // a day of nightlies repeats them. A repeated id gets its build, and the page's rows (keyed by
  // id) stay one per change; with keys repeated React kept stale rows and dropped others (Leo
  // 2026-11-01: the same changes listed twice on What's New).
  uniqueIds(items, (item, n) => `${item.id}@${builds.get(item)}${n > 2 ? `~${n}` : ""}`);
  const hero = pickHero(items);
  const groups = groupByCategory(items, hero);
  const allChanges: ChangeItem[] = [];
  for (let i = 0; i < notes.length; i += 1) {
    const noteChanges = changeItems(notes[i]!);
    for (let j = 0; j < noteChanges.length; j += 1) allChanges.push(noteChanges[j]!);
  }
  return { hero, groups, ...pageChanges(allChanges), count: items.length };
}

/** A title as two changes compare: case, runs of spaces and a closing period or ellipsis aside. */
export function titleKey(title: string): string {
  if (isAscii(title)) {
    return title.replace(WHITESPACE_GLOBAL_RE, " ").trim().replace(TRAIL_PUNCT_RE, "").toLowerCase();
  }
  return title
    .normalize("NFKC")
    .replace(SMART_QUOTE_RE, "'")
    .replace(WHITESPACE_GLOBAL_RE, " ")
    .trim()
    .replace(TRAIL_PUNCT_RE, "")
    .toLowerCase();
}

/** Gives every item an id no earlier item has, in place: the first keeps its own, a repeat takes
    `renamed(item, n)` for n = 2, 3, … until one is free. */
function uniqueIds(items: ReleaseItem[], renamed: (item: ReleaseItem, n: number) => string): void {
  const used = new Set<string>();
  for (let index = 0; index < items.length; index += 1) {
    const item = items[index]!;
    let id = item.id;
    for (let n = 2; used.has(id); n++) id = renamed(item, n);
    used.add(id);
    if (id !== item.id) items[index] = { ...item, id };
  }
}

/** A release day's title, Conductor style (2026-10-20): the curated headline of its newest build
    that has curated entries. A digest made from summary lines ("summary-N") is not curated: the
    pipeline heads it with its first line, a commit subject. Undefined when none has one: such a
    day lists its readable changes, or says "Maintenance and fixes" when it has none. */
export function releaseTitle(notes: ReleaseNotes[], language: string): string | undefined {
  for (const n of notes) {
    if (!n.whatsNew?.entries.some((e) => !e.id.startsWith("summary-"))) continue;
    const title = localized(n.whatsNew.headline, language).trim();
    if (title) return title;
  }
  return undefined;
}

/** Builds (newest first) in runs of one release day. */
export function groupByDay(builds: IndexEntry[]): { day: string; builds: IndexEntry[] }[] {
  const days: { day: string; builds: IndexEntry[] }[] = [];
  for (const build of builds) {
    const last = days[days.length - 1];
    if (last && last.day === build.date) last.builds.push(build);
    else days.push({ day: build.date, builds: [build] });
  }
  return days;
}

/** "Today", "Yesterday" (in the page's language), else the release date. */
export function dayLabel(date: string, language: string, now: Date = new Date()): string {
  const match = ISO_DATE_RE.exec(date);
  if (!match) return date;
  const day = Date.UTC(Number(match[1]), Number(match[2]) - 1, Number(match[3]));
  // Release dates are UTC days (the nightly job's `date -u`).
  const today = Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate());
  const diff = Math.round((day - today) / 86_400_000);
  if (diff === 0 || diff === -1) {
    try {
      const text = intl.RelativeTimeFormat(language, { numeric: "auto" }).format(diff, "day");
      return text.charAt(0).toLocaleUpperCase(language) + text.slice(1);
    } catch {
      return formatReleaseDate(date, language, now);
    }
  }
  return formatReleaseDate(date, language, now);
}

/** "Oct 11" (this year) or "Oct 11, 2025" in the page's language; the raw string when it is not a date. */
export function formatReleaseDate(date: string, language: string, now: Date = new Date()): string {
  const match = ISO_DATE_RE.exec(date);
  if (!match) return date;
  const value = new Date(Date.UTC(Number(match[1]), Number(match[2]) - 1, Number(match[3])));
  const sameYear = value.getUTCFullYear() === now.getUTCFullYear();
  try {
    return intl
      .DateTimeFormat(language, {
        month: "short",
        day: "numeric",
        year: sameYear ? undefined : "numeric",
        timeZone: "UTC",
      })
      .format(value);
  } catch {
    return date;
  }
}
