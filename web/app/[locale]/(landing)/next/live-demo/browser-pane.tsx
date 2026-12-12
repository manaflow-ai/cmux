"use client";

import { useEffect, useRef, useState, type ReactNode } from "react";
import { useTranslations } from "next-intl";
import { GitHubMark, XMark } from "./brand-marks";
import { GitHubPrPage, GitHubPullsPage } from "./browser-pages-github";
import { XHomePage } from "./browser-pages-x";
import { PackIcon, TOOLBAR_GLYPH } from "./browser-toolbar-icons";
import { Globe, Plus } from "./icons";
import type { BrowserTabKind } from "./interactive-data";
import { TryInCmuxCard } from "./try-in-cmux";

/** The browser toolbar's controls that only the real app has: each one's note in the card. */
type TrailNote = "browserUse" | "bookmarks" | "extensions" | "profiles" | "menu";

/** A live browser tab's navigation (the hero window); scenes leave it out. */
export type BrowserNav = {
  /** A typed address the preview has no page for. */
  unknownUrl?: string;
  canGoBack: boolean;
  canGoForward: boolean;
  onNavigate: (input: string) => void;
  onBack: () => void;
  onForward: () => void;
};

type Props = {
  embedded?: boolean;
  activeTab: BrowserTabKind;
  onSelectTab: (tab: BrowserTabKind) => void;
  onOpenNewTab: () => void;
  /** A page of its own (scenes): one tab with this title, url and content. */
  page?: { title: string; url: string; content: ReactNode };
  nav?: BrowserNav;
};

const PAGE_URL: Record<BrowserTabKind, string> = {
  "github-pr": "github.com/manaflow-ai/cmux/pull/418",
  "x-home": "x.com",
  localhost: "github.com/manaflow-ai/cmux/pulls",
};

/** The omnibar: shows the address; click it to type one and press Return to go. */
function Omnibar({ url, onNavigate }: { url: string; onNavigate?: (input: string) => void }) {
  const [editing, setEditing] = useState(false);
  const [value, setValue] = useState(url);
  const inputRef = useRef<HTMLInputElement>(null);

  useEffect(() => {
    if (editing) inputRef.current?.select();
  }, [editing]);

  if (!onNavigate || !editing) {
    return (
      onNavigate ? (
        // A real button, so a keyboard can start editing the address too.
        <button
          type="button"
          className="cm-omni-url is-editable"
          onClick={() => {
            setValue(url);
            setEditing(true);
          }}
        >
          {url}
        </button>
      ) : (
        <span className="cm-omni-url">{url}</span>
      )
    );
  }
  return (
    <input
      ref={inputRef}
      className="cm-omni-url cm-omni-input"
      value={value}
      aria-label="Address and search bar"
      spellCheck={false}
      autoComplete="off"
      onChange={(e) => setValue(e.target.value)}
      onBlur={() => setEditing(false)}
      onKeyDown={(e) => {
        if (e.key === "Escape") {
          setEditing(false);
        } else if (e.key === "Enter" && value.trim()) {
          e.preventDefault();
          setEditing(false);
          onNavigate(value.trim());
        }
      }}
    />
  );
}

function BrowserToolbar({
  url,
  nav,
  onReload,
  onTrail,
}: {
  url: string;
  nav?: BrowserNav;
  onReload: () => void;
  onTrail: (what: TrailNote) => void;
}) {
  return (
    <div className="cm-browser-bar">
      <div className="cm-browser-nav">
        <button
          type="button"
          className={`cm-bar-btn${nav?.canGoBack ? "" : " dim"}`}
          aria-label="Back"
          disabled={!nav?.canGoBack}
          onClick={nav?.onBack}
        >
          <PackIcon name="back" size={TOOLBAR_GLYPH} />
        </button>
        <button
          type="button"
          className={`cm-bar-btn${nav?.canGoForward ? "" : " dim"}`}
          aria-label="Forward"
          disabled={!nav?.canGoForward}
          onClick={nav?.onForward}
        >
          <PackIcon name="forward" size={TOOLBAR_GLYPH} />
        </button>
        <button type="button" className="cm-bar-btn" aria-label="Reload" onClick={onReload}>
          <PackIcon name="reload" size={TOOLBAR_GLYPH} />
        </button>
      </div>

      <div className="cm-omnibar">
        <button type="button" className="cm-bar-btn cm-omni-chip" aria-label="Page info">
          <PackIcon name="pageInfo" size={19.5} />
        </button>
        <Omnibar key={url} url={url} onNavigate={nav?.onNavigate} />
        <div className="cm-omni-right">
          <button
            type="button"
            className="cm-bar-btn cm-omni-btn"
            aria-label="Computer Use"
            onClick={() => onTrail("browserUse")}
          >
            <PackIcon name="annotate" size={21.5} />
          </button>
          <button
            type="button"
            className="cm-bar-btn cm-omni-btn"
            aria-label="Bookmark page"
            onClick={() => onTrail("bookmarks")}
          >
            <PackIcon name="star" size={25.5} />
          </button>
        </div>
      </div>

      <div className="cm-browser-trail">
        <button
          type="button"
          className="cm-bar-btn"
          aria-label="Extensions"
          onClick={() => onTrail("extensions")}
        >
          <PackIcon name="extensions" size={24} />
        </button>
        <button
          type="button"
          className="cm-bar-btn cm-profile-btn"
          aria-label="Browser profile"
          onClick={() => onTrail("profiles")}
        >
          <span className="cm-profile-badge">D</span>
        </button>
        <button
          type="button"
          className="cm-bar-btn"
          aria-label="Browser menu"
          onClick={() => onTrail("menu")}
        >
          <PackIcon name="more" size={TOOLBAR_GLYPH} />
        </button>
      </div>
    </div>
  );
}

function PageView({ activeTab }: { activeTab: BrowserTabKind }) {
  if (activeTab === "github-pr") return <GitHubPrPage />;
  if (activeTab === "x-home") return <XHomePage />;
  return <GitHubPullsPage />;
}

/**
 * Embedded Chromium browser pane: cmux NEXT's toolbar row (its icon pack, the tonal omnibar, no
 * dividers; measured off a dark capture of the real app) over authentic X / GitHub pages.
 * With `nav` the toolbar works: type an address, go back and forward, reload.
 */
export function BrowserPane({
  embedded = false,
  activeTab,
  onSelectTab,
  onOpenNewTab,
  page,
  nav,
}: Props) {
  const url = page ? page.url : (nav?.unknownUrl ?? PAGE_URL[activeTab]);
  const [reloadKey, setReloadKey] = useState(0);
  const [trailNote, setTrailNote] = useState<TrailNote | null>(null);
  const tTry = useTranslations("next.tryInCmux");

  const content = (
    <>
      {!embedded && page && (
        <div className="cm-tabbar">
          <span className="cm-tab on">
            <Globe size={12} strokeWidth={1.8} className="cm-tab-ic" />
            <span className="cm-tab-title">{page.title}</span>
          </span>
          <span className="cm-tab-plus" aria-hidden="true">
            <Plus size={14} strokeWidth={1.6} />
          </span>
        </div>
      )}
      {!embedded && !page && (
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

      <BrowserToolbar
        url={url}
        nav={nav}
        onReload={() => setReloadKey((k) => k + 1)}
        onTrail={setTrailNote}
      />

      <div className="cm-browser-viewport">
        {page ? (
          page.content
        ) : nav?.unknownUrl ? (
          <div className="cm-browser-unknown">
            <TryInCmuxCard
              placement="center"
              title={tTry("unknownTitle", { url: nav.unknownUrl })}
              detail={tTry("unknownDetail")}
            />
          </div>
        ) : (
          <div key={reloadKey} className={`cm-browser-page${reloadKey ? " is-reloaded" : ""}`}>
            <PageView activeTab={activeTab} />
          </div>
        )}
        {trailNote && (
          <div className="cm-browser-unknown is-overlay">
            <TryInCmuxCard
              placement="center"
              detail={tTry(`trail.${trailNote}`)}
              onDismiss={() => setTrailNote(null)}
            />
          </div>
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
