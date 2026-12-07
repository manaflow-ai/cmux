// Split-only surface launcher pills under the New Tab composer (Unified Segmented Dock).
// Shown only when NewTabPage.split opened the tab in a split pane (`isSplit: true`).
import { useEffect, useRef, useState } from "react";
import { Icon } from "../icons/Icon";

export type SplitSurfaceId = "files" | "diff" | "history" | "bookmarks" | "tasks";

export function SplitSurfaceDock({
  onOpenSurface,
  onCreate,
}: {
  onOpenSurface?(surface: SplitSurfaceId): void;
  onCreate?(kind: "terminal" | "browser"): void;
}) {
  const [moreOpen, setMoreOpen] = useState(false);
  const moreRef = useRef<HTMLDivElement>(null);

  useEffect(() => {
    if (!moreOpen) return;
    const onDown = (event: PointerEvent) => {
      if (moreRef.current && !moreRef.current.contains(event.target as Node)) setMoreOpen(false);
    };
    const onKey = (event: KeyboardEvent) => {
      if (event.key === "Escape") setMoreOpen(false);
    };
    document.addEventListener("pointerdown", onDown);
    document.addEventListener("keydown", onKey);
    return () => {
      document.removeEventListener("pointerdown", onDown);
      document.removeEventListener("keydown", onKey);
    };
  }, [moreOpen]);

  return (
    <div className="nt-surface-row" role="toolbar" aria-label="Open surface in split">
      <div className="nt-surface-dock">
        <button type="button" className="nt-surface-pill" onClick={() => onOpenSurface?.("files")}>
          <Icon name="folder" size={14} className="nt-surface-ico" />
          <span>File Viewer</span>
        </button>
        <span className="nt-surface-sep" aria-hidden="true" />
        <button type="button" className="nt-surface-pill" onClick={() => onCreate?.("terminal")}>
          <Icon name="terminal" size={14} className="nt-surface-ico" />
          <span>Terminal</span>
        </button>
        <span className="nt-surface-sep" aria-hidden="true" />
        <button type="button" className="nt-surface-pill" onClick={() => onCreate?.("browser")}>
          <Icon name="browser" size={14} className="nt-surface-ico" />
          <span>Browser</span>
        </button>
        <span className="nt-surface-sep" aria-hidden="true" />
        <button type="button" className="nt-surface-pill" onClick={() => onOpenSurface?.("diff")}>
          <Icon name="diff.file" size={14} className="nt-surface-ico" />
          <span>Diff Viewer</span>
        </button>
        <span className="nt-surface-sep" aria-hidden="true" />
        <div className="nt-surface-more" ref={moreRef}>
          <button
            type="button"
            className="nt-surface-pill"
            aria-expanded={moreOpen}
            aria-haspopup="menu"
            onClick={() => setMoreOpen((open) => !open)}
          >
            <span>More</span>
            <svg width="12" height="12" viewBox="0 0 24 24" className="nt-surface-ico" aria-hidden="true">
              <path
                d="M6 9L12 15L18 9"
                fill="none"
                stroke="currentColor"
                strokeWidth="1.75"
                strokeLinecap="round"
                strokeLinejoin="round"
              />
            </svg>
          </button>
          {moreOpen ? (
            <div className="ui-glass ui-popup nt-surface-menu" data-host-glass="menu" role="menu">
              <button
                type="button"
                role="menuitem"
                className="nt-surface-menu-item"
                onClick={() => {
                  setMoreOpen(false);
                  onOpenSurface?.("history");
                }}
              >
                <Icon name="history" size={14} />
                <span>History</span>
              </button>
              <button
                type="button"
                role="menuitem"
                className="nt-surface-menu-item"
                onClick={() => {
                  setMoreOpen(false);
                  onOpenSurface?.("bookmarks");
                }}
              >
                <Icon name="bookmark" size={14} />
                <span>Bookmarks</span>
              </button>
              <button
                type="button"
                role="menuitem"
                className="nt-surface-menu-item"
                onClick={() => {
                  setMoreOpen(false);
                  onOpenSurface?.("tasks");
                }}
              >
                <Icon name="apps.stack" size={14} />
                <span>Tasks</span>
              </button>
            </div>
          ) : null}
        </div>
      </div>
    </div>
  );
}
