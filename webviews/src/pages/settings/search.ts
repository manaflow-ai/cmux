// Smart search across every category by title, group, keywords, summary, key, current value, and
// long help, in the page's language and in English. Terms match on word boundaries (word prefixes,
// exact words, camelCase/dot-key tokens, semantic synonyms, and a 1-edit typo fallback when exact
// matching finds nothing) so short queries never spam unrelated mid-word substrings ("tes" never
// matches "updates" or "latest").
import {
  categoryById,
  categoryHidden,
  homes,
  shownSidebarSections,
  type Category,
  type CategoryGroup,
} from "./categories";
import { CLOUD_MODELS_FOCUS } from "./router";
import { menuChoices, WORK_STYLE_KEY } from "./editors/menuChoices";
import { valueText } from "./format";
import type { DevicesJoinState } from "./ops";
import { rowsByKey, type SchemaRow } from "./schema";
import { providerCatalog, providerName } from "./providerCatalog";
import {
  isPhase1CustomRowKey,
  PHASE1_LAYOUT,
  PHASE1_PAGES,
  PHASE1_SUMMARIES,
  PHASE1_TITLES,
  phase1CustomRowSection,
  type Phase1CustomRowKey,
} from "./phase1Overhaul";
import { ROW_LEVELS } from "./rowLevelsData";
import { english, locale, stringsTable, t, text } from "./strings";
import { releaseFlagOn } from "../../experiments/releaseFlags";
import { releaseGated } from "./labsGates";

const QUERY_WS_RE = /\s+/;
const CAMEL_BOUNDARY_RE = /([a-z])([A-Z])/g;
const TOKEN_SEP_RE = /[^a-z0-9\p{L}\p{N}]+/u;

export function queryTerms(query: string): string[] {
  const trimmed = query.trim();
  if (trimmed === "") return [];
  return trimmed.toLowerCase().split(QUERY_WS_RE);
}

/** Semantic shorthand aliases expanded at match time. */
const SYNONYMS: Readonly<Record<string, readonly string[]>> = {
  bg: ["background", "wallpaper"],
  notif: ["notification", "notifications"],
  notifs: ["notification", "notifications"],
  keybind: ["shortcut", "shortcuts", "keyboard", "hotkey"],
  keybinds: ["shortcut", "shortcuts", "keyboard", "hotkey"],
  keybinding: ["shortcut", "shortcuts", "keyboard", "hotkey"],
  keybindings: ["shortcut", "shortcuts", "keyboard", "hotkey"],
  hotkey: ["shortcut", "shortcuts", "keyboard"],
  hotkeys: ["shortcut", "shortcuts", "keyboard"],
  typeface: ["font"],
  chime: ["sound"],
  bell: ["sound"],
  audio: ["sound"],
  frosted: ["glass", "blur", "transparency", "material"],
  translucent: ["glass", "transparency", "opacity", "material"],
  acrylic: ["glass", "material", "transparency"],
  vibrancy: ["glass", "material", "transparency"],
  llm: ["model", "models", "agent"],
  ai: ["model", "models", "agent"],
  split: ["pane", "panes"],
  splits: ["pane", "panes"],
  telemetry: ["privacy", "diagnostics"],
  analytics: ["privacy", "diagnostics"],
  zoom: ["font", "size"],
  // Switch to cmux Classic is a row of Updates' Application card.
  classic: ["updates"],
  downgrade: ["updates"],
  rollback: ["updates"],
};

export function synonymExpansions(term: string): readonly string[] {
  return SYNONYMS[term] ?? [];
}

/** Visible sidebar categories for search: hidden/retired categories never surface. */
function visibleSearchCategories(devBuild: boolean, anyRelease = false): Category[] {
  const sections = shownSidebarSections(devBuild, anyRelease);
  const out: Category[] = [];
  for (let i = 0; i < sections.length; i += 1) {
    const cats = sections[i]!.categories;
    for (let j = 0; j < cats.length; j += 1) out.push(cats[j]!);
  }
  return out;
}

// Rows the page never lists: appearance.themeEdits is the theme pickers' "(custom)" themes and
// appearance.favoriteThemes their stars.
const UNLISTED = new Set(["appearance.themeEdits", "appearance.favoriteThemes"]);
/** A row search never offers: one the page never lists. */
const unlisted = (key: string) => UNLISTED.has(key);

function buildVisibleGroups(category: Category): CategoryGroup[] {
  const phase1 = PHASE1_PAGES[category.id];
  if (phase1) {
    const groups: CategoryGroup[] = [];
    for (const spec of phase1) {
      const seen = new Set<string>();
      const rows: SchemaRow[] = [];
      if (spec.leadWidget === "backgroundShelf") {
        const bg = rowsByKey.get("appearance.background");
        if (bg && !unlisted(bg.key)) {
          seen.add(bg.key);
          rows.push(bg);
        }
      }
      for (const key of spec.rows) {
        if (seen.has(key) || unlisted(key)) continue;
        const row = rowsByKey.get(key);
        if (!row) continue;
        seen.add(key);
        rows.push(row);
      }
      if (rows.length > 0) {
        groups.push({
          key: `${category.id}.${spec.id}`,
          title: { text: spec.title, key: null },
          rows,
        });
      }
    }
    return groups;
  }
  const groups: CategoryGroup[] = [];
  for (let i = 0; i < category.groups.length; i += 1) {
    const group = category.groups[i]!;
    const rows: SchemaRow[] = [];
    for (let j = 0; j < group.rows.length; j += 1) {
      const row = group.rows[j]!;
      if (!unlisted(row.key) && ROW_LEVELS.levels[row.key] !== "hidden") rows.push(row);
    }
    if (rows.length > 0) groups.push({ ...group, rows });
  }
  return groups;
}

// Built once with every release flag on; `visibleSearchCandidates` leaves out what is hidden now.
const visibleCandidatesUser = visibleSearchCategories(false, true).map((category) => ({
  category,
  groups: buildVisibleGroups(category),
}));
const visibleCandidatesDev = visibleSearchCategories(true, true).map((category) => ({
  category,
  groups: buildVisibleGroups(category),
}));

/** Maps every visible schema row key to the sidebar category and group that actually renders it. */
function buildVisibleRowMaps(candidates: readonly { category: Category; groups: CategoryGroup[] }[]): {
  visibleSectionByKey: ReadonlyMap<string, string>;
  rowGroupByKey: ReadonlyMap<string, CategoryGroup>;
} {
  const sections = new Map<string, string>();
  const groupsByKey = new Map<string, CategoryGroup>();
  for (const { category, groups } of candidates) {
    for (const group of groups) {
      for (const row of group.rows) {
        if (!sections.has(row.key)) sections.set(row.key, category.id);
        if (!groupsByKey.has(row.key)) groupsByKey.set(row.key, group);
      }
    }
  }
  return { visibleSectionByKey: sections, rowGroupByKey: groupsByKey };
}

const { visibleSectionByKey, rowGroupByKey } = buildVisibleRowMaps(visibleCandidatesDev);

/** The visible sidebar category that renders `key`, or null when `key` is hidden off the page. */
export function visibleRowSection(key: string): string | null {
  return visibleSectionByKey.get(key) ?? null;
}

/// A category hidden now (cmux Cloud's while its release flag is off) has no search results.
/// A row behind a release flag that is off (labsGates.ts releaseGated) is no result either.
function visibleSearchCandidates(devBuild: boolean) {
  const all = devBuild ? visibleCandidatesDev : visibleCandidatesUser;
  if (releaseFlagOn("cloudRelease")) return all;
  const out: { category: Category; groups: CategoryGroup[] }[] = [];
  for (let i = 0; i < all.length; i += 1) {
    const entry = all[i]!;
    if (categoryHidden(entry.category.id)) continue;
    const srcGroups = entry.groups;
    let filteredGroups: CategoryGroup[] | null = null;
    for (let g = 0; g < srcGroups.length; g += 1) {
      const group = srcGroups[g]!;
      const srcRows = group.rows;
      let filteredRows: SchemaRow[] | null = null;
      for (let r = 0; r < srcRows.length; r += 1) {
        const row = srcRows[r]!;
        if (releaseGated(row.key)) {
          if (filteredRows === null) filteredRows = srcRows.slice(0, r);
        } else if (filteredRows !== null) {
          filteredRows.push(row);
        }
      }
      if (filteredRows !== null) {
        if (filteredGroups === null) filteredGroups = srcGroups.slice(0, g);
        if (filteredRows.length > 0) filteredGroups.push({ ...group, rows: filteredRows });
      } else if (filteredGroups !== null) {
        filteredGroups.push(group);
      }
    }
    out.push(filteredGroups === null ? entry : { category: entry.category, groups: filteredGroups });
  }
  return out;
}

function visibilityBoost(row: SchemaRow): number {
  const section = visibleSectionByKey.get(row.key) ?? homes.get(row.key)?.category;
  if (section && PHASE1_LAYOUT.pages[section]) return 120;
  return 100;
}

/** Splits a string into lowercase word tokens, breaking camelCase and punctuation boundaries. */
function tokenize(value: string): string[] {
  if (!value) return [];
  return value.replace(CAMEL_BOUNDARY_RE, "$1 $2").toLowerCase().split(TOKEN_SEP_RE).filter(Boolean);
}

/** True when `word` and `term` are within 1 Damerau-Levenshtein edit (substitution, insertion,
 * deletion, or adjacent transposition), or `word`'s prefix matches `term` within 1 edit. */
export function fuzzyWordMatch(word: string, term: string): boolean {
  const m = term.length;
  if (m < 4) return false;
  const n = word.length;
  if (n < m - 1) return false;
  if (n <= m) return damerauAtMost1Prefix(word, n, term, m);
  // Longer word (e.g. "shortcuts" or "notifications" for "shrotcut" / "notificaton"): allow 1 edit
  // against either the exact-length prefix or the +1 prefix without allocating prefix slices.
  return damerauAtMost1Prefix(word, m, term, m) || damerauAtMost1Prefix(word, m + 1, term, m);
}

function damerauAtMost1Prefix(a: string, la: number, b: string, lb: number): boolean {
  if (Math.abs(la - lb) > 1) return false;
  let i = 0;
  const minLen = la < lb ? la : lb;
  while (i < minLen && a.charCodeAt(i) === b.charCodeAt(i)) i += 1;
  if (la === lb) {
    if (i === la) return true;
    // Single substitution
    let j = i + 1;
    while (j < la && a.charCodeAt(j) === b.charCodeAt(j)) j += 1;
    if (j === la) return true;
    // Adjacent transposition ("shrotcut" vs "shortcut", "opactiy" vs "opacity")
    if (i + 1 < la && a.charCodeAt(i) === b.charCodeAt(i + 1) && a.charCodeAt(i + 1) === b.charCodeAt(i)) {
      let k = i + 2;
      while (k < la && a.charCodeAt(k) === b.charCodeAt(k)) k += 1;
      return k === la;
    }
    return false;
  }
  // Single insertion / deletion
  const longer = la > lb ? a : b;
  const shorter = la > lb ? b : a;
  const shortLen = la > lb ? lb : la;
  let k = i;
  while (k < shortLen && longer.charCodeAt(k + 1) === shorter.charCodeAt(k)) k += 1;
  return k === shortLen;
}

type SearchTextContext = { scope: string; revision: number };

type StaticSearchFields = {
  locale: string;
  /** Primary displayed title (lowercase). */
  displayTitle: string;
  /** Displayed + English title (lowercase). */
  title: string;
  titleWords: string[];
  groupWords: string[];
  categoryWords: string[];
  summaryWords: string[];
  keywordWords: string[];
  key: string;
  keyTokens: string[];
  helpWords: string[];
  titleMask: number;
  keywordMask: number;
  summaryMask: number;
  keyTokensMask: number;
  helpMask: number;
  staticMask: number;
  boost: number;
};

type ValueSearchEntry = {
  locale: string;
  scope: string;
  revision: number;
  value: unknown;
  valueLower: string;
  valueWords: string[];
  valueMask: number;
};

/** 32-bit bitmask of a word's leading code unit (a-z -> bits 0..25, 0-9 -> bits 26..30,
 * non-ASCII/other -> bit 31). Sound over-approximation so non-matching rows reject in O(1). */
function firstCharBit(word: string): number {
  if (word.length === 0) return 0;
  const code = word.charCodeAt(0);
  if (code >= 97 && code <= 122) return 1 << (code - 97);
  if (code >= 48 && code <= 57) return 1 << (26 + ((code - 48) >> 1));
  return 1 << 31;
}

function wordsFirstCharMask(words: readonly string[]): number {
  let mask = 0;
  for (let i = 0; i < words.length; i += 1) {
    mask |= firstCharBit(words[i]!);
  }
  return mask;
}

// Schema rows are stable objects, so weak caches keep localization, tokenization and value
// formatting work out of the per-keystroke path. The scope/revision/value tuple is part of the
// value entry: a locale switch, a fresh owner revision, or an optimistic value update must never
// reuse text from an older settings snapshot.
const staticFieldsCache = new WeakMap<SchemaRow, StaticSearchFields>();
const valueEntryCache = new WeakMap<SchemaRow, ValueSearchEntry>();

let textBuilds = 0;

/** How many times a row's search text (its own fields or its value's) was built, not found in the
 * caches: a search key should build none (searchPrepared.test). */
export function searchTextBuilds(): number {
  return textBuilds;
}

function staticSearchFields(row: SchemaRow, activeLocale: string = locale()): StaticSearchFields {
  const cached = staticFieldsCache.get(row);
  if (cached?.locale === activeLocale) return cached;
  textBuilds += 1;
  const isEnglish = activeLocale === "en";
  const displayRaw = (isEnglish ? PHASE1_TITLES[row.key] : undefined) ?? text(row.title);
  const titleParts = [displayRaw, text(row.title), row.title.text, PHASE1_TITLES[row.key] ?? ""].filter(Boolean);
  const title = titleParts.join(" ").toLowerCase();
  const homeCategory = visibleSectionByKey.get(row.key) ?? homes.get(row.key)?.category;
  const cat = homeCategory ? categoryById(homeCategory) : null;
  const categoryTitle = cat ? `${text(cat.title)} ${cat.title.text}` : "";
  const group = rowGroupByKey.get(row.key);
  const groupTitle = group ? `${text(group.title)} ${group.title.text}` : "";
  const summaryParts = [
    (isEnglish ? PHASE1_SUMMARIES[row.key] : undefined) ?? "",
    text(row.summary),
    row.summary?.text ?? "",
    PHASE1_SUMMARIES[row.key] ?? "",
  ].filter(Boolean);
  const help = [text(row.help), row.help?.text ?? ""].filter(Boolean).join(" ");
  const keywordWords = tokenize(row.keywords.join(" "));
  if (row.key === WORK_STYLE_KEY) {
    // Index both visible labels as typed. Splitting on nonletters drops vowel marks in Khmer and Thai.
    for (const option of menuChoices(row, row.default).options) keywordWords.push(...queryTerms(option.label));
  }
  const titleWords = tokenize(titleParts.join(" "));
  const summaryWords = tokenize(summaryParts.join(" "));
  const keyTokens = tokenize(row.key);
  const helpWords = tokenize(help);
  const titleMask = wordsFirstCharMask(titleWords);
  const keywordMask = wordsFirstCharMask(keywordWords);
  const summaryMask = wordsFirstCharMask(summaryWords);
  const keyTokensMask = wordsFirstCharMask(keyTokens);
  const helpMask = wordsFirstCharMask(helpWords);
  const entry: StaticSearchFields = {
    locale: activeLocale,
    displayTitle: displayRaw.toLowerCase(),
    title,
    titleWords,
    groupWords: tokenize(groupTitle),
    categoryWords: tokenize(categoryTitle),
    summaryWords,
    keywordWords,
    key: row.key.toLowerCase(),
    keyTokens,
    helpWords,
    titleMask,
    keywordMask,
    summaryMask,
    keyTokensMask,
    helpMask,
    staticMask: titleMask | keywordMask | summaryMask | keyTokensMask | helpMask,
    boost: visibilityBoost(row),
  };
  staticFieldsCache.set(row, entry);
  return entry;
}

function valueEntry(
  row: SchemaRow,
  value: unknown,
  context: SearchTextContext,
  activeLocale: string = locale(),
): ValueSearchEntry {
  const cached = valueEntryCache.get(row);
  if (
    cached &&
    cached.locale === activeLocale &&
    cached.scope === context.scope &&
    cached.revision === context.revision &&
    Object.is(cached.value, value)
  ) {
    return cached;
  }
  textBuilds += 1;
  const valueLower = valueText(row, value).toLowerCase();
  const valueWords = tokenize(valueLower);
  const entry: ValueSearchEntry = {
    locale: activeLocale,
    scope: context.scope,
    revision: context.revision,
    value,
    valueLower,
    valueWords,
    valueMask: wordsFirstCharMask(valueWords),
  };
  valueEntryCache.set(row, entry);
  return entry;
}

/** Every searchable row, in search order, for the user and the DEV build: built once, on first use. */
const searchableRows: { user?: SchemaRow[]; dev?: SchemaRow[] } = {};
function searchable(devBuild: boolean): SchemaRow[] {
  const side = devBuild ? "dev" : "user";
  // buildVisibleGroups already left out the unlisted rows.
  let cached = searchableRows[side];
  if (!cached) {
    cached = [];
    const candidates = visibleSearchCandidates(devBuild);
    for (let i = 0; i < candidates.length; i += 1) {
      const groups = candidates[i]!.groups;
      for (let g = 0; g < groups.length; g += 1) {
        const groupRows = groups[g]!.rows;
        for (let r = 0; r < groupRows.length; r += 1) cached.push(groupRows[r]!);
      }
    }
    searchableRows[side] = cached;
  }
  return cached;
}

/**
 * Builds, a few rows at a time, the search text a search of this state would build on its first
 * key: each searchable row's own fields and its value's text. Each call to the returned step
 * prepares up to `rows` more rows and says whether any are left. A row's own fields are built once;
 * its value's text is kept per value, scope and revision, so a pass for a new revision (each write
 * ends in one) formats every value again, in idle time, and a pass for the same revision costs
 * cache lookups.
 */
export function searchTextPreparation({
  valueOf,
  devBuild = false,
  scope = "user",
  revision = 0,
}: Omit<ListFilter, "query" | "within">): (rows: number) => boolean {
  const context = { scope, revision };
  const order = searchable(devBuild);
  let next = 0;
  return (rows) => {
    const end = Math.min(order.length, next + rows);
    for (; next < end; next += 1) {
      const row = order[next]!;
      staticSearchFields(row);
      valueEntry(row, valueOf(row.key), context);
    }
    return next < order.length;
  };
}

type PreparedAlt = {
  term: string;
  firstCode: number;
  bit: number;
  hasDot: boolean;
};

type PreparedTerm = PreparedAlt & {
  alts: readonly PreparedAlt[] | undefined;
};

function prepareAlt(term: string): PreparedAlt {
  return {
    term,
    firstCode: term.charCodeAt(0),
    bit: firstCharBit(term),
    hasDot: term.includes("."),
  };
}

function prepareTerms(terms: readonly string[]): PreparedTerm[] {
  const prepared: PreparedTerm[] = [];
  for (let i = 0; i < terms.length; i += 1) {
    const term = terms[i]!;
    const rawAlts = SYNONYMS[term];
    let alts: PreparedAlt[] | undefined;
    if (rawAlts) {
      alts = [];
      for (let j = 0; j < rawAlts.length; j += 1) {
        alts.push(prepareAlt(rawAlts[j]!));
      }
    }
    prepared.push({
      term,
      firstCode: term.charCodeAt(0),
      bit: firstCharBit(term),
      hasDot: term.includes("."),
      alts,
    });
  }
  return prepared;
}

function matchWordScore(
  words: readonly string[],
  term: string,
  firstCode: number,
  exactScore: number,
  prefixScore: number,
): number {
  let best = 0;
  for (let i = 0; i < words.length; i += 1) {
    const word = words[i]!;
    if (word.charCodeAt(0) !== firstCode) continue;
    if (word === term) return exactScore;
    if (word.startsWith(term)) best = prefixScore;
  }
  return best;
}

/** Scores a single term against a row's own fields (title, keywords, summary, key, value, help)
 * strictly on word boundaries so short queries never match arbitrary mid-word substrings. */
function ownFieldScore(fields: StaticSearchFields, val: ValueSearchEntry, alt: PreparedAlt): number {
  const { term, firstCode, bit, hasDot } = alt;
  if (!hasDot && ((fields.staticMask | val.valueMask) & bit) === 0) return 0;
  let best = (fields.titleMask & bit) !== 0 ? matchWordScore(fields.titleWords, term, firstCode, 240, 170) : 0;
  if (best < 115 && (fields.keywordMask & bit) !== 0) {
    const score = matchWordScore(fields.keywordWords, term, firstCode, 115, 95);
    if (score > best) best = score;
  }
  if (best < 90 && hasDot && fields.key.includes(term)) best = 90;
  if (best < 80 && (fields.summaryMask & bit) !== 0) {
    const score = matchWordScore(fields.summaryWords, term, firstCode, 80, 66);
    if (score > best) best = score;
  }
  if (best < 72 && (fields.keyTokensMask & bit) !== 0) {
    const score = matchWordScore(fields.keyTokens, term, firstCode, 72, 58);
    if (score > best) best = score;
  }
  if (best < 60 && (val.valueMask & bit) !== 0) {
    const score = matchWordScore(val.valueWords, term, firstCode, 60, 48);
    if (score > best) best = score;
  }
  if (best < 60 && hasDot && val.valueLower.includes(term)) best = 60;
  // Long hidden help prose: match word prefixes only, ranked well below visible fields.
  if (best === 0 && (fields.helpMask & bit) !== 0) {
    best = matchWordScore(fields.helpWords, term, firstCode, 22, 16);
  }
  return best;
}

function scoreTerm(
  fields: StaticSearchFields,
  val: ValueSearchEntry,
  prepared: PreparedTerm,
  allowFuzzy: boolean,
): number {
  let own = ownFieldScore(fields, val, prepared);
  if (own === 0 && prepared.alts) {
    const alts = prepared.alts;
    for (let i = 0; i < alts.length; i += 1) {
      const altScore = ownFieldScore(fields, val, alts[i]!);
      if (altScore > 0) {
        const scaled = Math.round(altScore * 0.78);
        if (scaled > own) own = scaled;
      }
    }
  }
  if (own === 0 && allowFuzzy && prepared.term.length >= 4) {
    const term = prepared.term;
    if (fields.titleWords.some((word) => fuzzyWordMatch(word, term))) own = 115;
    else if (fields.keywordWords.some((word) => fuzzyWordMatch(word, term))) own = 70;
    else if (fields.keyTokens.some((token) => fuzzyWordMatch(token, term))) own = 48;
    else if (fields.summaryWords.some((word) => fuzzyWordMatch(word, term))) own = 36;
  }
  return own;
}

function scoreRow(
  row: SchemaRow,
  value: unknown,
  preparedTerms: readonly PreparedTerm[],
  phrase: string,
  phraseHasSpace: boolean,
  context: SearchTextContext,
  allowFuzzy: boolean,
  activeLocale: string,
): number {
  if (preparedTerms.length === 0) return 0;
  const fields = staticSearchFields(row, activeLocale);
  const val = valueEntry(row, value, context, activeLocale);
  let total = 0;

  for (let i = 0; i < preparedTerms.length; i += 1) {
    const hit = scoreTerm(fields, val, preparedTerms[i]!, allowFuzzy);
    if (hit === 0) return 0;
    total += hit;
  }

  // Phrase-level bonuses on the displayed title and exact key.
  if (fields.displayTitle === phrase || fields.key === phrase) total += 1200;
  else if (fields.displayTitle.startsWith(phrase)) total += 700;
  else if (phraseHasSpace && fields.displayTitle.includes(phrase)) total += 450;
  else if (phraseHasSpace && fields.title.includes(phrase)) total += 320;

  // Prefer visible curated settings over secondary settings of the same match tier.
  total += fields.boost;
  return total;
}

export function rowMatches(
  row: SchemaRow,
  value: unknown,
  terms: string[],
  context: SearchTextContext = { scope: "user", revision: 0 },
): boolean {
  if (terms.length === 0) return false;
  const phrase = terms.join(" ");
  return scoreRow(row, value, prepareTerms(terms), phrase, phrase.includes(" "), context, false, locale()) > 0;
}

export type SearchGroup = { category: Category; groups: CategoryGroup[]; rows: SchemaRow[] };

export type ListFilter = {
  query: string;
  valueOf(key: string): unknown;
  /** The host is a DEV build: DEV-only categories are searched too. */
  devBuild?: boolean;
  /** Settings scope and owner revision used to invalidate the searchable text cache. */
  scope?: string;
  revision?: number;
  /** The matches of a query this one extends ("fo" for "fon"), with the same values: only they can
   * match, so only they are tested (a key that adds a letter tests some tens of rows, not 1,000). */
  within?: readonly SearchGroup[];
};

/** Whether every match of `query` is among the matches of `prior`: `query` adds text to its end. */
export function narrows(query: string, prior: string): boolean {
  if (prior.trim() === "" || query.length <= prior.length) return false;
  const qLower = query.toLowerCase();
  const pLower = prior.toLowerCase();
  if (!qLower.startsWith(pLower)) return false;
  const qTerms = queryTerms(qLower);
  const pTerms = queryTerms(pLower);
  if (pTerms.length === 0 || qTerms.length < pTerms.length) return false;
  // Completed leading terms that stayed identical carry the exact same synonym expansions;
  // only an extended trailing term or newly added terms can enter/leave SYNONYMS.
  let shared = 0;
  while (shared < pTerms.length && qTerms[shared] === pTerms[shared]) shared += 1;
  for (let i = shared; i < pTerms.length; i += 1) {
    if (SYNONYMS[pTerms[i]!]) return false;
  }
  for (let i = shared; i < qTerms.length; i += 1) {
    if (SYNONYMS[qTerms[i]!]) return false;
  }
  return true;
}

const categorySearchCache = new WeakMap<Category, { locale: string; display: string; words: string[] }>();

function categorySearchEntry(category: Category): { display: string; words: string[] } {
  const activeLocale = locale();
  const cached = categorySearchCache.get(category);
  if (cached && cached.locale === activeLocale) return cached;
  const localized = text(category.title);
  const display = localized.toLowerCase();
  const words = tokenize(`${localized} ${category.title.text}`.toLowerCase());
  const entry = { locale: activeLocale, display, words };
  categorySearchCache.set(category, entry);
  return entry;
}

/** Matching visible rows of every visible category, ranked by relevance; an empty query matches none. */
function categoryMatchBonus(category: Category, terms: string[], phrase: string, allowFuzzy: boolean): number {
  const { display, words } = categorySearchEntry(category);
  if (display === phrase) return 520;
  if (display.startsWith(phrase)) return 320;
  let bonus = 0;
  for (let tIdx = 0; tIdx < terms.length; tIdx += 1) {
    const term = terms[tIdx]!;
    let exact = false;
    let prefix = false;
    for (let i = 0; i < words.length; i += 1) {
      const w = words[i]!;
      if (w === term) {
        exact = true;
        break;
      }
      if (!prefix && w.startsWith(term)) prefix = true;
    }
    if (exact) bonus += 240;
    else if (prefix) bonus += 160;
    else if (allowFuzzy && term.length >= 4) {
      for (let i = 0; i < words.length; i += 1) {
        if (fuzzyWordMatch(words[i]!, term)) {
          bonus += 200;
          break;
        }
      }
    }
  }
  return bonus;
}

function runFilterPass(
  candidatesList: readonly { category: Category; groups: readonly CategoryGroup[] }[],
  terms: string[],
  preparedTerms: readonly PreparedTerm[],
  phrase: string,
  valueOf: (key: string) => unknown,
  context: SearchTextContext,
  allowFuzzy: boolean,
): SearchGroup[] {
  const phraseHasSpace = phrase.includes(" ");
  const activeLocale = locale();
  const rankedCategories: Array<{ group: SearchGroup; topScore: number; navOrder: number }> = [];
  for (let navOrder = 0; navOrder < candidatesList.length; navOrder += 1) {
    const { category, groups: candidates } = candidatesList[navOrder]!;
    const rankedGroups: Array<{ group: CategoryGroup; topScore: number; order: number }> = [];
    for (let groupOrder = 0; groupOrder < candidates.length; groupOrder += 1) {
      const group = candidates[groupOrder]!;
      const scoredRows: Array<{ row: SchemaRow; score: number; order: number }> = [];
      for (let rowOrder = 0; rowOrder < group.rows.length; rowOrder += 1) {
        const row = group.rows[rowOrder]!;
        if (unlisted(row.key)) continue;
        const score = scoreRow(
          row,
          valueOf(row.key),
          preparedTerms,
          phrase,
          phraseHasSpace,
          context,
          allowFuzzy,
          activeLocale,
        );
        if (score > 0) scoredRows.push({ row, score, order: rowOrder });
      }
      if (scoredRows.length === 0) continue;
      scoredRows.sort((a, b) => b.score - a.score || a.order - b.order);
      const groupRows: SchemaRow[] = [];
      for (let i = 0; i < scoredRows.length; i += 1) groupRows.push(scoredRows[i]!.row);
      rankedGroups.push({
        group: { ...group, rows: groupRows },
        topScore: scoredRows[0]!.score,
        order: groupOrder,
      });
    }
    if (rankedGroups.length === 0) continue;
    rankedGroups.sort((a, b) => b.topScore - a.topScore || a.order - b.order);
    const groups: CategoryGroup[] = [];
    const rows: SchemaRow[] = [];
    for (let i = 0; i < rankedGroups.length; i += 1) {
      const group = rankedGroups[i]!.group;
      groups.push(group);
      for (let r = 0; r < group.rows.length; r += 1) rows.push(group.rows[r]!);
    }
    const topScore = rankedGroups[0]!.topScore + categoryMatchBonus(category, terms, phrase, allowFuzzy);
    rankedCategories.push({ group: { category, groups, rows }, topScore, navOrder });
  }
  rankedCategories.sort((a, b) => b.topScore - a.topScore || a.navOrder - b.navOrder);
  const result: SearchGroup[] = [];
  for (let i = 0; i < rankedCategories.length; i += 1) result.push(rankedCategories[i]!.group);
  return result;
}

export function filterRows({
  query,
  valueOf,
  devBuild = false,
  scope = "user",
  revision = 0,
  within,
}: ListFilter): SearchGroup[] {
  const terms = queryTerms(query);
  if (terms.length === 0) return [];
  const phrase = terms.join(" ");
  const preparedTerms = prepareTerms(terms);
  const context = { scope, revision };
  const source = within ?? visibleSearchCandidates(devBuild);
  const exact = runFilterPass(source, terms, preparedTerms, phrase, valueOf, context, false);
  if (exact.length > 0) return exact;
  // Typo-tolerant 1-edit fallback: only runs when the exact pass found nothing (zero cost while
  // typing normal queries; skipped when `within` was explicitly provided so narrowing stays O(within)).
  if (!within && terms.some((term) => term.length >= 4)) {
    return runFilterPass(source, terms, preparedTerms, phrase, valueOf, context, true);
  }
  return exact;
}

/**
 * A place on a page-only card that search finds beside the schema rows: Settings > Devices' join
 * consent switches (Screen sharing, Control, Your other Macs), which the host draws from its lists
 * (`devices_join`) while this Mac is joined to a team. Their text is the host's, already localized,
 * and `keywords` carry the page's language and English. Its key is the route's focus
 * (`#/settings/devices?focus=devices.join.control`, Swift `SettingsPageAnchor`).
 */
export type PagePlace = { key: string; category: string; title: string; help: string; keywords: string[] };

const JOIN_CONSENT = "devices.join.";

/** The focus key of a join consent switch (`devices.join.control`). */
export const joinConsentKey = (surface: string) => `${JOIN_CONSENT}${surface}`;

const CUSTOM_ROW_KEYWORDS: Readonly<Record<Phase1CustomRowKey, readonly string[]>> = {
  "keyboard.shortcuts": [
    "shortcuts",
    "keyboard shortcuts",
    "open keyboard shortcuts",
    "keybindings",
    "hotkeys",
    "bindings",
    "remap",
    "customize",
  ],
  "general.storage": ["storage", "disk", "cache", "worktrees", "archived workspaces"],
  "general.resetAll": ["reset", "factory defaults", "restore defaults"],
};

const PHASE1_CUSTOM_PLACES: readonly PagePlace[] = (() => {
  const places: PagePlace[] = [];
  for (const category in PHASE1_LAYOUT.pages) {
    if (!Object.hasOwn(PHASE1_LAYOUT.pages, category)) continue;
    const page = PHASE1_LAYOUT.pages[category]!;
    for (let s = 0; s < page.sections.length; s += 1) {
      const sectionRows = page.sections[s]!.rows;
      for (let r = 0; r < sectionRows.length; r += 1) {
        const row = sectionRows[r]!;
        if (!isPhase1CustomRowKey(row.key)) continue;
        places.push({
          key: row.key,
          category,
          title: row.title,
          help: row.summary,
          keywords: [...CUSTOM_ROW_KEYWORDS[row.key]],
        });
      }
    }
  }
  return places;
})();

/** Curated custom action rows (e.g. Keyboard > Keyboard shortcuts) indexed alongside schema rows. */
export function phase1CustomPlaces(): readonly PagePlace[] {
  return PHASE1_CUSTOM_PLACES;
}

/** The category a page place's key opens on; null for a key that names none. */
export function placeCategory(key: string): string | null {
  if (key.startsWith(JOIN_CONSENT)) return "devices";
  return phase1CustomRowSection(key);
}

const EMPTY_PLACES: PagePlace[] = [];
const joinConsentPlacesCache = new WeakMap<DevicesJoinState, PagePlace[]>();

/** The join consent switches as search places; none while this Mac shows no join group. */
export function joinConsentPlaces(join: DevicesJoinState | null | undefined): PagePlace[] {
  if (!join || !join.switches || join.switches.length === 0) return EMPTY_PLACES;
  const cached = joinConsentPlacesCache.get(join);
  if (cached) return cached;
  const built = join.switches.map((item) => ({
    key: joinConsentKey(item.surface),
    category: "devices",
    title: item.title,
    help: item.help,
    keywords: item.keywords ?? [],
  }));
  joinConsentPlacesCache.set(join, built);
  return built;
}

type PlaceSearchEntry = {
  title: string;
  help: string;
  keywords: string[];
  tokens: string[];
  phrases?: Set<string>;
};

const placeSearchCache = new WeakMap<PagePlace, PlaceSearchEntry>();

function sameStringArray(a: readonly string[], b: readonly string[]): boolean {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    if (a[i] !== b[i]) return false;
  }
  return true;
}

function placeSearchEntry(place: PagePlace): PlaceSearchEntry {
  const cached = placeSearchCache.get(place);
  if (
    cached &&
    cached.title === place.title &&
    cached.help === place.help &&
    sameStringArray(cached.keywords, place.keywords)
  ) {
    return cached;
  }
  const tokens = tokenize([place.title, place.help, ...place.keywords].join(" "));
  const entry = {
    title: place.title,
    help: place.help,
    keywords: place.keywords.slice(),
    tokens,
  };
  placeSearchCache.set(place, entry);
  return entry;
}

/** The places every term of `query` matches on word boundaries (title, help, keywords), in host order. */
export function filterPlaces(query: string, places: readonly PagePlace[]): PagePlace[] {
  const terms = queryTerms(query);
  if (terms.length === 0 || places.length === 0) return [];
  const termAlts = terms.map((term) => (Object.hasOwn(SYNONYMS, term) ? SYNONYMS[term] : undefined));
  const tokensByPlace = places.map((place) => placeSearchEntry(place).tokens);
  const matches = (allowFuzzy: boolean): PagePlace[] => {
    const out: PagePlace[] = [];
    for (let i = 0; i < places.length; i += 1) {
      const tokens = tokensByPlace[i]!;
      let ok = true;
      for (let t = 0; t < terms.length; t += 1) {
        const term = terms[t]!;
        let hit = false;
        for (let w = 0; w < tokens.length; w += 1) {
          if (tokens[w]!.startsWith(term)) {
            hit = true;
            break;
          }
        }
        if (!hit) {
          const alts = termAlts[t];
          if (alts) {
            outer: for (let a = 0; a < alts.length; a += 1) {
              const alt = alts[a]!;
              for (let w = 0; w < tokens.length; w += 1) {
                if (tokens[w]!.startsWith(alt)) {
                  hit = true;
                  break outer;
                }
              }
            }
          }
        }
        if (!hit && allowFuzzy && term.length >= 4) {
          for (let w = 0; w < tokens.length; w += 1) {
            if (fuzzyWordMatch(tokens[w]!, term)) {
              hit = true;
              break;
            }
          }
        }
        if (!hit) {
          ok = false;
          break;
        }
      }
      if (ok) out.push(places[i]!);
    }
    return out;
  };
  const exact = matches(false);
  if (exact.length > 0) return exact;
  return terms.some((term) => term.length >= 4) ? matches(true) : exact;
}

/** The place whose title or one of whose keywords is the whole query ("control", "remote control"):
 * Return opens it before any row that only contains the words. */
export function exactPlace(query: string, places: readonly PagePlace[]): PagePlace | null {
  const typed = queryTerms(query).join(" ");
  if (!typed) return null;
  for (let i = 0; i < places.length; i += 1) {
    const place = places[i]!;
    const entry = placeSearchEntry(place);
    if (!entry.phrases) {
      const phrases = new Set<string>();
      phrases.add(queryTerms(place.title).join(" "));
      for (const word of place.keywords) phrases.add(queryTerms(word).join(" "));
      entry.phrases = phrases;
    }
    if (entry.phrases.has(typed)) return place;
  }
  return null;
}

export function searchRows(query: string, valueOf: (key: string) => unknown): SearchGroup[] {
  return filterRows({ query, valueOf });
}

/**
 * Words that find a page by more than its title: its cards draw host data, not schema rows, so no
 * row would lead there. A catalog key whose value lists them, comma-separated (Leo 2026-11-22: "i
 * also couldnt find settings devices control"; the join prompt sends people to Settings > Devices
 * for its Screen sharing and Control switches).
 */
const PAGE_WORDS: Readonly<Record<string, string>> = {
  devices: "settingsPage.search.devicesWords",
};

type PageSearchEntry = {
  locale: string;
  strings: object;
  englishStrings: Record<string, string> | undefined;
  display: string;
  raw: string;
  displayNormalized: string;
  rawNormalized: string;
  tokens: string[];
};

const pageSearchCache = new WeakMap<Category, PageSearchEntry>();

function pageSearchEntry(category: Category): PageSearchEntry {
  const activeLocale = locale();
  const activeStrings = stringsTable();
  const activeEnglish = globalThis.__cmuxStrings?.en;
  const cached = pageSearchCache.get(category);
  if (
    cached &&
    cached.locale === activeLocale &&
    cached.strings === activeStrings &&
    cached.englishStrings === activeEnglish
  ) {
    return cached;
  }
  const wordsKey = PAGE_WORDS[category.id];
  const localized = text(category.title);
  const display = localized.toLowerCase();
  const raw = category.title.text.toLowerCase();
  const haystack = wordsKey
    ? `${display}\n${raw}\n${t(wordsKey)}\n${english(wordsKey)}`.toLowerCase()
    : `${display}\n${raw}`;
  const entry: PageSearchEntry = {
    locale: activeLocale,
    strings: activeStrings,
    englishStrings: activeEnglish,
    display,
    raw,
    displayNormalized: queryTerms(localized).join(" "),
    rawNormalized: queryTerms(category.title.text).join(" "),
    tokens: tokenize(haystack),
  };
  pageSearchCache.set(category, entry);
  return entry;
}

function hasPrefix(tokens: readonly string[], needle: string): boolean {
  for (let i = 0; i < tokens.length; i += 1) {
    if (tokens[i]!.startsWith(needle)) return true;
  }
  return false;
}

function scorePageEntry(entry: PageSearchEntry, terms: readonly string[], phrase: string, allowFuzzy: boolean): number {
  const { tokens } = entry;
  for (let i = 0; i < terms.length; i += 1) {
    const term = terms[i]!;
    if (hasPrefix(tokens, term)) continue;
    const alts = Object.hasOwn(SYNONYMS, term) ? SYNONYMS[term] : undefined;
    let matched = false;
    if (alts) {
      for (let j = 0; j < alts.length; j += 1) {
        if (hasPrefix(tokens, alts[j]!)) {
          matched = true;
          break;
        }
      }
    }
    if (!matched && allowFuzzy && term.length >= 4) {
      for (let j = 0; j < tokens.length; j += 1) {
        if (fuzzyWordMatch(tokens[j]!, term)) {
          matched = true;
          break;
        }
      }
    }
    if (!matched) return 0;
  }
  if (entry.display === phrase || entry.raw === phrase) return 300;
  if (entry.display.startsWith(phrase) || entry.raw.startsWith(phrase)) return 200;
  return 100;
}

/** Categories whose title or page words hold every term, ranked with exact/prefix titles first;
 * falls back to 1-edit typo matching when no category matches literally. */
export function filterPages({ query, devBuild = false }: Pick<ListFilter, "query" | "devBuild">): Category[] {
  const terms = queryTerms(query);
  if (terms.length === 0) return [];
  const phrase = terms.join(" ");
  const all = visibleSearchCategories(devBuild);
  const scored: Array<{ category: Category; score: number; index: number }> = [];
  for (let index = 0; index < all.length; index += 1) {
    const category = all[index]!;
    const score = scorePageEntry(pageSearchEntry(category), terms, phrase, false);
    if (score > 0) scored.push({ category, score, index });
  }
  if (scored.length > 0) {
    if (scored.length > 1) scored.sort((a, b) => b.score - a.score || a.index - b.index);
    return scored.map((entry) => entry.category);
  }
  let hasLongTerm = false;
  for (let i = 0; i < terms.length; i += 1) {
    if (terms[i]!.length >= 4) {
      hasLongTerm = true;
      break;
    }
  }
  if (hasLongTerm) {
    const fuzzy: Array<{ category: Category; score: number; index: number }> = [];
    for (let index = 0; index < all.length; index += 1) {
      const category = all[index]!;
      const score = scorePageEntry(pageSearchEntry(category), terms, phrase, true);
      if (score > 0) fuzzy.push({ category, score, index });
    }
    if (fuzzy.length > 1) fuzzy.sort((a, b) => b.score - a.score || a.index - b.index);
    return fuzzy.map((entry) => entry.category);
  }
  return [];
}

let exactDestCache:
  | {
      locale: string;
      strings: object;
      englishStrings: Record<string, string> | undefined;
      cloud: string;
      cloudEn: string;
      models: string;
      modelsEn: string;
    }
  | undefined;

function exactDestTitles() {
  const activeLocale = locale();
  const activeStrings = stringsTable();
  const activeEnglish = globalThis.__cmuxStrings?.en;
  if (
    exactDestCache &&
    exactDestCache.locale === activeLocale &&
    exactDestCache.strings === activeStrings &&
    exactDestCache.englishStrings === activeEnglish
  ) {
    return exactDestCache;
  }
  const cloudKey = "settingsWindow.cloud.models.title";
  const modelsKey = "settingsWindow.models.personal.title";
  exactDestCache = {
    locale: activeLocale,
    strings: activeStrings,
    englishStrings: activeEnglish,
    cloud: queryTerms(t(cloudKey)).join(" "),
    cloudEn: queryTerms(english(cloudKey)).join(" "),
    models: queryTerms(t(modelsKey)).join(" "),
    modelsEn: queryTerms(english(modelsKey)).join(" "),
  };
  return exactDestCache;
}

export function exactSettingsDestination(
  query: string,
  devBuild: boolean,
): { section: string; card?: string } | undefined {
  const normalized = queryTerms(query).join(" ");
  if (!normalized) return undefined;
  const all = visibleSearchCategories(devBuild);
  for (let i = 0; i < all.length; i += 1) {
    const category = all[i]!;
    const entry = pageSearchEntry(category);
    if (entry.displayNormalized === normalized || entry.rawNormalized === normalized) {
      return { section: category.id };
    }
  }
  const titles = exactDestTitles();
  if (titles.cloud === normalized || titles.cloudEn === normalized)
    return { section: "cloud", card: CLOUD_MODELS_FOCUS };
  if (titles.models === normalized || titles.modelsEn === normalized) return { section: "models" };
}

type ModelSettingsIndex = {
  locale: string;
  strings: object;
  englishStrings: Record<string, string> | undefined;
  modelTokens: string[];
  cloudTokens: string[];
  cloudTitleTerms: Set<string>;
  modelTerms: Set<string>;
};

let modelSettingsCache: ModelSettingsIndex | undefined;

function modelSettingsIndex(): ModelSettingsIndex {
  const activeLocale = locale();
  const activeStrings = stringsTable();
  const activeEnglish = globalThis.__cmuxStrings?.en;
  if (
    modelSettingsCache &&
    modelSettingsCache.locale === activeLocale &&
    modelSettingsCache.strings === activeStrings &&
    modelSettingsCache.englishStrings === activeEnglish
  ) {
    return modelSettingsCache;
  }
  const title = categoryById("models").title;
  const shared: string[] = [
    text(title),
    title.text,
    t("settingsWindow.models.personal.title"),
    t("settingsWindow.models.key.field"),
    t("settingsWindow.models.endpoint.title"),
  ];
  for (let i = 0; i < providerCatalog.length; i += 1) {
    const provider = providerCatalog[i]!;
    if (!provider.detectedOnly) shared.push(providerName(provider));
  }
  const modelsText = shared.join(" ").toLowerCase();
  const cloudTitle = t("settingsWindow.cloud.models.title");
  modelSettingsCache = {
    locale: activeLocale,
    strings: activeStrings,
    englishStrings: activeEnglish,
    modelTokens: tokenize(modelsText),
    cloudTokens: tokenize(`${modelsText} ${cloudTitle}`),
    cloudTitleTerms: new Set(queryTerms(cloudTitle)),
    modelTerms: new Set(queryTerms(modelsText)),
  };
  return modelSettingsCache;
}

export function modelSettingsMatches(query: string): { models: boolean; cloud: boolean } {
  const terms = queryTerms(query);
  if (!terms.length) return { models: false, cloud: false };
  const idx = modelSettingsIndex();
  let models = true;
  let cloud = true;
  for (let i = 0; i < terms.length; i += 1) {
    const term = terms[i]!;
    if (models && (!hasPrefix(idx.modelTokens, term) || (idx.cloudTitleTerms.has(term) && !idx.modelTerms.has(term)))) {
      models = false;
    }
    if (cloud && !hasPrefix(idx.cloudTokens, term)) {
      cloud = false;
    }
    if (!models && !cloud) break;
  }
  return { models, cloud };
}
