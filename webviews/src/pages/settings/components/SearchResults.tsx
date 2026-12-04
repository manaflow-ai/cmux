import { memo, useEffect, useLayoutEffect, useMemo, lazy, Suspense } from "react";
import { categoryById, shownCategories, sidebarSections, type Category, type CategoryGroup } from "../categories";
import { shallowEqual, useSettingsSelector, useStore, useSettingsRouter } from "../context";
import type { SettingsState } from "../store";
import type { DevicesJoinState } from "../ops";
import { Icon } from "../icons";
import { CLOUD_MODELS_FOCUS, sectionHref } from "../router";
import { filterRows, filterPages, modelSettingsMatches, filterPlaces, joinConsentPlaces, narrows } from "../search";
import { rowsByKey } from "../schema";
import { t, text } from "../strings";
import { CHIEF_PET_ROWS } from "../cardRows";
import { AskCmuxRow } from "./AskCmuxRow";
import { GroupList, SearchCategory } from "./GroupList";
import { drawOnScreen } from "../nearViewport";
import { SearchMarks } from "./Highlight";
import { Button } from "../../../ui/Button";

/** Each category's page title (the sidebar section that holds it), for a result's crumb. */
const pageTitles = new Map(
  sidebarSections.flatMap((section) =>
    section.title ? section.categories.map((id) => [id, section.title!] as const) : [],
  ),
);

const searchInputs = (state: SettingsState) => ({
  rows: state.rows,
  revision: state.revision,
  devBuild: state.host?.dev_build === true,
  // Settings > Devices' join consent state: the page-only places search matches beside the rows.
  join: state.host?.devices_join ?? null,
});

// The Chief Pet card (and its characters' art) loads when a search first matches its rows, not with
// the page; its Chief category may draw later (near the viewport, or as Up or Down steps onto its
// box), and then draws the loaded card in that frame, so the focus finds the card's stops.
let petCardModule: typeof import("./ChiefPetCard") | null = null;
let petCardLoad: Promise<void> | null = null;
const loadPetCard = () =>
  (petCardLoad ??= import("./ChiefPetCard").then((module) => {
    petCardModule = module;
  }));
const LazyChiefPetCard = lazy(() => loadPetCard().then(() => ({ default: petCardModule!.ChiefPetCard })));
function ChiefPetCard({ visibleRows }: { visibleRows: ReadonlySet<string> }) {
  const Loaded = petCardModule?.ChiefPetCard;
  return Loaded ? (
    <Loaded visibleRows={visibleRows} />
  ) : (
    <Suspense fallback={null}>
      <LazyChiefPetCard visibleRows={visibleRows} />
    </Suspense>
  );
}
// Settings > Devices' join consent switches, likewise, when a search first matches one.
const JoinGroup = lazy(() => import("./DevicesCard").then(({ JoinGroup }) => ({ default: JoinGroup })));

// The Chief category's groups without the rows its Pet card draws: one list per schema, so each
// group keeps its object across keys and its memoized SearchGroup skips the keys that leave it as is.
const petFree = new WeakMap<readonly CategoryGroup[], CategoryGroup[]>();
function withoutPetRows(groups: readonly CategoryGroup[]): CategoryGroup[] {
  let kept = petFree.get(groups);
  if (!kept) {
    kept = groups
      .map((group) => ({ ...group, rows: group.rows.filter((row) => !CHIEF_PET_ROWS.has(row.key)) }))
      .filter((group) => group.rows.length > 0);
    petFree.set(groups, kept);
  }
  return kept;
}

/**
 * Matching rows from every category, editable in place, grouped by category under a crumb, its
 * page then the category ("AI › Agents"; a page's own category is just its name), so a result says
 * where it lives among the six pages (findings G6, the search-first layout's results). Only
 * matching categories, groups and rows draw, at once, as a keystroke's results should (no motion on
 * what the keyboard changes many times a minute); a category or group far from the viewport is one
 * box until a scroll brings it near (GroupList's SearchCategory and SearchGroup). Page-only places match beside the rows (search.ts `PagePlace`): Settings >
 * Devices' join consent switches show, live, under Devices.
 */
// A memo component: the page draws again on any change to its state (the host's lists among them),
// and the results take only the query.
// perf-hot: 8ms settings-search-key (each key typed into the search: its whole page, busy p95)
export const SearchResults = memo(function SearchResults({ query }: { query: string }) {
  // Only what the filter reads: the values (a search finds a row by its value), the owner's
  // revision, whether the host is a DEV build and Devices' join consent state. The host's lists, connectivity and every other
  // part of the page's state change without filtering again or drawing the results.
  const { rows, revision, devBuild, join } = useSettingsSelector(searchInputs, shallowEqual);
  return <Results query={query} rows={rows} revision={revision} devBuild={devBuild} join={join} />;
});

type SearchInputs = ReturnType<typeof searchInputs>;

const Results = memo(function Results({ query, rows, revision, devBuild, join }: { query: string } & SearchInputs) {
  const store = useStore();
  const categories = useMemo(() => shownCategories(devBuild), [devBuild]);
  const matches = useMemo(() => filterNarrowing(query, rows, revision, devBuild), [devBuild, query, rows, revision]);
  const shown = useMemo(() => new Set(matches.flatMap((match) => match.rows.map((row) => row.key))), [matches]);
  // Each category's matching rows, in the page's order: the filter's own groups, no scan of every row.
  const byCategory = useMemo(() => new Map(matches.map((match) => [match.category.id, match.rows])), [matches]);
  // A search that matches the Chief Pet card's rows asks for its code (ChiefPetCard above).
  const petMatched = useMemo(() => [...CHIEF_PET_ROWS].some((key) => shown.has(key)), [shown]);
  useEffect(() => {
    if (petMatched) void loadPetCard();
  }, [petMatched]);
  const places = useMemo(() => filterPlaces(query, joinConsentPlaces(join)), [join, query]);
  // One key per line: the same places on the next key are the same prop (ResultCategory).
  const placeKeys = places.map((place) => place.key).join("\n");
  // Pages the words name (their title, or the words of cards that draw no schema rows, such as
  // Devices' Screen sharing and Control): a link to each, above the rows.
  const modelMatches = modelSettingsMatches(query);
  const pages = useMemo(() => {
    const hits = filterPages({ query, devBuild });
    return modelMatches.models && !hits.some((page) => page.id === "models") ? [categoryById("models"), ...hits] : hits;
  }, [devBuild, modelMatches.models, query]);
  const router = useSettingsRouter();
  const empty = shown.size === 0 && places.length === 0 && pages.length === 0 && !modelMatches.cloud;
  // No row draws with the key's first render: each category, group and row draws when it shows on
  // screen (before the frame paints, nearViewport.ts) or comes near the viewport, so a keystroke
  // costs the rows a window shows, not every match, nor a fixed count of first rows wherever they
  // are. The last matching row draws at once: End, Vim's G and Emacs' M-> reach it before the rows
  // above it draw. The Chief Pet card's rows count too: a Chief category whose Pet rows hold the
  // last match draws at once with its card.
  const eager = useMemo(() => {
    let last: string | undefined;
    for (const match of matches) last = match.rows.at(-1)?.key ?? last;
    return new Set(last ? [last] : []);
  }, [matches]);
  // After each commit of the results, every part that shows on screen and still waits draws, before
  // the frame paints (nearViewport.ts): a key's new categories, and the boxes a narrower query
  // moved up into view.
  useLayoutEffect(() => drawOnScreen());
  return (
    // The query reaches the marked texts alone (Highlight): no row, slot or group draws again for its marks.
    <SearchMarks value={query}>
      <div className="search-results" data-search-results="" data-matches={shown.size}>
        <div className="empty" data-open={empty ? "" : undefined} hidden={!empty}>
          <p>{t("settingsPage.noResults")}</p>
          {empty && query.trim() ? <AskCmuxRow words={query} onAsk={() => void store.askCmux(query)} /> : null}
        </div>
        {(pages.length > 0 || modelMatches.cloud) && (
          <div className="search-pages" data-search-pages="">
            {pages.map((page) => {
              const section = sidebarSections.find((run) => run.categories.includes(page.id))?.title;
              return (
                <Button
                  bare
                  type="button"
                  className="ask-cmux search-page"
                  key={page.id}
                  data-page-hit={page.id}
                  onClick={() => router.history.push(sectionHref(page.id))}
                >
                  <Icon name="arrow.turn.down.right" />
                  <span className="ask-cmux-text">
                    <span className="ask-cmux-title">{text(page.title)}</span>
                    {section ? <span className="ask-cmux-words">{text(section)}</span> : null}
                  </span>
                </Button>
              );
            })}
            {modelMatches.cloud && (
              <Button
                bare
                type="button"
                className="ask-cmux search-page"
                data-page-hit="cloudModels"
                onClick={() => router.history.push(sectionHref("cloud", CLOUD_MODELS_FOCUS))}
              >
                <Icon name="arrow.turn.down.right" />
                <span className="ask-cmux-text">
                  <span className="ask-cmux-title">{t("settingsWindow.cloud.models.title")}</span>
                  <span className="ask-cmux-words">{text(categoryById("cloud").title)}</span>
                </span>
              </Button>
            )}
          </div>
        )}
        {categories.map((category) => {
          const joinShown = join !== null && places.some((place) => place.category === category.id);
          const matched = byCategory.get(category.id) ?? [];
          // A category with no match draws nothing: hidden sections cost a one-letter search their
          // groups and slots, and a keystroke that brings one back draws only its boxes (GroupList).
          if (!joinShown && matched.length === 0) return null;
          return (
            <ResultCategory
              key={category.id}
              category={category}
              matched={matched.map((row) => row.key).join("\n")}
              first={matched
                .filter((row) => eager.has(row.key))
                .map((row) => row.key)
                .join("\n")}
              join={joinShown ? join : null}
              places={joinShown ? placeKeys : null}
            />
          );
        })}
      </div>
    </SearchMarks>
  );
});

type PriorFilter = {
  query: string;
  rows: SearchInputs["rows"];
  revision: number;
  devBuild: boolean;
  matches: ReturnType<typeof filterRows>;
};

const keySet = (keys: string) => new Set(keys ? keys.split("\n") : []);

/**
 * The last filter's query, inputs and matches: a key that adds text to the query tests only the rows
 * the last one matched (search.ts `narrows`). A cache of a pure function, kept out of the component
 * (the React Compiler compiles no component that writes a value it holds), so a render React drops
 * leaves it right, and any inputs but the last filter all rows.
 */
let lastFilter: PriorFilter | null = null;

function filterNarrowing(query: string, rows: SearchInputs["rows"], revision: number, devBuild: boolean) {
  const last = lastFilter;
  const within =
    last && last.rows === rows && last.revision === revision && last.devBuild === devBuild && narrows(query, last.query)
      ? last.matches
      : undefined;
  const matches = filterRows({
    query,
    // valueOf (store.ts) as it reads `state.rows`: the owner's value, else the schema's default.
    valueOf: (key) => {
      const row = rows.get(key);
      return row ? row.value : rowsByKey.get(key)?.default;
    },
    devBuild,
    scope: "user",
    revision,
    within,
  });
  lastFilter = { query, rows, revision, devBuild, matches };
  return matches;
}

/** A category's crumb: its page's title, unless the page is the category itself. */
const crumbOf = (category: Category) => {
  const page = pageTitles.get(category.id);
  const name = page ? text(page) : null;
  return name && name !== text(category.title) ? name : null;
};

/**
 * One category in the results. A memo over its matching rows and the rows it draws at once (one key
 * per line): a key that leaves both as they were draws nothing in it (a key that narrows the search
 * draws only the categories whose matches change). A category holding the search's last match, or
 * a join place, draws at once; any other is one box until it shows on screen or comes near the
 * viewport (SearchCategory), the Chief one and its Pet card too: the card's row keys hold most
 * letters, and its 18 mascot images drew on nearly every first letter, wherever the category sat.
 */
const ResultCategory = memo(function ResultCategory({
  category,
  matched,
  first,
  join,
  places,
}: {
  category: Category;
  matched: string;
  first: string;
  join: DevicesJoinState | null;
  /** The join places search shows, one key per line. */
  places: string | null;
}) {
  const shown = useMemo(() => keySet(matched), [matched]);
  const only = useMemo(() => (places === null ? null : keySet(places)), [places]);
  const eager = useMemo(() => keySet(first), [first]);
  const pet = category.id === "chief";
  const petRows = useMemo(
    () => (pet ? new Set([...shown].filter((key) => CHIEF_PET_ROWS.has(key))) : null),
    [pet, shown],
  );
  const groups = pet ? withoutPetRows(category.groups) : category.groups;
  const crumb = crumbOf(category);
  return (
    <SearchCategory
      id={category.id}
      eager={join !== null || eager.size > 0}
      // The box counts the Pet card's rows as rows.
      groups={category.groups}
      shown={shown}
      title={
        <h2 className="result-section-title">
          {crumb && (
            <>
              <span className="result-section-page">{crumb}</span>
              <span className="result-section-crumb" aria-hidden="true">
                {" › "}
              </span>
            </>
          )}
          {text(category.title)}
        </h2>
      }
    >
      {(onScreen) => (
        <>
          {petRows && petRows.size > 0 && <ChiefPetCard visibleRows={petRows} />}
          {join && only && (
            <Suspense fallback={null}>
              <JoinGroup join={join} only={only} />
            </Suspense>
          )}
          {/* The rows on screen as the category drew draw with it (SearchCategory). */}
          <GroupList
            groups={groups}
            shown={shown}
            eager={onScreen ? new Set([...eager, ...keySet(onScreen)]) : eager}
          />
        </>
      )}
    </SearchCategory>
  );
});
