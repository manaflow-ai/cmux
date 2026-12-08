import { RotateCw, Search, Star } from "./icons";
import { ExtensionsGlyph } from "./extensions-glyph";
import type { BrowserTab } from "./model";

/** Chrome's toolbar arrow, 16x14; `flip` points it forward. */
function Arrow({ left, flip, dim }: { left: number; flip?: boolean; dim?: boolean }) {
  return (
    <svg
      className={`b-ic${dim ? " dim" : ""}`}
      style={{ left, transform: flip ? "scaleX(-1)" : undefined }}
      width="16"
      height="14"
      viewBox="0 0 16 14"
      fill="none"
    >
      <path
        d="M15 7H1.8M7.6 1.2L1.8 7l5.8 5.8"
        stroke="currentColor"
        strokeWidth="1.7"
        strokeLinecap="round"
        strokeLinejoin="round"
      />
    </svg>
  );
}

/** Chrome's site-information "tune" glyph (two sliders), 14x14. */
function TuneGlyph() {
  return (
    <svg className="b-url-ic" width="14" height="14" viewBox="0 0 14 14" fill="none">
      <circle cx="3.2" cy="3.6" r="2.3" stroke="currentColor" strokeWidth="1.5" />
      <path d="M7.2 3.6h5.8" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" />
      <circle cx="10.8" cy="10.4" r="2.3" stroke="currentColor" strokeWidth="1.5" />
      <path d="M1 10.4h5.8" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" />
    </svg>
  );
}

/** Chrome's sparkle-and-pointer glyph in the address bar, 15x14. */
function SparkGlyph() {
  return (
    <svg className="b-url-spark" width="15" height="14" viewBox="0 0 15 14" fill="none">
      <path
        d="M6 5.2l7.6 3.1-3.3 1.1-1.2 3.4L6 5.2z"
        stroke="currentColor"
        strokeWidth="1.3"
        strokeLinejoin="round"
      />
      <path
        d="M3.4 0.8v2M0.6 3.6h2M1.4 1.6l1.1 1.1M5.4 1.6L4.3 2.7M1.4 5.6l1.1-1.1"
        stroke="currentColor"
        strokeWidth="1.1"
        strokeLinecap="round"
      />
    </svg>
  );
}

/** Chrome's extensions glyph, placed in the toolbar. */
function PuzzleGlyph() {
  return <ExtensionsGlyph className="b-ic" style={{ right: 81, top: 6 }} />;
}

/** Chrome's menu: three dots, 4x13. */
function MenuGlyph() {
  return (
    <svg
      className="b-ic"
      style={{ right: 22, top: 9 }}
      width="4"
      height="13"
      viewBox="0 0 4 13"
      fill="currentColor"
    >
      <circle cx="2" cy="1.9" r="1.8" />
      <circle cx="2" cy="6.5" r="1.8" />
      <circle cx="2" cy="11.1" r="1.8" />
    </svg>
  );
}

/** The page the fake dev server serves: a small product site that fades in. */
function AppPage() {
  let i = 0;
  const d = () => ({ animationDelay: `${60 * i++}ms` });
  return (
    <div className="page-app">
      <nav className="pa-nav up" style={d()}>
        <span className="pa-logo" />
        <b>Acme</b>
        <span className="pa-links">
          <span>Product</span>
          <span>Pricing</span>
          <span>Docs</span>
        </span>
        <span className="pa-cta">Sign in</span>
      </nav>
      <div className="pa-hero">
        <div className="pa-badge up" style={d()}>
          New · Rate limits on every route
        </div>
        <h1 className="up" style={d()}>
          Ship the API
          <br />
          your users trust.
        </h1>
        <p className="up" style={d()}>
          Typed routes, rate limits and logs in one small server. Start on localhost, deploy with
          one command.
        </p>
        <div className="pa-buttons up" style={d()}>
          <span className="pa-primary">Get started</span>
          <span className="pa-secondary">Read the docs</span>
        </div>
      </div>
      <div className="pa-cards">
        {["Routes", "Limits", "Logs"].map((t) => (
          <div key={t} className="pa-card up" style={d()}>
            <span className="pa-card-icon" />
            <b>{t}</b>
            <span className="pa-line" />
            <span className="pa-line short" />
          </div>
        ))}
      </div>
    </div>
  );
}

/** A Chromium tab: toolbar with the address pill, then the page. */
export function BrowserView({ tab }: { tab: BrowserTab }) {
  const typing = tab.typing !== null;
  const shown = typing ? tab.typing : tab.url;
  return (
    <div className="browser">
      <div className="b-toolbar">
        <Arrow left={12} />
        <Arrow left={44} flip dim />
        <RotateCw className="b-ic" style={{ left: 78, top: 7.5 }} size={16} strokeWidth={2} />
        <div className={`b-url${typing ? " focus" : ""}`} data-t={`url-${tab.id}`}>
          {tab.url || typing ? (
            <TuneGlyph />
          ) : (
            <Search className="b-url-ic" size={14} strokeWidth={2} />
          )}
          <span className={shown ? "b-url-text" : "b-url-text ph"}>
            {shown || "Search or type a URL"}
            {typing && <span className="caret" />}
          </span>
          {tab.url && !typing && <SparkGlyph />}
          <Star className="b-url-star" size={19} strokeWidth={1.6} />
        </div>
        <PuzzleGlyph />
        <span className="b-avatar">D</span>
        <MenuGlyph />
      </div>
      <div className="b-page">
        {tab.page === "loading" && <div className="b-progress" />}
        {tab.page === "app" && <AppPage />}
      </div>
    </div>
  );
}
