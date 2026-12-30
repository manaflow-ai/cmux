// The Updated card's summary of an update (whats-new lane, 2026-10-20): what changed since the
// version the person had, grouped by area and in their words, "Sidebar: groups take a palette
// color; a click never drags · New Tab: … · +12 more". It said one title, the newest commit's
// subject, even when the update spanned several skipped nightlies. Every build after the previous
// version counts (the host serves their notes, ChangelogStore loads them); a build with reviewed
// entries counts those, any other its readable commits. Internal work stays out (readableChange).
// Pure: no DOM, no state.
import { areaOf, type AreaKey } from "./areas";
import { changeItems, localized, readableChanges } from "./model";
import { changeArea, plainChange, readableChange, shortTitle, tidyTitle } from "./readableChange";
import type { ReleaseNotes, WhatsNewCategory, WhatsNewEntry } from "./types";
import type { UpdateHighlights } from "./updateHighlights";

/** One line of the card: a known area, else the category its changes share, and their phrases. */
export interface SummaryRow {
  area?: AreaKey;
  category?: WhatsNewCategory;
  phrases: string[];
  /** Each phrase's change in full, in the same order and case: the card's change line shows this, so a
      change is never cut at its first clause ("fix \"the glass on it", u51892: "we need to show everything").
      The card wraps it onto as many lines as it needs. */
  full: string[];
}

export interface UpdateSummary {
  rows: SummaryRow[];
  /** User-visible changes not listed. */
  more: number;
}

/** At most three lines on the card, two changes each, each change at most one clause long. */
const ROWS = 3;
const PHRASES = 2;
const PHRASE_LIMIT = 48;
const ENGLISH_LEAD_RE = /^[A-Z][a-z]*\s+[^A-Z\s]/;
const TRAILING_DOTS_RE = /[\s.]+$/u;

interface Change {
  title: string;
  category: WhatsNewCategory;
  area?: AreaKey;
  /** The commit subject the title came from, for its own casing. */
  raw?: string;
}

/** The change as it reads after "Sidebar:": its first clause when the title is long, lowercased
    where its subject wrote it so ("a click never drags", but "Return steers a running turn"). An
    English title with no subject is lowercased when it starts with a plain word ("Enroll Computer
    Use" keeps its capital); a localized one keeps its case (German nouns). Undefined when no
    clause is short enough. */
function phrase(change: Change, english: boolean): string | undefined {
  const short = shortTitle(change.title, PHRASE_LIMIT);
  return short ? cased(short, change, english) : undefined;
}

/** `text` (the change's title or its first clause) lowercased where ``phrase`` lowercases its clause. */
function cased(text: string, change: Change, english: boolean): string {
  const lower = text.charAt(0).toLowerCase() + text.slice(1);
  if (change.raw !== undefined) return change.raw.includes(lower) ? lower : text;
  return english && ENGLISH_LEAD_RE.test(text) ? lower : text;
}

/** The change in full, cased as its phrase `short` (its first clause, or the whole title when it fits):
    its whole title, without a closing period. */
function fullPhrase(change: Change, short: string): string {
  const whole = change.title.trim().replace(TRAILING_DOTS_RE, "");
  const lowered = short.charAt(0) !== whole.charAt(0) && short.charAt(0) === whole.charAt(0).toLowerCase();
  return lowered ? whole.charAt(0).toLowerCase() + whole.slice(1) : whole;
}

function category(group: string): WhatsNewCategory {
  return group === "new" ? "new" : group === "fixed" ? "fixed" : "improved";
}

/** The rows: named areas first, then by how many changes each has, then newest first. */
function summarize(changes: Change[], language: string, unlisted = 0): UpdateSummary {
  const english = language === "en" || language.startsWith("en-");
  const buckets = new Map<string, { row: SummaryRow; changes: Change[]; first: number }>();
  // The card says each change as the popover beside it does (readableChange.ts plainChange): a line
  // only a builder reads never leads the card; it still counts in "+N more" (Leo 2026-11-14).
  let index = 0;
  for (const change of changes) {
    const said = plainChange(change.title, undefined, language, false);
    if (!said) continue;
    let entry: Change;
    if (said.title === change.title) {
      entry = change;
    } else {
      entry = { title: said.title, category: change.category };
      if (change.area) entry.area = change.area;
    }
    const key = entry.area ?? `category:${entry.category}`;
    let bucket = buckets.get(key);
    if (!bucket) {
      bucket = {
        row: entry.area
          ? { area: entry.area, phrases: [], full: [] }
          : { category: entry.category, phrases: [], full: [] },
        changes: [],
        first: index,
      };
      buckets.set(key, bucket);
    }
    bucket.changes.push(entry);
    index += 1;
  }
  const ordered: { row: SummaryRow; changes: Change[]; first: number }[] = [];
  for (const bucket of buckets.values()) ordered.push(bucket);
  ordered.sort(
    (a, b) => Number(!a.row.area) - Number(!b.row.area) || b.changes.length - a.changes.length || a.first - b.first,
  );
  const rows: SummaryRow[] = [];
  let listed = 0;
  for (const bucket of ordered) {
    if (rows.length === ROWS) break;
    const phrases: string[] = [];
    const full: string[] = [];
    for (const c of bucket.changes) {
      const short = phrase(c, english);
      if (!short) continue;
      phrases.push(short);
      full.push(fullPhrase(c, short));
      if (phrases.length === PHRASES) break;
    }
    if (phrases.length === 0) continue;
    rows.push({ ...bucket.row, phrases, full });
    listed += phrases.length;
  }
  return { rows, more: changes.length + unlisted - listed };
}

/** The entry a build with nothing reviewed publishes in place of a What's New
    (scripts/cmux-next/release-notes.py GENERIC_ENTRY): "Fixes and improvements", which says nothing
    (Leo 2026-11-02, on the card reading "Improved: fixes and improvements"). It is not a change: the
    card reads that build's own commits instead. */
export const GENERIC_ENTRY_ID = "fixes-and-improvements";

/** Whether `id`/`title` is the generic entry, by its id and its English title. */
export function isGenericEntry(id: string, title: string): boolean {
  return id === GENERIC_ENTRY_ID && tidyTitle(title).toLowerCase() === "fixes and improvements";
}

/** Whether a What's New entry is the generic entry, by its source identity: its id and its English
    title, whatever language the page shows (#37615 F1). */
export function isGenericWhatsNewEntry(entry: WhatsNewEntry): boolean {
  return isGenericEntry(entry.id, localized(entry.title, "en"));
}

/** Whether a build has reviewed changes (``curatedChanges``): such a build reads as those, any other
    as its readable commits. */
export function hasCuratedChanges(notes: ReleaseNotes): boolean {
  return curatedChanges(notes, "en").length > 0;
}

/** A build's reviewed changes: its What's New entries (not the ones made from summary lines, nor
    the generic entry) and the highlights they do not carry. */
function curatedChanges(notes: ReleaseNotes, language: string): Change[] {
  const changes: Change[] = [];
  const ids = new Set<string>();
  for (const entry of notes.whatsNew?.entries ?? []) {
    if (entry.id.startsWith("summary-")) continue;
    if (isGenericWhatsNewEntry(entry)) continue;
    ids.add(entry.id);
    const title = tidyTitle(localized(entry.title, language));
    changes.push({ title, category: entry.category, area: areaOf(title) });
  }
  for (const highlight of notes.highlights) {
    if (ids.has(highlight.id)) continue;
    const title = tidyTitle(highlight.title);
    changes.push({ title, category: highlight.category ?? "new", area: areaOf(title) });
  }
  return changes;
}

/** The summary of an update's builds (`notes` newest first), each change once. */
export function summarizeUpdate(notes: ReleaseNotes[], language: string): UpdateSummary {
  const changes: Change[] = [];
  const seen = new Set<string>();
  const add = (change: Change) => {
    const key = change.title.toLowerCase();
    if (seen.has(key)) return;
    seen.add(key);
    changes.push(change);
  };
  for (const build of notes) {
    const curated = curatedChanges(build, language);
    if (curated.length) {
      curated.forEach(add);
      continue;
    }
    const items = changeItems(build).map((item) => ({ ...item, raw: item.title, label: changeArea(item.title) }));
    for (const item of readableChanges(items).changes) {
      const group = readableChange(item.raw).group;
      add({ title: item.title, raw: item.raw, category: category(group), area: areaOf(item.title, item.label) });
    }
  }
  return summarize(changes, language);
}

/** The summary of what the host sent for the installed build alone, when the span's notes did not
    load (an older host, offline): the same rows, from its already readable items. */
export function summarizeHighlights(data: UpdateHighlights): UpdateSummary {
  const changes: Change[] = [];
  const push = (item: UpdateHighlights["items"][number]) => {
    if (!isGenericEntry(item.id, item.title)) {
      changes.push({ title: item.title, category: item.category, area: areaOf(item.title) });
    }
  };
  for (const item of data.items) push(item);
  if (data.rest) for (const item of data.rest) push(item);
  return summarize(changes, data.language, Math.max(0, data.moreCount - (data.rest?.length ?? 0)));
}
