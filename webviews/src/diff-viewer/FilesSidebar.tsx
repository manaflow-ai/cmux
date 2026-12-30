// Owns the files sidebar: its backdrop, the filtered file tree source, the Pierre file tree,
// its selection and filter focus, and the tree row decorations.
import { FileTree, useFileTree } from "@pierre/trees/react";
import { preparePresortedFileTreeInput } from "@pierre/trees";
import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { type SidebarCommentEntry } from "../comments/annotations";
import { CommentsSidebarSection, type CommentsReview } from "../comments/CommentsSection";
import { type DiffCommentLabels } from "../comments/labels";
import type { CommentsSendState } from "../comments/types";
import { type DiffItem, type FileTreeSource } from "../diff-stream";
import { treeFileRowPath } from "../file-activation";
import { Menu, MenuButton, MenuItem, MenuPopup } from "../ui/Menu";
import { watchPress } from "../ui/pressRelease";
import { isPageHidden, onPageVisibilityChange } from "../ui/visibleInterval";
import type { NativePopupDescription, NativePopupEvent } from "../ui/nativePopup";
import { defaultDiffFileFilter, isDiffFileFilterActive, type DiffFileFilter } from "../file-filter";
import {
  folderOrderedPaths,
  planPierreFileTreeRefresh,
  selectOnlyPierreFileTreePath,
  selectPierreFileTreePath,
} from "../file-tree-refresh";
import {
  createTextMeasure,
  diffChangeSpriteSheet,
  diffFileChangeOf,
  fileTreeChangeDecoration,
  nameColoredGitStatus,
  type DiffFileChange,
  type FileTreeStatsDecoration,
  type MeasureText,
} from "../file-tree-stats";
import { Icon } from "../icons";
import { fileTreeUnsafeCSS } from "../pierre-options";
import { type ViewedFileState } from "../viewed-files";
import { experimentArm } from "../experiments/experiment";
import { attachTreeTitles } from "../agent-session/acpmux/changes/treeTitles";
import { TREE_NAME_FADES, treeNameFade } from "../agent-session/acpmux/changes/treeMotion.experiment";
import type { DiffViewerLabelResolver } from "../labels";
import { type AppAction, type AppState } from "./state";
import { LoadingFileList } from "./Loading";
import { useSyncedRef } from "./useSyncedRef";
import { RESIZE_HANDLE_PROPS } from "../scrollers";
import { diffChromeRows, FILE_TREE_ITEM_HEIGHT, useDiffDensityScale } from "./density";

export function FilesSidebarBackdrop({
  label,
  onClose,
  open,
}: {
  label: DiffViewerLabelResolver;
  onClose: () => void;
  open: boolean;
}) {
  if (!open) {
    return null;
  }
  return (
    <button
      id="files-sidebar-backdrop"
      type="button"
      aria-controls="files-sidebar"
      aria-label={label("hideFileSearch")}
      title={label("hideFileSearch")}
      onClick={onClose}
    />
  );
}

/**
 * The tree source narrowed to the visible (filtered) items. With no active
 * filter the streamed source passes through unchanged so incremental tree
 * appends keep working; a filtered source resets the tree instead.
 */
export function filteredFileTreeSource(
  source: FileTreeSource | null,
  filter: DiffFileFilter,
  visibleItems: readonly DiffItem[],
): FileTreeSource | null {
  if (source == null || !isDiffFileFilterActive(filter)) {
    return source;
  }
  const visibleIds = new Set<string>();
  for (let i = 0; i < visibleItems.length; i += 1) visibleIds.add(visibleItems[i]!.id);
  const paths: string[] = [];
  const pathSet = new Set<string>();
  for (let i = 0; i < source.paths.length; i += 1) {
    const path = source.paths[i]!;
    const itemId = source.pathToItemId.get(path);
    if (itemId != null && visibleIds.has(itemId)) {
      paths.push(path);
      pathSet.add(path);
    }
  }
  const gitStatus: FileTreeSource["gitStatus"] = [];
  for (let i = 0; i < source.gitStatus.length; i += 1) {
    const entry = source.gitStatus[i]!;
    if (pathSet.has(entry.path)) gitStatus.push(entry);
  }
  return {
    ...source,
    gitStatus,
    gitStatusPatch: undefined,
    pathCount: paths.length,
    paths,
    previousRevision: undefined,
    previousSource: undefined,
    statsChanged: true,
  };
}

export function FilesSidebar({
  commentEntries,
  commentLabels,
  commentsThreads = false,
  commentsReview,
  commentsSendState,
  dispatch,
  hasDraft,
  label,
  onActivateItem,
  onSelectComment,
  onSendComments,
  onReplyComment,
  onResolveComment,
  onSelectItem,
  onToggleViewedPath,
  selectedPath,
  state,
  treeSource,
  viewedStateOf,
  visibleItemCount,
}: {
  commentEntries: SidebarCommentEntry[];
  commentLabels: DiffCommentLabels;
  commentsThreads?: boolean;
  /** A review worktree's pull request and its Post to GitHub; absent for an ordinary worktree. */
  commentsReview?: CommentsReview;
  commentsSendState?: CommentsSendState;
  dispatch: React.Dispatch<AppAction>;
  hasDraft: boolean;
  label: DiffViewerLabelResolver;
  onActivateItem: (itemId: string) => void;
  onSelectComment: (entry: SidebarCommentEntry) => void;
  /** Sends every saved comment to the diff's chat; absent when the host cannot. */
  onSendComments?: () => void;
  onReplyComment?: (comment: SidebarCommentEntry["comment"], message: string) => void;
  onResolveComment?: (comment: SidebarCommentEntry["comment"], resolved: boolean) => void;
  onSelectItem: (itemId: string) => void;
  onToggleViewedPath: (path: string) => void;
  selectedPath: string;
  state: AppState;
  treeSource: FileTreeSource | null;
  viewedStateOf: (item: DiffItem) => ViewedFileState;
  visibleItemCount: number;
}) {
  const filter = state.fileFilter;
  const filterActive = isDiffFileFilterActive(filter);
  const itemHeight = diffChromeRows(useDiffDensityScale()).treeItem;
  useFileFilterFocus(state.fileSearchOpen, state.fileSearchRequest);
  // Viewed marks by tree path so the tree row decorations can look them up.
  const viewedStateByPath = useMemo(() => {
    const map = new Map<string, ViewedFileState>();
    const treePaths = state.treeSource?.treePathByItemId;
    if (!treePaths) return map;
    for (let i = 0; i < state.items.length; i += 1) {
      const item = state.items[i]!;
      const treePath = treePaths.get(item.id);
      if (treePath != null) {
        map.set(treePath, viewedStateOf(item));
      }
    }
    return map;
  }, [state.items, state.treeSource, viewedStateOf]);
  const dragStart = useRef<{ startWidth: number; startX: number } | null>(null);
  // The resize's press (pressRelease.ts): it ends also where the page never hears the release.
  const stopResize = useRef<() => void>(undefined);
  useEffect(() => () => stopResize.current?.(), []);
  const resizeFiles = (clientX: number) => {
    const start = dragStart.current;
    if (!start) {
      return;
    }
    const viewportWidth = document.documentElement.clientWidth || window.innerWidth;
    const maximumWidth = Math.max(220, Math.min(520, Math.floor(viewportWidth * 0.55)));
    const nextWidth = Math.max(180, Math.min(maximumWidth, Math.round(start.startWidth - (clientX - start.startX))));
    dispatch({ type: "set-files-width", width: nextWidth });
  };
  return (
    <aside
      id="files-sidebar"
      aria-label={label("changedFiles")}
      // The streamed file count (the sidebar no longer shows a "Files N" title).
      data-file-count={state.treeSource?.pathCount ?? 0}
      aria-hidden={!state.filesVisible}
      inert={!state.filesVisible}
    >
      <button
        id="files-resize-handle"
        {...RESIZE_HANDLE_PROPS}
        aria-label={label("files")}
        type="button"
        tabIndex={0}
        onPointerDown={(event) => {
          dragStart.current = { startWidth: state.filesWidth, startX: event.clientX };
          const handle = event.currentTarget;
          handle.setPointerCapture(event.pointerId);
          // Its pointerup sets the last width; any other end (cancelled, the window's blur, a move
          // with no button down: released where the page never heard it) only stops the drag.
          stopResize.current?.();
          stopResize.current = watchPress(handle.ownerDocument, {
            pointerId: event.pointerId,
            end: (how, last) => {
              stopResize.current = undefined;
              if (how === "up" && last) {
                resizeFiles(last.clientX);
                dragStart.current = null;
                handle.releasePointerCapture(last.pointerId);
              } else dragStart.current = null;
            },
          });
        }}
        onPointerMove={(event) => resizeFiles(event.clientX)}
        onKeyDown={(event) => {
          if (
            event.defaultPrevented ||
            event.nativeEvent.isComposing ||
            event.keyCode === 229 ||
            event.metaKey ||
            event.ctrlKey ||
            event.altKey ||
            event.shiftKey
          ) {
            return;
          }
          if (event.key !== "ArrowLeft" && event.key !== "ArrowRight") {
            return;
          }
          event.preventDefault();
          const delta = event.key === "ArrowLeft" ? 20 : -20;
          dispatch({
            type: "set-files-width",
            width: Math.max(180, Math.min(520, state.filesWidth + delta)),
          });
        }}
      />
      {/* The sidebar is the filter field and the tree, nothing else (Lawrence,
          round 2). "Hide viewed files" lives in the "..." menu. */}
      <div id="files-filter" data-filter-active={filterActive}>
        <Icon name="search" />
        <input
          id="file-filter-input"
          type="search"
          value={filter.query}
          placeholder={label("filterFiles")}
          aria-label={label("filterFiles")}
          autoComplete="off"
          spellCheck={false}
          onChange={(event) => dispatch({ type: "set-file-filter", filter: { query: event.currentTarget.value } })}
        />
        {filterActive ? (
          <button
            id="file-filter-clear"
            type="button"
            className="files-filter-button"
            aria-label={label("clearFileFilter")}
            onClick={() => dispatch({ type: "set-file-filter", filter: defaultDiffFileFilter() })}
          >
            <Icon name="close" />
          </button>
        ) : null}
      </div>
      <div id="file-list">
        {treeSource && (visibleItemCount > 0 || !filterActive) ? (
          // A new row height is a new tree: its virtualizer takes the height once (diff-viewer/density.ts).
          <PierreFileTree
            key={itemHeight}
            itemHeight={itemHeight}
            label={label}
            onActivateItem={onActivateItem}
            onSelectItem={onSelectItem}
            onToggleViewedPath={onToggleViewedPath}
            selectedPath={selectedPath}
            source={treeSource}
            viewedStateByPath={viewedStateByPath}
          />
        ) : treeSource && filterActive ? (
          <div id="files-filter-empty">{label("noFilesMatchFilter")}</div>
        ) : state.status.loading || state.status.pending ? (
          <LoadingFileList />
        ) : (
          <div className="visually-hidden">{state.status.message}</div>
        )}
      </div>
      <CommentsSidebarSection
        entries={commentEntries}
        hasDraft={hasDraft}
        labels={commentLabels}
        onSelect={onSelectComment}
        onSend={onSendComments}
        threads={commentsThreads}
        onReply={onReplyComment}
        onResolve={onResolveComment}
        sendState={commentsSendState}
        {...commentsReview}
      />
    </aside>
  );
}

function PierreFileTree({
  itemHeight,
  label,
  onActivateItem,
  onSelectItem,
  onToggleViewedPath,
  selectedPath,
  source,
  viewedStateByPath,
}: {
  /** A row's height at the app density (diff-viewer/density.ts). */
  itemHeight: number;
  label: DiffViewerLabelResolver;
  /** A plain click (or Enter/Space) on a file row: the shared file activation. */
  onActivateItem: (itemId: string) => void;
  /** A selection the tree made some other way (arrow keys): scroll to the file. */
  onSelectItem: (itemId: string) => void;
  onToggleViewedPath: (path: string) => void;
  selectedPath: string;
  source: FileTreeSource;
  viewedStateByPath: ReadonlyMap<string, ViewedFileState>;
}) {
  const latest = useSyncedRef({ label, onSelectItem, selectedPath, source, viewedStateByPath });
  // Set by a file row click in the capture phase, before the tree selects the
  // row, and cleared when the click finishes bubbling.
  const activatedPath = useRef<string | null>(null);
  const syncingSelection = useRef(false);
  const onActivate = useSyncedRef(onActivateItem);
  const fadeWidth = TREE_NAME_FADES[experimentArm(treeNameFade)];
  // Native listeners (not JSX handlers): the wrapper is not itself a control,
  // the row buttons are, and keyboard activation reaches it as their click.
  const treeActivationRef = useCallback(
    (element: HTMLDivElement | null) => {
      if (element == null) {
        return;
      }
      const capture = (event: MouseEvent) => {
        activatedPath.current = null;
        const path = treeFileRowPath(event);
        const itemId = path == null ? undefined : latest.current.source.pathToItemId.get(path);
        if (path != null && itemId != null) {
          activatedPath.current = path;
          onActivate.current(itemId);
        }
      };
      const finish = () => {
        activatedPath.current = null;
      };
      element.addEventListener("click", capture, true);
      element.addEventListener("click", finish);
      // Long names fade at their end and scroll once on hover or focus, as in the changes view.
      const detachTitles = attachTreeTitles(element, { fadeWidth });
      return () => {
        element.removeEventListener("click", capture, true);
        element.removeEventListener("click", finish);
        detachTitles();
      };
    },
    [fadeWidth, latest, onActivate],
  );
  const [initialPreparedInput] = useState(() => preparePresortedFileTreeInput(folderOrderedPaths(source.paths)));
  const [measureStats] = useState(() => createTextMeasure(FILE_TREE_FONT_FAMILY));
  const { model } = useFileTree({
    // Single-child folder chains render as one row ("infra / tsadmin").
    flattenEmptyDirectories: true,
    id: "cmux-diff-file-tree",
    initialExpansion: "open",
    initialSelectedPaths: selectedPath ? [selectedPath] : [],
    initialVisibleRowCount: getInitialFileTreeRowCount(itemHeight),
    // The sidebar's own filter field (FilesSidebar) is the one search; the
    // rows are the classic viewer's 29 px (screenshot 5.20.26) at the default density.
    itemHeight,
    overscan: 12,
    preparedInput: initialPreparedInput,
    search: false,
    stickyFolders: true,
    // Only Added and Deleted go to the tree's git status, for their green and red names; its
    // status letters and changed-folder dots are hidden (pierre-options.ts). The row's square
    // says the change (fileTreeRowDecoration).
    gitStatus: nameColoredGitStatus(source.gitStatus, source.paths),
    icons: fileTreeIcons(source, measureStats),
    sort: () => 0,
    unsafeCSS: fileTreeUnsafeCSS(),
    composition: { contextMenu: { enabled: true, triggerMode: "right-click" } },
    // "+N -N" in green and red, then the change square (file-tree-stats.ts). Viewed marks stay
    // on the file bar's eye and the row's context menu.
    renderRowDecoration({ item }) {
      const current = latest.current.source;
      if (!current.pathToItemId.has(item.path)) {
        return null;
      }
      return fileTreeRowDecoration(
        fileChangeOf(current, item.path),
        current.statsByPath.get(item.path),
        latest.current.label,
        measureStats,
      );
    },
    onSelectionChange(paths: readonly string[]) {
      const path = paths[paths.length - 1];
      // A folder row's click toggles the folder and selects it too; the highlight goes back to the
      // file in view, so a folder never keeps one. (A modified click's multiple selection stays.)
      if (!syncingSelection.current && paths.length === 1 && path?.endsWith("/")) {
        syncingSelection.current = true;
        try {
          selectOnlyPierreFileTreePath(model, latest.current.selectedPath);
        } finally {
          syncingSelection.current = false;
        }
        return;
      }
      // The click that activated this row already acted on the file, and a
      // selection the viewer made (following the file in view) must not
      // scroll the viewer back.
      if (
        syncingSelection.current ||
        path === latest.current.selectedPath ||
        (activatedPath.current != null && activatedPath.current === path)
      ) {
        return;
      }
      const itemId = latest.current.source.pathToItemId.get(path);
      if (itemId) {
        latest.current.onSelectItem(itemId);
      }
    },
  });

  usePierreFileTreeSource(model, source, measureStats);
  usePierreFileTreeSelection(model, selectedPath, syncingSelection);

  const [contextMenu, setContextMenu] = useState<{ path: string; x: number; y: number } | null>(null);
  // The host refused to draw this opening's rows (an older host): the page menu shows it instead.
  const [contextRefused, setContextRefused] = useState(false);
  const contextModel = useMemo<NativePopupDescription>(() => {
    const path = contextMenu?.path;
    const viewed = path ? viewedStateByPath.get(path) === "viewed" : false;
    return {
      side: "bottom",
      align: "start",
      width: 220,
      rows: [
        {
          id: "toggleViewed",
          kind: "action",
          label: viewed ? label("markNotViewed") : label("markViewed"),
          icon: viewed ? "eye" : "checkmark",
        },
      ],
    };
  }, [contextMenu?.path, label, viewedStateByPath]);
  const contextNative = useMemo(
    () => ({
      model: contextModel,
      onEvent: (event: NativePopupEvent) => {
        if (event.type !== "pick" || event.id !== "toggleViewed" || !contextMenu) return;
        onToggleViewedPath(contextMenu.path);
        setContextMenu(null);
      },
      onDismiss: () => setContextMenu(null),
      onRefused: () => setContextRefused(true),
    }),
    [contextMenu, contextModel, onToggleViewedPath],
  );

  return (
    // A file row click acts on the file like its header bar (file-activation.ts).
    // The capture phase sees the row before the tree's own click handler
    // selects it, so the action reads the state the user clicked on.
    <div
      className="file-tree-activation"
      ref={treeActivationRef}
      onContextMenuCapture={(event) => {
        const path = treeFileRowPath({ composedPath: () => event.nativeEvent.composedPath() });
        if (!path || !source.pathToItemId.has(path)) return;
        event.preventDefault();
        event.stopPropagation();
        // The sidebar's transform and containment make it the fixed anchor's containing
        // block, so the point is placed from its padding box, not the viewport.
        const box = event.currentTarget.closest<HTMLElement>("#files-sidebar");
        const rect = box?.getBoundingClientRect();
        const left = box && rect ? rect.left + box.clientLeft : 0;
        const top = box && rect ? rect.top + box.clientTop : 0;
        setContextRefused(false);
        setContextMenu({ path, x: event.clientX - left, y: event.clientY - top });
      }}
    >
      <Menu
        open={contextMenu !== null}
        native={contextRefused ? undefined : contextNative}
        onOpenChange={(open) => {
          if (!open) setContextMenu(null);
        }}
      >
        {contextMenu ? (
          <span
            className="file-tree-context-anchor"
            style={{ left: contextMenu.x, top: contextMenu.y }}
            aria-hidden="true"
          >
            <MenuButton label="">{null}</MenuButton>
          </span>
        ) : null}
        <FileTree model={model} style={{ height: "100%" }} renderContextMenu={() => null} />
        <MenuPopup
          atPointer
          className="file-tree-context-menu"
          label={
            contextMenu && viewedStateByPath.get(contextMenu.path) === "viewed"
              ? label("markNotViewed")
              : label("markViewed")
          }
        >
          <MenuItem
            onSelect={() => {
              if (contextMenu) onToggleViewedPath(contextMenu.path);
              setContextMenu(null);
            }}
          >
            <span className="ui-menu-icon" aria-hidden="true">
              <Icon name={contextMenu && viewedStateByPath.get(contextMenu.path) === "viewed" ? "eye" : "check"} />
            </span>
            <span className="ui-menu-label">
              {contextMenu && viewedStateByPath.get(contextMenu.path) === "viewed"
                ? label("markNotViewed")
                : label("markViewed")}
            </span>
          </MenuItem>
        </MenuPopup>
      </Menu>
    </div>
  );
}

function usePierreFileTreeSource(
  model: ReturnType<typeof useFileTree>["model"],
  source: FileTreeSource,
  measureStats: MeasureText,
): void {
  const previousSource = useRef<FileTreeSource | null>(null);
  useEffect(() => {
    const previous = previousSource.current;
    previousSource.current = source;
    const plan = planPierreFileTreeRefresh(previous, source, source.paths);
    let useFullGitStatus = plan.kind === "append" ? plan.requiresFullGitStatus : false;
    if (plan.kind === "append") {
      if (plan.addedPaths.length > 0) {
        try {
          const ops: Array<{ type: "add"; path: string }> = [];
          for (let i = 0; i < plan.addedPaths.length; i += 1) ops.push({ type: "add", path: plan.addedPaths[i]! });
          model.batch(ops);
          useFullGitStatus = !plan.sourceFollowsPrevious;
        } catch {
          resetPierreFileTreePaths(model, source.paths);
          useFullGitStatus = true;
        }
      }
    } else {
      resetPierreFileTreePaths(model, source.paths);
      useFullGitStatus = true;
    }
    // Setting the icons re-renders the rows, so new counts show, and adds the
    // count symbols of new files (file-tree-stats.ts).
    if (useFullGitStatus || plan.kind !== "append" || plan.addedPaths.length > 0 || source.statsChanged === true) {
      model.setGitStatus(nameColoredGitStatus(source.gitStatus, source.paths));
      model.setIcons(fileTreeIcons(source, measureStats));
    }
  }, [measureStats, model, source]);
}

/** Rebuilds the tree from `paths`, each folder's rows together (`folderOrderedPaths`). */
function resetPierreFileTreePaths(model: ReturnType<typeof useFileTree>["model"], paths: readonly string[]): void {
  const ordered = folderOrderedPaths(paths);
  model.resetPaths(ordered, { preparedInput: preparePresortedFileTreeInput(ordered) });
}

/** "Open file search" (the native action, `diffViewerOpenFileSearch`) focuses the sidebar's filter field. */
function useFileFilterFocus(fileSearchOpen: boolean, fileSearchRequest: number): void {
  useLayoutEffect(() => {
    if (!fileSearchOpen) {
      return;
    }
    const input = document.getElementById("file-filter-input") as HTMLInputElement | null;
    if (!input) return;
    const doc = input.ownerDocument;
    const focusAndSelect = () => {
      if (isPageHidden(doc)) return false;
      input.focus();
      input.select();
      return true;
    };
    if (focusAndSelect()) return;
    let active = true;
    let stop = () => {};
    stop = onPageVisibilityChange((hidden) => {
      if (!active || hidden) return;
      stop();
      stop = () => {};
      focusAndSelect();
    }, doc);
    return () => {
      active = false;
      stop();
    };
  }, [fileSearchOpen, fileSearchRequest]);
}

function usePierreFileTreeSelection(
  model: ReturnType<typeof useFileTree>["model"],
  selectedPath: string,
  syncing: React.MutableRefObject<boolean>,
): void {
  useLayoutEffect(() => {
    syncing.current = true;
    try {
      selectPierreFileTreePath(model, selectedPath);
    } finally {
      syncing.current = false;
    }
  }, [model, selectedPath, syncing]);
}

const FILE_TREE_FONT_FAMILY = '-apple-system, BlinkMacSystemFont, system-ui, "Helvetica Neue", Arial, sans-serif';

export function getInitialFileTreeRowCount(itemHeight = FILE_TREE_ITEM_HEIGHT): number {
  const viewportHeight = window.visualViewport?.height ?? window.innerHeight;
  if (!Number.isFinite(viewportHeight) || viewportHeight <= 0) {
    return 25;
  }
  return Math.min(96, Math.max(25, Math.ceil(viewportHeight / itemHeight)));
}

const CHANGE_TITLE_KEYS = {
  added: "filterAddedFiles",
  deleted: "filterDeletedFiles",
  modified: "filterModifiedFiles",
  renamed: "filterRenamedFiles",
} as const;

/**
 * A file row's decoration: the nonzero "+N" and "-N" counts (screenshot parity: "+75 -10",
 * "-1", "+18"), then the change square: a plus when added, a minus when deleted, a dot when
 * edited or renamed. Folders get none.
 */
export function fileTreeRowDecoration(
  change: DiffFileChange,
  stats: { added: number; deleted: number } | undefined,
  label: DiffViewerLabelResolver,
  measure: MeasureText,
): FileTreeStatsDecoration {
  return fileTreeChangeDecoration(
    change,
    stats,
    {
      additions: label("additions"),
      deletions: label("deletions"),
      change: label(CHANGE_TITLE_KEYS[change]),
    },
    measure,
  );
}

function fileChangeOf(source: FileTreeSource, path: string): DiffFileChange {
  return diffFileChangeOf(changeByPath(source).get(path));
}

/** The tree source's git status by path, made once per source. */
const changesBySource = new WeakMap<FileTreeSource, Map<string, string>>();
function changeByPath(source: FileTreeSource): Map<string, string> {
  let changes = changesBySource.get(source);
  if (!changes) {
    changes = new Map<string, string>();
    for (let i = 0; i < source.gitStatus.length; i += 1) {
      const entry = source.gitStatus[i]!;
      changes.set(entry.path, entry.status);
    }
    changesBySource.set(source, changes);
  }
  return changes;
}

/**
 * The tree's icon config: the built-in set, the classic list's thin folder
 * caret, and one symbol per change and count pair.
 */
function fileTreeIcons(source: FileTreeSource, measure: MeasureText) {
  const changes = changeByPath(source);
  const files: Array<{ change: DiffFileChange; stats: { added: number; deleted: number } | undefined }> = [];
  for (let i = 0; i < source.paths.length; i += 1) {
    const path = source.paths[i]!;
    files.push({
      change: diffFileChangeOf(changes.get(path)),
      stats: source.statsByPath.get(path),
    });
  }
  return {
    set: "complete" as const,
    remap: {
      "file-tree-icon-chevron": {
        name: FILE_TREE_CARET_SYMBOL,
        width: 16,
        height: 16,
        viewBox: "0 0 16 16",
      },
    },
    spriteSheet: diffChangeSpriteSheet(files, measure, FILE_TREE_CARET_SPRITE),
  };
}

const FILE_TREE_CARET_SYMBOL = "cmux-tree-caret";
const FILE_TREE_CARET_SPRITE = `<symbol id="${FILE_TREE_CARET_SYMBOL}" viewBox="0 0 16 16"><path d="M4.5 6.5 8 10l3.5-3.5" fill="none" stroke="currentColor" stroke-width="1.2" stroke-linecap="round" stroke-linejoin="round"/></symbol>`;
