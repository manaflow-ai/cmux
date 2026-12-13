import { memo, useEffect, useRef, type ReactNode } from "react";
import { DrivenList, DrivenRow } from "../../../ui/DrivenList";
import { Icon } from "../icons";
import { t } from "../strings";
import type { SidebarSearchItem, SidebarSearchModel } from "./sidebarSearch";

type Marks = { [data: `data-${string}`]: string | undefined } & { "aria-selected"?: boolean };

/**
 * A result row. Live, it is a ui/DrivenRow option: the search field keeps the keyboard and focus,
 * its arrows move the active row, and a press picks the row without taking focus from the field.
 * In the rehearsal it is the same box and classes with no role and no marks.
 */
function ResultRow({
  rehearsal,
  className,
  marks,
  onHover,
  onPick,
  children,
}: {
  rehearsal: boolean;
  className: string;
  marks: Marks;
  onHover: () => void;
  onPick: () => void;
  children: ReactNode;
}) {
  if (rehearsal) return <div className={className}>{children}</div>;
  return (
    <DrivenRow kind="option" className={className} {...marks} onMouseEnter={onHover} onPick={onPick}>
      {children}
    </DrivenRow>
  );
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
  const listRef = useRef<HTMLDivElement | null>(null);

  useEffect(() => {
    const active = listRef.current?.querySelector<HTMLElement>(`[data-search-index="${activeIndex}"]`);
    active?.scrollIntoView?.({ block: "nearest" });
  }, [activeIndex]);

  const { sections, totalCount } = model;
  const empty = sections.length === 0;

  const body = empty ? (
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
            {...(rehearsal ? {} : { "data-search-section": header.section })}
          >
            <ResultRow
              rehearsal={rehearsal}
              className="sidebar-search-item sidebar-search-section"
              marks={{
                "aria-selected": headerActive,
                "data-search-index": String(headerIndex),
                "data-page-hit": header.id === "page:cloudModels" ? "cloudModels" : header.section,
                "data-active": headerActive ? "" : undefined,
                "data-selected-hit": headerSelected ? "" : undefined,
              }}
              onHover={() => onHover(headerIndex)}
              onPick={() => onSelect(header, headerIndex)}
            >
              <span className="sidebar-search-icon">
                <Icon name={header.symbol} />
              </span>
              <span className="sidebar-search-label">{header.title}</span>
            </ResultRow>
            {children.map(({ item, index }) => {
              const isActive = index === activeIndex;
              const isSelected = item.id === selectedId;
              return (
                <ResultRow
                  key={item.id}
                  rehearsal={rehearsal}
                  className="sidebar-search-item sidebar-search-row"
                  marks={{
                    "aria-selected": isActive,
                    "data-search-index": String(index),
                    "data-row-key": item.key,
                    "data-active": isActive ? "" : undefined,
                    "data-selected-hit": isSelected ? "" : undefined,
                  }}
                  onHover={() => onHover(index)}
                  onPick={() => onSelect(item, index)}
                >
                  <span className="sidebar-search-label">{item.title}</span>
                </ResultRow>
              );
            })}
          </div>
        );
      })}
    </div>
  );

  if (rehearsal) {
    return (
      <div ref={listRef} className="sidebar-search-results">
        {body}
      </div>
    );
  }
  return (
    <DrivenList
      ref={listRef}
      kind="listbox"
      label={t("settingsPage.search")}
      className="sidebar-search-results"
      data-sidebar-search-results=""
      data-search-results=""
      // The query these results are for (searchOneCommit.test).
      data-results-for={query.trim()}
      data-matches={String(totalCount)}
    >
      {body}
    </DrivenList>
  );
});
