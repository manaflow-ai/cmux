import { Button } from "../../../ui/Button";
import { memo, useEffect, useRef } from "react";
import { Icon } from "../icons";
import { t } from "../strings";
import type { SidebarSearchItem, SidebarSearchModel } from "./sidebarSearch";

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
