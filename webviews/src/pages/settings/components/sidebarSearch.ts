import { categoryById, homes, type Category } from "../categories";
import { PHASE1_TITLES } from "../phase1Overhaul";
import { CLOUD_MODELS_FOCUS } from "../router";
import type { SchemaRow } from "../schema";
import {
  exactPlace,
  exactSettingsDestination,
  filterPages,
  filterPlaces,
  filterRows,
  joinConsentPlaces,
  modelSettingsMatches,
  narrows,
  phase1CustomPlaces,
  visibleRowSection,
  type PagePlace,
  type SearchGroup,
} from "../search";
import type { SettingsState } from "../store";
import { valueOf } from "../store";
import { locale, stringsTable, t, text } from "../strings";

// The sidebar search's model, apart from the component that draws it (SidebarSearchResults.tsx): a
// component file that also exports a function loses Fast Refresh (scripts/check-refresh-exports.mjs).

const CATEGORY_ICON_OVERRIDES: Readonly<Record<string, string>> = {
  developer: "key",
};

export type SidebarSearchPageItem = {
  kind: "page";
  id: string;
  title: string;
  symbol: string;
  section: string;
  cardFocus?: string;
};

export type SidebarSearchChildItem =
  | {
      kind: "place";
      id: string;
      key: string;
      title: string;
      section: string;
    }
  | {
      kind: "row";
      id: string;
      key: string;
      title: string;
      section: string;
    };

export type SidebarSearchItem = SidebarSearchPageItem | SidebarSearchChildItem;

export type SidebarSearchSection = {
  header: SidebarSearchPageItem;
  headerIndex: number;
  children: Array<{ item: SidebarSearchChildItem; index: number }>;
};

export type SidebarSearchModel = {
  sections: SidebarSearchSection[];
  items: SidebarSearchItem[];
  defaultActiveIndex: number;
  totalCount: number;
};

const MAX_SECTIONS = 6;
const MAX_ROWS_PER_SECTION = 5;
const MAX_ROWS_SINGLE_SECTION = 10;

function sectionSymbol(category: Category): string {
  return CATEGORY_ICON_OVERRIDES[category.id] ?? category.symbol;
}

function rowTitle(row: SchemaRow, isEnglish: boolean): string {
  return (isEnglish ? PHASE1_TITLES[row.key] : undefined) ?? text(row.title);
}

/** How many recent queries' results the sidebar keeps. */
const RECENT_QUERIES = 64;

const NO_RESULTS: SidebarSearchModel = { sections: [], items: [], defaultActiveIndex: 0, totalCount: 0 };

/**
 * The recent queries' results, for the one page state and strings table they were made from. The
 * state is one object until a value, the host or the UI changes (SettingsStore.getSnapshot), and
 * the table until the locale or the catalog changes (strings.ts `stringsTable`): either new, the
 * results go and the search runs again. A delete only walks back through queries of the state now,
 * so no older state keeps any.
 */
let recentSearches: { state: SettingsState; strings: object; byQuery: Map<string, SidebarSearchModel> } | null = null;

/** Recent `filterRows` outputs for the current rows snapshot + locale so typing forward narrows
 * from the longest matching prior prefix instead of rescanning every schema row on every key. */
const RECENT_ROW_FILTERS = 16;
let recentRowFilters: {
  rows: SettingsState["rows"];
  revision: number;
  devBuild: boolean;
  strings: object;
  entries: Array<{ query: string; groups: SearchGroup[] } | undefined>;
  head: number;
  count: number;
} | null = null;

function filterRowsNarrowing(trimmed: string, state: SettingsState, devBuild: boolean): SearchGroup[] {
  const strings = stringsTable();
  if (
    !recentRowFilters ||
    recentRowFilters.rows !== state.rows ||
    recentRowFilters.revision !== state.revision ||
    recentRowFilters.devBuild !== devBuild ||
    recentRowFilters.strings !== strings
  ) {
    recentRowFilters = {
      rows: state.rows,
      revision: state.revision,
      devBuild,
      strings,
      entries: [],
      head: 0,
      count: 0,
    };
  }
  const entries = recentRowFilters.entries;
  const head = recentRowFilters.head;
  const count = recentRowFilters.count;
  let best: { query: string; groups: SearchGroup[] } | undefined;
  for (let offset = 1; offset <= count; offset += 1) {
    const entry = entries[(head - offset + RECENT_ROW_FILTERS) % RECENT_ROW_FILTERS]!;
    if (narrows(trimmed, entry.query) && (!best || entry.query.length > best.query.length)) {
      best = entry;
    }
  }
  const readValue = (key: string) => valueOf(state, key);
  let groups = filterRows({
    query: trimmed,
    valueOf: readValue,
    devBuild,
    scope: "user",
    revision: state.revision,
    within: best?.groups,
  });
  // `within` skips the 1-edit typo fallback; when an exact narrowed pass finds nothing on a 4+
  // char query, fall back to the full pass so typo tolerance stays identical.
  if (groups.length === 0 && best !== undefined && trimmed.length >= 4) {
    groups = filterRows({
      query: trimmed,
      valueOf: readValue,
      devBuild,
      scope: "user",
      revision: state.revision,
    });
  }
  if (groups.length > 0) {
    entries[recentRowFilters.head] = { query: trimmed, groups };
    recentRowFilters.head = (recentRowFilters.head + 1) % RECENT_ROW_FILTERS;
    if (recentRowFilters.count < RECENT_ROW_FILTERS) recentRowFilters.count += 1;
  }
  return groups;
}

/**
 * Builds Linear-style grouped sidebar search results: each matching category appears once as a
 * clickable icon + title header, with its matching settings cleanly indented beneath it. A query
 * searched before with the same page state gets the same results back without searching again:
 * deleting walks back through the queries just typed, and each delete scored every setting again
 * (searchRecent.test).
 */
export function buildSidebarSearch(query: string, state: SettingsState): SidebarSearchModel {
  const trimmed = query.trim();
  if (!trimmed) return NO_RESULTS;
  const strings = stringsTable();
  if (recentSearches?.state !== state || recentSearches.strings !== strings)
    recentSearches = { state, strings, byQuery: new Map() };
  const recent = recentSearches.byQuery;
  const known = recent.get(trimmed);
  if (known) {
    // The query asked last goes last, so the one evicted is the one asked longest ago.
    recent.delete(trimmed);
    recent.set(trimmed, known);
    return known;
  }
  const model = searchSidebar(trimmed, state);
  if (recent.size >= RECENT_QUERIES) recent.delete(recent.keys().next().value!);
  recent.set(trimmed, model);
  return model;
}

function searchSidebar(trimmed: string, state: SettingsState): SidebarSearchModel {
  const devBuild = state.host?.dev_build === true;
  const isEnglish = locale() === "en";

  type Bucket = {
    header: SidebarSearchPageItem;
    headerMatched: boolean;
    children: SidebarSearchChildItem[];
    seenChildIds: Set<string>;
  };

  const buckets: Bucket[] = [];
  const bucketById = new Map<string, Bucket>();

  const ensureBucket = (
    category: Category,
    options?: { cardFocus?: string; titleOverride?: string; idOverride?: string; headerMatched?: boolean },
  ): Bucket => {
    const id = options?.idOverride ?? `page:${category.id}`;
    const existing = bucketById.get(id);
    if (existing) {
      if (options?.headerMatched) existing.headerMatched = true;
      return existing;
    }
    const bucket: Bucket = {
      header: {
        kind: "page",
        id,
        title: options?.titleOverride ?? text(category.title),
        symbol: sectionSymbol(category),
        section: category.id,
        cardFocus: options?.cardFocus,
      },
      headerMatched: options?.headerMatched === true,
      children: [],
      seenChildIds: new Set(),
    };
    bucketById.set(id, bucket);
    buckets.push(bucket);
    return bucket;
  };

  const addChild = (bucket: Bucket, child: SidebarSearchChildItem) => {
    if (bucket.seenChildIds.has(child.id)) return;
    bucket.seenChildIds.add(child.id);
    bucket.children.push(child);
  };

  // 1. Exact destination match (e.g. "Appearance", "Updates", "Cloud models") comes first.
  const exactDest = exactSettingsDestination(trimmed, devBuild);
  if (exactDest) {
    if (exactDest.card === CLOUD_MODELS_FOCUS) {
      ensureBucket(categoryById("cloud"), {
        cardFocus: CLOUD_MODELS_FOCUS,
        titleOverride: t("settingsWindow.cloud.models.title"),
        idOverride: "page:cloudModels",
        headerMatched: true,
      });
    } else {
      ensureBucket(categoryById(exactDest.section), { headerMatched: true });
    }
  }

  // 2. Exact page-place match (curated custom rows like Keyboard shortcuts and Devices join switches).
  const customPlaces = phase1CustomPlaces();
  const joinPlaces = joinConsentPlaces(state.host?.devices_join);
  const allPlaces = [...joinPlaces, ...customPlaces];
  const exactJoin = exactPlace(trimmed, allPlaces);
  const matchedCustom = filterPlaces(trimmed, customPlaces);
  const matchedJoin = filterPlaces(trimmed, joinPlaces);
  const pushPlace = (place: PagePlace) => {
    const bucket = ensureBucket(categoryById(place.category));
    addChild(bucket, {
      kind: "place",
      id: `place:${place.key}`,
      key: place.key,
      title: place.title,
      section: place.category,
    });
  };
  if (exactJoin) pushPlace(exactJoin);
  for (const place of matchedCustom) {
    if (place.key !== exactJoin?.key) pushPlace(place);
  }

  // 3. Direct section/page matches (word-prefix category matches + Models / Cloud models).
  const modelHits = modelSettingsMatches(trimmed);
  if (modelHits.models) ensureBucket(categoryById("models"), { headerMatched: true });
  for (const page of filterPages({ query: trimmed, devBuild })) {
    ensureBucket(page, { headerMatched: true });
  }
  if (modelHits.cloud) {
    ensureBucket(categoryById("cloud"), {
      cardFocus: CLOUD_MODELS_FOCUS,
      titleOverride: t("settingsWindow.cloud.models.title"),
      idOverride: "page:cloudModels",
      headerMatched: true,
    });
  }

  // 4. Ranked schema rows grouped under their home section.
  const groups = filterRowsNarrowing(trimmed, state, devBuild);

  for (const match of groups) {
    for (const group of match.groups) {
      for (const row of group.rows) {
        const homeCatId = visibleRowSection(row.key) ?? homes.get(row.key)?.category ?? match.category.id;
        const bucket = ensureBucket(categoryById(homeCatId));
        addChild(bucket, {
          kind: "row",
          id: `row:${row.key}`,
          key: row.key,
          title: rowTitle(row, isEnglish),
          section: homeCatId,
        });
      }
    }
  }

  // 5. Remaining matching Devices join places.
  for (const place of matchedJoin) {
    if (place.key !== exactJoin?.key) pushPlace(place);
  }

  // Cap sections and per-section children so the sidebar stays tight and scannable.
  const shownBuckets = buckets.slice(0, MAX_SECTIONS);
  const childCap = shownBuckets.length === 1 ? MAX_ROWS_SINGLE_SECTION : MAX_ROWS_PER_SECTION;

  const sections: SidebarSearchSection[] = [];
  const items: SidebarSearchItem[] = [];
  let totalCount = 0;

  for (const bucket of buckets) {
    totalCount += 1 + bucket.children.length;
  }

  for (const bucket of shownBuckets) {
    const headerIndex = items.length;
    items.push(bucket.header);
    const children: Array<{ item: SidebarSearchChildItem; index: number }> = [];
    for (const child of bucket.children.slice(0, childCap)) {
      const index = items.length;
      items.push(child);
      children.push({ item: child, index });
    }
    sections.push({ header: bucket.header, headerIndex, children });
  }

  const firstBucket = shownBuckets[0];
  const firstSection = sections[0];
  const exactPlaceId = exactJoin ? `place:${exactJoin.key}` : null;
  const exactPlaceIndex = exactPlaceId ? items.findIndex((item) => item.id === exactPlaceId) : -1;
  const onlyPlaceChild =
    !exactDest && firstSection && firstSection.children.length === 1 && firstSection.children[0]!.item.kind === "place"
      ? firstSection.children[0]!.index
      : -1;
  const defaultActiveIndex =
    exactPlaceIndex >= 0
      ? exactPlaceIndex
      : onlyPlaceChild >= 0
        ? onlyPlaceChild
        : firstBucket && firstSection && !firstBucket.headerMatched && firstSection.children.length > 0
          ? firstSection.children[0]!.index
          : 0;

  return { sections, items, defaultActiveIndex, totalCount };
}
