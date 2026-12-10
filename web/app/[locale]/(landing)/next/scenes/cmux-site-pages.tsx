import type { ReactNode } from "react";

/**
 * cmux.com as the Browser Use recording shows it: captures of the real home
 * page and docs page (1024px wide layout, 2x), which the agent opens in a
 * browser split and clicks through.
 */

// Where the home page's Docs nav link sits, in the pane's px (the capture
// is 1024px wide; the link spans x 326-358, y 14-34 there).
export const SITE_DOCS_LINK = { x: 207, y: 15 };

export function CmuxSiteHome({ tagline }: { tagline: string }) {
  return (
    <div className="mc-site">
      {/* eslint-disable-next-line @next/next/no-img-element -- a fixed capture scaled with the scene */}
      <img src="/next/live/cmux-com-home.png" alt="" width={2048} height={1276} draggable={false} />
      <span className="mc-site-tagline">
        {tagline}
        <span className="mc-site-caret" />
      </span>
    </div>
  );
}

export function CmuxSiteDocs() {
  return (
    <div className="mc-site">
      {/* eslint-disable-next-line @next/next/no-img-element -- a fixed capture scaled with the scene */}
      <img src="/next/live/cmux-com-docs.png" alt="" width={2048} height={1276} draggable={false} />
    </div>
  );
}

/** The badge cmux puts on a page while an agent drives it. */
export function AgentDrivingBadge({ children }: { children: ReactNode }) {
  return (
    <span className="mc-site-badge">
      <span className="mc-site-badge-dot" />
      {children}
    </span>
  );
}
