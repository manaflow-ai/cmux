"use client";

import { useState, type ReactNode } from "react";
import { GitHubMark } from "./brand-marks";

export function PrOpenIcon({ size = 12 }: { size?: number }) {
  return (
    <svg width={size} height={size} viewBox="0 0 16 16" fill="currentColor" aria-hidden="true">
      <path d="M1.5 3.25a2.25 2.25 0 1 1 3 2.122v5.256a2.251 2.251 0 1 1-1.5 0V5.372A2.25 2.25 0 0 1 1.5 3.25Zm5.677-.177L9.573.677A.25.25 0 0 1 10 .854V2.5h1A2.5 2.5 0 0 1 13.5 5v5.628a2.251 2.251 0 1 1-1.5 0V5a1 1 0 0 0-1-1h-1v1.646a.25.25 0 0 1-.427.177L7.177 3.427a.25.25 0 0 1 0-.354ZM3.75 2.5a.75.75 0 1 0 0 1.5.75.75 0 0 0 0-1.5Zm0 9.5a.75.75 0 1 0 0 1.5.75.75 0 0 0 0-1.5Zm8.25.75a.75.75 0 1 0 1.5 0 .75.75 0 0 0-1.5 0Z" />
    </svg>
  );
}

export function PrMergedIcon({ size = 12 }: { size?: number }) {
  return (
    <svg width={size} height={size} viewBox="0 0 16 16" fill="currentColor" aria-hidden="true">
      <path d="M5.45 5.154A4.25 4.25 0 0 0 9.25 7.5h1.378a2.251 2.251 0 1 1 0 1.5H9.25A5.734 5.734 0 0 1 5 7.123v3.505a2.25 2.25 0 1 1-1.5 0V5.372a2.25 2.25 0 1 1 1.95-.218ZM4.25 13.5a.75.75 0 1 0 0-1.5.75.75 0 0 0 0 1.5Zm8.5-4.5a.75.75 0 1 0 0-1.5.75.75 0 0 0 0 1.5ZM5 3.25a.75.75 0 1 0-1.5 0 .75.75 0 0 0 1.5 0Z" />
    </svg>
  );
}

function TriangleDownIcon({ size = 12 }: { size?: number }) {
  return (
    <svg width={size} height={size} viewBox="0 0 16 16" fill="currentColor" aria-hidden="true">
      <path d="M4.427 7.427l3.396 3.396a.25.25 0 0 0 .354 0l3.396-3.396A.25.25 0 0 0 11.396 7H4.604a.25.25 0 0 0-.177.427Z" />
    </svg>
  );
}

const LUCAS_GITHUB_AVATAR = "/next/live/gh-avatar.png";

function LucasAvatar({ size = 18 }: { size?: number }) {
  return (
    <img
      src={LUCAS_GITHUB_AVATAR}
      alt=""
      width={size}
      height={size}
      className="gh-horizon-av"
      style={{ width: size, height: size }}
      aria-hidden="true"
    />
  );
}

export function GitHubSiteChrome({
  org = "manaflow-ai",
  repo = "cmux",
  issuesCount = "142",
  prCount = "18",
}: {
  org?: string;
  repo?: string;
  issuesCount?: string;
  prCount?: string;
}) {
  return (
    <div className="gh-site-chrome">
      <div className="gh-topbar">
        <button type="button" className="gh-icon-box" aria-label="Open navigation menu">
          <svg width="11" height="11" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" aria-hidden="true">
            <path d="M2.5 4h11M2.5 8h11M2.5 12h11" />
          </svg>
        </button>
        <button type="button" className="gh-top-logo-btn" aria-label="GitHub Home">
          <GitHubMark size={18} className="gh-top-logo" />
        </button>
        <nav className="gh-crumb" aria-label="Repository breadcrumb">
          <button type="button" className="gh-crumb-seg">{org}</button>
          <i aria-hidden="true">/</i>
          <button type="button" className="gh-crumb-seg is-bold">{repo}</button>
        </nav>

        <div className="gh-top-right">
          <span className="gh-split-btn">
            <button type="button" className="gh-split-half" aria-label="Search GitHub">
              <svg width="10.5" height="10.5" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.5" aria-hidden="true">
                <circle cx="7" cy="7" r="4.5" />
                <path d="m13 13-2.8-2.8" strokeLinecap="round" />
              </svg>
            </button>
            <i className="gh-split-sep" aria-hidden="true" />
            <button type="button" className="gh-split-half" aria-label="Open Copilot">
              <svg width="10.5" height="10.5" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" aria-hidden="true">
                <path d="m4.5 5 3 3-3 3M8.8 11h3" />
              </svg>
            </button>
          </span>
          <button type="button" className="gh-icon-box" aria-label="Create new">
            <svg width="11" height="11" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.4" aria-hidden="true">
              <path d="M8 3.5v9M3.5 8h9" strokeLinecap="round" />
            </svg>
          </button>
          <button type="button" className="gh-icon-box gh-inbox-box" aria-label="Notifications">
            <svg width="11" height="11" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.4" aria-hidden="true">
              <rect x="2.5" y="3.5" width="11" height="9" rx="1.6" />
              <path d="M2.5 9h3.2l1.1 1.5h2.4L10.3 9h3.2" />
            </svg>
            <i className="gh-inbox-dot" aria-hidden="true" />
          </button>
          <button type="button" className="gh-av-btn" aria-label="Account profile">
            <LucasAvatar size={19} />
          </button>
        </div>
      </div>

      <div className="gh-repo-tabs" role="tablist" aria-label="Repository navigation">
        <button type="button" role="tab" aria-selected={false} className="gh-rtab-btn">Code</button>
        <button type="button" role="tab" aria-selected={false} className="gh-rtab-btn">
          Issues <i>{issuesCount}</i>
        </button>
        <button type="button" role="tab" aria-selected={true} className="gh-rtab-btn on">
          Pull requests <i>{prCount}</i>
        </button>
        <button type="button" role="tab" aria-selected={false} className="gh-rtab-btn">Agents</button>
        <button type="button" role="tab" aria-selected={false} className="gh-rtab-btn">Discussions</button>
        <button type="button" className="gh-rtab-btn gh-repo-more">
          More <TriangleDownIcon size={12} />
        </button>
      </div>
    </div>
  );
}

function PrTimelineFooter() {
  const [checksOpen, setChecksOpen] = useState(false);
  const [merged, setMerged] = useState(false);

  return (
    <div className="gh-timeline">
      <div className="gh-tl-row">
        <span className="gh-tl-ic" aria-hidden="true">
          <svg width="11" height="11" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.5">
            <circle cx="8" cy="8" r="2.8" />
            <path d="M1.5 8h3.7M10.8 8h3.7" />
          </svg>
        </span>
        <LucasAvatar size={15} />
        <button type="button" className="gh-tl-msg">
          make sliding-window quota atomic in redis pipeline
        </button>
        <span className="gh-tl-right">
          <span className="gh-tl-pass" aria-label="Checks passed">✓</span>
          <button type="button" className="gh-tl-sha">a8c4e1f</button>
        </span>
      </div>

      <div className="gh-tl-row">
        <span className="gh-tl-ic is-approved" aria-hidden="true">
          <svg width="11" height="11" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.9" strokeLinecap="round" strokeLinejoin="round">
            <path d="m3.2 8.4 3.1 3.1 6.5-6.8" />
          </svg>
        </span>
        <span className="gh-tl-text">
          <button type="button" className="gh-inline-link is-strong">maya</button> approved these
          changes{" "}
          <button type="button" className="gh-inline-link">24 minutes ago</button>
        </span>
        <button type="button" className="gh-dark-btn gh-tl-view">View changes</button>
      </div>

      <div className="gh-merge-card">
        <div className="gh-merge-row">
          <span className="gh-chk-circle" aria-hidden="true">✓</span>
          <div className="gh-merge-copy">
            <b>All checks have passed</b>
            <span>14 successful checks</span>
          </div>
          <button
            type="button"
            className="gh-inline-link gh-merge-toggle"
            aria-expanded={checksOpen}
            onClick={() => setChecksOpen((v) => !v)}
          >
            {checksOpen ? "Hide all checks" : "Show all checks"}
          </button>
        </div>

        {checksOpen && (
          <div className="gh-checks-list">
            <div className="gh-check-item">
              <span className="gh-tl-pass">✓</span>
              <b>ci / unit-tests</b>
              <span>Passed in 18s</span>
              <button type="button" className="gh-inline-link">Details</button>
            </div>
            <div className="gh-check-item">
              <span className="gh-tl-pass">✓</span>
              <b>ci / typecheck-and-lint</b>
              <span>Passed in 9s</span>
              <button type="button" className="gh-inline-link">Details</button>
            </div>
          </div>
        )}

        <div className="gh-merge-row">
          <span className="gh-chk-circle" aria-hidden="true">✓</span>
          <div className="gh-merge-copy">
            <b>No conflicts with base branch</b>
            <span>Merging can be performed automatically.</span>
          </div>
        </div>

        <div className="gh-merge-actions">
          <div className="gh-merge-split">
            <button
              type="button"
              className={`gh-merge-main${merged ? " is-merged" : ""}`}
              aria-pressed={merged}
              onClick={() => setMerged((m) => !m)}
            >
              {merged ? "Pull request merged" : "Squash and merge"}
            </button>
            {!merged && (
              <button type="button" className="gh-merge-caret-btn" aria-label="Select merge method">
                <TriangleDownIcon size={13} />
              </button>
            )}
          </div>
          <span className="gh-merge-note">
            You can also view{" "}
            <button type="button" className="gh-inline-link is-blue">
              command line instructions
            </button>
            .
          </span>
        </div>
      </div>
    </div>
  );
}

/**
 * Photorealistic GitHub Dark PR page matched to 6.38.21 PM:
 * Scrollable conversation body, authentic Primer hover/focus states on every link and control,
 * reaction pills, timeline commits, and checks/merge box.
 */
export function GitHubPrPage({
  extraAction,
  belowComment,
}: {
  extraAction?: ReactNode;
  belowComment?: ReactNode;
} = {}) {
  const [copiedBranch, setCopiedBranch] = useState(false);
  const [thumbsOn, setThumbsOn] = useState(false);
  const [rocketOn, setRocketOn] = useState(false);

  return (
    <div className="gh-page gh-rich gh-v2">
      <GitHubSiteChrome />

      <div className="gh-scroll-body">
        <div className="gh-overview-bar">
          <button type="button" className="gh-try-overview">
            <svg width="11" height="11" viewBox="0 0 16 16" fill="#d29922" aria-hidden="true">
              <path d="M8 1.5 9.6 6 14 7.5 9.6 9 8 13.5 6.4 9 2 7.5 6.4 6 8 1.5Z" />
            </svg>
            Try the Overview page
          </button>
          <div className="gh-ov-btns">
            <button type="button" className="gh-dark-btn">
              <svg width="10.5" height="10.5" viewBox="0 0 16 16" fill="none" stroke="#d29922" strokeWidth="1.6" aria-hidden="true">
                <circle cx="8" cy="8" r="5.5" />
                <path d="M8 5v3.2l2 1.2" strokeLinecap="round" />
              </svg>
              Status
            </button>
            <button type="button" className="gh-dark-btn">
              Code <TriangleDownIcon size={12} />
            </button>
            {extraAction}
          </div>
        </div>

        <div className="gh-pr-header-v2">
          <div className="gh-pr-title-v2">
            Atomic sliding-window quota checks in Redis pipeline{" "}
            <span className="gh-pr-num">#418</span>
            <button type="button" className="gh-edit-pen-btn" aria-label="Edit pull request title">
              <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.4" aria-hidden="true">
                <path d="M11.3 2.7a1.5 1.5 0 0 1 2.1 2.1L5.8 12.4l-3 .8.8-3 7.7-7.5Z" />
              </svg>
            </button>
          </div>
          <div className="gh-pr-meta-row">
            <span className="gh-open-pill">
              <PrOpenIcon size={11} />
              Open
            </span>
            <span className="gh-pr-sub-v2">
              <button type="button" className="gh-user">lucas</button> wants to merge 2 commits
              into{" "}
              <button type="button" className="gh-branch">main</button> from{" "}
              <button type="button" className="gh-branch">fix/rate-limit</button>
              <button
                type="button"
                className={`gh-copy-btn${copiedBranch ? " is-copied" : ""}`}
                aria-label="Copy branch name"
                onClick={() => setCopiedBranch((v) => !v)}
              >
                {copiedBranch ? (
                  <svg width="11" height="11" viewBox="0 0 16 16" fill="none" stroke="#3fb950" strokeWidth="1.7" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
                    <path d="m3 8.5 3.2 3.2L13 4.5" />
                  </svg>
                ) : (
                  <svg width="11" height="11" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.4" aria-hidden="true">
                    <rect x="5" y="5" width="8" height="8" rx="1.4" />
                    <path d="M3 10.5V3.8A.8.8 0 0 1 3.8 3h6.7" />
                  </svg>
                )}
              </button>
            </span>
          </div>
        </div>

        <div className="gh-pr-boxed-tabs" role="tablist" aria-label="Pull request sections">
          <button type="button" role="tab" aria-selected={true} className="gh-btab on">
            <svg width="11" height="11" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.4" aria-hidden="true">
              <path d="M2.5 3.5h11v7.5H7l-3 2.5V11H2.5V3.5Z" strokeLinejoin="round" />
            </svg>
            Conversation <i>1</i>
          </button>
          <button type="button" role="tab" aria-selected={false} className="gh-btab">
            <svg width="11" height="11" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.4" aria-hidden="true">
              <circle cx="8" cy="8" r="2.6" />
              <path d="M2 8h3.4M10.6 8H14" />
            </svg>
            Commits <i>2</i>
          </button>
          <button type="button" role="tab" aria-selected={false} className="gh-btab">
            <svg width="11" height="11" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.4" aria-hidden="true">
              <rect x="2.5" y="2.5" width="11" height="11" rx="2" />
              <path d="m5.5 8.2 1.8 1.8 3.4-3.8" strokeLinecap="round" strokeLinejoin="round" />
            </svg>
            Checks <i>14</i>
          </button>
          <button type="button" role="tab" aria-selected={false} className="gh-btab">
            <svg width="11" height="11" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.4" aria-hidden="true">
              <rect x="3" y="2.5" width="10" height="11" rx="1.5" />
              <path d="M6 6.2h4M8 4.2v4M6 10.8h4" strokeLinecap="round" />
            </svg>
            Files changed <i>3</i>
          </button>
        </div>

        <div className="gh-author-card">
          <div className="gh-author-card-head">
            <LucasAvatar size={17} />
            <button type="button" className="gh-inline-link is-strong">lucas</button>
            <span>
              commented <button type="button" className="gh-inline-link is-under">1 hour ago</button>{" "}
              · edited by <button type="button" className="gh-inline-link">review-bot</button>
            </span>
            <span className="gh-bot-pill">Bot</span>
            <span className="gh-member-pill">Member</span>
            <button type="button" className="gh-card-dots" aria-label="Comment options">···</button>
          </div>

          <div className="gh-author-card-body">
            <p>
              The sliding-window quota check ran <code>zcount</code> and <code>zadd</code> as
              separate Redis calls, letting concurrent workers exceed the burst limit. Both now run
              in one atomic pipeline.
            </p>
            <ul className="gh-md-ul">
              <li>
                <b>Pipeline:</b> <code>redis.multi()</code> trims expired keys, counts active slots,
                and inserts the token inside one round-trip.
              </li>
              <li>
                <b>Expiry:</b> <code>pexpire(key, WINDOW_MS)</code> refreshes TTL on every write so
                idle buckets never leak memory.
              </li>
            </ul>
            <h4 className="gh-md-h2">Changelog</h4>
            <ul className="gh-md-ul">
              <li>Changed: burst quota checks execute atomically in <code>rate-limit.ts</code>.</li>
            </ul>
            <h4 className="gh-md-h2">Tests</h4>
            <ul className="gh-md-ul">
              <li><code>rate-limit.test.ts</code>: 42/42 passing under 200 concurrent requests.</li>
            </ul>

            <div className="gh-react-row">
              <button type="button" className="gh-react-add" aria-label="Add reaction">
                <svg width="11.5" height="11.5" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.4" aria-hidden="true">
                  <circle cx="8" cy="8" r="6.2" />
                  <path d="M5.6 9.4c.6 1 1.4 1.4 2.4 1.4s1.8-.4 2.4-1.4" strokeLinecap="round" />
                  <circle cx="6" cy="6.6" r="0.7" fill="currentColor" stroke="none" />
                  <circle cx="10" cy="6.6" r="0.7" fill="currentColor" stroke="none" />
                </svg>
              </button>
              <button
                type="button"
                className={`gh-react-pill${thumbsOn ? " on" : ""}`}
                aria-pressed={thumbsOn}
                onClick={() => setThumbsOn((v) => !v)}
              >
                <span aria-hidden="true">👍</span> {thumbsOn ? 4 : 3}
              </button>
              <button
                type="button"
                className={`gh-react-pill${rocketOn ? " on" : ""}`}
                aria-pressed={rocketOn}
                onClick={() => setRocketOn((v) => !v)}
              >
                <span aria-hidden="true">🚀</span> {rocketOn ? 3 : 2}
              </button>
            </div>
          </div>
        </div>

        <PrTimelineFooter />
        {belowComment}
      </div>
    </div>
  );
}

/** Realistic GitHub Pull Requests list using the same authentic #010409 header chrome. */
export function GitHubPullsPage() {
  const prs = [
    { num: 418, title: "Atomic sliding-window quota checks in Redis pipeline", author: "lucas", status: "open", label: "backend", tone: "blue", comments: 3, time: "18m ago" },
    { num: 415, title: "Idempotent Stripe webhook replay with advisory locks", author: "maya", status: "merged", label: "billing", tone: "purple", comments: 5, time: "2h ago" },
    { num: 412, title: "Banker's rounding for multi-currency VAT invoices", author: "sam", status: "merged", label: "billing", tone: "purple", comments: 2, time: "5h ago" },
    { num: 409, title: "Partial composite index on memberships(org_id)", author: "lucas", status: "merged", label: "perf", tone: "green", comments: 4, time: "Yesterday" },
  ];

  return (
    <div className="gh-page gh-rich gh-v2">
      <GitHubSiteChrome />
      <div className="gh-scroll-body">
        <div className="gh-filter-bar">
          <button type="button" className="gh-filter-pill">
            Filters <TriangleDownIcon size={11} />
          </button>
          <span className="gh-filter-input">is:pr sort:updated-desc</span>
          <button type="button" className="gh-new-pr-btn">New pull request</button>
        </div>
        <div className="gh-pulls-box">
          <div className="gh-pulls-bar">
            <button type="button" className="gh-pulls-tab on">
              <PrOpenIcon size={11} /> 1 Open
            </button>
            <button type="button" className="gh-pulls-tab">✓ 3 Merged</button>
            <button type="button" className="gh-pulls-tab gh-pulls-sort">
              Sort <TriangleDownIcon size={11} />
            </button>
          </div>
          {prs.map((pr) => (
            <div key={pr.num} className="gh-pulls-row">
              <span className={`gh-pulls-ic ${pr.status}`}>
                {pr.status === "open" ? <PrOpenIcon size={13} /> : <PrMergedIcon size={13} />}
              </span>
              <div className="gh-pulls-meta">
                <div className="gh-pulls-title">
                  <button type="button" className="gh-pr-row-link">{pr.title}</button>
                  <span className={`gh-lbl ${pr.tone}`}>{pr.label}</span>
                </div>
                <div className="gh-pulls-sub">
                  #{pr.num} {pr.status === "open" ? "opened" : "merged"} {pr.time} by{" "}
                  <button type="button" className="gh-inline-link">{pr.author}</button>
                </div>
              </div>
              <button type="button" className="gh-pulls-chk" aria-label={`${pr.comments} comments`}>
                ✓ {pr.comments}
              </button>
            </div>
          ))}
        </div>
      </div>
    </div>
  );
}
