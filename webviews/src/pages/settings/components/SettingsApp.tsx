import { Outlet, useRouterState } from "@tanstack/react-router";
import {
  useCallback,
  useDeferredValue,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  lazy,
  Suspense,
} from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { useStableCallback } from "../../../agent-session/acpmux/stableCallback";
import { useSettingsRouter, useStore, useRowState, shallowEqual, useDevBuild, useSettingsSelector } from "../context";
import { installKeyboard, runPageCommand } from "../keyboard";
import { parseLocation, sectionHref } from "../router";
import { homes, shownSection } from "../categories";
import { modelConnectionFocus } from "../sectionQueries";
import { rowsByKey } from "../schema";
import { placeCategory, visibleRowSection } from "../search";
import { preparedSearchOptions, usePreparedSearch } from "../preparedSearch";
import { managedOf, type SettingsState } from "../store";
import { ReadOnlyNotice } from "./ReadOnlyBanner";
import { SearchField } from "./SearchField";
import { TryOnSlot } from "./TryOnBar";
import { doctorTreatment } from "../customizeDoctor";
import { SidebarSearchResults } from "./SidebarSearchResults";
import { buildSidebarSearch, type SidebarSearchItem } from "./sidebarSearch";
import { SectionList } from "./SectionList";
import { SearchRehearsal } from "./SearchRehearsal";
import { ScrollArea } from "../../../ui/ScrollArea";
import { whenPageShown } from "../../shared/paintGate";
import { glassControlsOn } from "../glassControls";
import { configureKeyStyle, KEY_STYLE_KEY, SHORTCUT_LAYOUT_KEY } from "../../../ui/keyStyle";
import { useReleaseFlag } from "../../../experiments/releaseFlags";

/// The doctor's banner lives in ./DoctorNotice, its own chunk read when drawn, so the page's startup
/// script carries no card (lazyCards.test.ts).
const DoctorNoticeSlot = lazy(() =>
  import("./DoctorNotice").then(({ DoctorNoticeSlot }) => ({ default: DoctorNoticeSlot })),
);

/** What the page's frame reads of the store: the read-only notice's parts and the glass switch. */
const frameSlice = (state: SettingsState) => ({
  connected: state.connected,
  loaded: state.loaded,
  readable: state.readable,
  glassControls: glassControlsOn(state),
});

const wholeState = (state: SettingsState) => state;
const noState = () => null;

/**
 * The page (P1): the search field and the categories (or live ranked search results while typing)
 * in the sidebar at the window's left; the real category page stays visible on the right, jumping
 * and spotlighting the picked setting directly in place.
 */
export function SettingsApp() {
  const router = useSettingsRouter();
  const store = useStore();
  // The page's frame subscribes to the parts it draws, not to the whole store: a host list, Models
  // or Accounts change renders the card that shows it, not the frame, the sidebar and the route.
  const frame = useSettingsSelector(frameSlice, shallowEqual);
  const devBuild = useDevBuild();
  // cmux Cloud's categories hide and show with its release flag (categories.ts categoryHidden).
  useReleaseFlag("cloudRelease");
  const href = useRouterState({ router, select: (routerState) => routerState.location.href });
  // `app.keyStyle` and `app.shortcutLayout` are this page's own rows: every list on it follows them
  // (the page gets no `display` event), the rows and search field (keyboard.ts) and its listboxes.
  const keyStyle = useRowState(KEY_STYLE_KEY).value;
  const shortcutLayout = useRowState(SHORTCUT_LAYOUT_KEY).value;
  useEffect(() => {
    // A build whose schema has no such row (yet) keeps what the page was given.
    if (keyStyle === undefined && shortcutLayout === undefined) return;
    configureKeyStyle({ [KEY_STYLE_KEY]: keyStyle, [SHORTCUT_LAYOUT_KEY]: shortcutLayout });
  }, [keyStyle, shortcutLayout]);
  const location = parseLocation(href);
  useEffect(() => {
    const url = new URL(href, "settings://page");
    const connectionFocus = modelConnectionFocus(url.searchParams.get("focus"));
    if (!connectionFocus) return;
    url.searchParams.set("focus", connectionFocus);
    router.history.replace("/settings/models" + url.search);
  }, [href, router]);
  const [query, setFieldQuery] = useState(location.query);
  const written = useRef(location.query);
  const typed = useRef(location.query);
  // The search's text is built in idle moments, not by the key that starts a search (searchPrepared.test),
  // then one search is rehearsed unseen, unless a search already ran: the person's, or the one a
  // route with a query opened (searchRehearsal.test).
  const warmed = useRef(false);
  const [rehearsing, setRehearsing] = useState(false);
  const rehearse = useCallback(() => {
    if (warmed.current) return;
    warmed.current = true;
    if (typed.current === "" && preparedSearchOptions.rehearse) setRehearsing(true);
  }, []);
  const endRehearsal = useCallback(() => setRehearsing(false), []);
  // A query from anywhere (a key, the route) ends a rehearsal: it draws only beside an empty field, and
  // one hidden by a query would otherwise come back when the field empties.
  if (rehearsing && query !== "") setRehearsing(false);
  const prepared = usePreparedSearch(store, devBuild, rehearse);
  const place = `${location.section}\n${location.focus ?? ""}\n${location.workspace ?? ""}`;
  const routed = useRef(place);
  useEffect(() => {
    const moved = routed.current !== place;
    routed.current = place;
    if (!moved && location.query === written.current) return;
    written.current = location.query;
    if (location.query === typed.current) return;
    typed.current = location.query;
    setFieldQuery(location.query);
  }, [place, location.query]);
  const replaceSearch = useCallback(
    (next: { query: string }) => {
      const current = parseLocation(router.state.location.href);
      written.current = next.query;
      router.history.replace(sectionHref(current.section, current.focus, current.workspace, next));
    },
    [router],
  );
  const setQuery = (next: string) => {
    typed.current = next;
    // A search of the person's own warms the code. A rehearsal queued or drawn goes: this update
    // follows any queued one, and the rehearsal never draws beside a query (below).
    warmed.current = true;
    setRehearsing(false);
    setFieldQuery(next);
  };
  const keepSearch = useCallback(() => {
    if (typed.current !== written.current) replaceSearch({ query: typed.current });
  }, [replaceSearch]);
  // Once the search text is prepared, the results draw with the key that asks for them, in one pass
  // (searchOneCommit.test): they are sidebar rows, and their search costs a fraction of a millisecond.
  // Before, a key's results draw a pass after its letter: that search builds the text, and the field
  // shows the letter first (searchPrepared.test). The deferred value is constant once prepared, so a
  // key then schedules no second pass.
  const settledQuery = useDeferredValue(prepared ? "" : query);
  const shownQuery = prepared ? query : settledQuery;
  const searching = shownQuery.trim() !== "" && query.trim() !== "";
  // The results read the whole state (values, notes, managed keys), so only a search shown follows
  // every store change; with no search this is null and no store change renders the frame.
  const searchState = useSettingsSelector(searching ? wholeState : noState);

  const sidebarModel = useMemo(
    () =>
      searchState
        ? buildSidebarSearch(shownQuery, searchState)
        : { sections: [], items: [], defaultActiveIndex: 0, totalCount: 0 },
    [shownQuery, searchState],
  );

  // Tag pointer/keyboard overrides by `shownQuery` so changing the query resets them without
  // calling setState during render (which would force a second render of SettingsApp on every key).
  const [activeOverride, setActiveOverride] = useState<{ query: string; index: number } | null>(null);
  const [selectedOverride, setSelectedOverride] = useState<{ query: string; id: string } | null>(null);
  const [scrollStep, setScrollStep] = useState(0);
  const activeIndex = activeOverride?.query === shownQuery ? activeOverride.index : null;
  const selectedId = selectedOverride?.query === shownQuery ? selectedOverride.id : null;
  const resolvedActive = activeIndex ?? sidebarModel.defaultActiveIndex;
  const clampedActive = sidebarModel.items.length > 0 ? Math.min(resolvedActive, sidebarModel.items.length - 1) : 0;

  const clearField = useCallback(() => {
    written.current = "";
    typed.current = "";
    setFieldQuery("");
  }, []);
  const go = useCallback(
    (section: string, focus?: string, options?: { keepQuery?: boolean }) => {
      if (options?.keepQuery) {
        const activeQuery = typed.current;
        written.current = activeQuery;
        router.history.push(sectionHref(section, focus, null, activeQuery ? { query: activeQuery } : undefined));
      } else {
        keepSearch();
        clearField();
        router.history.push(sectionHref(section, focus));
      }
    },
    [router, clearField, keepSearch],
  );
  const reveal = useCallback(
    (key: string) => {
      const row = rowsByKey.get(key);
      if (row) go(visibleRowSection(key) ?? homes.get(key)?.category ?? row.section, key, { keepQuery: true });
      else {
        const category = placeCategory(key);
        if (category) go(category, key, { keepQuery: true });
      }
    },
    [go],
  );
  const keyboardRef = useCallback(
    (root: HTMLDivElement | null) => {
      if (!root) return;
      const actions = {
        back: () => {
          keepSearch();
          router.history.back();
        },
        forward: () => {
          keepSearch();
          router.history.forward();
        },
        reveal,
        reset: (key: string) => {
          const current = store.getSnapshot();
          if (current.rows.get(key)?.customized && !managedOf(current, key)) void store.reset(key);
        },
      };
      const removeKeys = installKeyboard(root, actions);
      const removeCommands = store.onCommand((command) => runPageCommand(root.ownerDocument, command, actions));
      return () => {
        removeKeys();
        removeCommands();
      };
    },
    [router, store, reveal, keepSearch],
  );
  const section = shownSection(location.section, devBuild);
  const [pageShown, setPageShown] = useState(false);
  useEffect(() => whenPageShown(() => setPageShown(true)), []);
  const [openedOn, setOpenedOn] = useState(section);
  if (!pageShown && section !== openedOn) setOpenedOn(section);
  const [switched, setSwitched] = useState(false);
  if (pageShown && !switched && section !== openedOn) setSwitched(true);
  const content = useRef<HTMLElement>(null);
  const prevSection = useRef(section);
  useLayoutEffect(() => {
    if (prevSection.current === section) return;
    prevSection.current = section;
    if (location.focus) return;
    const node = content.current;
    if (!node) return;
    const doc = node.ownerDocument;
    const scrollTop = () => {
      if (isPageHidden(doc)) return false;
      node.scrollTo?.({ top: 0 });
      return true;
    };
    if (scrollTop()) return;
    let active = true;
    let stop = () => {};
    stop = onPageVisibilityChange((hidden) => {
      if (!active || hidden) return;
      stop();
      stop = () => {};
      scrollTop();
    }, doc);
    return () => {
      active = false;
      stop();
    };
  }, [section, location.focus]);
  const select = (category: string) => {
    if (category === section && !searching) content.current?.scrollTo?.({ top: 0 });
    keepSearch();
    clearField();
  };
  const selectSection = useStableCallback(select);

  const activateSearchItem = useStableCallback((item: SidebarSearchItem, index: number, keepQuery: boolean) => {
    setActiveOverride({ query: shownQuery, index });
    setSelectedOverride(keepQuery ? { query: shownQuery, id: item.id } : null);
    if (item.kind === "page") {
      go(item.section, item.cardFocus, { keepQuery });
    } else {
      go(item.section, item.key, { keepQuery });
    }
  });

  const handleSelectItem = useStableCallback((item: SidebarSearchItem, index: number) => {
    activateSearchItem(item, index, true);
  });

  const handleHoverItem = useStableCallback((index: number) => {
    setActiveOverride((prev) =>
      prev?.query === shownQuery && prev.index === index ? prev : { query: shownQuery, index },
    );
  });

  const handleStep = useStableCallback((delta: -1 | 1): boolean => {
    if (!searching || sidebarModel.items.length === 0) return false;
    setActiveOverride((prev) => {
      const base = prev?.query === shownQuery ? prev.index : sidebarModel.defaultActiveIndex;
      const next = Math.max(0, Math.min(sidebarModel.items.length - 1, base + delta));
      return { query: shownQuery, index: next };
    });
    setScrollStep((step) => step + 1);
    return true;
  });

  const submit = () => {
    const trimmed = query.trim();
    if (!trimmed) return;
    const liveModel = shownQuery === query ? sidebarModel : buildSidebarSearch(query, store.getSnapshot());
    const idx = activeIndex ?? liveModel.defaultActiveIndex;
    const chosen = liveModel.items[Math.min(idx, Math.max(0, liveModel.items.length - 1))];
    if (chosen) {
      activateSearchItem(chosen, Math.min(idx, liveModel.items.length - 1), true);
    }
  };

  return (
    <div
      className="settings"
      ref={keyboardRef}
      data-section-switched={switched ? "" : undefined}
      data-page-shown={pageShown ? "" : undefined}
      data-glass-controls={frame.glassControls ? "" : undefined}
    >
      {/* The search's mark sits on the sidebar, not on the page's root: a root attribute restyles the
          whole page on the key that starts a search and on the one that ends it (searchContained.test). */}
      <aside className="sidebar" data-searching={query !== "" || shownQuery !== "" ? "" : undefined}>
        <SearchField query={query} onQuery={setQuery} onSubmit={submit} onStep={handleStep} onRest={keepSearch} />
        {/* The sidebar scrollbar only appears while scrolling (refined.css), so watching every
            keystroke's search-result height change via BaseScrollArea.Content's ResizeObserver only
            adds wasted computeThumbPosition + --scroll-area-overflow-* style recalcs on the typing
            hot path. Viewport scroll and window resize still keep the thumb accurate. */}
        <ScrollArea
          fade
          observeContentSize={false}
          className="sidebar-scroll"
          viewportClassName="sidebar-scroll-viewport"
        >
          {searching && (
            <SidebarSearchResults
              query={shownQuery}
              model={sidebarModel}
              activeIndex={clampedActive}
              scrollStep={scrollStep}
              selectedId={selectedId}
              onSelect={handleSelectItem}
              onHover={handleHoverItem}
            />
          )}
          {/* Hidden, not unmounted, while the results show: the key that ends a search would
              otherwise mount every category link again (searchKeepsList.test). */}
          <SectionList current={section} onSelect={selectSection} hidden={searching} />
        </ScrollArea>
        {rehearsing && query === "" && <SearchRehearsal onDone={endRehearsal} />}
      </aside>
      <main className="content" ref={content}>
        <div className="column">
          <ReadOnlyNotice connected={frame.connected} loaded={frame.loaded} readable={frame.readable} />
          <TryOnSlot />
          {doctorTreatment() === "banner" && (
            <Suspense fallback={null}>
              <DoctorNoticeSlot place="banner" />
            </Suspense>
          )}
          <div className="search-swap" data-category-page="" data-shown="">
            <Outlet />
          </div>
        </div>
      </main>
    </div>
  );
}
