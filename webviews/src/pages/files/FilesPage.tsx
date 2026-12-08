// Files surface coordinator: clean Home / Monaco / Markdown / Image stage on the left,
// virtualized collapsible File Tree sidebar on the right.
import { useCallback, useEffect, useMemo, useRef, useState, useSyncExternalStore } from "react";
import { FileIcon } from "../../file-icons";
import { focusRoute } from "../../ui/focusRoute";
import type { Strings } from "../shared/i18n";
import { ZoomInIcon, ZoomOutIcon } from "./FilesIcons";
import { FilesEmptyState } from "./FilesEmptyState";
import { FilesHome } from "./FilesHome";
import { FileSidebar, type CreateTarget } from "./FileSidebar";
import { FilesToolbar } from "./FilesToolbar";
import { MarkdownFilePane, type ReadingPrefs } from "./MarkdownFilePane";
import { MonacoFilePane } from "./MonacoFilePane";
import { FilesStringsContext, useFilesStrings } from "./filesStrings";
import type { ActiveFileState, FilesStore, SearchHit } from "./store";
import { formatByteSize, isImagePath, isMarkdownPath } from "./types";

function ImageViewerPane({ file, onOpenTab }: { file: ActiveFileState; onOpenTab(): void }) {
  const [zoom, setZoom] = useState(1);
  const strings = useFilesStrings();
  const src = file.dataUrl;

  if (!src) {
    return (
      <div className="fv-binary">
        <FileIcon path={file.name} />
        <strong>{file.name}</strong>
        <span>{strings.format("files.image.preview", formatByteSize(file.size))}</span>
        <button type="button" className="fv-btn" onClick={onOpenTab}>
          {strings.t("files.action.openInTab")}
        </button>
      </div>
    );
  }

  return (
    <div className="fv-image-stage">
      <div className="fv-image-canvas">
        <img
          src={src}
          alt={file.name}
          className="fv-image-img"
          style={{ transform: `scale(${zoom})` }}
          draggable={false}
        />
      </div>
      <div className="fv-image-pill" role="toolbar" aria-label={strings.t("files.image.zoom")}>
        <button
          type="button"
          className="fv-image-pill-btn"
          aria-label={strings.t("files.image.zoomOut")}
          onClick={() => setZoom((z) => Math.max(0.25, Number((z - 0.25).toFixed(2))))}
        >
          <ZoomOutIcon />
        </button>
        <button
          type="button"
          className="fv-image-pill-btn"
          aria-label={strings.t("files.image.zoomIn")}
          onClick={() => setZoom((z) => Math.min(4, Number((z + 0.25).toFixed(2))))}
        >
          <ZoomInIcon />
        </button>
        <button type="button" className="fv-image-pill-fit" onClick={() => setZoom(1)}>
          {zoom === 1 ? strings.t("files.image.fit") : `${Math.round(zoom * 100)}%`}
        </button>
      </div>
    </div>
  );
}

function FileStageViewer({
  file,
  mdMode,
  wordWrap,
  minimap,
  reading,
  onChange,
  onSave,
  onOpenTab,
}: {
  file: ActiveFileState;
  mdMode: "preview" | "source";
  wordWrap: boolean;
  minimap: boolean;
  reading: ReadingPrefs;
  onChange(text: string): void;
  onSave(): void;
  onOpenTab(): void;
}) {
  const strings = useFilesStrings();
  if (file.loading) return <div className="fv-empty-pane">{strings.format("files.stage.loadingFile", file.name)}</div>;
  if (file.error) return <div className="fv-empty-pane is-error">{file.error}</div>;
  if (isImagePath(file.path) && (file.dataUrl || file.binary)) {
    return <ImageViewerPane key={file.path} file={file} onOpenTab={onOpenTab} />;
  }
  if (file.binary) {
    const label = file.readOnlyReason === "too_large" ? "files.stage.large" : "files.stage.binary";
    return (
      <div className="fv-binary">
        <FileIcon path={file.name} />
        <strong>{file.name}</strong>
        <span>{strings.format(label, formatByteSize(file.size))}</span>
        <button type="button" className="fv-btn" onClick={onOpenTab}>
          {strings.t("files.action.openInTab")}
        </button>
      </div>
    );
  }
  if (isMarkdownPath(file.path) && mdMode === "preview") {
    return <MarkdownFilePane file={file} reading={reading} onChange={onChange} onSave={onSave} />;
  }
  return <MonacoFilePane file={file} wordWrap={wordWrap} minimap={minimap} onChange={onChange} onSave={onSave} />;
}

function useFilesSearch(
  store: FilesStore,
  folders: ReadonlyMap<string, unknown>,
  hasActiveFile: boolean,
  isRemote: boolean,
  onOpenSidebar: () => void,
) {
  const [quickOpen, setQuickOpen] = useState(false);
  const [searchQuery, setSearchQuery] = useState("");
  const [searchIndex, setSearchIndex] = useState(0);
  const homeSearchRef = useRef<HTMLInputElement | null>(null);

  useEffect(() => {
    const onKeyDown = (event: KeyboardEvent) => {
      if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === "p") {
        event.preventDefault();
        store.prefetchForSearch();
        if (!hasActiveFile) {
          focusRoute(homeSearchRef.current, "person", "Cmd+P focuses Files Home search");
        } else {
          setQuickOpen((open) => !open);
          setSearchIndex(0);
        }
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [hasActiveFile, store]);

  const searchHits = useMemo<readonly SearchHit[]>(() => {
    void folders;
    return searchQuery.trim() ? store.searchEntries(searchQuery) : [];
  }, [searchQuery, folders, store]);

  const handleCloseQuickOpen = useCallback(() => setQuickOpen(false), []);
  const handleFocusHomeSearch = useCallback(
    () => focusRoute(homeSearchRef.current, "person", "search button focuses Files Home search"),
    [],
  );
  const handleToggleQuickOpen = useCallback(() => {
    store.prefetchForSearch();
    setQuickOpen((open) => !open);
    setSearchIndex(0);
  }, [store]);

  const handleSearchChange = useCallback((value: string) => {
    setSearchQuery(value);
    setSearchIndex(0);
  }, []);

  const handleSearchPick = useCallback(
    (hit: SearchHit) => {
      setSearchQuery("");
      setQuickOpen(false);
      if (hit.kind === "directory") {
        const abs = isRemote ? undefined : store.absolutePath(hit.path);
        if (abs) {
          void store.openFolder(abs).then((opened) => {
            if (!opened) {
              onOpenSidebar();
              store.expand(hit.path);
              store.select(hit.path);
            }
          });
        } else {
          onOpenSidebar();
          store.expand(hit.path);
          store.select(hit.path);
        }
      } else {
        store.openFile(hit.path);
      }
    },
    [isRemote, onOpenSidebar, store],
  );

  const handleSearchKeyDown = useCallback(
    (event: React.KeyboardEvent<HTMLInputElement>) => {
      if (event.key === "Escape") {
        setSearchQuery("");
        setQuickOpen(false);
        return;
      }
      const visibleCount = quickOpen ? Math.min(searchHits.length, 12) : searchHits.length;
      if (!visibleCount) return;
      if (event.key === "ArrowDown") {
        event.preventDefault();
        setSearchIndex((i) => Math.min(visibleCount - 1, i + 1));
      } else if (event.key === "ArrowUp") {
        event.preventDefault();
        setSearchIndex((i) => Math.max(0, i - 1));
      } else if (event.key === "Enter") {
        event.preventDefault();
        const clamped = Math.min(searchIndex, visibleCount - 1);
        const hit = searchHits[clamped] ?? searchHits[0];
        if (hit) handleSearchPick(hit);
      }
    },
    [quickOpen, searchHits, searchIndex, handleSearchPick],
  );

  return {
    homeSearchRef,
    quickOpen,
    searchQuery,
    searchIndex,
    searchHits,
    handleCloseQuickOpen,
    handleFocusHomeSearch,
    handleToggleQuickOpen,
    handleSearchChange,
    handleSearchPick,
    handleSearchKeyDown,
  };
}

/** The Files page; its components read `strings` from FilesStringsContext. */
export function FilesPage({ store, strings }: { store: FilesStore; strings: Strings }) {
  return (
    <FilesStringsContext.Provider value={strings}>
      <FilesPageBody store={store} strings={strings} />
    </FilesStringsContext.Provider>
  );
}

function FilesPageBody({ store, strings }: { store: FilesStore; strings: Strings }) {
  const snapshot = useSyncExternalStore(store.subscribe, store.getSnapshot);
  const {
    loaded,
    root,
    homeDir,
    recentFolders,
    draggingPath,
    rows,
    folders,
    activeFile,
    mdMode,
    recents,
    canGoBack,
    canGoForward,
  } = snapshot;
  const isDragging = draggingPath !== undefined;
  const isRemote = Boolean(root?.remote);

  useEffect(() => () => store.dispose(), [store]);

  const [sidebarOpen, setSidebarOpen] = useState(true);
  const [sidebarWidth, setSidebarWidth] = useState(248);
  const [wordWrap, setWordWrap] = useState(true);
  const [minimap, setMinimap] = useState(false);
  const [reading, setReading] = useState<ReadingPrefs>({ font: "sans", size: 15, width: "68ch" });
  const [creatingIn, setCreatingIn] = useState<CreateTarget | null>(null);

  const handleBrowseFiles = useCallback(() => setSidebarOpen(true), []);
  const {
    homeSearchRef,
    quickOpen,
    searchQuery,
    searchIndex,
    searchHits,
    handleCloseQuickOpen,
    handleFocusHomeSearch,
    handleToggleQuickOpen,
    handleSearchChange,
    handleSearchPick,
    handleSearchKeyDown,
  } = useFilesSearch(store, folders, activeFile !== null, isRemote, handleBrowseFiles);

  const handleStartCreate = useCallback(
    (folder: string, kind: "file" | "folder") => {
      setSidebarOpen(true);
      if (folder) store.expand(folder);
      setCreatingIn({ folder, kind });
    },
    [store],
  );

  const handleCommitCreate = useCallback(
    (target: CreateTarget, name: string) => {
      setCreatingIn(null);
      if (target.kind === "folder") {
        void store.createFolder(target.folder, name);
        return;
      }
      void store.createFile(target.folder, name);
    },
    [store],
  );

  const handleCancelCreate = useCallback(() => setCreatingIn(null), []);
  const handleSelectPath = useCallback((path: string) => store.select(path), [store]);
  const handleExpandDir = useCallback((path: string) => store.expand(path), [store]);
  const handleCollapseDir = useCallback((path: string) => store.collapse(path), [store]);
  const handleToggleDir = useCallback((path: string) => store.toggle(path), [store]);
  const handleOpenFile = useCallback((path: string) => store.openFile(path), [store]);
  const handleRefresh = useCallback(() => void store.refresh(), [store]);
  const handleSave = useCallback(() => void store.saveActive(), [store]);
  const handleDraft = useCallback((text: string) => store.setDraft(text), [store]);
  const handleGoBack = useCallback(() => store.goBack(), [store]);
  const handleGoForward = useCallback(() => store.goForward(), [store]);
  const handleGoHome = useCallback(() => store.goHome(), [store]);
  const handleSetMdMode = useCallback((mode: "preview" | "source") => store.setMarkdownMode(mode), [store]);
  const handleToggleSidebar = useCallback(() => setSidebarOpen((open) => !open), []);
  const handlePrefetchSearch = useCallback(() => store.prefetchForSearch(), [store]);
  const handleNewRootFile = useCallback(() => handleStartCreate("", "file"), [handleStartCreate]);
  const handleChooseFolder = useCallback(() => void store.chooseFolder(), [store]);
  const handleOpenFolder = useCallback((path: string) => void store.openFolder(path), [store]);
  const handleStartDrag = useCallback((path: string) => store.startDrag(path), [store]);
  const handleStartDragFolder = useCallback((folderPath: string) => store.startDragFolder(folderPath), [store]);
  const handleToggleWordWrap = useCallback(() => setWordWrap((w) => !w), []);
  const handleToggleMinimap = useCallback(() => setMinimap((m) => !m), []);

  const activePath = activeFile?.path;
  const handleOpenActiveTab = useCallback(() => {
    if (activePath) void store.open(activePath);
  }, [activePath, store]);
  const handleCopyRelative = useCallback(() => {
    if (activePath) void store.copy(activePath);
  }, [activePath, store]);
  const handleCopyFull = useCallback(() => {
    if (!activePath) return;
    const abs = store.absolutePath(activePath);
    if (abs) void store.copy(abs);
  }, [activePath, store]);

  if (snapshot.unavailable) return <p className="files-message">{strings.t("files.page.unavailable")}</p>;
  if (snapshot.failed) return <p className="files-message">{snapshot.failed}</p>;
  if (!loaded) return <p className="files-message files-muted">{strings.t("files.page.loading")}</p>;
  if (!root) {
    return (
      <div className="fv-root" data-dragging={isDragging ? "true" : undefined}>
        <FilesEmptyState
          homeDir={homeDir}
          recentFolders={recentFolders}
          draggingPath={draggingPath}
          notice={snapshot.notice}
          onChooseFolder={handleChooseFolder}
          onOpenFolder={handleOpenFolder}
          onStartDragFolder={handleStartDragFolder}
        />
      </div>
    );
  }

  return (
    <div className="fv-root" data-dragging={isDragging ? "true" : undefined}>
      <FilesToolbar
        activeFile={activeFile}
        canGoBack={canGoBack}
        canGoForward={canGoForward}
        mdMode={mdMode}
        wordWrap={wordWrap}
        minimap={minimap}
        reading={reading}
        sidebarOpen={sidebarOpen}
        quickOpen={quickOpen}
        searchQuery={searchQuery}
        searchIndex={searchIndex}
        searchHits={searchHits}
        recents={recents}
        onGoBack={handleGoBack}
        onGoForward={handleGoForward}
        onGoHome={handleGoHome}
        onSave={handleSave}
        onSetMdMode={handleSetMdMode}
        onToggleWordWrap={handleToggleWordWrap}
        onToggleMinimap={handleToggleMinimap}
        onChangeReading={setReading}
        onOpenInTab={handleOpenActiveTab}
        onCopyRelative={handleCopyRelative}
        onCopyFull={handleCopyFull}
        onNewFile={handleNewRootFile}
        onRefresh={handleRefresh}
        onToggleQuickOpen={handleToggleQuickOpen}
        onCloseQuickOpen={handleCloseQuickOpen}
        onFocusHomeSearch={handleFocusHomeSearch}
        onSearchChange={handleSearchChange}
        onSearchKeyDown={handleSearchKeyDown}
        onPickHit={handleSearchPick}
        onOpenRecent={handleOpenFile}
        onToggleSidebar={handleToggleSidebar}
      />

      <div className="fv-workspace">
        <section className="fv-stage" aria-label={activeFile ? activeFile.name : strings.t("files.stage.home")}>
          {activeFile ? (
            <FileStageViewer
              file={activeFile}
              mdMode={mdMode}
              wordWrap={wordWrap}
              minimap={minimap}
              reading={reading}
              onChange={handleDraft}
              onSave={handleSave}
              onOpenTab={handleOpenActiveTab}
            />
          ) : (
            <FilesHome
              searchInputRef={homeSearchRef}
              searchQuery={searchQuery}
              searchIndex={searchIndex}
              searchHits={searchHits}
              sidebarOpen={sidebarOpen}
              isRemote={isRemote}
              recents={recents}
              onSearchFocus={handlePrefetchSearch}
              onSearchChange={handleSearchChange}
              onSearchKeyDown={handleSearchKeyDown}
              onPickHit={handleSearchPick}
              onBrowseFiles={handleBrowseFiles}
              onNewFile={handleNewRootFile}
              onChooseFolder={handleChooseFolder}
              onOpenRecent={handleOpenFile}
            />
          )}
        </section>

        {sidebarOpen ? (
          <FileSidebar
            root={root}
            homeDir={homeDir}
            recentFolders={recentFolders}
            draggingPath={draggingPath}
            rows={rows}
            rootState={folders.get("")}
            selectedPath={snapshot.selected}
            activePath={activePath}
            width={sidebarWidth}
            creatingIn={creatingIn}
            onResizeWidth={setSidebarWidth}
            onRefresh={handleRefresh}
            onSelectPath={handleSelectPath}
            onExpandDir={handleExpandDir}
            onCollapseDir={handleCollapseDir}
            onToggleDir={handleToggleDir}
            onOpenFile={handleOpenFile}
            onStartCreate={handleStartCreate}
            onCommitCreate={handleCommitCreate}
            onCancelCreate={handleCancelCreate}
            onChooseFolder={handleChooseFolder}
            onOpenFolder={handleOpenFolder}
            onStartDrag={handleStartDrag}
          />
        ) : null}
      </div>

      {snapshot.notice ? (
        <div className="fv-notice-bar">
          <span>{snapshot.notice}</span>
          <button type="button" className="fv-notice-close" onClick={() => store.clearNotice()}>
            {strings.t("files.notice.dismiss")}
          </button>
        </div>
      ) : null}
    </div>
  );
}
