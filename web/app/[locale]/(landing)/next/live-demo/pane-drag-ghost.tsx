"use client";

import { ClaudeMark, GitHubMark, TerminalGlyph, XMark } from "./brand-marks";
import { Globe, SquarePlus } from "./icons";
import type { PaneTab } from "./pane-tree";

type Props = {
  tab: PaneTab;
  x: number;
  y: number;
};

function TabIconSmall({ tab }: { tab: PaneTab }) {
  if (tab.kind === "chat") return <ClaudeMark size={11} fill="currentColor" className="cm-tab-spark" />;
  if (tab.kind === "terminal") return <TerminalGlyph size={11} />;
  if (tab.kind === "newtab") return <SquarePlus size={11} strokeWidth={1.8} />;
  if (tab.browserTab === "github-pr") return <GitHubMark size={11} />;
  if (tab.browserTab === "x-home") return <XMark size={10} />;
  return <Globe size={11} strokeWidth={1.8} />;
}

/**
 * Floating translucent drag preview card matched to cmux NEXT's TabDragGhostPanel
 * (Lucas's reference screenshot: miniature live preview card following cursor when detached).
 */
export function PaneDragGhost({ tab, x, y }: Props) {
  return (
    <div
      className="cm-drag-ghost"
      style={{ transform: `translate3d(${Math.round(x - 104)}px, ${Math.round(y - 20)}px, 0)` }}
      aria-hidden="true"
    >
      <div className="cm-drag-ghost-head">
        <TabIconSmall tab={tab} />
        <span className="cm-drag-ghost-title">{tab.title}</span>
      </div>

      <div className="cm-drag-ghost-body">
        {tab.kind === "browser" && tab.browserTab === "github-pr" && (
          <div className="cm-ghost-mini-gh">
            <div className="cm-ghost-gh-row">
              <span className="cm-ghost-open">Open</span>
              <span className="cm-ghost-bar w-65" />
            </div>
            <div className="cm-ghost-card">
              <span className="cm-ghost-bar w-45 bright" />
              <span className="cm-ghost-bar w-90" />
              <span className="cm-ghost-bar w-78" />
              <span className="cm-ghost-bar w-60" />
            </div>
          </div>
        )}

        {tab.kind === "browser" && tab.browserTab === "x-home" && (
          <div className="cm-ghost-mini-x">
            <div className="cm-ghost-x-rail">
              <XMark size={9} />
            </div>
            <div className="cm-ghost-x-feed">
              <div className="cm-ghost-x-tabs">
                <span className="on">For you</span>
                <span>Following</span>
              </div>
              <span className="cm-ghost-bar w-85" />
              <span className="cm-ghost-bar w-65" />
              <span className="cm-ghost-bar w-90" />
            </div>
          </div>
        )}

        {tab.kind === "browser" && tab.browserTab === "localhost" && (
          <div className="cm-ghost-mini-chat">
            <span className="cm-ghost-bar w-45 bright" />
            <span className="cm-ghost-bar w-85" />
            <span className="cm-ghost-bar w-65" />
          </div>
        )}

        {tab.kind === "chat" && (
          <div className="cm-ghost-mini-chat">
            <span className="cm-ghost-bubble-user" />
            <span className="cm-ghost-bar w-45" />
            <span className="cm-ghost-bar w-90 bright" />
            <span className="cm-ghost-bar w-78" />
            <span className="cm-ghost-pill" />
          </div>
        )}

        {tab.kind === "terminal" && (
          <div className="cm-ghost-mini-term">
            <span className="cm-ghost-tline meta">diff --git a/prime.md</span>
            <span className="cm-ghost-tline hunk">@@ -1,21 +1,26 @@</span>
            <span className="cm-ghost-tline del">-Load cmux context.</span>
            <span className="cm-ghost-tline add">+Load context fast.</span>
            <span className="cm-ghost-tline del">-1. Read CLAUDE.md</span>
          </div>
        )}

        {tab.kind === "newtab" && (
          <div className="cm-ghost-mini-nt">
            <span className="cm-ghost-nt-box">Type a question, command, or URL</span>
          </div>
        )}
      </div>
    </div>
  );
}
