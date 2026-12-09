"use client";

import { GitHubMark, XMark } from "./brand-marks";
import { GitHubPrPage, GitHubPullsPage } from "./browser-pages-github";
import { XHomePage } from "./browser-pages-x";
import {
  ExtensionsPuzzleIcon,
  MoreVerticalIcon,
  NavBackIcon,
  NavForwardIcon,
  NavReloadIcon,
  OmniboxCuIcon,
  OmniboxStarIcon,
  OmniboxTuneIcon,
} from "./browser-toolbar-icons";
import { Globe, Plus } from "./icons";
import type { BrowserTabKind } from "./interactive-data";

type Props = {
  embedded?: boolean;
  activeTab: BrowserTabKind;
  onSelectTab: (tab: BrowserTabKind) => void;
  onOpenNewTab: () => void;
};

/**
 * Embedded Chromium browser pane matched pixel-for-pixel to cmux NEXT Chromium chrome
 * (6.37.29 PM toolbar icon proportions, hairline dividers, and authentic X / GitHub pages).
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
            <NavBackIcon size={14} />
          </button>
          <button type="button" className="cm-bar-btn dim" aria-label="Forward">
            <NavForwardIcon size={14} />
          </button>
          <button type="button" className="cm-bar-btn" aria-label="Reload">
            <NavReloadIcon size={13.5} />
          </button>
        </div>

        <span className="cm-bar-sep" aria-hidden="true" />

        <div className="cm-omnibar">
          <button type="button" className="cm-bar-btn cm-omni-btn" aria-label="Page info">
            <OmniboxTuneIcon size={14} />
          </button>
          <span className="cm-omni-url">{url}</span>
          <div className="cm-omni-right">
            <button type="button" className="cm-bar-btn cm-omni-btn" aria-label="Computer Use">
              <OmniboxCuIcon size={14} />
            </button>
            <button type="button" className="cm-bar-btn cm-omni-btn" aria-label="Bookmark page">
              <OmniboxStarIcon size={14} />
            </button>
          </div>
        </div>

        <span className="cm-bar-sep" aria-hidden="true" />

        <div className="cm-browser-trail">
          <button type="button" className="cm-bar-btn" aria-label="Extensions">
            <ExtensionsPuzzleIcon size={14.5} />
          </button>
          <button type="button" className="cm-bar-btn cm-profile-btn" aria-label="Browser profile">
            <span className="cm-profile-badge">D</span>
          </button>
          <button type="button" className="cm-bar-btn" aria-label="Browser menu">
            <MoreVerticalIcon size={14.5} />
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
