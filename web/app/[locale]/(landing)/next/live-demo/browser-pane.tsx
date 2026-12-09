"use client";

import { GitHubMark, XMark } from "./brand-marks";
import { GitHubPrPage, GitHubPullsPage } from "./browser-pages-github";
import { XHomePage } from "./browser-pages-x";
import { PackIcon, TOOLBAR_GLYPH } from "./browser-toolbar-icons";
import { Globe, Plus } from "./icons";
import type { BrowserTabKind } from "./interactive-data";

type Props = {
  embedded?: boolean;
  activeTab: BrowserTabKind;
  onSelectTab: (tab: BrowserTabKind) => void;
  onOpenNewTab: () => void;
};

/**
 * Embedded Chromium browser pane: cmux NEXT's toolbar row (its icon pack, the tonal omnibar, no
 * dividers; measured off a dark capture of the real app) over authentic X / GitHub pages.
 */
export function BrowserPane({ embedded = false, activeTab, onSelectTab, onOpenNewTab }: Props) {
  const url =
    activeTab === "github-pr"
      ? "github.com/manaflow-ai/cmux/pull/418"
      : activeTab === "x-home"
        ? "x.com"
        : "github.com/manaflow-ai/cmux/pulls";

  const content = (
    <>
      {!embedded && (
        <div className="cm-tabbar">
          <button
            type="button"
            className={`cm-tab${activeTab === "github-pr" ? " on" : ""}`}
            onClick={() => onSelectTab("github-pr")}
          >
            <GitHubMark size={13} className="cm-tab-ic" />
            <span className="cm-tab-title">PR #418 · rate-limit</span>
          </button>
          <button
            type="button"
            className={`cm-tab${activeTab === "x-home" ? " on" : ""}`}
            onClick={() => onSelectTab("x-home")}
          >
            <XMark size={11} className="cm-tab-ic" />
            <span className="cm-tab-title">Home / X</span>
          </button>
          {activeTab === "localhost" && (
            <button
              type="button"
              className="cm-tab cm-tab-compact on"
              onClick={() => onSelectTab("localhost")}
            >
              <Globe size={12} strokeWidth={1.8} className="cm-tab-ic" />
              <span className="cm-tab-title">Pull requests</span>
            </button>
          )}
          <button
            type="button"
            className="cm-tab-plus"
            aria-label="New browser tab"
            onClick={onOpenNewTab}
          >
            <Plus size={14} strokeWidth={1.6} />
          </button>
        </div>
      )}

      <div className="cm-browser-bar">
        <div className="cm-browser-nav">
          <button type="button" className="cm-bar-btn dim" aria-label="Back">
            <PackIcon name="back" size={TOOLBAR_GLYPH} />
          </button>
          <button type="button" className="cm-bar-btn dim" aria-label="Forward">
            <PackIcon name="forward" size={TOOLBAR_GLYPH} />
          </button>
          <button type="button" className="cm-bar-btn" aria-label="Reload">
            <PackIcon name="reload" size={TOOLBAR_GLYPH} />
          </button>
        </div>

        <div className="cm-omnibar">
          <button type="button" className="cm-bar-btn cm-omni-chip" aria-label="Page info">
            <PackIcon name="pageInfo" size={16.5} />
          </button>
          <span className="cm-omni-url">{url}</span>
          <div className="cm-omni-right">
            <button type="button" className="cm-bar-btn cm-omni-btn" aria-label="Computer Use">
              <PackIcon name="annotate" size={19.5} />
            </button>
            <button type="button" className="cm-bar-btn cm-omni-btn" aria-label="Bookmark page">
              <PackIcon name="star" size={28} />
            </button>
          </div>
        </div>

        <div className="cm-browser-trail">
          <button type="button" className="cm-bar-btn" aria-label="Extensions">
            <PackIcon name="extensions" size={28} />
          </button>
          <button type="button" className="cm-bar-btn cm-profile-btn" aria-label="Browser profile">
            <span className="cm-profile-badge">D</span>
          </button>
          <button type="button" className="cm-bar-btn" aria-label="Browser menu">
            <PackIcon name="more" size={TOOLBAR_GLYPH} />
          </button>
        </div>
      </div>

      <div className="cm-browser-viewport">
        {activeTab === "github-pr" ? (
          <GitHubPrPage />
        ) : activeTab === "x-home" ? (
          <XHomePage />
        ) : (
          <GitHubPullsPage />
        )}
      </div>
    </>
  );

  if (embedded) return content;
  return (
    <section className="cm-pane cm-browser-pane" aria-label="Embedded Chromium browser">
      {content}
    </section>
  );
}
