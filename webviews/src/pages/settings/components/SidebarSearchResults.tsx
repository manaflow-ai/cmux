import { Button } from "../../../ui/Button";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { memo, useLayoutEffect, useRef, type MouseEvent } from "react";
import { Icon } from "../icons";
import { t } from "../strings";
import type {
  SidebarSearchChildItem,
  SidebarSearchItem,
  SidebarSearchModel,
  SidebarSearchPageItem,
} from "./sidebarSearch";

const SidebarSearchSectionButton = memo(function SidebarSearchSectionButton({
  header,
  index,
  active,
  selected,
  rehearsal,
}: {
  header: SidebarSearchPageItem;
  index: number;
  active: boolean;
  selected: boolean;
  rehearsal: boolean;
}) {
  const optionMarks = rehearsal
    ? {}
    : {
        role: "option" as const,
        "aria-selected": active,
        "data-search-index": index,
        "data-page-hit": header.id === "page:cloudModels" ? "cloudModels" : header.section,
        "data-active": active ? "" : undefined,
        "data-selected-hit": selected ? "" : undefined,
      };
  return (
    <Button
      bare
      type="button"
      // A result stays out of the Tab order, as a plain button is in WebKit: the arrows
      // reach it from the field. (Base UI's button would set tabindex="0".)
      tabIndex={undefined}
      className="sidebar-search-item sidebar-search-section"
      {...optionMarks}
    >
      <span className="sidebar-search-icon">
        <Icon name={header.symbol} />
      </span>
      <span className="sidebar-search-label">{header.title}</span>
    </Button>
  );
});

const SidebarSearchRowButton = memo(function SidebarSearchRowButton({
  item,
  index,
  active,
  selected,
  rehearsal,
}: {
  item: SidebarSearchChildItem;
  index: number;
  active: boolean;
  selected: boolean;
  rehearsal: boolean;
}) {
  const optionMarks = rehearsal
    ? {}
    : {
        role: "option" as const,
        "aria-selected": active,
        "data-search-index": index,
        "data-row-key": item.key,
        "data-active": active ? "" : undefined,
        "data-selected-hit": selected ? "" : undefined,
      };
  return (
    <Button bare type="button" tabIndex={undefined} className="sidebar-search-item sidebar-search-row" {...optionMarks}>
      <span className="sidebar-search-label">{item.title}</span>
    </Button>
  );
});

function optionIndexFromEvent(event: MouseEvent<HTMLDivElement>): number {
  const target = event.target;
  if (!(target instanceof Element)) return -1;
  const option = target.closest<HTMLElement>("[data-search-index]");
  if (!option) return -1;
  const raw = option.dataset.searchIndex;
  if (raw === undefined) return -1;
  const parsed = Number(raw);
  return Number.isInteger(parsed) && parsed >= 0 ? parsed : -1;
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
  scrollStep = 0,
  selectedId,
  onSelect,
  onHover,
  rehearsal = false,
}: {
  query: string;
  model: SidebarSearchModel;
  activeIndex: number;
  /** Incremented only on explicit keyboard stepping (ArrowUp/ArrowDown); typing never calls
   * scrollIntoView so a search key triggers zero forced synchronous layouts. */
  scrollStep?: number;
  selectedId: string | null;
  onSelect: (item: SidebarSearchItem, index: number) => void;
  onHover: (index: number) => void;
  /** Drawn unseen by SearchRehearsal: the same boxes and classes, with none of the roles and data
   * attributes the page and its tests look results up by. */
  rehearsal?: boolean;
}) {
  const listRef = useRef<HTMLDivElement | null>(null);
  const scrolledByStep = useRef(false);

  // Only scroll an option into view when the person stepped with keyboard arrows: calling
  // scrollIntoView on every query mount or defaultActiveIndex flip forces a synchronous style
  // recalc and full layout on the typing hot path.
  useLayoutEffect(() => {
    if (rehearsal || scrollStep === 0) return;
    const activeEl = listRef.current?.querySelector<HTMLElement>(`[data-search-index="${activeIndex}"]`);
    if (!activeEl) return;
    const doc = activeEl.ownerDocument;
    if (!isPageHidden(doc)) {
      scrolledByStep.current = true;
      activeEl.scrollIntoView?.({ block: "nearest" });
      return;
    }
    let done = false;
    let stop = () => {};
    const reveal = () => {
      if (done || isPageHidden(doc)) return;
      done = true;
      stop();
      if (!activeEl.isConnected) return;
      scrolledByStep.current = true;
      activeEl.scrollIntoView?.({ block: "nearest" });
    };
    stop = onPageVisibilityChange((hidden) => {
      if (!hidden) reveal();
    }, doc);
    if (!isPageHidden(doc)) reveal();
    return () => {
      done = true;
      stop();
    };
  }, [activeIndex, scrollStep, rehearsal]);

  // If keyboard stepping scrolled the list, return to the top pre-paint when a new query replaces
  // it without reading or writing scroll geometry during ordinary typing or while hidden.
  useLayoutEffect(() => {
    if (rehearsal || !scrolledByStep.current) return;
    const node = listRef.current;
    const viewport = node?.closest<HTMLElement>(".sidebar-scroll-viewport");
    if (!viewport) {
      scrolledByStep.current = false;
      return;
    }
    const doc = viewport.ownerDocument;
    if (!isPageHidden(doc)) {
      scrolledByStep.current = false;
      viewport.scrollTop = 0;
      return undefined;
    }
    let stopVisibility: (() => void) | undefined;
    stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) return;
      stopVisibility?.();
      stopVisibility = undefined;
      if (!scrolledByStep.current) return;
      scrolledByStep.current = false;
      if (viewport.isConnected) viewport.scrollTop = 0;
    }, doc);
    return () => {
      stopVisibility?.();
    };
  }, [query, rehearsal]);

  // Delegate hover and click once on the groups container so individual Base UI buttons carry no
  // per-row event closures (avoids mergeProps / trampoline overhead across all search options).
  const handleMouseOver = (event: MouseEvent<HTMLDivElement>) => {
    if (rehearsal) return;
    const index = optionIndexFromEvent(event);
    if (index >= 0 && index !== activeIndex) onHover(index);
  };

  const handleClick = (event: MouseEvent<HTMLDivElement>) => {
    if (rehearsal) return;
    const index = optionIndexFromEvent(event);
    if (index < 0) return;
    const item = model.items[index];
    if (item) onSelect(item, index);
  };

  const { sections, totalCount } = model;
  const empty = sections.length === 0;
  const rootMarks = rehearsal
    ? {}
    : {
        "data-sidebar-search-results": "",
        "data-search-results": "",
        // The query these results are for (searchOneCommit.test).
        "data-results-for": query.trim(),
        "data-matches": totalCount,
        role: "listbox" as const,
        "aria-label": t("settingsPage.search"),
      };

  return (
    <div ref={listRef} className="sidebar-search-results" {...rootMarks}>
      {empty ? (
        <div className="sidebar-search-empty empty" data-open="">
          <p className="sidebar-search-empty-title">{t("settingsPage.noResults")}</p>
        </div>
      ) : (
        // Keep the groups container mounted across keystrokes so surviving sections, Base UI
        // buttons and SVG icons reconcile in place instead of unmounting/remounting on every key.
        <div className="sidebar-search-groups" onMouseOver={handleMouseOver} onClick={handleClick}>
          {sections.map(({ header, headerIndex, children }) => (
            <div
              key={header.id}
              className="sidebar-search-group"
              {...(rehearsal ? {} : { "data-search-section": header.section })}
            >
              <SidebarSearchSectionButton
                header={header}
                index={headerIndex}
                active={headerIndex === activeIndex}
                selected={header.id === selectedId}
                rehearsal={rehearsal}
              />
              {children.map(({ item, index }) => (
                <SidebarSearchRowButton
                  key={item.id}
                  item={item}
                  index={index}
                  active={index === activeIndex}
                  selected={item.id === selectedId}
                  rehearsal={rehearsal}
                />
              ))}
            </div>
          ))}
        </div>
      )}
    </div>
  );
});
