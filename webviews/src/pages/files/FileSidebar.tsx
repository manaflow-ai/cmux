// Virtualized, memoized right-sidebar File Explorer: renders only visible rows via
// @tanstack/react-virtual so large directories stay smooth and editor typing never re-renders rows.
import { memo, useCallback, useEffect, useMemo, useRef, useState } from "react";
import { useVirtualizer } from "@tanstack/react-virtual";
import { FileIcon } from "../../file-icons";
import { ChevronIcon, FilePlusIcon, FolderIcon, FolderPlusIcon, RefreshIcon } from "./FilesIcons";
import type { FolderState, Row } from "./store";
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
  isActive,
  onToggle,
  onOpenFile,
  onStartCreate,
}: {
  row: Row;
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
      aria-selected={isActive}
      aria-expanded={isDir ? row.expanded : undefined}
      tabIndex={0}
      className={`fv-tree-row${isDir ? " is-dir" : ""}${isActive ? " is-active" : ""}`}
      style={{ paddingLeft: `${8 + row.depth * 16}px` }}
      onClick={activate}
      onKeyDown={(event) => {
        if (event.key === "Enter" || event.key === " ") {
          event.preventDefault();
          activate();
        }
      }}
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
            aria-label={`New file in ${row.name}`}
            title="New File"
            onClick={(event) => {
              event.stopPropagation();
              onStartCreate(row.path, "file");
            }}
          >
            <FilePlusIcon size={14} />
          </button>
          <button
            type="button"
            className="fv-sb-btn"
            aria-label={`New folder in ${row.name}`}
            title="New Folder"
            onClick={(event) => {
              event.stopPropagation();
              onStartCreate(row.path, "folder");
            }}
          >
            <FolderPlusIcon size={14} />
          </button>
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
    inputRef.current?.focus();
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

export const FileSidebar = memo(function FileSidebar({
  root,
  rows,
  rootState,
  activePath,
  width,
  creatingIn,
  onResizeWidth,
  onRefresh,
  onToggleDir,
  onOpenFile,
  onStartCreate,
  onCommitCreate,
  onCancelCreate,
}: {
  root: RootInfo;
  rows: readonly Row[];
  rootState: FolderState | undefined;
  activePath: string | undefined;
  width: number;
  creatingIn: CreateTarget | null;
  onResizeWidth(next: number): void;
  onRefresh(): void;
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

  const startResize = useCallback(
    (event: React.PointerEvent<HTMLDivElement>) => {
      event.preventDefault();
      const startX = event.clientX;
      const startWidth = width;
      const onMove = (moveEvent: PointerEvent) => {
        const next = Math.min(420, Math.max(185, startWidth + (startX - moveEvent.clientX)));
        onResizeWidth(next);
      };
      const onUp = () => {
        window.removeEventListener("pointermove", onMove);
        window.removeEventListener("pointerup", onUp);
      };
      window.addEventListener("pointermove", onMove);
      window.addEventListener("pointerup", onUp);
    },
    [width, onResizeWidth],
  );

  const virtualRows = virtualizer.getVirtualItems();

  return (
    <aside className="fv-sidebar" style={{ width: `${width}px` }} aria-label="File explorer">
      <div className="fv-sb-resize" onPointerDown={startResize} aria-hidden="true" />
      <div className="fv-sb-head">
        <span className="fv-sb-root" title={root.folder}>
          {root.name}
        </span>
        <div className="fv-sb-actions">
          <button type="button" className="fv-sb-btn" aria-label="Refresh files" title="Refresh" onClick={onRefresh}>
            <RefreshIcon />
          </button>
          <button
            type="button"
            className="fv-sb-btn"
            aria-label="New file"
            title="New File"
            onClick={() => onStartCreate("", "file")}
          >
            <FilePlusIcon size={14} />
          </button>
          <button
            type="button"
            className="fv-sb-btn"
            aria-label="New folder"
            title="New Folder"
            onClick={() => onStartCreate("", "folder")}
          >
            <FolderPlusIcon size={14} />
          </button>
        </div>
      </div>

      <div className="fv-tree" ref={scrollRef} role="tree" aria-label={root.name}>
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
