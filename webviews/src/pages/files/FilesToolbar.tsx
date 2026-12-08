// Top 38px toolbar for the Files surface: Back/Forward navigation, active filename, Markdown
// Preview|Source toggle, overflow menu, quick-open search popover, and right-sidebar toggle.
import { useEffect, useEffectEvent, useRef, useState } from "react";
import { FileIcon } from "../../file-icons";
import { focusRoute } from "../../ui/focusRoute";
import { SearchHitRow } from "./FilesHome";
import { ArrowLeftIcon, ArrowRightIcon, DotsIcon, SearchIcon, SidebarToggleIcon } from "./FilesIcons";
import type { ReadingPrefs } from "./MarkdownFilePane";
import type { ActiveFileState, SearchHit } from "./store";
import { isMarkdownPath, type MarkdownViewMode } from "./types";
import { useFilesStrings } from "./filesStrings";

function ToolbarOverflowMenu({
  activeFile,
  isMd,
  mdMode,
  wordWrap,
  minimap,
  reading,
  onClose,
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
  onClose(): void;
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
  const strings = useFilesStrings();
  if (!activeFile) {
    return (
      <div className="ui-glass ui-popup fv-menu" role="menu">
        <button
          type="button"
          role="menuitem"
          className="fv-menu-item"
          onClick={() => {
            onClose();
            onNewFile();
          }}
        >
          <span>{strings.t("files.action.newFile")}</span>
        </button>
        <button
          type="button"
          role="menuitem"
          className="fv-menu-item"
          onClick={() => {
            onClose();
            onRefresh();
          }}
        >
          <span>{strings.t("files.menu.refreshFiles")}</span>
        </button>
      </div>
    );
  }

  const showEditorToggles = !activeFile.binary && (!isMd || mdMode === "source");
  const showReadingPrefs = !activeFile.binary && isMd && mdMode === "preview";

  return (
    <div className="ui-glass ui-popup fv-menu" role="menu">
      {activeFile.dirty ? (
        <button
          type="button"
          role="menuitem"
          className="fv-menu-item"
          onClick={() => {
            onClose();
            onSave();
          }}
        >
          <span>{strings.t("files.menu.save")}</span>
          <span className="fv-menu-meta">⌘S</span>
        </button>
      ) : null}
      {showEditorToggles ? (
        <>
          <button
            type="button"
            role="menuitemcheckbox"
            aria-checked={wordWrap}
            className="fv-menu-item"
            onClick={onToggleWordWrap}
          >
            <span>{strings.t("files.menu.wordWrap")}</span>
            <span className="fv-menu-meta">{wordWrap ? "✓" : ""}</span>
          </button>
          <button
            type="button"
            role="menuitemcheckbox"
            aria-checked={minimap}
            className="fv-menu-item"
            onClick={onToggleMinimap}
          >
            <span>{strings.t("files.menu.minimap")}</span>
            <span className="fv-menu-meta">{minimap ? "✓" : ""}</span>
          </button>
        </>
      ) : null}
      {showReadingPrefs ? (
        <div className="fv-menu-reading">
          <span className="fv-rs-label">{strings.t("files.menu.typeface")}</span>
          <div className="fv-rs-row">
            {(
              [
                ["sans", "files.menu.font.sans"],
                ["serif", "files.menu.font.serif"],
                ["mono", "files.menu.font.mono"],
              ] as const
            ).map(([value, label]) => (
              <button
                key={value}
                type="button"
                className={reading.font === value ? "is-active" : undefined}
                onClick={() => onChangeReading({ ...reading, font: value })}
              >
                {strings.t(label)}
              </button>
            ))}
          </div>
          <span className="fv-rs-label">{strings.t("files.menu.size")}</span>
          <div className="fv-rs-row">
            {([14, 15, 17] as const).map((size) => (
              <button
                key={size}
                type="button"
                className={reading.size === size ? "is-active" : undefined}
                onClick={() => onChangeReading({ ...reading, size })}
              >
                {`${size}px`}
              </button>
            ))}
          </div>
        </div>
      ) : null}
      <div className="fv-menu-sep" />
      <button
        type="button"
        role="menuitem"
        className="fv-menu-item"
        onClick={() => {
          onClose();
          onOpenInTab();
        }}
      >
        <span>{strings.t("files.menu.openInOwnTab")}</span>
      </button>
      <button
        type="button"
        role="menuitem"
        className="fv-menu-item"
        onClick={() => {
          onClose();
          onCopyRelative();
        }}
      >
        <span>{strings.t("files.menu.copyRelativePath")}</span>
      </button>
      <button
        type="button"
        role="menuitem"
        className="fv-menu-item"
        onClick={() => {
          onClose();
          onCopyFull();
        }}
      >
        <span>{strings.t("files.menu.copyFullPath")}</span>
      </button>
      <div className="fv-menu-sep" />
      <button
        type="button"
        role="menuitem"
        className="fv-menu-item"
        onClick={() => {
          onClose();
          onGoHome();
        }}
      >
        <span>{strings.t("files.menu.backHome")}</span>
      </button>
    </div>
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
  const strings = useFilesStrings();
  const inputRef = useRef<HTMLInputElement | null>(null);

  useEffect(() => {
    const id = requestAnimationFrame(() =>
      focusRoute(inputRef.current, "person", "quick open popover focuses search input"),
    );
    return () => cancelAnimationFrame(id);
  }, []);

  return (
    <div className="ui-glass ui-popup fv-quick-pop" role="region" aria-label={strings.t("files.quickOpen.label")}>
      <label className="fv-quick-input-wrap">
        <SearchIcon size={14} />
        <input
          ref={inputRef}
          type="text"
          className="fv-quick-input"
          placeholder={strings.t("files.search.placeholder")}
          value={searchQuery}
          onChange={(event) => onSearchChange(event.target.value)}
          onKeyDown={onSearchKeyDown}
        />
      </label>
      <div className="fv-quick-list" role="listbox" aria-label={strings.t("files.quickOpen.matches")}>
        {searchQuery.trim() ? (
          searchHits.length === 0 ? (
            <div className="fv-search-empty">{strings.t("files.quickOpen.noMatches")}</div>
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
              <button
                key={path}
                type="button"
                role="option"
                aria-selected={false}
                className="fv-home-row"
                onClick={() => {
                  onClose();
                  onOpenRecent(path);
                }}
              >
                <span className="fv-tree-ico">
                  <FileIcon path={name} />
                </span>
                <span className="fv-home-row-label">{name}</span>
              </button>
            );
          })
        ) : (
          <div className="fv-search-empty">{strings.t("files.quickOpen.hint")}</div>
        )}
      </div>
    </div>
  );
}

function SaveStatusChip({ file, onSave }: { file: ActiveFileState | null; onSave(): void }) {
  const strings = useFilesStrings();
  if (!file) return null;
  if (file.saving) return <span className="fv-save-state">{strings.t("files.save.saving")}</span>;
  if (file.dirty) {
    return (
      <button type="button" className="fv-save-chip" onClick={onSave}>
        {strings.t("files.menu.save")}
      </button>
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
  const strings = useFilesStrings();
  const [menuOpen, setMenuOpen] = useState(false);
  const menuRef = useRef<HTMLDivElement | null>(null);
  const quickRef = useRef<HTMLDivElement | null>(null);

  const handleCloseQuick = useEffectEvent(() => onCloseQuickOpen());

  useEffect(() => {
    if (!menuOpen && !quickOpen) return;
    const onDown = (event: PointerEvent) => {
      if (menuOpen && menuRef.current && !menuRef.current.contains(event.target as Node)) setMenuOpen(false);
      if (quickOpen && quickRef.current && !quickRef.current.contains(event.target as Node)) handleCloseQuick();
    };
    const onKey = (event: KeyboardEvent) => {
      if (event.key === "Escape") {
        setMenuOpen(false);
        handleCloseQuick();
      }
    };
    document.addEventListener("pointerdown", onDown);
    document.addEventListener("keydown", onKey);
    return () => {
      document.removeEventListener("pointerdown", onDown);
      document.removeEventListener("keydown", onKey);
    };
  }, [menuOpen, quickOpen]);

  const isMd = activeFile ? isMarkdownPath(activeFile.path) : false;

  return (
    <header className="fv-toolbar">
      <div className="fv-tb-left">
        <button
          type="button"
          className="fv-icon-btn"
          aria-label={strings.t("files.toolbar.back")}
          disabled={!canGoBack}
          onClick={onGoBack}
        >
          <ArrowLeftIcon />
        </button>
        <button
          type="button"
          className="fv-icon-btn"
          aria-label={strings.t("files.toolbar.forward")}
          disabled={!canGoForward}
          onClick={onGoForward}
        >
          <ArrowRightIcon />
        </button>
        {activeFile ? (
          <span className="fv-tb-title" title={activeFile.path}>
            {activeFile.path.includes("/") ? (
              <>
                <span className="fv-tb-crumb-dir">{activeFile.path.slice(0, activeFile.path.lastIndexOf("/"))}</span>
                <span className="fv-tb-crumb-sep" aria-hidden="true">
                  ›
                </span>
                <span className="fv-tb-crumb-file">{activeFile.name}</span>
              </>
            ) : (
              activeFile.name
            )}
          </span>
        ) : null}
        <SaveStatusChip file={activeFile} onSave={onSave} />
      </div>

      <div className="fv-tb-right">
        {activeFile && !activeFile.binary && isMd ? (
          <div className="fv-md-toggle" role="tablist" aria-label={strings.t("files.toolbar.markdownView")}>
            <button
              type="button"
              role="tab"
              aria-selected={mdMode === "preview"}
              className={mdMode === "preview" ? "is-active" : undefined}
              onClick={() => onSetMdMode("preview")}
            >
              {strings.t("files.toolbar.preview")}
            </button>
            <button
              type="button"
              role="tab"
              aria-selected={mdMode === "source"}
              className={mdMode === "source" ? "is-active" : undefined}
              onClick={() => onSetMdMode("source")}
            >
              {strings.t("files.toolbar.source")}
            </button>
          </div>
        ) : null}

        <div className="fv-pop-anchor" ref={menuRef}>
          <button
            type="button"
            className={`fv-icon-btn${menuOpen ? " is-active" : ""}`}
            aria-label={strings.t("files.toolbar.more")}
            aria-expanded={menuOpen}
            onClick={() => {
              onCloseQuickOpen();
              setMenuOpen((open) => !open);
            }}
          >
            <DotsIcon />
          </button>
          {menuOpen ? (
            <ToolbarOverflowMenu
              activeFile={activeFile}
              isMd={isMd}
              mdMode={mdMode}
              wordWrap={wordWrap}
              minimap={minimap}
              reading={reading}
              onClose={() => setMenuOpen(false)}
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
          ) : null}
        </div>

        <div className="fv-pop-anchor" ref={quickRef}>
          <button
            type="button"
            className={`fv-icon-btn${quickOpen ? " is-active" : ""}`}
            aria-label={strings.t("files.toolbar.search")}
            onClick={() => {
              setMenuOpen(false);
              if (!activeFile) onFocusHomeSearch();
              else onToggleQuickOpen();
            }}
          >
            <SearchIcon size={14} />
          </button>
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

        <button
          type="button"
          className="fv-icon-btn"
          aria-label={strings.t(sidebarOpen ? "files.toolbar.hideSidebar" : "files.toolbar.showSidebar")}
          aria-pressed={sidebarOpen}
          onClick={onToggleSidebar}
        >
          <SidebarToggleIcon open={sidebarOpen} />
        </button>
      </div>
    </header>
  );
}
