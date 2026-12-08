import { Button } from "../../../ui/Button";
import { memo, useEffect, useRef } from "react";
import { categoryById, homes, type Category } from "../categories";
import { Icon } from "../icons";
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
  phase1CustomPlaces,
  visibleRowSection,
  type PagePlace,
} from "../search";
import type { SettingsState } from "../store";
import { valueOf } from "../store";
import { locale, stringsTable, t, text } from "../strings";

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

  // 1. Exact destination match (e.g. "Appearance", "Updates", "Cloud connections") comes first.
  const exactDest = exactSettingsDestination(trimmed, devBuild);
  if (exactDest) {
    if (exactDest.card === CLOUD_MODELS_FOCUS) {
      ensureBucket(categoryById("models"), {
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

  // 3. Direct section/page matches (word-prefix category matches + Models / Cloud connections).
  const modelHits = modelSettingsMatches(trimmed);
  if (modelHits.models) ensureBucket(categoryById("models"), { headerMatched: true });
  for (const page of filterPages({ query: trimmed, devBuild })) {
    ensureBucket(page, { headerMatched: true });
  }
  if (modelHits.cloud) {
    ensureBucket(categoryById("models"), {
      cardFocus: CLOUD_MODELS_FOCUS,
      titleOverride: t("settingsWindow.cloud.models.title"),
      idOverride: "page:cloudModels",
      headerMatched: true,
    });
  }

  // 4. Ranked schema rows grouped under their home section.
  const groups = filterRows({
    query: trimmed,
    valueOf: (key) => valueOf(state, key),
    devBuild,
    scope: "user",
    revision: state.revision,
  });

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

/**
 * Linear-style grouped live search results rendered directly underneath the sidebar search field.
 * Clean typography, zero noisy text highlights: each section shows its icon and name with matching
 * settings indented directly under the section label.
 */
export const SidebarSearchResults = memo(function SidebarSearchResults({
  query,
  model,
  activeIndex,
  selectedId,
  onSelect,
  onHover,
  rehearsal = false,
}: {
  query: string;
  model: SidebarSearchModel;
  activeIndex: number;
  selectedId: string | null;
  onSelect: (item: SidebarSearchItem, index: number) => void;
  onHover: (index: number) => void;
  /** Drawn unseen by SearchRehearsal: the same boxes and classes, with none of the roles and data
   * attributes the page and its tests look results up by. */
  rehearsal?: boolean;
}) {
  const marks = <T extends object>(attributes: T): T | Record<string, never> => (rehearsal ? {} : attributes);
  const listRef = useRef<HTMLDivElement | null>(null);

  useEffect(() => {
    const active = listRef.current?.querySelector<HTMLElement>(`[data-search-index="${activeIndex}"]`);
    active?.scrollIntoView?.({ block: "nearest" });
  }, [activeIndex]);

  const { sections, totalCount } = model;
  const empty = sections.length === 0;

  return (
    <div
      ref={listRef}
      className="sidebar-search-results"
      {...marks({
        "data-sidebar-search-results": "",
        "data-search-results": "",
        // The query these results are for (searchOneCommit.test).
        "data-results-for": query.trim(),
        "data-matches": totalCount,
        role: "listbox",
        "aria-label": t("settingsPage.search"),
      })}
    >
      {empty ? (
        <div className="sidebar-search-empty empty" data-open="">
          <p className="sidebar-search-empty-title">{t("settingsPage.noResults")}</p>
        </div>
      ) : (
        <div key={query.trim().toLowerCase()} className="sidebar-search-groups">
          {sections.map(({ header, headerIndex, children }) => {
            const headerActive = headerIndex === activeIndex;
            const headerSelected = header.id === selectedId;
            return (
              <div
                key={header.id}
                className="sidebar-search-group"
                {...marks({ "data-search-section": header.section })}
              >
                <Button
                  bare
                  type="button"
                  // A result stays out of the Tab order, as a plain button is in WebKit: the arrows
                  // reach it from the field. (Base UI's button would set tabindex="0".)
                  tabIndex={undefined}
                  className="sidebar-search-item sidebar-search-section"
                  {...marks({
                    role: "option",
                    "aria-selected": headerActive,
                    "data-search-index": headerIndex,
                    "data-page-hit": header.id === "page:cloudModels" ? "cloudModels" : header.section,
                  })}
                  {...marks({
                    "data-active": headerActive ? "" : undefined,
                    "data-selected-hit": headerSelected ? "" : undefined,
                  })}
                  onMouseEnter={() => onHover(headerIndex)}
                  onClick={() => onSelect(header, headerIndex)}
                >
                  <span className="sidebar-search-icon">
                    <Icon name={header.symbol} />
                  </span>
                  <span className="sidebar-search-label">{header.title}</span>
                </Button>
                {children.map(({ item, index }) => {
                  const isActive = index === activeIndex;
                  const isSelected = item.id === selectedId;
                  return (
                    <Button
                      bare
                      key={item.id}
                      type="button"
                      tabIndex={undefined}
                      className="sidebar-search-item sidebar-search-row"
                      {...marks({
                        role: "option",
                        "aria-selected": isActive,
                        "data-search-index": index,
                        "data-row-key": item.key,
                      })}
                      {...marks({
                        "data-active": isActive ? "" : undefined,
                        "data-selected-hit": isSelected ? "" : undefined,
                      })}
                      onMouseEnter={() => onHover(index)}
                      onClick={() => onSelect(item, index)}
                    >
                      <span className="sidebar-search-label">{item.title}</span>
                    </Button>
                  );
                })}
              </div>
            );
          })}
        </div>
      )}
    </div>
  );
});
