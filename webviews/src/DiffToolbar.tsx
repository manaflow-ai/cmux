// Diff toolbar controls: the source menu pill, the jump-to-file palette, the
// floating toolbar pill and its "..." options menu. State lives in App; the
// models (what each control shows and does) are in toolbar-model.ts.
import { memo, useCallback, useEffect, useId, useRef, useState, type CSSProperties } from "react";
import { createPortal } from "react-dom";
import { useInPlaceGlassBlur } from "./ui/glass/pageGlassBlur";
import { useScrollEdges } from "./ui/scrollEdges";
import { VirtualList } from "./ui/VirtualList";
import { useHoverSubmenu } from "./ui/useHoverSubmenu";
import { usePopupSettle } from "./ui/popupSettle";
import "./ui/popupSurface.css";
import type { DiffItem } from "./diff-stream";
import { diffStatParts } from "./file-tree-stats";
import { Icon, type IconName } from "./icons";
import { sourcePillTooltip, viewedProgressSuffix } from "./viewed-files";
import type { DiffViewerLabelResolver } from "./labels";
import {
  jumpToFileRows,
  rovingIndex,
  type OverflowMenuItem,
  type OverflowMenuItemId,
  type PillButton,
  type PillButtonId,
  type SourceMenuEntry,
  type SourceMenuModel,
  type SourceTarget,
} from "./toolbar-model";

// ---------------------------------------------------------------------------
// Anchored popovers
// ---------------------------------------------------------------------------

type AnchorStyle = Pick<React.CSSProperties, "top" | "left" | "maxHeight" | "width">;
const POPOVER_GAP = 6;
const VIEWPORT_MARGIN = 8;

/**
 * Viewport position for a popover portaled to `document.body`, under its anchor
 * and clamped to the viewport. The toolbar cells clip horizontally and are
 * container-query containers (a containing block for fixed descendants), so a
 * popover left inside them would be clipped. Recomputed on resize and scroll.
 */
function useAnchoredPopover(open: boolean, anchorRef: React.RefObject<HTMLElement | null>, width: number) {
  const [style, setStyle] = useState<AnchorStyle | null>(null);
  useEffect(() => {
    if (!open) {
      setStyle(null);
      return;
    }
    const reposition = () => {
      const anchor = anchorRef.current;
      if (!anchor) return;
      const rect = anchor.getBoundingClientRect();
      const fitted = Math.min(width, window.innerWidth - VIEWPORT_MARGIN * 2);
      const left = Math.max(VIEWPORT_MARGIN, Math.min(rect.left, window.innerWidth - fitted - VIEWPORT_MARGIN));
      const top = rect.bottom + POPOVER_GAP;
      const maxHeight = Math.max(120, window.innerHeight - top - VIEWPORT_MARGIN);
      // Scrolling inside the popover reaches this capture listener too: the same place keeps the
      // same style object, so the popover and its rows do not render again for it.
      setStyle((previous) =>
        previous?.top === top && previous.left === left && previous.width === fitted && previous.maxHeight === maxHeight
          ? previous
          : { top, left, width: fitted, maxHeight },
      );
    };
    reposition();
    window.addEventListener("resize", reposition);
    window.addEventListener("scroll", reposition, true);
    return () => {
      window.removeEventListener("resize", reposition);
      window.removeEventListener("scroll", reposition, true);
    };
  }, [anchorRef, open, width]);
  return style;
}

/** Closes an open popover on a press outside `refs`. One listener per open popover. */
function useDismissOnOutsidePress(open: boolean, refs: React.RefObject<HTMLElement | null>[], onDismiss: () => void) {
  const latest = useRef({ refs, onDismiss });
  latest.current = { refs, onDismiss };
  useEffect(() => {
    if (!open) return;
    const onPointerDown = (event: MouseEvent) => {
      const target = event.target;
      if (!(target instanceof Node)) return;
      if (latest.current.refs.some((ref) => ref.current?.contains(target))) return;
      latest.current.onDismiss();
    };
    document.addEventListener("mousedown", onPointerDown);
    return () => document.removeEventListener("mousedown", onPointerDown);
  }, [open]);
}

function isPlainKey(event: React.KeyboardEvent): boolean {
  return (
    !event.defaultPrevented &&
    !event.nativeEvent.isComposing &&
    event.keyCode !== 229 &&
    !event.metaKey &&
    !event.ctrlKey &&
    !event.altKey &&
    !event.shiftKey
  );
}

/** Arrow, Home and End move focus between a menu's enabled items. */
function onMenuKeyDown(event: React.KeyboardEvent<HTMLElement>, onEscape: () => void) {
  if (!isPlainKey(event)) return;
  if (event.key === "Escape") {
    event.preventDefault();
    event.stopPropagation();
    onEscape();
    return;
  }
  const menu = event.currentTarget;
  const items = Array.from(menu.querySelectorAll<HTMLElement>("[role^='menuitem']")).filter(
    (item) => item.closest("[role='menu']") === menu,
  );
  const current = items.indexOf(document.activeElement as HTMLElement);
  const next = rovingIndex(event.key, current < 0 ? -1 : current, items.length, "vertical");
  if (next != null) {
    event.preventDefault();
    items[next]?.focus();
  }
}

function focusFirstMenuItem(node: HTMLElement | null) {
  const target =
    node?.querySelector<HTMLElement>("[role^='menuitem']:not([aria-disabled='true'])") ??
    node?.querySelector<HTMLElement>("[role^='menuitem']");
  target?.focus();
}

// ---------------------------------------------------------------------------
// Source menu
// ---------------------------------------------------------------------------

export function SourceMenu({
  additions,
  deletions,
  label,
  model,
  onSelect,
  progressLook = "tooltip",
  viewedProgress = null,
}: {
  /** Null while the diff is still loading: the counts keep their place but show no made-up +0 -0. */
  additions: number | null;
  deletions: number | null;
  label: DiffViewerLabelResolver;
  model: SourceMenuModel;
  onSelect: (target: SourceTarget) => void;
  /** How the pill shows the review's progress (diff-viewer/viewedProgress.experiment.ts). */
  progressLook?: "tooltip" | "suffix";
  /** How many files are marked viewed; null while loading. */
  viewedProgress?: { viewed: number; total: number } | null;
}) {
  const [open, setOpen] = useState(false);
  const committedSubmenu = useHoverSubmenu();
  const suppressSubmenuClickRef = useRef(false);
  const submenuEdges = useScrollEdges();
  const submenuRef = usePopupSettle<HTMLElement>(focusFirstMenuItem);
  const buttonRef = useRef<HTMLButtonElement | null>(null);
  const menuRef = useRef<HTMLDivElement | null>(null);
  const sourceMenuRef = usePopupSettle<HTMLDivElement>((node) => {
    menuRef.current = node;
    if (node && !node.contains(document.activeElement)) focusFirstMenuItem(node);
  });
  const menuId = useId();
  const style = useAnchoredPopover(open, buttonRef, 230);
  const close = (refocus = true) => {
    setOpen(false);
    committedSubmenu.closeNow();
    if (refocus) buttonRef.current?.focus();
  };
  useDismissOnOutsidePress(open, [buttonRef, menuRef], () => close(false));
  const entryText = (entry: SourceMenuEntry) => entry.text ?? (entry.labelKey ? label(entry.labelKey) : entry.id);
  const choose = (entry: SourceMenuEntry) => {
    if (!entry.target) return;
    close();
    if (!entry.checked) onSelect(entry.target);
  };
  const selectedText = model.selected ? entryText(model.selected) : label("diffTarget");
  const stats = additions == null || deletions == null ? null : diffStatParts({ added: additions, deleted: deletions });
  const tooltip = sourcePillTooltip({
    source: selectedText,
    stats,
    progress: viewedProgress,
    template: label("filesViewedProgress"),
  });
  const suffix = progressLook === "suffix" ? viewedProgressSuffix(viewedProgress) : null;
  return (
    // tooltip-allow: the review's progress ("3 of 30 files viewed"), which the pill does not show (hq #19495)
    <div id="source-menu" className="source-pill" title={tooltip ?? undefined}>
      <button
        ref={buttonRef}
        id="source-menu-button"
        type="button"
        className="source-pill-button"
        aria-haspopup="menu"
        aria-expanded={open}
        aria-controls={open ? menuId : undefined}
        aria-label={`${label("diffTarget")}: ${selectedText}`}
        onClick={() => (open ? close(false) : setOpen(true))}
        onKeyDown={(event) => {
          if (!isPlainKey(event)) return;
          if (event.key === "ArrowDown" && !open) {
            event.preventDefault();
            setOpen(true);
          }
        }}
      >
        <span className="source-pill-label">{selectedText}</span>
        <Icon name="chevronDown" />
      </button>
      {additions == null || deletions == null ? (
        <span className="source-pill-stats invisible" aria-hidden="true">
          <span className="source-pill-additions">+0</span>
          <span className="source-pill-deletions">-0</span>
        </span>
      ) : stats ? (
        // Only the counts that are not zero, as the file headers and the files list show them.
        <span className="source-pill-stats" aria-label={label("diffStats")}>
          {stats.added ? <span className="source-pill-additions">{stats.added}</span> : null}
          {stats.deleted ? <span className="source-pill-deletions">{stats.deleted}</span> : null}
        </span>
      ) : null}
      {suffix ? (
        <span className="source-pill-progress" aria-hidden="true">
          · {suffix}
        </span>
      ) : null}
      {open && style
        ? createPortal(
            <div
              ref={sourceMenuRef}
              id={menuId}
              className="toolbar-menu ui-popup ui-glass source-menu"
              role="menu"
              tabIndex={-1}
              aria-label={label("diffTarget")}
              style={style}
              onKeyDown={(event) => onMenuKeyDown(event, () => close())}
            >
              {model.sections.map((section, index) => (
                <div key={section[0]?.id ?? index} className="toolbar-menu-section">
                  {index > 0 ? <hr className="menu-separator" /> : null}
                  {section.map((entry) =>
                    entry.children ? (
                      <div
                        key={entry.id}
                        className="toolbar-submenu-anchor"
                        data-submenu-open={committedSubmenu.open ? "" : undefined}
                        onMouseEnter={committedSubmenu.onMouseEnter}
                        onMouseLeave={committedSubmenu.onMouseLeave}
                      >
                        <button
                          type="button"
                          role="menuitem"
                          className="menu-item toolbar-menu-item"
                          aria-haspopup="menu"
                          aria-expanded={committedSubmenu.open}
                          data-checked={entry.checked}
                          onPointerDown={() => {
                            suppressSubmenuClickRef.current = false;
                          }}
                          onBlur={() => {
                            suppressSubmenuClickRef.current = false;
                          }}
                          onClick={(event) => {
                            if (suppressSubmenuClickRef.current) {
                              suppressSubmenuClickRef.current = false;
                              return;
                            }
                            if (event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return;
                            committedSubmenu.toggle();
                          }}
                          onKeyDown={(event) => {
                            if (!isPlainKey(event)) {
                              if (event.key === "Enter" || event.key === " ") suppressSubmenuClickRef.current = true;
                              return;
                            }
                            suppressSubmenuClickRef.current = false;
                            if (event.key === "ArrowRight" || event.key === "Enter" || event.key === " ") {
                              event.preventDefault();
                              event.stopPropagation();
                              committedSubmenu.openNow();
                            }
                          }}
                          onKeyUp={(event) => {
                            if (event.key === "Enter") suppressSubmenuClickRef.current = false;
                          }}
                        >
                          <span className="menu-label">{entryText(entry)}</span>
                          <span className="menu-check">
                            <Icon name="chevronRight" />
                          </span>
                        </button>
                        {committedSubmenu.open ? (
                          <div
                            ref={submenuRef}
                            // The rows fade inside; the glass, rim and shadow stay whole (popupSurface.css).
                            // one-material-allow: a submenu is a floating menu of its own beside its parent, not a control on the parent's glass; the parent's tree holds it for hover and focus
                            className="toolbar-menu ui-popup ui-glass toolbar-submenu ui-popup-scroll-shell"
                            role="menu"
                            tabIndex={-1}
                            aria-label={entryText(entry)}
                            onKeyDown={(event) => {
                              if (!isPlainKey(event)) return;
                              if (event.key === "ArrowLeft") {
                                event.preventDefault();
                                event.stopPropagation();
                                committedSubmenu.closeNow();
                                (event.currentTarget.previousElementSibling as HTMLElement | null)?.focus();
                                return;
                              }
                              onMenuKeyDown(event, () => close());
                              event.stopPropagation();
                            }}
                          >
                            <div ref={submenuEdges} className="ui-popup-scroll ui-scroll-edge-fade">
                              {entry.children.length === 0 ? (
                                <div
                                  className="menu-item toolbar-menu-item"
                                  role="menuitem"
                                  aria-disabled="true"
                                  tabIndex={-1}
                                >
                                  <span className="menu-label">{label("sourceNoCommits")}</span>
                                </div>
                              ) : (
                                entry.children.map((child) => (
                                  <SourceMenuRow
                                    key={child.id}
                                    entry={child}
                                    label={label}
                                    text={entryText(child)}
                                    onChoose={() => choose(child)}
                                  />
                                ))
                              )}
                            </div>
                          </div>
                        ) : null}
                      </div>
                    ) : (
                      <SourceMenuRow
                        key={entry.id}
                        entry={entry}
                        label={label}
                        text={entryText(entry)}
                        onChoose={() => choose(entry)}
                      />
                    ),
                  )}
                </div>
              ))}
            </div>,
            document.body,
          )
        : null}
    </div>
  );
}

function SourceMenuRow({
  entry,
  label,
  onChoose,
  text,
}: {
  entry: SourceMenuEntry;
  label: DiffViewerLabelResolver;
  onChoose: () => void;
  text: string;
}) {
  const unavailable = entry.target == null;
  return (
    <button
      type="button"
      role="menuitemradio"
      className="menu-item toolbar-menu-item"
      data-source-id={entry.id}
      aria-checked={entry.checked}
      aria-disabled={unavailable || undefined}
      // tooltip-allow: why the option is unavailable
      title={unavailable ? label("optionNeedsHostSupport") : undefined}
      onClick={() => {
        if (!unavailable) onChoose();
      }}
    >
      <span className="menu-label">{text}</span>
      <span className="menu-check">{entry.checked ? <Icon name="check" /> : null}</span>
    </button>
  );
}

// ---------------------------------------------------------------------------
// Jump to file palette
// ---------------------------------------------------------------------------

export function JumpToFilePalette({
  items,
  label,
  onJump,
}: {
  items: DiffItem[];
  label: DiffViewerLabelResolver;
  onJump: (itemId: string) => void;
}) {
  const [open, setOpen] = useState(false);
  const [query, setQuery] = useState("");
  const [highlight, setHighlight] = useState(0);
  const buttonRef = useRef<HTMLButtonElement | null>(null);
  const paletteRef = useRef<HTMLDivElement | null>(null);
  const settlePalette = usePopupSettle<HTMLDivElement>((node) => {
    paletteRef.current = node;
  });
  const listboxId = useId();
  const style = useAnchoredPopover(open, buttonRef, 440);
  useDismissOnOutsidePress(open, [buttonRef, paletteRef], () => setOpen(false));
  if (items.length === 0) {
    return null;
  }
  const { rows, hidden } = open ? jumpToFileRows(items, query, label("untitled")) : { rows: [], hidden: 0 };
  const active = rows.length === 0 ? 0 : Math.min(highlight, rows.length - 1);
  const close = () => {
    setOpen(false);
    buttonRef.current?.focus();
  };
  const jump = (id: string) => {
    setOpen(false);
    onJump(id);
  };
  return (
    <div id="jump-to-file">
      <button
        ref={buttonRef}
        id="jump-to-file-button"
        type="button"
        className="toolbar-round-button"
        aria-haspopup="dialog"
        aria-expanded={open}
        aria-label={label("jumpToFile")}
        title={label("jumpToFile")}
        onClick={() => {
          if (open) {
            setOpen(false);
            return;
          }
          setQuery("");
          setHighlight(0);
          setOpen(true);
        }}
      >
        <Icon name="files" />
      </button>
      {open && style
        ? createPortal(
            <div
              ref={settlePalette}
              className="toolbar-menu ui-popup ui-glass jump-palette"
              // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role
              role="dialog"
              aria-label={label("jumpToFile")}
              style={style}
            >
              <div className="jump-palette-search">
                <Icon name="search" />
                <input
                  ref={(node) => node?.focus()}
                  type="text"
                  className="jump-palette-input"
                  placeholder={label("jumpToFile")}
                  aria-label={label("jumpToFile")}
                  aria-controls={listboxId}
                  aria-activedescendant={rows[active] ? `${listboxId}-${active}` : undefined}
                  value={query}
                  onChange={(event) => {
                    setQuery(event.currentTarget.value);
                    setHighlight(0);
                  }}
                  onKeyDown={(event) => {
                    if (!isPlainKey(event)) return;
                    if (event.key === "Escape") {
                      event.preventDefault();
                      event.stopPropagation();
                      close();
                      return;
                    }
                    if (event.key === "Enter") {
                      event.preventDefault();
                      if (rows[active]) jump(rows[active].id);
                      return;
                    }
                    const next = rovingIndex(
                      event.key === "Home" || event.key === "End" ? "" : event.key,
                      active,
                      rows.length,
                      "vertical",
                    );
                    if (next != null) {
                      // The list scrolls the highlighted row into view (VirtualList's activeIndex).
                      event.preventDefault();
                      setHighlight(next);
                    }
                  }}
                />
              </div>
              {rows.length === 0 ? (
                <div
                  id={listboxId}
                  className="jump-palette-list"
                  // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role
                  role="listbox"
                  aria-label={label("jumpToFile")}
                >
                  <div className="jump-palette-status">{label("jumpToFileNoMatches")}</div>
                </div>
              ) : (
                // Only the rows near the viewport are in the DOM, plus the highlighted one; the
                // "N more" note is the last row when the palette caps the files.
                <VirtualList
                  id={listboxId}
                  className="jump-palette-list"
                  label={label("jumpToFile")}
                  fade
                  measureRows
                  count={rows.length + (hidden > 0 ? 1 : 0)}
                  estimateSize={estimateJumpRowSize}
                  activeIndex={active}
                  renderRow={(index, rowStyle, measure) => {
                    const row = rows[index];
                    return row ? (
                      <JumpToFileRow
                        key={row.id}
                        id={row.id}
                        name={row.name}
                        directory={row.directory}
                        index={index}
                        // Every match, the ones past the cap too: the options' aria-setsize.
                        count={rows.length + hidden}
                        listboxId={listboxId}
                        active={index === active}
                        onHover={setHighlight}
                        onJump={jump}
                        style={rowStyle}
                        measure={measure}
                      />
                    ) : (
                      <div key="more" ref={measure} data-index={index} style={rowStyle} className="jump-palette-status">
                        {label("jumpToFileMore").replace("{count}", String(hidden))}
                      </div>
                    );
                  }}
                />
              )}
            </div>,
            document.body,
          )
        : null}
    </div>
  );
}

/** A row's height before it is measured. */
function estimateJumpRowSize(): number {
  return 28;
}

/** One windowed palette row: plain values and handlers that take the index or id, so a row renders
    again only when its own file, highlight or place changes. */
const JumpToFileRow = memo(function JumpToFileRow({
  active,
  count,
  directory,
  id,
  index,
  listboxId,
  measure,
  name,
  onHover,
  onJump,
  style,
}: {
  active: boolean;
  count: number;
  directory: string;
  id: string;
  index: number;
  listboxId: string;
  measure?: (element: Element | null) => void;
  name: string;
  onHover: (index: number) => void;
  onJump: (id: string) => void;
  style: CSSProperties;
}) {
  return (
    <div
      ref={measure}
      data-index={index}
      style={style}
      id={`${listboxId}-${index}`}
      // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role
      role="option"
      tabIndex={-1}
      aria-selected={active}
      aria-posinset={index + 1}
      aria-setsize={count}
      className={active ? "jump-palette-row jump-palette-row-active" : "jump-palette-row"}
      onMouseMove={() => onHover(index)}
      onMouseDown={(event) => {
        event.preventDefault();
        onJump(id);
      }}
    >
      <span className="jump-palette-name">{name}</span>
      {directory ? <span className="jump-palette-dir">{directory}</span> : null}
    </div>
  );
});

// ---------------------------------------------------------------------------
// Floating toolbar pill and its "..." menu
// ---------------------------------------------------------------------------

export function FloatingToolbar({
  buttons,
  label,
  menuItems,
  menuOpen,
  onButton,
  onCloseMenu,
  onMenuItem,
  viewMenu,
}: {
  buttons: PillButton[];
  label: DiffViewerLabelResolver;
  menuItems: OverflowMenuItem[];
  menuOpen: boolean;
  onButton: (id: PillButtonId) => void;
  onCloseMenu: () => void;
  onMenuItem: (id: OverflowMenuItemId) => void;
  /** Further view options rendered under the main menu rows. */
  viewMenu?: React.ReactNode;
}) {
  const [focusIndex, setFocusIndex] = useState(0);
  const toolbarRef = useRef<HTMLDivElement | null>(null);
  // Drawn in place, not portalled: it blurs the file list and diff under it itself (pageGlassBlur.ts).
  const menuRef = useRef<HTMLDivElement | null>(null);
  useInPlaceGlassBlur(menuRef, menuOpen);
  // The menu also keeps the box it opened with (ui/popupSettle.ts), which forwards the node here.
  const setMenu = usePopupSettle<HTMLDivElement>(
    useCallback((node: HTMLDivElement | null) => {
      menuRef.current = node;
      focusFirstMenuItem(node);
    }, []),
  );
  const closeMenu = () => {
    onCloseMenu();
    document.getElementById("options-button")?.focus();
  };
  return (
    <div id="diff-pill" className="diff-pill-anchor">
      {menuOpen ? (
        <div
          ref={setMenu}
          id="options-menu"
          className="toolbar-menu ui-popup ui-glass options-menu"
          role="menu"
          tabIndex={-1}
          aria-label={label("options")}
          onKeyDown={(event) => onMenuKeyDown(event, closeMenu)}
        >
          {menuItems.map((item) => (
            <OverflowMenuRow key={item.id} item={item} label={label} onChoose={() => onMenuItem(item.id)} />
          ))}
          {viewMenu}
        </div>
      ) : null}
      <div
        ref={toolbarRef}
        className="diff-pill"
        role="toolbar"
        tabIndex={-1}
        aria-label={label("diffToolbar")}
        aria-orientation="horizontal"
        onKeyDown={(event) => {
          if (!isPlainKey(event)) return;
          const next = rovingIndex(event.key, focusIndex, buttons.length, "horizontal");
          if (next == null || !(event.target instanceof HTMLButtonElement)) return;
          event.preventDefault();
          setFocusIndex(next);
          toolbarRef.current?.querySelectorAll<HTMLButtonElement>(".diff-pill-button")[next]?.focus();
        }}
      >
        {buttons.map((button, index) => (
          <button
            key={button.id}
            id={button.domId}
            type="button"
            className="diff-pill-button"
            data-pill={button.id}
            data-tooltip={label(button.labelKey)}
            aria-label={label(button.labelKey)}
            aria-pressed={button.pressed}
            aria-expanded={button.expanded}
            aria-disabled={button.unavailable || undefined}
            aria-haspopup={button.id === "options" ? "menu" : undefined}
            aria-controls={button.id === "options" && button.expanded ? "options-menu" : undefined}
            tabIndex={index === focusIndex ? 0 : -1}
            onFocus={() => setFocusIndex(index)}
            onClick={() => {
              if (!button.unavailable) onButton(button.id);
            }}
          >
            <Icon name={button.icon} />
          </button>
        ))}
      </div>
    </div>
  );
}

export function OverflowMenuRow({
  item,
  label,
  onChoose,
}: {
  item: OverflowMenuItem;
  label: DiffViewerLabelResolver;
  onChoose: () => void;
}) {
  const toggle = item.checked !== undefined;
  return (
    <button
      type="button"
      role={toggle ? "menuitemcheckbox" : "menuitem"}
      className="menu-item toolbar-menu-item"
      data-option={item.id}
      aria-checked={toggle ? item.checked : undefined}
      aria-disabled={item.available ? undefined : true}
      // tooltip-allow: why the option is unavailable
      title={item.available ? undefined : label(item.unavailableKey ?? "optionNeedsHostSupport")}
      onClick={() => {
        if (item.available) onChoose();
      }}
    >
      <Icon name={item.icon} />
      <span className="menu-label">{label(item.labelKey)}</span>
      <span className="menu-check">{item.checked ? <Icon name="check" /> : null}</span>
    </button>
  );
}

/** A submenu inside the options menu, opening to the left of the right-anchored menu. */
export function ViewMenuSubmenu({
  children,
  icon,
  id,
  label,
}: {
  children: React.ReactNode;
  icon: IconName;
  id?: string;
  label: string;
}) {
  const submenu = useHoverSubmenu();
  const suppressClickRef = useRef(false);
  const triggerRef = useRef<HTMLButtonElement | null>(null);
  const submenuRef = usePopupSettle<HTMLDivElement>(focusFirstMenuItem);
  return (
    <div
      className="toolbar-submenu-anchor"
      data-submenu-open={submenu.open ? "" : undefined}
      data-submenu-side="left"
      onMouseEnter={submenu.onMouseEnter}
      onMouseLeave={submenu.onMouseLeave}
    >
      <button
        ref={triggerRef}
        type="button"
        role="menuitem"
        className="menu-item toolbar-menu-item"
        data-option={id}
        aria-haspopup="menu"
        aria-expanded={submenu.open}
        onPointerDown={() => {
          suppressClickRef.current = false;
        }}
        onBlur={() => {
          suppressClickRef.current = false;
        }}
        onClick={(event) => {
          if (suppressClickRef.current) {
            suppressClickRef.current = false;
            return;
          }
          if (event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return;
          submenu.toggle();
        }}
        onKeyDown={(event) => {
          if (!isPlainKey(event)) {
            if (event.key === "Enter" || event.key === " ") suppressClickRef.current = true;
            return;
          }
          suppressClickRef.current = false;
          if (event.key === "ArrowLeft" || event.key === "ArrowRight" || event.key === "Enter" || event.key === " ") {
            event.preventDefault();
            event.stopPropagation();
            submenu.openNow();
          }
        }}
        onKeyUp={(event) => {
          if (event.key === "Enter") suppressClickRef.current = false;
        }}
      >
        <Icon name={icon} />
        <span className="menu-label">{label}</span>
        <span className="menu-check">
          <Icon name="chevronRight" />
        </span>
      </button>
      {submenu.open ? (
        <div
          ref={submenuRef}
          // one-material-allow: a submenu is a floating menu of its own beside its parent, not a control on the parent's glass; the parent's tree holds it for hover and focus
          className="toolbar-menu ui-popup ui-glass toolbar-submenu options-submenu"
          role="menu"
          tabIndex={-1}
          aria-label={label}
          onKeyDown={(event) => {
            if (!isPlainKey(event)) return;
            if (event.key === "ArrowRight" || event.key === "Escape") {
              event.preventDefault();
              event.stopPropagation();
              submenu.closeNow();
              triggerRef.current?.focus();
              return;
            }
            onMenuKeyDown(event, () => {
              submenu.closeNow();
              triggerRef.current?.focus();
            });
            event.stopPropagation();
          }}
        >
          {children}
        </div>
      ) : null}
    </div>
  );
}

/** A plain options-menu row (for the view options under the main rows). */
export function ViewMenuButton({
  checked,
  detail,
  icon,
  id,
  label,
  onClick,
}: {
  checked?: boolean;
  /** Quiet text after the label ("3 of 30 viewed"). */
  detail?: string | null;
  icon: IconName;
  id?: string;
  label: string;
  onClick: () => void;
}) {
  return (
    <button
      id={id}
      type="button"
      role={checked === undefined ? "menuitem" : "menuitemcheckbox"}
      className="menu-item toolbar-menu-item"
      aria-checked={checked}
      data-detail={detail ? "" : undefined}
      onClick={onClick}
    >
      <Icon name={icon} />
      <span className="menu-label">{label}</span>
      {detail ? <span className="menu-detail">{detail}</span> : null}
      <span className="menu-check">{checked ? <Icon name="check" /> : null}</span>
    </button>
  );
}

// ---------------------------------------------------------------------------
// File bar "..." menu
// ---------------------------------------------------------------------------

export type FileMenuItem = { id: string; icon: IconName; label: string; onChoose: () => void };

/**
 * The file bar's "..." button and its menu (the classic viewer's last bar
 * control). The menu is portaled to the body like the toolbar popovers, so
 * the sticky header never clips it. The button is a bar control: its click
 * never toggles the file (file-header-toggle.ts).
 */
export function FileMenuButton({ items, label }: { items: FileMenuItem[]; label: string }) {
  const [open, setOpen] = useState(false);
  const buttonRef = useRef<HTMLButtonElement | null>(null);
  const menuRef = useRef<HTMLDivElement | null>(null);
  const settleMenu = usePopupSettle<HTMLDivElement>((node) => {
    menuRef.current = node;
    focusFirstMenuItem(node);
  });
  const menuId = useId();
  const style = useAnchoredPopover(open, buttonRef, 200);
  const close = (refocus = true) => {
    setOpen(false);
    if (refocus) buttonRef.current?.focus();
  };
  useDismissOnOutsidePress(open, [buttonRef, menuRef], () => close(false));
  return (
    <>
      <button
        ref={buttonRef}
        type="button"
        className="file-header-menu-button"
        data-file-header-control=""
        aria-label={label}
        aria-haspopup="menu"
        aria-expanded={open}
        aria-controls={open ? menuId : undefined}
        onClick={(event) => {
          event.stopPropagation();
          setOpen((value) => !value);
        }}
      >
        <Icon name="dots" />
      </button>
      {open && style
        ? createPortal(
            <div
              ref={settleMenu}
              id={menuId}
              className="toolbar-menu ui-popup ui-glass file-header-menu"
              role="menu"
              tabIndex={-1}
              aria-label={label}
              style={{ position: "fixed", top: style.top, left: style.left, width: style.width }}
              // React bubbles portal events through the file bar: keep the
              // menu's clicks and keys from reaching its toggle.
              onClick={(event) => event.stopPropagation()}
              onKeyDown={(event) => {
                if (!isPlainKey(event)) return;
                event.stopPropagation();
                onMenuKeyDown(event, close);
              }}
            >
              {items.map((item) => (
                <button
                  key={item.id}
                  type="button"
                  role="menuitem"
                  className="menu-item toolbar-menu-item"
                  onClick={() => {
                    close();
                    item.onChoose();
                  }}
                >
                  <Icon name={item.icon} />
                  <span className="menu-label">{item.label}</span>
                </button>
              ))}
            </div>,
            document.body,
          )
        : null}
    </>
  );
}
