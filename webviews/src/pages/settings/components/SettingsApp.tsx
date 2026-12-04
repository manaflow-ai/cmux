import { Outlet, useRouterState } from "@tanstack/react-router";
import { useCallback, useDeferredValue, useEffect, useRef, useState, lazy, Suspense } from "react";
import { useStableCallback } from "../../../agent-session/acpmux/stableCallback";
import { useSettingsRouter, useSettingsState, useStore, useRowState } from "../context";
import { installKeyboard, runPageCommand } from "../keyboard";
import { CLOUD_MODELS_FOCUS, parseLocation, sectionHref } from "../router";
import { homes, shownSection } from "../categories";
import { modelConnectionFocus } from "../sectionQueries";
import { rowsByKey } from "../schema";
import {
  exactSettingsDestination,
  filterRows,
  modelSettingsMatches,
  exactPlace,
  filterPlaces,
  joinConsentPlaces,
  placeCategory,
} from "../search";
import { managedOf, valueOf } from "../store";
import { ReadOnlyNotice } from "./ReadOnlyBanner";
import { SearchField } from "./SearchField";
import { TryOnSlot } from "./TryOnBar";
import { doctorTreatment } from "../customizeDoctor";
import { SearchResults } from "./SearchResults";
import { SectionList } from "./SectionList";
import { ScrollArea } from "../../../ui/ScrollArea";
import { whenPageShown } from "../../shared/paintGate";
import { PageShown } from "../pageShown";
import { glassControlsOn } from "../glassControls";
import { configureKeyStyle, KEY_STYLE_KEY, SHORTCUT_LAYOUT_KEY } from "../../../ui/keyStyle";

/// The doctor's banner lives in ./DoctorNotice, its own chunk read when drawn, so the page's startup
/// script carries no card (lazyCards.test.ts).
const DoctorNoticeSlot = lazy(() =>
  import("./DoctorNotice").then(({ DoctorNoticeSlot }) => ({ default: DoctorNoticeSlot })),
);

/**
 * The page (P1): the search field and the categories in the sidebar at the window's left, the
 * category (or the search results) in a centered column on the right. The root route's
 * component: the category is the matched section route (`<Outlet />`), and the search's text is
 * the route's search (`?q=`).
 */
export function SettingsApp() {
  const router = useSettingsRouter();
  const store = useStore();
  const state = useSettingsState();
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
  // The field answers each keystroke from its own text. The URL keeps it (replace, no history
  // entry) once the search rests: when the field loses focus (a click anywhere else, a section
  // link among them) and before the page's own navigations (go, Back, Forward), so Back returns to
  // the search. Not on each keystroke: a route change runs the router's load and draws the page
  // again, synchronously, which took the deferred results out of the background and was most of
  // a keystroke's cost. Any other route change (back, forward, a swipe, the host, a section link)
  // puts its text in the field, typed text not yet written included. The route reaches the page
  // after the history does (the router's load), so its own write can arrive after more keys: a
  // route holding the text last written, at the same place (section, focus and workspace), is that
  // write landing, and leaves the field's newer text alone.
  const [query, setFieldQuery] = useState(location.query);
  const written = useRef(location.query);
  const typed = useRef(location.query);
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
    setFieldQuery(next);
  };
  const keepSearch = useCallback(() => {
    if (typed.current !== written.current) replaceSearch({ query: typed.current });
  }, [replaceSearch]);
  // The field answers each keystroke at once; the results (many rows with editors) render at a
  // lower priority that React can interrupt, so typing never waits on them.
  const shownQuery = useDeferredValue(query);
  // The results show while the field holds a search: the deferred text names them, and the field's
  // own text ends them at once (a revealed row's category shows in the same frame as its route).
  const searching = shownQuery.trim() !== "" && query.trim() !== "";
  // The category page stays mounted and laid out while a search shows: the key that empties the
  // field shows it again as it was, with no box, style or effect to build again (real app,
  // 2026-12-03: that key's p50 10 to 7 ms against a hidden Activity, which took down every box and
  // effect of the page and built them again). Hidden, it is skipped content (layout.css
  // `content-visibility: hidden`), no paint, and inert: no focus, no assistive tech, and Up/Down
  // (keyboard.ts) skip its rows; its own keys stop and its popovers close (pageShown.ts). The results draw
  // only while a search shows: kept hidden after one, they cost the next first letter more than
  // drawing them anew (real app, 2026-12-03: its p50 19 ms kept, 12 ms anew).

  // A section link or a revealed row ends the search: the field empties with the URL.
  const clearField = useCallback(() => {
    written.current = "";
    typed.current = "";
    setFieldQuery("");
  }, []);
  // A result revealed on the place the hidden page already shows (its section and focus): the route
  // does not change, so nothing on the page would reveal it again. The page draws anew, as a hidden
  // Activity's did as it showed, and reveals it (its rows' and cards' own reveal on mount).
  const [revealed, setRevealed] = useState(0);
  const go = useCallback(
    (section: string, focus?: string) => {
      const current = parseLocation(router.state.location.href);
      if (focus && current.section === section && current.focus === focus) setRevealed((count) => count + 1);
      keepSearch();
      clearField();
      router.history.push(sectionHref(section, focus));
    },
    [router, clearField, keepSearch],
  );
  const reveal = useCallback(
    (key: string) => {
      const row = rowsByKey.get(key);
      if (row) go(homes.get(key)?.category ?? row.section, key);
      else {
        // A page-only place (a join consent switch) opens its card's category on it.
        const category = placeCategory(key);
        if (category) go(category, key);
      }
    },
    [go],
  );
  // Stable across renders, so the document listeners are installed once per mount.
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
  // A DEV-only category (Development) is never shown outside DEV builds, however it was reached.
  const section = shownSection(location.section, state.host?.dev_build === true);
  // The category the page opens on draws still: no entrance on the open, whose first shown frame is
  // the settled page (Leo, 2026-10-20: "the settings flicker is bad when you load it";
  // settings-open-frames). The open is every category shown before the page is (a pooled page's
  // claim may route it first, paintGate.ts); a category picked after that fades in (layout.css
  // `settings-enter`).
  const [pageShown, setPageShown] = useState(false);
  useEffect(() => whenPageShown(() => setPageShown(true)), []);
  const [openedOn, setOpenedOn] = useState(section);
  if (!pageShown && section !== openedOn) setOpenedOn(section);
  const [switched, setSwitched] = useState(false);
  if (pageShown && !switched && section !== openedOn) setSwitched(true);
  // Reset scroll to the top when switching categories (unless landing on a focused row/card),
  // and also when clicking the active category again.
  const content = useRef<HTMLElement>(null);
  const prevSection = useRef(section);
  useEffect(() => {
    if (prevSection.current !== section) {
      prevSection.current = section;
      if (!location.focus) content.current?.scrollTo?.({ top: 0 });
    }
  }, [section, location.focus]);
  const select = (category: string) => {
    if (category === section && !searching) content.current?.scrollTo?.({ top: 0 });
    keepSearch();
    clearField();
  };
  // The category list takes one select for the page's life (its latest is read on a click), so a
  // keystroke, which draws this page again, draws none of its ~30 router links.
  const selectSection = useStableCallback(select);
  const submit = () => {
    const exact = exactSettingsDestination(query, state.host?.dev_build === true);
    if (exact) return go(exact.section, exact.card);
    // A place named exactly ("control", "remote control") opens first; one that only contains the words
    // comes after every matching row.
    const places = joinConsentPlaces(state.host?.devices_join);
    const exactJoin = exactPlace(query, places);
    if (exactJoin) {
      go(exactJoin.category, exactJoin.key);
      return;
    }
    const first = filterRows({
      query,
      valueOf: (key) => valueOf(state, key),
      devBuild: state.host?.dev_build === true,
      scope: "user",
      revision: state.revision,
    })[0]?.rows[0];
    const place = filterPlaces(query, places)[0];
    const matches = modelSettingsMatches(query);
    if (matches.models) go("models");
    else if (matches.cloud) go("cloud", CLOUD_MODELS_FOCUS);
    else if (first) reveal(first.key);
    else if (place) go(place.category, place.key);
    // Nothing matches: Return asks cmux for it, as the row under "No settings match." does.
    else if (query.trim()) void store.askCmux(query);
  };

  return (
    <div
      className="settings"
      ref={keyboardRef}
      data-section-switched={switched ? "" : undefined}
      // From the key that starts a search until the results of the key that ends it are gone: the
      // sidebar link of the page shown loses and takes back its mark with no transition (look.css).
      data-searching={query !== "" || shownQuery !== "" ? "" : undefined}
      data-page-shown={pageShown ? "" : undefined}
      data-glass-controls={glassControlsOn(state) ? "" : undefined}
    >
      <aside className="sidebar">
        <SearchField query={query} onQuery={setQuery} onSubmit={submit} onRest={keepSearch} />
        {/* The categories scroll under the search in the app's own thin scrollbar, the one the New Tab
            page's folder menu draws (Lucas 2026-11-11), never WebKit's. No title above the search and
            no notice under the list (Lawrence 2026-11-23: "remove settings header ... remove this
            thing"): the window already says Settings, and Personalization's card holds the doctor's
            findings. */}
        <ScrollArea fade className="sidebar-scroll" viewportClassName="sidebar-scroll-viewport">
          <SectionList current={searching ? null : section} onSelect={selectSection} />
        </ScrollArea>
      </aside>
      <main className="content" ref={content}>
        <div className="column">
          <ReadOnlyNotice connected={state.connected} loaded={state.loaded} readable={state.readable} />
          <TryOnSlot />
          {doctorTreatment() === "banner" && (
            <Suspense fallback={null}>
              <DoctorNoticeSlot place="banner" />
            </Suspense>
          )}
          <div
            key={revealed}
            className="search-swap"
            data-category-page=""
            data-shown={searching ? undefined : ""}
            inert={searching}
          >
            <PageShown value={!searching}>
              <Outlet />
            </PageShown>
          </div>
          {searching && <SearchResults query={shownQuery} />}
        </div>
      </main>
    </div>
  );
}
