// Empty state for a Files tab with no folder yet: lets the user pick a folder via cmux's native
// picker, open Home, drop a folder onto the page, or click/drag a recent folder onto any pane/split.
import { memo, useEffect, useRef, useState, type DragEvent } from "react";
import { dragMayOpen, droppedItem } from "../../viewer-empty/drop";
import { FolderIcon } from "./FilesIcons";
import { useFilesStrings } from "./filesStrings";
import type { RecentFolderItem } from "./types";

const DRAG_SLOP_PX = 6;

function formatParentDir(fullPath: string, homeDir?: string): string {
  const clean = fullPath.replace(/\/+$/, "");
  const slash = clean.lastIndexOf("/");
  const parent = slash <= 0 ? "/" : clean.slice(0, slash);
  if (homeDir && parent === homeDir) return "~";
  if (homeDir && parent.startsWith(`${homeDir}/`)) return `~${parent.slice(homeDir.length)}`;
  return parent;
}

export const FilesEmptyState = memo(function FilesEmptyState({
  homeDir,
  recentFolders,
  draggingPath,
  notice,
  onChooseFolder,
  onOpenFolder,
  onStartDragFolder,
}: {
  homeDir: string | undefined;
  recentFolders: readonly RecentFolderItem[];
  draggingPath: string | undefined;
  notice: string | undefined;
  onChooseFolder(): void;
  onOpenFolder(path: string): void;
  onStartDragFolder(folderPath: string): void;
}) {
  const strings = useFilesStrings();
  const [draggingOver, setDraggingOver] = useState(false);
  const dragDepthRef = useRef(0);
  const dragCleanupRef = useRef<(() => void) | null>(null);
  const suppressClickRef = useRef(false);

  useEffect(() => {
    return () => {
      dragCleanupRef.current?.();
      dragCleanupRef.current = null;
    };
  }, []);

  const beginRowDrag = (event: React.PointerEvent<HTMLButtonElement>, folderPath: string) => {
    suppressClickRef.current = false;
    if (event.button !== 0) return;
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
      onStartDragFolder(folderPath);
    };
    dragCleanupRef.current = cleanup;
    window.addEventListener("pointermove", onMove);
    window.addEventListener("pointerup", cleanup);
    window.addEventListener("pointercancel", cleanup);
  };

  const handleDragEnter = (event: DragEvent<HTMLDivElement>) => {
    if (!dragMayOpen(event.dataTransfer)) return;
    event.preventDefault();
    dragDepthRef.current += 1;
    setDraggingOver(true);
  };

  const handleDragLeave = () => {
    dragDepthRef.current = Math.max(0, dragDepthRef.current - 1);
    if (dragDepthRef.current === 0) setDraggingOver(false);
  };

  const handleDrop = (event: DragEvent<HTMLDivElement>) => {
    event.preventDefault();
    dragDepthRef.current = 0;
    setDraggingOver(false);
    const item = droppedItem(event.dataTransfer);
    if (item?.path) onOpenFolder(item.path);
  };

  return (
    <div
      className="fv-empty-state"
      data-dragging={draggingOver || undefined}
      onDragEnter={handleDragEnter}
      onDragOver={(event) => {
        if (!dragMayOpen(event.dataTransfer)) return;
        event.preventDefault();
        event.dataTransfer.dropEffect = "copy";
      }}
      onDragLeave={handleDragLeave}
      onDrop={handleDrop}
    >
      <div className="fv-empty-card">
        <div className="fv-empty-mark" aria-hidden="true">
          <FolderIcon open={false} />
        </div>
        <h1 className="fv-empty-title">{strings.t("files.empty.title")}</h1>
        <p className="fv-empty-sub">{strings.t("files.empty.subtitle")}</p>

        <div className="fv-empty-actions">
          <button type="button" className="fv-empty-btn-primary" onClick={onChooseFolder}>
            {strings.t("files.action.chooseFolder")}
          </button>
          {homeDir ? (
            <button type="button" className="fv-empty-btn-secondary" onClick={() => onOpenFolder(homeDir)}>
              {strings.t("files.empty.home")}
            </button>
          ) : null}
        </div>

        {notice ? (
          <p className="fv-empty-error" role="alert">
            {notice}
          </p>
        ) : null}

        {recentFolders.length > 0 ? (
          <div className="fv-empty-recents">
            <div className="fv-home-section">{strings.t("files.recentFolders")}</div>
            <div className="fv-empty-recent-list">
              {recentFolders.slice(0, 8).map((item) => (
                <button
                  key={item.path}
                  type="button"
                  data-drag-source={draggingPath === item.path ? "true" : undefined}
                  className="fv-home-row"
                  title={item.path}
                  onPointerDown={(event) => beginRowDrag(event, item.path)}
                  onClick={() => {
                    if (suppressClickRef.current) {
                      suppressClickRef.current = false;
                      return;
                    }
                    onOpenFolder(item.path);
                  }}
                >
                  <span className="fv-tree-ico">
                    <FolderIcon open={false} />
                  </span>
                  <span className="fv-home-row-label">{item.name}</span>
                  <span className="fv-home-row-dir">{formatParentDir(item.path, homeDir)}</span>
                </button>
              ))}
            </div>
          </div>
        ) : null}

        <p className="fv-empty-tip">{strings.t("files.empty.tip")}</p>
      </div>

      {draggingOver ? (
        <div className="fv-empty-drop" aria-hidden="true">
          <span className="fv-empty-drop-label">{strings.t("files.empty.drop")}</span>
        </div>
      ) : null}
    </div>
  );
});
