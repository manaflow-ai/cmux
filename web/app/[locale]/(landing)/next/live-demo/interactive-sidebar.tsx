"use client";

import { useRef } from "react";
import { GitHubMark, TerminalGlyph, XMark } from "./brand-marks";
import type { DemoWorkspace } from "./interactive-data";
import { useSidebarReorder } from "./use-sidebar-reorder";

type Props = {
  workspaces: DemoWorkspace[];
  activeId: string;
  monet: boolean;
  activeBrowserTab: "github-pr" | "x-home" | "localhost" | null;
  showNewTabRow: boolean;
  collapsed?: boolean;
  onToggleSidebar: () => void;
  onSelectChief: () => void;
  onSelectWorkspace: (id: string) => void;
  onOpenNewTab: () => void;
  onOpenPalette: () => void;
  canGoBack?: boolean;
  canGoForward?: boolean;
  onBack?: () => void;
  onForward?: () => void;
  /** Drag a workspace to move it before another (null: to the end). */
  onReorder?: (id: string, beforeId: string | null) => void;
};

export function SidebarToggleGlyph() {
  return (
    <svg width="15" height="12" viewBox="0 0 15 12" fill="none" aria-hidden="true">
      <rect x="0.7" y="0.7" width="13.6" height="10.6" rx="2.4" stroke="currentColor" strokeWidth="1.25" />
      <path d="M5.2 1v10" stroke="currentColor" strokeWidth="1.25" />
    </svg>
  );
}

/** The titlebar's back and forward arrows: 11 x 12 pt of ink, like the app's toolbar glyphs. */
function NavArrowGlyph({ forward = false }: { forward?: boolean }) {
  return (
    <svg
      width="11"
      height="12"
      viewBox="0 0 11 12"
      fill="none"
      aria-hidden="true"
      style={forward ? { transform: "scaleX(-1)" } : undefined}
    >
      <path
        d="M10.2 6H0.9M5.3 1.4 0.8 6l4.5 4.6"
        stroke="currentColor"
        strokeWidth="1.5"
        strokeLinecap="round"
        strokeLinejoin="round"
      />
    </svg>
  );
}

/** New workspace +: 11 x 11 pt of ink. */
function PlusGlyph() {
  return (
    <svg width="11" height="11" viewBox="0 0 11 11" fill="none" aria-hidden="true">
      <path d="M5.5 0.75v9.5M0.75 5.5h9.5" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" />
    </svg>
  );
}

function HouseGlyph() {
  return (
    <svg width="12.8" height="12.8" viewBox="0 0 16 16" fill="none" className="cm-sb-house-ic" aria-hidden="true">
      <path
        d="M1.8 7.5 8 2.2l6.2 5.3"
        stroke="currentColor"
        strokeWidth="1.4"
        strokeLinecap="round"
        strokeLinejoin="round"
      />
      <path
        d="M3.6 6.3v6.5a1.1 1.1 0 0 0 1.1 1.1h1.9v-3.5a.55.55 0 0 1 .55-.55h1.7a.55.55 0 0 1 .55.55v3.5h1.9a1.1 1.1 0 0 0 1.1-1.1V6.3"
        stroke="currentColor"
        strokeWidth="1.4"
        strokeLinecap="round"
        strokeLinejoin="round"
      />
    </svg>
  );
}

function SearchGlyph() {
  return (
    <svg width="14" height="14" viewBox="0 0 14 14" fill="none" aria-hidden="true">
      <circle cx="5.8" cy="5.8" r="4.6" stroke="currentColor" strokeWidth="1.35" />
      <path d="M9.4 9.4 12.6 12.6" stroke="currentColor" strokeWidth="1.35" strokeLinecap="round" />
    </svg>
  );
}

/**
 * Pixel-perfect cmux NEXT sidebar matched to Screenshots 2-6:
 * macOS lights + nav icons | Chief | Flat workspaces + Purple & Amber NeedsYouGlow pills | Footer.
 */
export function InteractiveSidebar({
  workspaces,
  activeId,
  monet,
  activeBrowserTab,
  showNewTabRow,
  collapsed = false,
  onToggleSidebar,
  onSelectChief,
  onSelectWorkspace,
  onOpenNewTab,
  onOpenPalette,
  canGoBack = false,
  canGoForward = false,
  onBack,
  onForward,
  onReorder,
}: Props) {
  const listRef = useRef<HTMLDivElement>(null);
  const { draggingId, rowProps } = useSidebarReorder(listRef, onReorder);
  const visibleWorkspaces = showNewTabRow
    ? workspaces
    : workspaces.filter((ws) => ws.id !== "workspace-22");
  const isChiefActive = activeId === "chief";
  return (
    <aside
      className={`cm-sidebar${collapsed ? " is-collapsed" : ""}`}
      aria-label="Workspaces sidebar"
      aria-hidden={collapsed}
    >
      {/* Top titlebar: traffic lights + aligned sidebar toggle / back / forward / + (7.14.30 PM) */}
      <div className="cm-sb-titlebar">
        <div className="cm-lights" aria-hidden="true">
          <span className="cm-light-r" />
          <span className="cm-light-y" />
          <span className="cm-light-g" />
        </div>
        <div className="cm-sb-controls">
          <button
            type="button"
            className="cm-sb-ctrl-btn"
            data-tour="sb-toggle"
            title="Toggle sidebar"
            aria-label="Toggle sidebar"
            onClick={onToggleSidebar}
          >
            <SidebarToggleGlyph />
          </button>
          <button
            type="button"
            className={`cm-sb-ctrl-btn${canGoBack ? "" : " dim"}`}
            aria-label="Back"
            disabled={!canGoBack}
            onClick={onBack}
          >
            <NavArrowGlyph />
          </button>
          <button
            type="button"
            className={`cm-sb-ctrl-btn${canGoForward ? "" : " dim"}`}
            aria-label="Forward"
            disabled={!canGoForward}
            onClick={onForward}
          >
            <NavArrowGlyph forward />
          </button>
        </div>
        <button
          type="button"
          className="cm-sb-plus"
          data-tour="sb-plus"
          title="New workspace (⌘N)"
          aria-label="New workspace"
          onClick={onOpenNewTab}
        >
          <PlusGlyph />
        </button>
      </div>

      {/* Chief row */}
      <div ref={listRef} className={`cm-sb-list${draggingId ? " is-reordering" : ""}`}>
        <button
          type="button"
          className={`cm-sb-chief${isChiefActive ? " selected" : ""}`}
          data-tour="sb-chief"
          aria-current={isChiefActive ? "page" : undefined}
          onClick={onSelectChief}
        >
          <HouseGlyph />
          <span>Chief</span>
        </button>

        {/* Workspaces + glowing notification pills */}
        {visibleWorkspaces.map((ws) => {
          const isSelected = ws.id === activeId;
          const glowClass =
            ws.glow === "unread"
              ? " glow-unread"
              : ws.glow === "waiting"
                ? " glow-waiting"
                : "";
          // Mirror Screenshot 3: when Monet + X tab is active on Greeting, show X icon + git diff
          const showXRow = ws.id === "greeting" && isSelected && monet && activeBrowserTab === "x-home";
          const displayTitle = showXRow ? "git diff" : ws.title;

          return (
            <button
              key={ws.id}
              type="button"
              className={`cm-sb-row${isSelected ? " selected" : ""}${glowClass}${
                draggingId === ws.id ? " is-dragging" : ""
              }`}
              data-tour={`sb-ws-${ws.id}`}
              title="Drag to reorder"
              {...rowProps(ws.id)}
              onClick={() => onSelectWorkspace(ws.id)}
              aria-current={isSelected ? "page" : undefined}
            >
              {(showXRow || ws.sidebarIcon === "github" || ws.sidebarIcon === "terminal") && (
                <span className="cm-sb-row-icbox">
                  {showXRow ? (
                    <XMark size={11} className="cm-sb-row-ic" />
                  ) : ws.sidebarIcon === "github" ? (
                    <GitHubMark size={12} className="cm-sb-row-ic" />
                  ) : (
                    <TerminalGlyph size={11} className="cm-sb-row-ic" />
                  )}
                </span>
              )}
              <span className="cm-sb-row-title">{displayTitle}</span>
              {ws.status === "dot" && <span className="cm-sb-dot" aria-hidden="true" />}
              {ws.status === "spinner" && <span className="cm-sb-spinner" aria-hidden="true" />}
            </button>
          );
        })}
      </div>

      {/* Footer: Avatar L (left) | Search magnifying glass (right) — exact match to Screenshots 2-6 */}
      <div className="cm-sb-footer">
        <span className="cm-sb-avatar" aria-hidden="true">
          L
        </span>
        <button
          type="button"
          className="cm-sb-search-btn"
          data-tour="sb-search"
          title="Command Palette (⌘⇧P)"
          aria-label="Open Command Palette"
          onClick={onOpenPalette}
        >
          <SearchGlyph />
        </button>
      </div>
    </aside>
  );
}
