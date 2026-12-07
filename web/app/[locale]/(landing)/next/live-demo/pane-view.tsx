import { Globe, Plus, Search, SquarePlus } from "./icons";
import { BrowserView } from "./browser-view";
import { ExtensionsGlyph } from "./extensions-glyph";
import { NewTabView } from "./new-tab-view";
import type { Pane } from "./model";
import { TerminalView } from "./terminal-view";

/** The `>_` glyph cmux draws on terminal tabs. */
function TermGlyph() {
  return (
    <svg className="tab-ic" width="12" height="10" viewBox="0 0 12 10" fill="none">
      <path
        d="M0.8 0.8L5.2 5L0.8 9.2"
        stroke="currentColor"
        strokeWidth="1.5"
        strokeLinecap="round"
        strokeLinejoin="round"
      />
      <path d="M7.2 9.2h4" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" />
    </svg>
  );
}

/** A small Chromium-style favicon for the dev server page. */
function Favicon({ page }: { page: string }) {
  if (page === "app") return <span className="tab-fav app" />;
  return <Globe className="tab-ic" size={14} strokeWidth={1.8} />;
}

/** One column: a row of pill tabs, then the active tab's surface. */
export function PaneView({
  pane,
  focused,
  current,
}: {
  pane: Pane;
  /** The window has focus and this pane holds it (terminal cursor fills in). */
  focused: boolean;
  /** This pane is the workspace's focused pane, window focused or not. */
  current: boolean;
}) {
  const tab = pane.tabs[pane.active];
  return (
    <section
      className={`pane${focused ? " focused" : ""}${current ? " current" : ""}${tab.kind === "newtab" ? " newtab-pane" : ""}`}
      style={{ width: pane.width }}
    >
      <div className="tabbar">
        {tab.kind === "newtab" && (
          <div className="addr-pill" data-t={`addr-${pane.id}`}>
            <Search size={12} strokeWidth={2.4} />
            Search or type a URL
          </div>
        )}
        {pane.tabs.map((t, i) => (
          <div
            key={t.id}
            className={`tab tab-in${i === pane.active ? " on" : ""}`}
            data-t={`tab-${t.id}`}
          >
            {t.kind === "terminal" ? (
              <TermGlyph />
            ) : t.kind === "newtab" ? (
              <SquarePlus className="tab-ic" size={15} strokeWidth={1.7} />
            ) : (
              <Favicon page={t.page} />
            )}
            <span className="tab-title">{t.title}</span>
          </div>
        ))}
        <span className="tab-plus" data-t={`plus-${pane.id}`}>
          <Plus size={20} strokeWidth={2} />
        </span>
        {tab.kind === "newtab" && (
          <span className="nt-tb-right">
            <ExtensionsGlyph className="nt-tb-ext" />
            <b>D</b>
            <span className="nt-tb-menu">
              <i />
              <i />
              <i />
            </span>
          </span>
        )}
        <span className="tab-actions">
          <span className="tab-act" data-t={`newterm-${pane.id}`}>
            <TermGlyph />
          </span>
          <span className="tab-act" data-t={`newweb-${pane.id}`}>
            <Globe size={15} strokeWidth={1.7} />
          </span>
        </span>
      </div>
      <div className="surface" key={tab.id}>
        {tab.kind === "terminal" ? (
          <TerminalView tab={tab} focused={focused} />
        ) : tab.kind === "newtab" ? (
          <NewTabView tab={tab} />
        ) : (
          <BrowserView tab={tab} />
        )}
      </div>
    </section>
  );
}
