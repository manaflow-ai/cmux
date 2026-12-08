import type { CSSProperties } from "react";
import type { BrowserTab } from "./model";

/**
 * Each pack icon's box (size in points, top-left in toolbar pixels), fitted against the real cmux NEXT
 * capture: the app's own renderer drew each icon at many sizes and the best match was kept. `r` places
 * a box from the toolbar's right edge so a wider pane keeps the trailing buttons in place.
 */
const BOX = {
  back: { size: 21.5, x: 9.5, y: 4.5 },
  forward: { size: 19, x: 44, y: 6 },
  reload: { size: 22, x: 75.5, y: 4.5 },
  pageInfo: { size: 16.5, x: 113.5, y: 8 },
  search: { size: 16, x: 776 - 662, y: 8 },
  annotate: { size: 19.5, x: 938.5 - 662, y: 6.5 },
  star: { size: 28, x: 961 - 662, y: 2 },
  extensions: { size: 28, r: 1100 - 995.5 - 28, y: 1.5 },
  more: { size: 23.5, r: 1100 - 1064 - 23.5, y: 3 },
} as const;

type Box = { size: number; x?: number; r?: number; y: number };
function at(b: Box, urlLeft = 0): CSSProperties {
  if (b.r !== undefined) return { right: b.r, top: b.y };
  return { left: (b.x ?? 0) - urlLeft, top: b.y - URL_TOP };
}
const URL_LEFT = 767 - 662;
const URL_TOP = 0.25;
function tb(b: Box): CSSProperties {
  return b.r !== undefined ? { right: b.r, top: b.y } : { left: b.x, top: b.y };
}

/**
 * One toolbar icon as cmux NEXT draws it: the app's own renderer (CGContext.drawIcon with IconPixelGrid
 * snapping) wrote each icon at its fitted size and 2x, and the PNG's alpha masks the current color, so
 * the strokes land on the same device pixels as the real app's instead of SVG's unsnapped edges.
 */
function Snapped({ name, size, className, style }: { name: string; size: number; className: string; style: CSSProperties }) {
  const url = `url(/next/live/px/${name}-line-${size}.png)`;
  return (
    <span
      className={`${className} px-ic`}
      style={{ ...style, width: size, height: size, WebkitMaskImage: url, maskImage: url }}
    />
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

/**
 * The browser toolbar row: back, forward, reload, the omnibar, Extensions, the profile badge and More.
 * On the New Tab page (`newTab`) the row is the same, with cmux NEXT's New Tab treatment
 * (OmnibarStyle.toolbarRestTint / toolbarDisabledAlpha): half-muted ink, back and forward at 32%,
 * reload at 40%, the search glyph, no fill and no star.
 */
export function Toolbar({ id, url, typing, newTab = false }: { id: string; url: string; typing: string | null; newTab?: boolean }) {
  const shown = typing ?? url;
  const hasUrl = !!url || typing !== null;
  return (
    <div className={`b-toolbar${newTab ? " nt" : ""}`}>
      <Snapped name="browser.toolbar.back" className="b-ic dim-back" size={BOX.back.size} style={tb(BOX.back)} />
      <Snapped name="browser.toolbar.forward" className="b-ic dim" size={BOX.forward.size} style={tb(BOX.forward)} />
      <Snapped name="browser.toolbar.reload" className="b-ic dim-reload" size={BOX.reload.size} style={tb(BOX.reload)} />
      <div className={`b-url${typing !== null ? " focus" : ""}`} data-t={`url-${id}`}>
        {hasUrl && !newTab ? (
          <Snapped name="browser.omnibox.pageinfo" className="b-url-ic" size={BOX.pageInfo.size} style={at(BOX.pageInfo, URL_LEFT)} />
        ) : (
          <Snapped name="browser.omnibox.search" className="b-url-ic" size={BOX.search.size} style={at(BOX.search, URL_LEFT)} />
        )}
        <span className={shown ? "b-url-text" : "b-url-text ph"}>
          {shown || "Search or type a URL"}
          {typing !== null && <span className="caret" />}
        </span>
        {url && typing === null && (
          <Snapped name="computeruse.click" className="b-url-ic" size={BOX.annotate.size} style={at(BOX.annotate, URL_LEFT)} />
        )}
        {!newTab && (
          <Snapped name="browser.omnibox.star" className="b-url-ic" size={BOX.star.size} style={at(BOX.star, URL_LEFT)} />
        )}
      </div>
      <Snapped name="browser.toolbar.extensions" className="b-ic" size={BOX.extensions.size} style={tb(BOX.extensions)} />
      <span className="b-avatar">D</span>
      <Snapped name="browser.toolbar.more" className="b-ic" size={BOX.more.size} style={tb(BOX.more)} />
    </div>
  );
}

/** A Chromium tab: the toolbar row, then the page. */
export function BrowserView({ tab }: { tab: BrowserTab }) {
  return (
    <div className="browser">
      <Toolbar id={tab.id} url={tab.url} typing={tab.typing} />
      <div className="b-page">
        {tab.page === "loading" && <div className="b-progress" />}
        {tab.page === "app" && <AppPage />}
      </div>
    </div>
  );
}
