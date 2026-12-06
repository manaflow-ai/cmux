// Virtualized, memoized right-sidebar File Explorer: renders only visible rows via
// @tanstack/react-virtual so large directories stay smooth and editor typing never re-renders rows.
// Supports full keyboard navigation (Up/Down/Left/Right/Home/End/Enter/typeahead).
import { memo, useCallback, useEffect, useMemo, useRef, useState } from "react";
import { useVirtualizer } from "@tanstack/react-virtual";
import { FileIcon } from "../../file-icons";
import { Button } from "../../ui/Button";
import { focusRoute } from "../../ui/focusRoute";
import { Tooltip } from "../../ui/Tooltip";
import { ChevronIcon, FilePlusIcon, FolderIcon, FolderPlusIcon, RefreshIcon } from "./FilesIcons";
import { parentPath, type FolderState, type Row } from "./store";
import type { RootInfo } from "./types";

const ROW_HEIGHT = 29;
const OVERSCAN = 14;

export interface CreateTarget {
  folder: string;
  kind: "file" | "folder";
}

type TreeDisplayItem =
  | { type: "row"; key: string; row: Row }
  | { type: "create"; key: string; folder: string; kind: "file" | "folder"; depth: number };

const FileTreeRow = memo(function FileTreeRow({
  row,
  isSelected,
  isActive,
  onToggle,
  onOpenFile,
  onStartCreate,
}: {
  row: Row;
  isSelected: boolean;
  isActive: boolean;
  onToggle(path: string): void;
  onOpenFile(path: string): void;
  onStartCreate(folder: string, kind: "file" | "folder"): void;
}) {
  const isDir = row.kind === "directory";
  const activate = () => {
    if (isDir) onToggle(row.path);
    else onOpenFile(row.path);
  };

  return (
    <div
      role="treeitem"
      tabIndex={-1}
      aria-selected={isSelected || isActive}
      aria-expanded={isDir ? row.expanded : undefined}
      className={`fv-tree-row${isDir ? " is-dir" : ""}${isActive ? " is-active" : isSelected ? " is-selected" : ""}`}
      style={{ paddingLeft: `${8 + row.depth * 16}px` }}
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
          <Tooltip label="New File">
            <Button
              bare
              className="fv-sb-btn"
              aria-label={`New file in ${row.name}`}
              onClick={(event) => {
                event.stopPropagation();
                onStartCreate(row.path, "file");
              }}
            >
              <FilePlusIcon size={14} />
            </Button>
          </Tooltip>
          <Tooltip label="New Folder">
            <Button
              bare
              className="fv-sb-btn"
              aria-label={`New folder in ${row.name}`}
              onClick={(event) => {
                event.stopPropagation();
                onStartCreate(row.path, "folder");
              }}
            >
              <FolderPlusIcon size={14} />
            </Button>
          </Tooltip>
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

export const FileSidebar = memo(function FileSidebar({
  root,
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
}: {
  root: RootInfo;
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
}) {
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
    <aside className="fv-sidebar" style={{ width: `${width}px` }} aria-label="File explorer">
      <div className="fv-sb-resize" onPointerDown={startResize} aria-hidden="true" />
      <div className="fv-sb-head">
        <Tooltip label={root.folder}>
          <span className="fv-sb-root">{root.name}</span>
        </Tooltip>
        <div className="fv-sb-actions">
          <Tooltip label="Refresh">
            <Button bare className="fv-sb-btn" aria-label="Refresh files" onClick={onRefresh}>
              <RefreshIcon />
            </Button>
          </Tooltip>
          <Tooltip label="New File">
            <Button bare className="fv-sb-btn" aria-label="New file" onClick={() => onStartCreate("", "file")}>
              <FilePlusIcon size={14} />
            </Button>
          </Tooltip>
          <Tooltip label="New Folder">
            <Button bare className="fv-sb-btn" aria-label="New folder" onClick={() => onStartCreate("", "folder")}>
              <FolderPlusIcon size={14} />
            </Button>
          </Tooltip>
        </div>
      </div>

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
          <div className="fv-tree-note">Loading…</div>
        ) : rootState?.failed ? (
          <div className="fv-tree-note">{rootState.failed}</div>
        ) : items.length === 0 ? (
          <div className="fv-tree-note">Empty folder</div>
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
                      isSelected={selectedPath === item.row.path}
                      isActive={activePath === item.row.path}
                      onToggle={onToggleDir}
                      onOpenFile={onOpenFile}
                      onStartCreate={onStartCreate}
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
