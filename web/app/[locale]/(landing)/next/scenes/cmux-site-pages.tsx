import type { ReactNode } from "react";

/**
 * cmux.com as the Browser Use recording shows it: the home page an agent opens
 * in a browser split, and the docs page it clicks through to.
 */

function SiteMark() {
  return (
    <span className="mc-site-mark" aria-hidden="true">
      <svg width="12" height="12" viewBox="0 0 16 16" fill="none">
        <path d="M5 3.5 10 8l-5 4.5" stroke="currentColor" strokeWidth="2.2" strokeLinecap="round" strokeLinejoin="round" />
      </svg>
    </span>
  );
}

function SiteNav({ docsActive, docsHover }: { docsActive?: boolean; docsHover?: boolean }) {
  return (
    <div className="mc-site-nav">
      <span className="mc-site-brand">
        <SiteMark />
        cmux
      </span>
      <span className={`mc-site-link${docsActive ? " is-on" : ""}${docsHover ? " is-hover" : ""}`}>
        Docs
      </span>
      <span className="mc-site-link">Blog</span>
      <span className="mc-site-link">Changelog</span>
      <span className="mc-site-stars">★ 29.1k</span>
    </div>
  );
}

const FEATURES: [string, string][] = [
  ["Vertical tabs", "sidebar shows git branch, ports and notification text"],
  ["Notification rings", "panes light up when agents need attention"],
  ["In-app browser", "split a browser beside your terminal, scriptable"],
  ["Split panes", "horizontal and vertical splits in each tab"],
  ["Open source", "free and GPL-licensed"],
];

export function CmuxSiteHome({ tagline, docsHover }: { tagline: string; docsHover?: boolean }) {
  return (
    <div className="mc-site">
      <SiteNav docsHover={docsHover} />
      <div className="mc-site-hero">
        <SiteMark />
        <h4>
          {tagline}
          <span className="mc-site-caret" />
        </h4>
        <p>
          Free and open source native macOS terminal built on Ghostty. Vertical tabs, notification
          rings when agents need attention, split panes, and a CLI.
        </p>
        <div className="mc-site-ctas">
          <span className="mc-site-cta is-primary"> Download</span>
          <span className="mc-site-cta">View on GitHub</span>
        </div>
        <ul>
          {FEATURES.map(([title, body]) => (
            <li key={title}>
              <strong>{title}</strong>: {body}
            </li>
          ))}
        </ul>
      </div>
    </div>
  );
}

const DOCS_NAV = ["Getting Started", "Concepts", "Configuration", "Keyboard Shortcuts", "Browser Automation", "API"];

export function CmuxSiteDocs() {
  return (
    <div className="mc-site">
      <SiteNav docsActive />
      <div className="mc-site-docs">
        <nav>
          {DOCS_NAV.map((item, i) => (
            <span key={item} className={i === 0 ? "is-on" : undefined}>
              {item}
            </span>
          ))}
        </nav>
        <article>
          <h4>Getting Started</h4>
          <p>Install cmux, open a workspace and start your first agent.</p>
          <code>brew install --cask cmux</code>
          <p>Then press ⌘T for a New Tab and ask anything.</p>
        </article>
      </div>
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
