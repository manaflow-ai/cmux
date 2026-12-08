// Virtualized, memoized right-sidebar File Explorer: renders only visible rows via
// @tanstack/react-virtual so large directories stay smooth and editor typing never re-renders rows.
// Supports full keyboard navigation (Up/Down/Left/Right/Home/End/Enter/typeahead).
import { memo, useCallback, useEffect, useMemo, useRef, useState } from "react";
import { useVirtualizer } from "@tanstack/react-virtual";
import { FileIcon } from "../../file-icons";
import { focusRoute } from "../../ui/focusRoute";
import { ChevronIcon, FilePlusIcon, FolderIcon, FolderPlusIcon, RefreshIcon } from "./FilesIcons";
import { parentPath, type FolderState, type Row } from "./store";
import type { RecentFolderItem, RootInfo } from "./types";
import { useFilesStrings } from "./filesStrings";

const ROW_HEIGHT = 29;
const OVERSCAN = 14;
const DRAG_SLOP_PX = 6;

function compactParentPath(fullPath: string, homeDir?: string): string {
  const clean = fullPath.replace(/\/+$/, "");
  const slash = clean.lastIndexOf("/");
  const parent = slash <= 0 ? "/" : clean.slice(0, slash);
  if (homeDir && parent === homeDir) return "~";
  if (homeDir && parent.startsWith(`${homeDir}/`)) return `~${parent.slice(homeDir.length)}`;
  return parent;
}

export interface CreateTarget {
  folder: string;
  kind: "file" | "folder";
}

type TreeDisplayItem =
  | { type: "row"; key: string; row: Row }
  | { type: "create"; key: string; folder: string; kind: "file" | "folder"; depth: number };

const FileTreeRow = memo(function FileTreeRow({
  row,
  isRemote,
  isSelected,
  isActive,
  isDragSource,
  onToggle,
  onOpenFile,
  onStartCreate,
  onStartDrag,
}: {
  row: Row;
  isRemote: boolean;
  isSelected: boolean;
  isActive: boolean;
  isDragSource: boolean;
  onToggle(path: string): void;
  onOpenFile(path: string): void;
  onStartCreate(folder: string, kind: "file" | "folder"): void;
  onStartDrag(path: string): void;
}) {
  const strings = useFilesStrings();
  const isDir = row.kind === "directory";
  const suppressClickRef = useRef(false);
  const dragCleanupRef = useRef<(() => void) | null>(null);

  useEffect(() => {
    return () => {
      dragCleanupRef.current?.();
      dragCleanupRef.current = null;
    };
  }, []);

  const handlePointerDown = (event: React.PointerEvent<HTMLDivElement>) => {
    suppressClickRef.current = false;
    if (isRemote || event.button !== 0) return;
    if ((event.target as HTMLElement | null)?.closest("button")) return;
    dragCleanupRef.current?.();
    const startX = event.clientX;
    const startY = event.clientY;
    const cleanup = () => {
      window.removeEventListener("pointermove", onMove);
      window.removeEventListener("pointerup", cleanup);
      window.removeEventListener("pointercancel", cleanup);
      dragCleanupRef.current = null;
    };
    const onMove = (moveEvent: PointerEvent) => {
      if (Math.hypot(moveEvent.clientX - startX, moveEvent.clientY - startY) < DRAG_SLOP_PX) return;
      cleanup();
      suppressClickRef.current = true;
      onStartDrag(row.path);
    };
    dragCleanupRef.current = cleanup;
    window.addEventListener("pointermove", onMove);
    window.addEventListener("pointerup", cleanup);
    window.addEventListener("pointercancel", cleanup);
  };

  const activate = () => {
    if (suppressClickRef.current) {
      suppressClickRef.current = false;
      return;
    }
    if (isDir) onToggle(row.path);
    else onOpenFile(row.path);
  };

  return (
    <div
      role="treeitem"
      tabIndex={-1}
      aria-selected={isSelected || isActive}
      aria-expanded={isDir ? row.expanded : undefined}
      data-drag-source={isDragSource ? "true" : undefined}
      className={`fv-tree-row${isDir ? " is-dir" : ""}${isActive ? " is-active" : isSelected ? " is-selected" : ""}`}
      style={{ paddingLeft: `${8 + row.depth * 16}px` }}
      onPointerDown={handlePointerDown}
      onClick={activate}
    >
      <span className="fv-tree-ico">
        {isDir ? (
          <>
            <span className="fv-ico-default">
              <FolderIcon open={row.expanded} />
            </span>
            <span className="fv-ico-hover">
              <ChevronIcon open={row.expanded} />
            </span>
          </>
        ) : (
          <FileIcon path={row.name} />
        )}
      </span>
      <span className="fv-tree-name">{row.name}</span>
      {isDir ? (
        <span className="fv-row-actions">
          <button
            type="button"
            className="fv-sb-btn"
            aria-label={strings.format("files.row.newFileIn", row.name)}
            title={strings.t("files.action.newFile")}
            onClick={(event) => {
              event.stopPropagation();
              onStartCreate(row.path, "file");
            }}
          >
            <FilePlusIcon size={14} />
          </button>
          {!isRemote ? (
            <button
              type="button"
              className="fv-sb-btn"
              aria-label={strings.format("files.row.newFolderIn", row.name)}
              title={strings.t("files.action.newFolder")}
              onClick={(event) => {
                event.stopPropagation();
                onStartCreate(row.path, "folder");
              }}
            >
              <FolderPlusIcon size={14} />
            </button>
          ) : null}
        </span>
      ) : row.git ? (
        <span className={`fv-git-badge is-${row.git.toLowerCase()}`}>{row.git}</span>
      ) : null}
    </div>
  );
});

function InlineCreatorRow({
  kind,
  depth,
  onCommit,
  onCancel,
}: {
  kind: "file" | "folder";
  depth: number;
  onCommit(name: string): void;
  onCancel(): void;
}) {
  const [value, setValue] = useState("");
  const inputRef = useRef<HTMLInputElement | null>(null);
  const doneRef = useRef(false);

  useEffect(() => {
    focusRoute(inputRef.current, "person", "focus inline new-file input in file tree");
  }, []);

  const finish = (cancelled: boolean) => {
    if (doneRef.current) return;
    doneRef.current = true;
    const trimmed = value.trim();
    if (cancelled || !trimmed) onCancel();
    else onCommit(trimmed);
  };

  return (
    <div className="fv-tree-create" style={{ paddingLeft: `${8 + depth * 16}px` }}>
      <span className="fv-tree-ico">
        {kind === "folder" ? <FolderIcon open={false} /> : <FileIcon path={value.trim() || "untitled.txt"} />}
      </span>
      <input
        ref={inputRef}
        type="text"
        className="fv-tree-input"
        value={value}
        placeholder={kind === "folder" ? "folder-name" : "new-file.txt"}
        onChange={(event) => setValue(event.target.value)}
        onBlur={() => finish(false)}
        onKeyDown={(event) => {
          if (event.key === "Enter") {
            event.preventDefault();
            finish(false);
          } else if (event.key === "Escape") {
            event.preventDefault();
            finish(true);
          }
        }}
      />
    </div>
  );
}

function handleTreeKeyNavigation(
  event: React.KeyboardEvent<HTMLDivElement>,
  rows: readonly Row[],
  selectedPath: string | undefined,
  callbacks: {
    onSelect(path: string): void;
    onExpand(path: string): void;
    onCollapse(path: string): void;
    onToggle(path: string): void;
    onOpenFile(path: string): void;
    scrollToPath(path: string): void;
  },
): void {
  if (!rows.length || event.metaKey || event.ctrlKey || event.altKey) return;
  const target = event.target as HTMLElement | null;
  if (target && /^(INPUT|TEXTAREA)$/.test(target.tagName)) return;

  const curIndex = selectedPath ? rows.findIndex((r) => r.path === selectedPath) : -1;
  const current = curIndex >= 0 ? rows[curIndex] : undefined;
  const pick = (row: Row | undefined) => {
    if (!row) return;
    callbacks.onSelect(row.path);
    callbacks.scrollToPath(row.path);
  };

  switch (event.key) {
    case "ArrowDown":
      event.preventDefault();
      pick(rows[Math.min(rows.length - 1, curIndex + 1)] ?? rows[0]);
      return;
    case "ArrowUp":
      event.preventDefault();
      pick(rows[curIndex <= 0 ? 0 : curIndex - 1]);
      return;
    case "Home":
      event.preventDefault();
      pick(rows[0]);
      return;
    case "End":
      event.preventDefault();
      pick(rows[rows.length - 1]);
      return;
    case "ArrowRight":
      if (!current || current.kind !== "directory") return;
      event.preventDefault();
      if (!current.expanded) {
        callbacks.onExpand(current.path);
      } else {
        const next = rows[curIndex + 1];
        if (next && next.depth > current.depth) pick(next);
      }
      return;
    case "ArrowLeft": {
      if (!current) return;
      event.preventDefault();
      if (current.kind === "directory" && current.expanded) {
        callbacks.onCollapse(current.path);
      } else {
        const parent = parentPath(current.path);
        if (parent) pick(rows.find((r) => r.path === parent));
      }
      return;
    }
    case "Enter":
    case " ":
      if (!current) return;
      event.preventDefault();
      if (current.kind === "directory") callbacks.onToggle(current.path);
      else callbacks.onOpenFile(current.path);
      return;
    default:
      if (event.key.length === 1 && !event.key.startsWith(" ")) {
        const prefix = event.key.toLowerCase();
        const start = curIndex >= 0 ? curIndex + 1 : 0;
        const match =
          rows.slice(start).find((r) => r.name.toLowerCase().startsWith(prefix)) ??
          rows.slice(0, start).find((r) => r.name.toLowerCase().startsWith(prefix));
        if (match) {
          event.preventDefault();
          pick(match);
        }
      }
  }
}

const SidebarHeader = memo(function SidebarHeader({
  root,
  homeDir,
  recentFolders,
  onRefresh,
  onStartCreate,
  onChooseFolder,
  onOpenFolder,
  onStartDrag,
}: {
  root: RootInfo;
  homeDir: string | undefined;
  recentFolders: readonly RecentFolderItem[];
  onRefresh(): void;
  onStartCreate(folder: string, kind: "file" | "folder"): void;
  onChooseFolder(): void;
  onOpenFolder(path: string): void;
  onStartDrag(path: string): void;
}) {
  const strings = useFilesStrings();
  const headRef = useRef<HTMLDivElement | null>(null);
  const rootDragCleanupRef = useRef<(() => void) | null>(null);
  const rootSuppressClickRef = useRef(false);
  const [folderMenuOpen, setFolderMenuOpen] = useState(false);

  const otherRecentFolders = useMemo(
    () => recentFolders.filter((item) => item.path !== root.folder).slice(0, 6),
    [recentFolders, root.folder],
  );

  useEffect(() => {
    if (!folderMenuOpen) return;
    const onPointerDown = (event: PointerEvent) => {
      if (!headRef.current?.contains(event.target as Node)) setFolderMenuOpen(false);
    };
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === "Escape") setFolderMenuOpen(false);
    };
    window.addEventListener("pointerdown", onPointerDown);
    window.addEventListener("keydown", onKeyDown);
    return () => {
      window.removeEventListener("pointerdown", onPointerDown);
      window.removeEventListener("keydown", onKeyDown);
    };
  }, [folderMenuOpen]);

  useEffect(() => {
    return () => {
      rootDragCleanupRef.current?.();
      rootDragCleanupRef.current = null;
    };
  }, []);

  const handleRootPointerDown = (event: React.PointerEvent<HTMLButtonElement>) => {
    rootSuppressClickRef.current = false;
    if (root.remote || event.button !== 0) return;
    rootDragCleanupRef.current?.();
    const startX = event.clientX;
    const startY = event.clientY;
    const cleanup = () => {
      window.removeEventListener("pointermove", onMove);
      window.removeEventListener("pointerup", cleanup);
      window.removeEventListener("pointercancel", cleanup);
      rootDragCleanupRef.current = null;
    };
    const onMove = (moveEvent: PointerEvent) => {
      if (Math.hypot(moveEvent.clientX - startX, moveEvent.clientY - startY) < DRAG_SLOP_PX) return;
      cleanup();
      rootSuppressClickRef.current = true;
      setFolderMenuOpen(false);
      onStartDrag("");
    };
    rootDragCleanupRef.current = cleanup;
    window.addEventListener("pointermove", onMove);
    window.addEventListener("pointerup", cleanup);
    window.addEventListener("pointercancel", cleanup);
  };

  return (
    <div className="fv-sb-head" ref={headRef}>
      {root.remote ? (
        <span className="fv-sb-root" title={root.folder}>
          {root.name}
        </span>
      ) : (
        <button
          type="button"
          className="fv-sb-root-btn"
          title={`${root.folder} - Click to switch folder, or drag onto a pane`}
          aria-expanded={folderMenuOpen}
          onPointerDown={handleRootPointerDown}
          onClick={() => {
            if (rootSuppressClickRef.current) {
              rootSuppressClickRef.current = false;
              return;
            }
            setFolderMenuOpen((open) => !open);
          }}
        >
          <span className="fv-sb-root">{root.name}</span>
          <span className="fv-sb-root-chevron" aria-hidden="true">
            <ChevronIcon open={true} />
          </span>
        </button>
      )}
      <div className="fv-sb-actions">
        <button
          type="button"
          className="fv-sb-btn"
          aria-label={strings.t("files.sidebar.refreshLabel")}
          title={strings.t("files.menu.refresh")}
          onClick={onRefresh}
        >
          <RefreshIcon />
        </button>
        <button
          type="button"
          className="fv-sb-btn"
          aria-label={strings.t("files.sidebar.newFileLabel")}
          title={strings.t("files.action.newFile")}
          onClick={() => onStartCreate("", "file")}
        >
          <FilePlusIcon size={14} />
        </button>
        {!root.remote ? (
          <button
            type="button"
            className="fv-sb-btn"
            aria-label={strings.t("files.sidebar.newFolderLabel")}
            title={strings.t("files.action.newFolder")}
            onClick={() => onStartCreate("", "folder")}
          >
            <FolderPlusIcon size={14} />
          </button>
        ) : null}
      </div>

      {folderMenuOpen && !root.remote ? (
        <div
          className="ui-glass ui-popup fv-menu fv-folder-menu"
          role="region"
          aria-label={strings.t("files.sidebar.switchFolder")}
        >
          <button
            type="button"
            className="fv-menu-item"
            onClick={() => {
              setFolderMenuOpen(false);
              onChooseFolder();
            }}
          >
            <span>{strings.t("files.action.chooseFolder")}</span>
          </button>
          {otherRecentFolders.length > 0 ? (
            <>
              <div className="fv-menu-sep" />
              <div className="fv-folder-menu-label">{strings.t("files.recentFolders")}</div>
              {otherRecentFolders.map((item) => (
                <button
                  key={item.path}
                  type="button"
                  className="fv-menu-item fv-folder-menu-item"
                  title={item.path}
                  onClick={() => {
                    setFolderMenuOpen(false);
                    onOpenFolder(item.path);
                  }}
                >
                  <span className="fv-folder-menu-name">{item.name}</span>
                  <span className="fv-menu-meta">{compactParentPath(item.path, homeDir)}</span>
                </button>
              ))}
            </>
          ) : null}
        </div>
      ) : null}
    </div>
  );
});

export const FileSidebar = memo(function FileSidebar({
  root,
  homeDir,
  recentFolders,
  draggingPath,
  rows,
  rootState,
  selectedPath,
  activePath,
  width,
  creatingIn,
  onResizeWidth,
  onRefresh,
  onSelectPath,
  onExpandDir,
  onCollapseDir,
  onToggleDir,
  onOpenFile,
  onStartCreate,
  onCommitCreate,
  onCancelCreate,
  onChooseFolder,
  onOpenFolder,
  onStartDrag,
}: {
  root: RootInfo;
  homeDir: string | undefined;
  recentFolders: readonly RecentFolderItem[];
  draggingPath: string | undefined;
  rows: readonly Row[];
  rootState: FolderState | undefined;
  selectedPath: string | undefined;
  activePath: string | undefined;
  width: number;
  creatingIn: CreateTarget | null;
  onResizeWidth(next: number): void;
  onRefresh(): void;
  onSelectPath(path: string): void;
  onExpandDir(path: string): void;
  onCollapseDir(path: string): void;
  onToggleDir(path: string): void;
  onOpenFile(path: string): void;
  onStartCreate(folder: string, kind: "file" | "folder"): void;
  onCommitCreate(target: CreateTarget, name: string): void;
  onCancelCreate(): void;
  onChooseFolder(): void;
  onOpenFolder(path: string): void;
  onStartDrag(path: string): void;
}) {
  const strings = useFilesStrings();
  const scrollRef = useRef<HTMLDivElement | null>(null);

  const items = useMemo<TreeDisplayItem[]>(() => {
    const out: TreeDisplayItem[] = [];
    if (creatingIn && creatingIn.folder === "") {
      out.push({ type: "create", key: "__create__", folder: "", kind: creatingIn.kind, depth: 0 });
    }
    for (const row of rows) {
      out.push({ type: "row", key: row.path, row });
      if (creatingIn && row.kind === "directory" && row.expanded && creatingIn.folder === row.path) {
        out.push({
          type: "create",
          key: `__create__:${row.path}`,
          folder: row.path,
          kind: creatingIn.kind,
          depth: row.depth + 1,
        });
      }
    }
    return out;
  }, [rows, creatingIn]);

  // react-doctor-disable-next-line react-hooks-js/incompatible-library
  const virtualizer = useVirtualizer({
    count: items.length,
    getScrollElement: () => scrollRef.current,
    estimateSize: () => ROW_HEIGHT,
    getItemKey: (index) => items[index]?.key ?? index,
    overscan: OVERSCAN,
  });

  const scrollToPath = useCallback(
    (path: string) => {
      const idx = items.findIndex((item) => item.type === "row" && item.row.path === path);
      if (idx >= 0) virtualizer.scrollToIndex(idx, { align: "auto" });
    },
    [items, virtualizer],
  );

  const resizeCleanupRef = useRef<(() => void) | null>(null);

  useEffect(() => {
    return () => {
      resizeCleanupRef.current?.();
      resizeCleanupRef.current = null;
    };
  }, []);

  const startResize = useCallback(
    (event: React.PointerEvent<HTMLDivElement>) => {
      event.preventDefault();
      resizeCleanupRef.current?.();
      const startX = event.clientX;
      const startWidth = width;
      const onMove = (moveEvent: PointerEvent) => {
        const next = Math.min(420, Math.max(185, startWidth + (startX - moveEvent.clientX)));
        onResizeWidth(next);
      };
      const cleanup = () => {
        window.removeEventListener("pointermove", onMove);
        window.removeEventListener("pointerup", cleanup);
        window.removeEventListener("pointercancel", cleanup);
        resizeCleanupRef.current = null;
      };
      resizeCleanupRef.current = cleanup;
      window.addEventListener("pointermove", onMove);
      window.addEventListener("pointerup", cleanup);
      window.addEventListener("pointercancel", cleanup);
    },
    [width, onResizeWidth],
  );

  const virtualRows = virtualizer.getVirtualItems();

  return (
    <aside className="fv-sidebar" style={{ width: `${width}px` }} aria-label={strings.t("files.sidebar.label")}>
      <div className="fv-sb-resize" onPointerDown={startResize} aria-hidden="true" />
      <SidebarHeader
        root={root}
        homeDir={homeDir}
        recentFolders={recentFolders}
        onRefresh={onRefresh}
        onStartCreate={onStartCreate}
        onChooseFolder={onChooseFolder}
        onOpenFolder={onOpenFolder}
        onStartDrag={onStartDrag}
      />

      <div
        className="fv-tree"
        ref={scrollRef}
        role="tree"
        tabIndex={0}
        aria-label={root.name}
        onKeyDown={(event) =>
          handleTreeKeyNavigation(event, rows, selectedPath ?? activePath, {
            onSelect: onSelectPath,
            onExpand: onExpandDir,
            onCollapse: onCollapseDir,
            onToggle: onToggleDir,
            onOpenFile,
            scrollToPath,
          })
        }
      >
        {rootState?.loading && items.length === 0 ? (
          <div className="fv-tree-note">{strings.t("files.page.loading")}</div>
        ) : rootState?.failed ? (
          <div className="fv-tree-note">{rootState.failed}</div>
        ) : items.length === 0 ? (
          <div className="fv-tree-note">{strings.t("files.sidebar.emptyFolder")}</div>
        ) : (
          <div className="fv-tree-virtual" style={{ height: `${virtualizer.getTotalSize()}px` }}>
            {virtualRows.map((vRow) => {
              const item = items[vRow.index];
              if (!item) return null;
              return (
                <div
                  key={item.key}
                  className="fv-tree-slot"
                  style={{ height: `${vRow.size}px`, transform: `translateY(${vRow.start}px)` }}
                >
                  {item.type === "create" ? (
                    <InlineCreatorRow
                      kind={item.kind}
                      depth={item.depth}
                      onCommit={(name) => onCommitCreate({ folder: item.folder, kind: item.kind }, name)}
                      onCancel={onCancelCreate}
                    />
                  ) : (
                    <FileTreeRow
                      row={item.row}
                      isRemote={Boolean(root.remote)}
                      isSelected={selectedPath === item.row.path}
                      isActive={activePath === item.row.path}
                      isDragSource={draggingPath === item.row.path}
                      onToggle={onToggleDir}
                      onOpenFile={onOpenFile}
                      onStartCreate={onStartCreate}
                      onStartDrag={onStartDrag}
                    />
                  )}
                </div>
              );
            })}
          </div>
        )}
      </div>
    </aside>
  );
});
