// Top 38px toolbar for the Files surface: Back/Forward navigation, active filename, Markdown
// Preview|Source toggle, overflow menu, quick-open search popover, and right-sidebar toggle.
// The ui/ parts own the keys and focus: More is a ui/Menu (its rows, outside press, Escape), the
// toggle ui/Tabs, the quick-open list a ui/DrivenList, the buttons ui/Button and the path a ui/Tooltip.
import { useEffect, useEffectEvent, useRef, useState } from "react";
import { FileIcon } from "../../file-icons";
import { Button } from "../../ui/Button";
import { DrivenList, DrivenRow } from "../../ui/DrivenList";
import { focusRoute } from "../../ui/focusRoute";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { Menu, MenuButton, MenuCheckboxItem, MenuItem, MenuPopup } from "../../ui/Menu";
import { Tabs, TabsList, TabsTrigger } from "../../ui/Tabs";
import { Tooltip, TooltipProvider } from "../../ui/Tooltip";
import { SearchHitRow } from "./FilesHome";
import { ArrowLeftIcon, ArrowRightIcon, DotsIcon, SearchIcon, SidebarToggleIcon } from "./FilesIcons";
import type { ReadingPrefs } from "./MarkdownFilePane";
import type { ActiveFileState, SearchHit } from "./store";
import { isMarkdownPath, type MarkdownViewMode } from "./types";

/** The More menu's rows; ui/Menu closes it after a row's action (the checks and reading settings keep it open). */
function ToolbarOverflowMenu({
  activeFile,
  isMd,
  mdMode,
  wordWrap,
  minimap,
  reading,
  onSave,
  onToggleWordWrap,
  onToggleMinimap,
  onChangeReading,
  onOpenInTab,
  onCopyRelative,
  onCopyFull,
  onGoHome,
  onNewFile,
  onRefresh,
}: {
  activeFile: ActiveFileState | null;
  isMd: boolean;
  mdMode: MarkdownViewMode;
  wordWrap: boolean;
  minimap: boolean;
  reading: ReadingPrefs;
  onSave(): void;
  onToggleWordWrap(): void;
  onToggleMinimap(): void;
  onChangeReading(next: ReadingPrefs): void;
  onOpenInTab(): void;
  onCopyRelative(): void;
  onCopyFull(): void;
  onGoHome(): void;
  onNewFile(): void;
  onRefresh(): void;
}) {
  if (!activeFile) {
    return (
      <>
        <MenuItem className="fv-menu-item" onSelect={() => onNewFile()}>
          <span>New File</span>
        </MenuItem>
        <MenuItem className="fv-menu-item" onSelect={() => onRefresh()}>
          <span>Refresh Files</span>
        </MenuItem>
      </>
    );
  }

  const showEditorToggles = !activeFile.binary && (!isMd || mdMode === "source");
  const showReadingPrefs = !activeFile.binary && isMd && mdMode === "preview";

  return (
    <>
      {activeFile.dirty ? (
        <MenuItem className="fv-menu-item" onSelect={() => onSave()}>
          <span>Save</span>
          <span className="fv-menu-meta">⌘S</span>
        </MenuItem>
      ) : null}
      {showEditorToggles ? (
        <>
          <MenuCheckboxItem className="fv-menu-item" checked={wordWrap} onCheckedChange={() => onToggleWordWrap()}>
            <span>Word Wrap</span>
            <span className="fv-menu-meta">{wordWrap ? "✓" : ""}</span>
          </MenuCheckboxItem>
          <MenuCheckboxItem className="fv-menu-item" checked={minimap} onCheckedChange={() => onToggleMinimap()}>
            <span>Minimap</span>
            <span className="fv-menu-meta">{minimap ? "✓" : ""}</span>
          </MenuCheckboxItem>
        </>
      ) : null}
      {showReadingPrefs ? (
        <div className="fv-menu-reading">
          <span className="fv-rs-label">Typeface</span>
          <div className="fv-rs-row">
            {(
              [
                ["sans", "Sans"],
                ["serif", "Serif"],
                ["mono", "Mono"],
              ] as const
            ).map(([value, label]) => (
              <Button
                bare
                key={value}
                className={reading.font === value ? "is-active" : undefined}
                onClick={() => onChangeReading({ ...reading, font: value })}
              >
                {label}
              </Button>
            ))}
          </div>
          <span className="fv-rs-label">Size</span>
          <div className="fv-rs-row">
            {([14, 15, 17] as const).map((size) => (
              <Button
                bare
                key={size}
                className={reading.size === size ? "is-active" : undefined}
                onClick={() => onChangeReading({ ...reading, size })}
              >
                {size}px
              </Button>
            ))}
          </div>
        </div>
      ) : null}
      <div className="fv-menu-sep" />
      <MenuItem className="fv-menu-item" onSelect={() => onOpenInTab()}>
        <span>Open in Own Tab</span>
      </MenuItem>
      <MenuItem className="fv-menu-item" onSelect={() => onCopyRelative()}>
        <span>Copy Relative Path</span>
      </MenuItem>
      <MenuItem className="fv-menu-item" onSelect={() => onCopyFull()}>
        <span>Copy Full Path</span>
      </MenuItem>
      <div className="fv-menu-sep" />
      <MenuItem className="fv-menu-item" onSelect={() => onGoHome()}>
        <span>Back to Files Home</span>
      </MenuItem>
    </>
  );
}

function ToolbarQuickOpen({
  searchQuery,
  searchIndex,
  searchHits,
  recents,
  onSearchChange,
  onSearchKeyDown,
  onPickHit,
  onClose,
  onOpenRecent,
}: {
  searchQuery: string;
  searchIndex: number;
  searchHits: readonly SearchHit[];
  recents: readonly string[];
  onSearchChange(value: string): void;
  onSearchKeyDown(event: React.KeyboardEvent<HTMLInputElement>): void;
  onPickHit(hit: SearchHit): void;
  onClose(): void;
  onOpenRecent(path: string): void;
}) {
  const inputRef = useRef<HTMLInputElement | null>(null);

  useEffect(() => {
    const doc = inputRef.current?.ownerDocument ?? (typeof document === "undefined" ? undefined : document);
    let id = 0;
    let stopVisibility: (() => void) | undefined;
    let focused = false;
    const cancel = () => {
      if (id) {
        cancelAnimationFrame(id);
        id = 0;
      }
      stopVisibility?.();
      stopVisibility = undefined;
    };
    const scheduleFocus = () => {
      if (focused || id) return;
      if (isPageHidden(doc)) {
        if (!stopVisibility && doc && typeof doc.addEventListener === "function") {
          stopVisibility = onPageVisibilityChange((hidden) => {
            if (!hidden) {
              stopVisibility?.();
              stopVisibility = undefined;
              scheduleFocus();
            }
          }, doc);
        }
        return;
      }
      if (!stopVisibility && doc && typeof doc.addEventListener === "function") {
        stopVisibility = onPageVisibilityChange((hidden) => {
          if (hidden && id) {
            cancelAnimationFrame(id);
            id = 0;
          } else if (!hidden && !focused && !id) {
            scheduleFocus();
          }
        }, doc);
      }
      id = requestAnimationFrame(() => {
        id = 0;
        if (isPageHidden(doc)) return;
        focused = true;
        stopVisibility?.();
        stopVisibility = undefined;
        focusRoute(inputRef.current, "person", "quick open popover focuses search input");
      });
    };
    scheduleFocus();
    return cancel;
  }, []);

  return (
    // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role
    <div className="ui-glass ui-popup fv-quick-pop" role="region" aria-label="Quick open files">
      <label className="fv-quick-input-wrap">
        <SearchIcon size={14} />
        <input
          ref={inputRef}
          type="text"
          className="fv-quick-input"
          aria-label="Search for files, folders"
          placeholder="Search for files, folders..."
          value={searchQuery}
          onChange={(event) => onSearchChange(event.target.value)}
          onKeyDown={onSearchKeyDown}
        />
      </label>
      <DrivenList kind="listbox" label="Quick open matches" className="fv-quick-list">
        {searchQuery.trim() ? (
          searchHits.length === 0 ? (
            <div className="fv-search-empty">No matches</div>
          ) : (
            searchHits
              .slice(0, 12)
              .map((hit, idx) => (
                <SearchHitRow key={hit.path} hit={hit} active={idx === searchIndex} onPick={onPickHit} />
              ))
          )
        ) : recents.length > 0 ? (
          recents.map((path) => {
            const name = path.slice(path.lastIndexOf("/") + 1);
            return (
              <DrivenRow
                key={path}
                kind="option"
                tabbable
                aria-selected={false}
                className="fv-home-row"
                onPick={() => {
                  onClose();
                  onOpenRecent(path);
                }}
              >
                <span className="fv-tree-ico">
                  <FileIcon path={name} />
                </span>
                <span className="fv-home-row-label">{name}</span>
              </DrivenRow>
            );
          })
        ) : (
          <div className="fv-search-empty">Type to search files</div>
        )}
      </DrivenList>
    </div>
  );
}

function SaveStatusChip({ file, onSave }: { file: ActiveFileState | null; onSave(): void }) {
  if (!file) return null;
  if (file.saving) return <span className="fv-save-state">Saving…</span>;
  if (file.dirty) {
    return (
      <Button bare className="fv-save-chip" onClick={() => onSave()}>
        Save
      </Button>
    );
  }
  return null;
}

export function FilesToolbar({
  activeFile,
  canGoBack,
  canGoForward,
  mdMode,
  wordWrap,
  minimap,
  reading,
  sidebarOpen,
  quickOpen,
  searchQuery,
  searchIndex,
  searchHits,
  recents,
  onGoBack,
  onGoForward,
  onGoHome,
  onSave,
  onSetMdMode,
  onToggleWordWrap,
  onToggleMinimap,
  onChangeReading,
  onOpenInTab,
  onCopyRelative,
  onCopyFull,
  onNewFile,
  onRefresh,
  onToggleQuickOpen,
  onCloseQuickOpen,
  onFocusHomeSearch,
  onSearchChange,
  onSearchKeyDown,
  onPickHit,
  onOpenRecent,
  onToggleSidebar,
}: {
  activeFile: ActiveFileState | null;
  canGoBack: boolean;
  canGoForward: boolean;
  mdMode: MarkdownViewMode;
  wordWrap: boolean;
  minimap: boolean;
  reading: ReadingPrefs;
  sidebarOpen: boolean;
  quickOpen: boolean;
  searchQuery: string;
  searchIndex: number;
  searchHits: readonly SearchHit[];
  recents: readonly string[];
  onGoBack(): void;
  onGoForward(): void;
  onGoHome(): void;
  onSave(): void;
  onSetMdMode(mode: MarkdownViewMode): void;
  onToggleWordWrap(): void;
  onToggleMinimap(): void;
  onChangeReading(next: ReadingPrefs): void;
  onOpenInTab(): void;
  onCopyRelative(): void;
  onCopyFull(): void;
  onNewFile(): void;
  onRefresh(): void;
  onToggleQuickOpen(): void;
  onCloseQuickOpen(): void;
  onFocusHomeSearch(): void;
  onSearchChange(value: string): void;
  onSearchKeyDown(event: React.KeyboardEvent<HTMLInputElement>): void;
  onPickHit(hit: SearchHit): void;
  onOpenRecent(path: string): void;
  onToggleSidebar(): void;
}) {
  const [menuOpen, setMenuOpen] = useState(false);
  const quickRef = useRef<HTMLDivElement | null>(null);

  const handleCloseQuick = useEffectEvent(() => onCloseQuickOpen());

  // Quick open closes on a press outside it and on Escape; the More menu's own are ui/Menu's.
  useEffect(() => {
    if (!quickOpen) return;
    const onDown = (event: PointerEvent) => {
      if (quickRef.current && !quickRef.current.contains(event.target as Node)) handleCloseQuick();
    };
    const onKey = (event: KeyboardEvent) => {
      if (
        event.defaultPrevented ||
        event.isComposing ||
        event.keyCode === 229 ||
        event.metaKey ||
        event.ctrlKey ||
        event.altKey ||
        event.shiftKey ||
        event.key !== "Escape"
      )
        return;
      event.preventDefault();
      handleCloseQuick();
    };
    document.addEventListener("pointerdown", onDown);
    document.addEventListener("keydown", onKey);
    return () => {
      document.removeEventListener("pointerdown", onDown);
      document.removeEventListener("keydown", onKey);
    };
  }, [quickOpen]);

  const isMd = activeFile ? isMarkdownPath(activeFile.path) : false;

  return (
    // The path's tooltip waits the app's hover delay, as the title tooltip it replaces did.
    <TooltipProvider>
      <header className="fv-toolbar">
        <div className="fv-tb-left">
          <Button bare className="fv-icon-btn" aria-label="Back" disabled={!canGoBack} onClick={() => onGoBack()}>
            <ArrowLeftIcon />
          </Button>
          <Button
            bare
            className="fv-icon-btn"
            aria-label="Forward"
            disabled={!canGoForward}
            onClick={() => onGoForward()}
          >
            <ArrowRightIcon />
          </Button>
          {activeFile ? (
            <Tooltip label={activeFile.path}>
              <span className="fv-tb-title">
                {activeFile.path.includes("/") ? (
                  <>
                    <span className="fv-tb-crumb-dir">
                      {activeFile.path.slice(0, activeFile.path.lastIndexOf("/"))}
                    </span>
                    <span className="fv-tb-crumb-sep" aria-hidden="true">
                      ›
                    </span>
                    <span className="fv-tb-crumb-file">{activeFile.name}</span>
                  </>
                ) : (
                  activeFile.name
                )}
              </span>
            </Tooltip>
          ) : null}
          <SaveStatusChip file={activeFile} onSave={onSave} />
        </div>

        <div className="fv-tb-right">
          {activeFile && !activeFile.binary && isMd ? (
            <Tabs className="fv-md-tabs" value={mdMode} onValueChange={(mode: MarkdownViewMode) => onSetMdMode(mode)}>
              <TabsList className="fv-md-toggle" aria-label="Markdown view">
                <TabsTrigger value="preview" className={mdMode === "preview" ? "is-active" : undefined}>
                  Preview
                </TabsTrigger>
                <TabsTrigger value="source" className={mdMode === "source" ? "is-active" : undefined}>
                  Source
                </TabsTrigger>
              </TabsList>
            </Tabs>
          ) : null}

          <Menu
            open={menuOpen}
            onOpenChange={(open) => {
              if (open) onCloseQuickOpen();
              setMenuOpen(open);
            }}
          >
            <MenuButton
              className={`fv-icon-btn${menuOpen ? " is-active" : ""}`}
              label="More options"
              aria-haspopup="menu"
            >
              <DotsIcon />
            </MenuButton>
            {/* Under More, its trailing edge on More's, 6 px down, as before; the rows are the popup's own children. */}
            <MenuPopup side="bottom" align="end" scroll={false} className="fv-menu">
              <ToolbarOverflowMenu
                activeFile={activeFile}
                isMd={isMd}
                mdMode={mdMode}
                wordWrap={wordWrap}
                minimap={minimap}
                reading={reading}
                onSave={onSave}
                onToggleWordWrap={onToggleWordWrap}
                onToggleMinimap={onToggleMinimap}
                onChangeReading={onChangeReading}
                onOpenInTab={onOpenInTab}
                onCopyRelative={onCopyRelative}
                onCopyFull={onCopyFull}
                onGoHome={onGoHome}
                onNewFile={onNewFile}
                onRefresh={onRefresh}
              />
            </MenuPopup>
          </Menu>

          <div className="fv-pop-anchor" ref={quickRef}>
            <Button
              bare
              className={`fv-icon-btn${quickOpen ? " is-active" : ""}`}
              aria-label="Search files"
              onClick={() => {
                setMenuOpen(false);
                if (!activeFile) onFocusHomeSearch();
                else onToggleQuickOpen();
              }}
            >
              <SearchIcon size={14} />
            </Button>
            {quickOpen ? (
              <ToolbarQuickOpen
                searchQuery={searchQuery}
                searchIndex={searchIndex}
                searchHits={searchHits}
                recents={recents}
                onSearchChange={onSearchChange}
                onSearchKeyDown={onSearchKeyDown}
                onPickHit={onPickHit}
                onClose={onCloseQuickOpen}
                onOpenRecent={onOpenRecent}
              />
            ) : null}
          </div>

          <Button
            bare
            className="fv-icon-btn"
            aria-label={sidebarOpen ? "Hide file sidebar" : "Show file sidebar"}
            aria-pressed={sidebarOpen}
            onClick={() => onToggleSidebar()}
          >
            <SidebarToggleIcon open={sidebarOpen} />
          </Button>
        </div>
      </header>
    </TooltipProvider>
  );
}
