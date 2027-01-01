// The pre-publish check of a nightly's notes (Leo 2026-10-18; nightly.yml check-release-notes, run
// by scripts/cmux-next/check-release-notes.ts). Before the signed notes upload, it reads them as
// people will see them:
//  - the notes' own lines (What's New entries, summary lines, highlights): no title cut with "…",
//    no bead id, no title twice, and no internal work among the machine-made lines;
//  - the What's New page for an update of 1 nightly and of 10 (this build and the nine before it);
//  - the update card and popup for this build (the three items UpdateHighlights hands them).
// On the page and card a row may not repeat its title as its description either. Only this
// build's defects count: the 10-nightly page is compared with the same page without this build,
// so a defect an older nightly already published never blocks the notes after it.
import { localized, mergedView, readableUpdateItems, releaseTitle, type ReleaseView } from "./model";
import { readableChange } from "./readableChange";
import type { ReleaseNotes } from "./types";
import type { UpdateHighlightItem } from "./updateHighlights";

export type DefectKind = "duplicate" | "truncated" | "bead" | "internal";

export interface NotesDefect {
  kind: DefectKind;
  where: "notes" | "page (1 nightly)" | "page (10 nightlies)" | "card";
  text: string;
}

/** How many nightlies the wider page check spans, this build included. */
export const RANGE = 10;
/** Items the update card and popup get (UpdateHighlights.shownItems). */
const CARD_ITEMS = 3;
const BEAD = /\bcx-[a-z0-9]{3,}(?:\.\d+)*\b/i;
/** A sentence cut with "…" or "..."; a menu command keeps its ellipsis ("Rename Workspace…"), as
    release-notes.py writes it. */
const CUT = /(?<![A-Z][\w-]*)(?:…|\.\.\.)$/u;
const TRAILING_PUNCT_RE = /[.!…\s]+$/u;
const CATEGORY_RANK: Readonly<Record<string, number>> = { new: 0, improved: 1, fixed: 2, security: 3 };
const categoryRank = (category: string): number =>
  Object.hasOwn(CATEGORY_RANK, category) ? CATEGORY_RANK[category]! : -1;

interface Row {
  title: string;
  summary?: string;
  /** A machine-made line, judged by the commit rules. */
  machine?: boolean;
}

function key(text: string): string {
  return text.trim().replace(TRAILING_PUNCT_RE, "").toLowerCase();
}

function firstLine(text: string): string | null {
  const nl = text.indexOf("\n");
  const head = (nl < 0 ? text : text.slice(0, nl)).trim();
  return head || null;
}

/** Cut, bead and (for machine lines) internal-work defects of each row, and titles seen twice. */
function rowDefects(where: NotesDefect["where"], rows: Row[], shown: boolean): NotesDefect[] {
  const defects: NotesDefect[] = [];
  const titles = new Set<string>();
  for (const row of rows) {
    const title = row.title.trim();
    const summary = (row.summary ?? "").trim();
    if (CUT.test(title)) defects.push({ kind: "truncated", where, text: title });
    if (BEAD.test(title) || BEAD.test(summary)) defects.push({ kind: "bead", where, text: title });
    if (row.machine && readableChange(title).internal) defects.push({ kind: "internal", where, text: title });
    // The page and the card show the summary beside the title; the notes may carry both alike. A
    // multi-line description shows as written (model.ts readableItem), so only a one-line summary
    // that opens with the title echoes it.
    const titleKey = key(title);
    let echoes = false;
    if (shown && summary) {
      const summaryKey = key(summary);
      echoes = summaryKey === titleKey || (!summary.includes("\n") && summaryKey.startsWith(`${titleKey} `));
    }
    if (titles.has(titleKey) || echoes) defects.push({ kind: "duplicate", where, text: title });
    titles.add(titleKey);
  }
  return defects;
}

/** The lines the notes carry for people. */
function noteRows(notes: ReleaseNotes, language: string): Row[][] {
  const entries = notes.whatsNew?.entries;
  const whatsNewRows: Row[] = [];
  let hasCurated = false;
  if (entries) {
    for (let i = 0; i < entries.length; i += 1) {
      const e = entries[i]!;
      const machine = e.id.startsWith("summary-");
      if (!machine) hasCurated = true;
      whatsNewRows.push({ title: localized(e.title, language), machine });
    }
  }
  const headline = hasCurated ? localized(notes.whatsNew?.headline, language) : "";
  if (headline) whatsNewRows.push({ title: headline });
  const summaryRows: Row[] = [];
  if (notes.summary) {
    for (let i = 0; i < notes.summary.length; i += 1) {
      summaryRows.push({ title: notes.summary[i]!.title, machine: true });
    }
  }
  const highlightRows: Row[] = [];
  for (let i = 0; i < notes.highlights.length; i += 1) {
    highlightRows.push({ title: notes.highlights[i]!.title });
  }
  return [whatsNewRows, summaryRows, highlightRows];
}

/** The page's rows: the hero and New / Improved / Fixed / Security; All Changes only for bead ids. */
function pageDefects(where: NotesDefect["where"], view: ReleaseView, heading = ""): NotesDefect[] {
  const rows: Row[] = [];
  if (heading) rows.push({ title: heading, summary: "" });
  if (view.hero !== undefined) rows.push(view.hero);
  for (let i = 0; i < view.groups.length; i += 1) {
    const items = view.groups[i]!.items;
    for (let j = 0; j < items.length; j += 1) rows.push(items[j]!);
  }
  const defects = rowDefects(where, rows, true);
  for (let i = 0; i < view.changes.length; i += 1) {
    const c = view.changes[i]!;
    if (BEAD.test(c.title)) defects.push({ kind: "bead", where, text: c.title });
  }
  return defects;
}

/** The update span has no curated heading. The journal's ledger gives each day
    its own heading and view, even across a ten-nightly range. */
function pageRangeDefects(where: NotesDefect["where"], notes: ReleaseNotes[], language: string): NotesDefect[] {
  const days = new Map<string, ReleaseNotes[]>();
  for (let i = 0; i < notes.length; i += 1) {
    const note = notes[i]!;
    let day = days.get(note.date);
    if (!day) {
      day = [];
      days.set(note.date, day);
    }
    day.push(note);
  }
  const out = pageDefects(where, mergedView(notes, language));
  for (const day of days.values()) {
    const dayDefects = pageDefects(where, mergedView(day, language), releaseTitle(day, language));
    for (let i = 0; i < dayDefects.length; i += 1) out.push(dayDefects[i]!);
  }
  return out;
}

/** UpdateHighlights.pick: the What's New entries (New, Improved, Fixed, Security), else the
    highlights, else the summary lines; the first three, as the card and popup read them. */
export function cardItems(notes: ReleaseNotes, language: string): UpdateHighlightItem[] {
  const rawEntries = notes.whatsNew?.entries;
  const picked: UpdateHighlightItem[] = [];
  if (rawEntries && rawEntries.length > 0) {
    const entries =
      rawEntries.length > 1
        ? rawEntries.slice().sort((a, b) => categoryRank(a.category) - categoryRank(b.category))
        : rawEntries;
    const limit = entries.length < CARD_ITEMS ? entries.length : CARD_ITEMS;
    for (let i = 0; i < limit; i += 1) {
      const e = entries[i]!;
      picked.push({
        id: e.id,
        title: localized(e.title, language),
        summary: firstLine(localized(e.summary, language)),
        category: e.category,
        pr: e.pr,
      });
    }
  } else if (notes.highlights.length > 0) {
    const limit = notes.highlights.length < CARD_ITEMS ? notes.highlights.length : CARD_ITEMS;
    for (let i = 0; i < limit; i += 1) {
      const h = notes.highlights[i]!;
      picked.push({ id: h.id, title: h.title, summary: firstLine(h.body), category: "new" });
    }
  } else if (notes.summary && notes.summary.length > 0) {
    const limit = notes.summary.length < CARD_ITEMS ? notes.summary.length : CARD_ITEMS;
    for (let i = 0; i < limit; i += 1) {
      const line = notes.summary[i]!;
      picked.push({
        id: `summary-${i}`,
        title: line.title,
        summary: null,
        category: line.group === "fixed" ? "fixed" : line.group === "new" ? "new" : "improved",
      });
    }
  }
  return readableUpdateItems(picked);
}

/** Whether a defect withholds the notes. Internal work among the machine lines only warns: the
    page and the card fold those lines (model.ts readableItem, readableUpdateItems), so none reaches
    people, and a line the page reads as internal on a second pass ("Merge the green pull request…")
    would otherwise withhold this nightly and every nightly after it. */
export function blocksPublish(defect: NotesDefect): boolean {
  return defect.kind !== "internal";
}

/** Every defect of `notes` (one nightly) as people will see it; `previous` are the nightlies
    published before it, newest first (the first RANGE - 1 are read). */
export function checkNightlyNotes(notes: ReleaseNotes, previous: ReleaseNotes[], language = "en"): NotesDefect[] {
  const before: ReleaseNotes[] = [];
  for (let i = 0; i < previous.length && before.length < RANGE - 1; i += 1) {
    const candidate = previous[i]!;
    if (candidate.build !== notes.build) before.push(candidate);
  }
  const older = pageRangeDefects("page (10 nightlies)", before, language);
  const olderKeys = new Set<string>();
  for (let i = 0; i < older.length; i += 1) {
    const defect = older[i]!;
    olderKeys.add(`${defect.kind}\0${defect.text}`);
  }
  const defects: NotesDefect[] = [];
  const allNoteRows = noteRows(notes, language);
  for (let i = 0; i < allNoteRows.length; i += 1) {
    const found = rowDefects("notes", allNoteRows[i]!, false);
    for (let j = 0; j < found.length; j += 1) defects.push(found[j]!);
  }
  const oneNightly = pageRangeDefects("page (1 nightly)", [notes], language);
  for (let i = 0; i < oneNightly.length; i += 1) defects.push(oneNightly[i]!);
  const tenNightlies = pageRangeDefects("page (10 nightlies)", [notes, ...before], language);
  for (let i = 0; i < tenNightlies.length; i += 1) {
    const defect = tenNightlies[i]!;
    if (!olderKeys.has(`${defect.kind}\0${defect.text}`)) defects.push(defect);
  }
  const cardRows: Row[] = [];
  const items = cardItems(notes, language);
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    cardRows.push({ title: item.title, summary: item.summary ?? "" });
  }
  const cardDefects = rowDefects("card", cardRows, true);
  for (let i = 0; i < cardDefects.length; i += 1) defects.push(cardDefects[i]!);
  return dedupeDefects(defects);
}

/** Each defect once, the first of its (where, kind, text) kept, in order. */
export function dedupeDefects(defects: readonly NotesDefect[]): NotesDefect[] {
  const seen = new Set<string>();
  const out: NotesDefect[] = [];
  for (const defect of defects) {
    const id = `${defect.where}\0${defect.kind}\0${defect.text}`;
    if (seen.has(id)) continue;
    seen.add(id);
    out.push(defect);
  }
  return out;
}

const LABELS: Record<DefectKind, string> = {
  duplicate: "a title shown twice or as its own description",
  truncated: "a cut title",
  bead: "a bead id",
  internal: "internal work in New, Improved or Fixed",
};

/** One GitHub Actions annotation: an error for a defect that withholds the notes, else a warning. */
export function annotation(build: string, defect: NotesDefect): string {
  const level = blocksPublish(defect) ? "error" : "warning";
  return `::${level} title=Release notes::${build} ${defect.where}: ${LABELS[defect.kind]}: ${defect.text}`;
}
