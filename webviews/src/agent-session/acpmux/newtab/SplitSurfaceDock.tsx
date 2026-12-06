// Split-only surface launcher pills under the New Tab composer (Unified Segmented Dock).
// Shown only when NewTabPage.split opened the tab in a split pane (`isSplit: true`).
// The pills are ui/Button; More is a ui/Menu, which owns its rows' keys, focus, outside press and Escape.
import { Button } from "../../../ui/Button";
import { Menu, MenuButton, MenuItem, MenuPopup } from "../../../ui/Menu";
import { Icon } from "../icons/Icon";

export type SplitSurfaceId = "files" | "diff" | "history" | "bookmarks" | "tasks";

export function SplitSurfaceDock({
  onOpenSurface,
  onCreate,
}: {
  onOpenSurface?(surface: SplitSurfaceId): void;
  onCreate?(kind: "terminal" | "browser"): void;
}) {
  return (
    <div className="nt-surface-row" role="toolbar" aria-label="Open surface in split">
      <div className="nt-surface-dock">
        <Button bare className="nt-surface-pill" onClick={() => onOpenSurface?.("files")}>
          <Icon name="folder" size={14} className="nt-surface-ico" />
          <span>File Viewer</span>
        </Button>
        <span className="nt-surface-sep" aria-hidden="true" />
        <Button bare className="nt-surface-pill" onClick={() => onCreate?.("terminal")}>
          <Icon name="terminal" size={14} className="nt-surface-ico" />
          <span>Terminal</span>
        </Button>
        <span className="nt-surface-sep" aria-hidden="true" />
        <Button bare className="nt-surface-pill" onClick={() => onCreate?.("browser")}>
          <Icon name="browser" size={14} className="nt-surface-ico" />
          <span>Browser</span>
        </Button>
        <span className="nt-surface-sep" aria-hidden="true" />
        <Button bare className="nt-surface-pill" onClick={() => onOpenSurface?.("diff")}>
          <Icon name="diff.file" size={14} className="nt-surface-ico" />
          <span>Diff Viewer</span>
        </Button>
        <span className="nt-surface-sep" aria-hidden="true" />
        <div className="nt-surface-more">
          <Menu>
            <MenuButton className="nt-surface-pill" aria-haspopup="menu">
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
            </MenuButton>
            {/* Under More, its trailing edge on More's, as before; the rows are the popup's own children. */}
            <MenuPopup side="bottom" align="end" scroll={false} className="nt-surface-menu">
              <MenuItem className="nt-surface-menu-item" onSelect={() => onOpenSurface?.("history")}>
                <Icon name="history" size={14} />
                <span>History</span>
              </MenuItem>
              <MenuItem className="nt-surface-menu-item" onSelect={() => onOpenSurface?.("bookmarks")}>
                <Icon name="bookmark" size={14} />
                <span>Bookmarks</span>
              </MenuItem>
              <MenuItem className="nt-surface-menu-item" onSelect={() => onOpenSurface?.("tasks")}>
                <Icon name="apps.stack" size={14} />
                <span>Tasks</span>
              </MenuItem>
            </MenuPopup>
          </Menu>
        </div>
      </div>
    </div>
  );
}
