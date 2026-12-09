"use client";

import { useLayoutEffect, useRef, useState, type ReactNode } from "react";
import { ClaudeMark, GitHubMark, TerminalGlyph, XMark } from "./live-demo/brand-marks";
import { GitHubPrPage } from "./live-demo/browser-pages-github";
import { XHomePage } from "./live-demo/browser-pages-x";
import { ChiefPane, type ChiefItem } from "./live-demo/chief-pane";
import { ComputerUseShowcaseBand } from "./computer-use-showcase";
import {
  ExtensionsPuzzleIcon,
  MoreVerticalIcon,
  NavBackIcon,
  NavForwardIcon,
  NavReloadIcon,
  OmniboxCuIcon,
  OmniboxStarIcon,
  OmniboxTuneIcon,
} from "./live-demo/browser-toolbar-icons";
import {
  ArrowLeft,
  ArrowRight,
  Plus,
  Search,
} from "./live-demo/icons";
import "./feature-showcases.css";

const STAGE_W = 920;
const STAGE_H = 540;

type MiniRow = { label: string; glow?: "purple" | "amber"; dot?: boolean; spin?: boolean };

const BASE_ROWS: MiniRow[] = [
  { label: "Fix rate limiter race" },
  { label: "Idempotent Stripe webhooks", dot: true },
  { label: "Profile slow memberships query", spin: true },
  { label: "Sheet fling velocity" },
  { label: "OpenAPI v2 examples", dot: true },
  { label: "Apple Pay express checkout", glow: "purple" },
  { label: "Fix 1-cent VAT rounding", glow: "purple" },
  { label: "Move PDF invoices to queue", glow: "purple" },
  { label: "Webhook retry backoff", glow: "purple" },
  { label: "pricing-tiers", glow: "purple" },
  { label: "Coupon expiry checks", glow: "purple" },
  { label: "Design Tokens" },
  { label: "eu-west staging", glow: "amber" },
];

function SidebarToggleIcon() {
  return (
    <svg width="13" height="10" viewBox="0 0 15 12" fill="none" aria-hidden="true">
      <rect x="0.8" y="0.8" width="13.4" height="10.4" rx="2.2" stroke="currentColor" strokeWidth="1.25" />
      <path d="M5.4 1v10" stroke="currentColor" strokeWidth="1.25" />
    </svg>
  );
}

function HouseIcon() {
  return (
    <svg width="12.5" height="12.5" viewBox="0 0 16 16" fill="none" className="sc-sb-house-ic" aria-hidden="true">
      <path
        d="M1.8 7.5 8 2.2l6.2 5.3"
        stroke="currentColor"
        strokeWidth="1.45"
        strokeLinecap="round"
        strokeLinejoin="round"
      />
      <path
        d="M3.6 6.3v6.5a1.1 1.1 0 0 0 1.1 1.1h1.9v-3.5a.55.55 0 0 1 .55-.55h1.7a.55.55 0 0 1 .55.55v3.5h1.9a1.1 1.1 0 0 0 1.1-1.1V6.3"
        stroke="currentColor"
        strokeWidth="1.45"
        strokeLinecap="round"
        strokeLinejoin="round"
      />
    </svg>
  );
}

/** Exact cmux NEXT Computer Use blue-cyan kite cursor + floating "cmux" tag pill. */
export function ComputerUseKiteCursor({
  x,
  y,
  rippleKey,
  pressing = false,
}: {
  x: number;
  y: number;
  rippleKey: number;
  pressing?: boolean;
}) {
  return (
    <div
      className={`sc-cu-cursor${pressing ? " is-pressing" : ""}`}
      style={{ transform: `translate3d(${x}px, ${y}px, 0)` }}
      aria-hidden="true"
    >
      {rippleKey > 0 && <span key={rippleKey} className="sc-cu-ripple" />}
      <svg className="sc-cu-kite" viewBox="-1 -1 19 19" width="21" height="21">
        <defs>
          <linearGradient
            id="sc-cu-cursor-grad"
            gradientUnits="userSpaceOnUse"
            x1="0"
            y1="0"
            x2="10.34"
            y2="13.38"
          >
            <stop offset="0" stopColor="#62d8fb" />
            <stop offset="0.45" stopColor="#2691fc" />
            <stop offset="1" stopColor="#3060f6" />
          </linearGradient>
        </defs>
        <path
          d="M-0.46 2.40 A2.16 2.16 0 0 1 2.40 -0.38 L15.54 5.25 A1.08 1.08 0 0 1 15.66 7.17 L10.17 10.41 A0.81 0.81 0 0 0 9.83 10.79 L8.15 14.83 A2.03 2.03 0 0 1 4.39 14.79 Z"
          fill="url(#sc-cu-cursor-grad)"
        />
      </svg>
      <span className="sc-cu-tag">cmux</span>
    </div>
  );
}

/** Crisp macOS menu bar + museum wallpaper + scaled 920x540 cmux NEXT window + frosted Dock. */
export function DesktopStage({
  wallpaper,
  wallpaperPos = "center",
  label,
  monetGlass = false,
  winClassName,
  desktopOverlay,
  children,
}: {
  wallpaper: string;
  wallpaperPos?: string;
  label: string;
  monetGlass?: boolean;
  winClassName?: string;
  desktopOverlay?: ReactNode;
  children: ReactNode;
}) {
  const frameRef = useRef<HTMLDivElement>(null);
  const [scale, setScale] = useState(0.62);

  useLayoutEffect(() => {
    const el = frameRef.current;
    if (!el) return;
    const fit = () => {
      const innerW = el.clientWidth - 48;
      const innerH = el.clientHeight - 62;
      if (innerW > 0 && innerH > 0) {
        setScale(Math.min(innerW / STAGE_W, innerH / STAGE_H));
      }
    };
    fit();
    const ro = new ResizeObserver(fit);
    ro.observe(el);
    return () => ro.disconnect();
  }, []);

  return (
    <div ref={frameRef} className="sc-desktop" role="region" aria-label={label}>
      <div
        className="sc-wallpaper"
        style={{ backgroundImage: `url(${wallpaper})`, backgroundPosition: wallpaperPos }}
        aria-hidden="true"
      />

      <div className="sc-menubar" aria-hidden="true">
        <div className="sc-menubar-l">
          <svg width="7.5" height="9" viewBox="0 0 814 1000" fill="currentColor">
            <path d="M788.1 340.9c-5.8 4.5-108.2 62.2-108.2 190.5 0 148.4 130.3 200.9 134.2 202.2-.6 3.2-20.7 71.9-68.7 141.9-42.8 61.6-87.5 123.1-155.5 123.1s-85.5-39.5-164-39.5c-76.5 0-103.7 40.8-165.9 40.8s-105.6-57.8-155.5-127.4c-58.3-81.6-105.6-208.4-105.6-328.6 0-193 125.6-295.5 249.2-295.5 65.7 0 120.5 43.1 161.7 43.1 39.2 0 100.4-45.8 175.1-45.8 28.3 0 130.3 2.6 197.2 99.2zM554.1 159.4c31.1-36.9 53.1-88.1 53.1-139.3 0-7.1-.6-14.3-1.9-20.1-50.6 1.9-110.8 33.7-147.1 75.8-28.9 32.4-57.2 83.6-57.2 135.4 0 7.8 1.3 15.6 1.9 18.1 3.2.6 8.4 1.3 13.6 1.3 45.4 0 102.5-30.4 137.6-71.2z" />
          </svg>
          <b>cmux</b>
          <span>File</span>
          <span>Edit</span>
          <span>View</span>
          <span>Window</span>
          <span>Help</span>
        </div>
        <div className="sc-menubar-r">
          <svg width="9.5" height="7.5" viewBox="0 0 18 14" fill="currentColor" aria-hidden="true">
            <path d="M9 10.6a1.55 1.55 0 1 0 0 3.1 1.55 1.55 0 0 0 0-3.1Zm-3.6-2.4a5.2 5.2 0 0 1 7.2 0l1.15-1.2a6.9 6.9 0 0 0-9.5 0l1.15 1.2Zm-2.7-2.8a9 9 0 0 1 12.6 0l1.15-1.2a10.7 10.7 0 0 0-14.9 0l1.15 1.2Z" />
          </svg>
          <svg width="13.5" height="7.5" viewBox="0 0 24 13" fill="none" aria-hidden="true">
            <rect x="1" y="1.4" width="19.2" height="10.2" rx="2.7" stroke="currentColor" strokeOpacity="0.62" strokeWidth="1.25" />
            <rect x="2.9" y="3.3" width="13.6" height="6.4" rx="1.2" fill="currentColor" />
            <path d="M21.8 4.6v3.8a1.4 1.4 0 0 0 1.2-1.4V6a1.4 1.4 0 0 0-1.2-1.4Z" fill="currentColor" fillOpacity="0.62" />
          </svg>
          <svg width="8" height="8" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.75" strokeLinecap="round" aria-hidden="true">
            <circle cx="6.8" cy="6.8" r="4.6" />
            <path d="m10.5 10.5 3.6 3.6" />
          </svg>
          <svg width="9.5" height="8.5" viewBox="0 0 18 16" fill="none" aria-hidden="true">
            <rect x="1.2" y="1.4" width="15.6" height="5.4" rx="2.7" stroke="currentColor" strokeWidth="1.35" />
            <circle cx="4.3" cy="4.1" r="1.45" fill="currentColor" />
            <rect x="1.2" y="9.2" width="15.6" height="5.4" rx="2.7" fill="currentColor" />
            <circle cx="13.7" cy="11.9" r="1.6" fill="#1b1e24" />
          </svg>
          <span>Tue Dec 8 &nbsp;5:16 PM</span>
        </div>
      </div>

      <div className="sc-win-slot" inert>
        <div
          className="sc-win-scaler"
          style={{
            width: STAGE_W,
            height: STAGE_H,
            transform: `translate(-50%, -50%) scale(${scale})`,
          }}
        >
          <div
            className={`sc-win${monetGlass ? " is-monet" : ""}${winClassName ? ` ${winClassName}` : ""}`}
          >
            {children}
          </div>
          {desktopOverlay}
        </div>
      </div>

      <div className="sc-dock" aria-hidden="true">
        <div className="sc-dock-item">
          <div className="sc-dock-ic">
            <img src="/next/live/dock-finder.png" alt="" width={24} height={24} loading="lazy" decoding="async" />
          </div>
        </div>
        <div className="sc-dock-item is-active">
          <div className="sc-dock-ic">
            <img src="/next/live/dock-cmux.png" alt="" width={24} height={24} loading="lazy" decoding="async" />
          </div>
        </div>
        <div className="sc-dock-item">
          <div className="sc-dock-ic">
            <img src="/next/live/dock-safari.png" alt="" width={24} height={24} loading="lazy" decoding="async" />
          </div>
        </div>
        <div className="sc-dock-item">
          <div className="sc-dock-ic">
            <img src="/next/live/dock-messages.png" alt="" width={24} height={24} loading="lazy" decoding="async" />
          </div>
        </div>
        <div className="sc-dock-sep" />
        <div className="sc-dock-item">
          <div className="sc-dock-ic">
            <img src="/next/live/dock-trash.png" alt="" width={24} height={24} loading="lazy" decoding="async" />
          </div>
        </div>
      </div>
    </div>
  );
}

/** Pixel-matched miniature cmux NEXT sidebar for the 920x540 showcase stages. */
export function MiniSidebar({
  active,
  rows = BASE_ROWS,
  onSelect,
}: {
  active: string;
  rows?: MiniRow[];
  onSelect?: (label: string) => void;
}) {
  const [readSet, setReadSet] = useState<Record<string, boolean>>({});
  return (
    <div className="sc-sb">
      <div className="sc-sb-top">
        <span className="sc-lights">
          <i className="r" />
          <i className="y" />
          <i className="g" />
        </span>
        <span className="sc-sb-nav" aria-hidden="true">
          <SidebarToggleIcon />
          <ArrowLeft size={10.5} strokeWidth={1.7} />
          <ArrowRight size={10.5} strokeWidth={1.7} className="sc-sb-nav-dim" />
        </span>
        <span className="sc-sb-plus" aria-hidden="true">
          <Plus size={12} strokeWidth={1.7} />
        </span>
      </div>

      <button
        type="button"
        className={`sc-sb-chief${active === "Chief" ? " on" : ""}`}
        onClick={() => onSelect?.("Chief")}
      >
        <HouseIcon />
        <span>Chief</span>
      </button>

      <div className="sc-sb-rows">
        {rows.map((r) => (
          <button
            key={r.label}
            type="button"
            className={`sc-sb-row${r.label === active ? " on" : ""}${r.glow ? ` glow-${r.glow}` : ""}`}
            onClick={() => {
              if (r.dot) setReadSet((prev) => ({ ...prev, [r.label]: true }));
              onSelect?.(r.label);
            }}
          >
            <span>{r.label}</span>
            {r.dot && !readSet[r.label] && <i className="sc-dot" />}
            {r.spin && <i className="sc-spin" />}
          </button>
        ))}
      </div>

      <div className="sc-sb-foot">
        <span className="sc-av">L</span>
        <span className="sc-mag" aria-hidden="true">
          <Search size={12} strokeWidth={1.7} />
        </span>
      </div>
    </div>
  );
}

/** Row 1: Split Showcase matching Radius's crisp framed macOS desktop row. */
function SplitShowcaseBand() {
  const [activeWs, setActiveWs] = useState("Fix rate limiter race");

  return (
    <section className="next-band next-sc-row">
      <div className="next-sc-copy">
        <h3 className="next-sc-h">Split anything.</h3>
        <p className="next-sc-p">
          Put an agent chat next to a terminal, a diff, or a live browser tab. Drag tabs across
          splits or open scrolling columns so panes keep their width.
        </p>
      </div>

      <DesktopStage
        wallpaper="/next/live/bierstadt-storm-rockies.avif"
        wallpaperPos="center 52%"
        label="cmux NEXT split panes"
      >
        <MiniSidebar active={activeWs} onSelect={setActiveWs} />
        <div className="sc-main sc-split-2">
          <div className="sc-pane">
            <div className="sc-tabbar">
              <span className="sc-tab on">
                <ClaudeMark size={11} fill="currentColor" />
                <span>Fix rate limiter race</span>
              </span>
              <span className="sc-plus" aria-hidden="true">
                <Plus size={12} strokeWidth={1.6} />
              </span>
            </div>
            <div className="sc-chat">
              <div className="sc-bubble-u">
                Check why burst requests slip past the sliding window.
              </div>
              <div className="sc-worked">Worked for 4s</div>
              <p className="sc-prose">
                Moved <code>zcount</code> and <code>zadd</code> into a single Redis multi pipeline
                and verified exact quota counts under 200 concurrent requests.
              </p>
              <div className="sc-diff-card">
                <div className="sc-diff-head">
                  <b>Edited 2 files</b>
                  <span className="add">+38</span>
                  <span className="del">-11</span>
                  <span className="sc-review-pill">Review</span>
                </div>
                <div className="sc-diff-row">
                  <span>src/middleware/rate-limit.ts</span>
                  <span className="add">+26</span>
                  <span className="del">-7</span>
                </div>
                <div className="sc-diff-row">
                  <span>tests/rate-limit.test.ts</span>
                  <span className="add">+12</span>
                  <span className="del">-4</span>
                </div>
              </div>
              <div className="sc-composer">
                <div className="sc-comp-pill">
                  <Plus size={12} strokeWidth={1.6} />
                  <span>Type / for commands</span>
                </div>
                <div className="sc-comp-foot">
                  <span>Bypass permissions ⌄</span>
                  <span className="sc-comp-model">
                    <ClaudeMark size={11} />
                    <b>Opus 5.5</b> Medium
                  </span>
                </div>
              </div>
            </div>
          </div>

          <div className="sc-vdiv" />

          <div className="sc-col-stack">
            <div className="sc-pane">
              <div className="sc-tabbar">
                <span className="sc-tab on">
                  <TerminalGlyph size={11} />
                  <span>bun test</span>
                </span>
                <span className="sc-plus" aria-hidden="true">
                  <Plus size={12} strokeWidth={1.6} />
                </span>
              </div>
              <div className="sc-term">
                <div className="t-dim">~/cmux on fix/rate-limit</div>
                <div className="t-cmd">$ bun test tests/rate-limit.test.ts</div>
                <div className="t-blank" />
                <div className="t-ok">✓ enforces exact sliding window under 200 concurrent reqs</div>
                <div className="t-ok">✓ expires stale buckets atomically in Redis pipeline</div>
                <div className="t-ok">✓ returns accurate Retry-After headers</div>
                <div className="t-blank" />
                <div className="t-cyan">42 pass · 0 fail [148ms]</div>
                <div className="t-cursor-line">
                  <span>:</span>
                  <i className="sc-cursor" />
                </div>
              </div>
            </div>
          </div>
        </div>
      </DesktopStage>
    </section>
  );
}

const CHIEF_SHOWCASE_ROWS: MiniRow[] = [
  { label: "Webhook retry backoff", dot: true },
  { label: "Profile slow memberships query", spin: true },
  { label: "Fix rate limiter race" },
  { label: "Idempotent Stripe webhooks", dot: true },
  { label: "Sheet fling velocity" },
  { label: "OpenAPI v2 examples" },
  { label: "Apple Pay express checkout", glow: "purple" },
  { label: "Fix 1-cent VAT rounding", glow: "purple" },
  { label: "Move PDF invoices to queue", glow: "purple" },
  { label: "pricing-tiers", glow: "purple" },
  { label: "Coupon expiry checks", glow: "purple" },
  { label: "Design Tokens" },
  { label: "eu-west staging", glow: "amber" },
];

const CHIEF_SHOWCASE_ITEMS: ChiefItem[] = [
  { id: "sc-t0", kind: "timestamp", label: "Today 5:14 PM" },
  {
    id: "sc-o1",
    kind: "outgoing",
    text: "spin up an agent to audit webhook retries and another to profile the slow memberships query",
    receipt: "Read 5:14 PM",
  },
  {
    id: "sc-i1",
    kind: "incoming",
    avatar: "CH",
    text: "Started Opus 5.5 in ",
    linkText: "Webhook retry backoff",
    linkTargetWs: "greeting",
    afterLink: " and Gemini 4 on the memberships query. I will ping you here as each one finishes.",
  },
  { id: "sc-t1", kind: "timestamp", label: "Today 5:18 PM" },
  {
    id: "sc-i2",
    kind: "incoming",
    avatar: "CH",
    hideAvatar: true,
    noTail: true,
    text: "Webhook retry audit finished with 14/14 checks green. Here is where your active workspaces stand:",
  },
  {
    id: "sc-i3",
    kind: "incoming",
    avatar: "CH",
    table: {
      headers: ["Workspace", "Model", "Status"],
      rows: [
        ["Webhook retry backoff", "Opus 5.5", "PR #419 ready to review"],
        ["Profile slow memberships query", "Gemini 4", "Running EXPLAIN on replica"],
        ["Fix rate limiter race", "Opus 5.5", "14/14 checks green"],
      ],
    },
  },
  {
    id: "sc-i4",
    kind: "incoming",
    avatar: "CM",
    senderLabel: "Webhook retry backoff",
    text: "Added advisory locks and capped exponential backoff. Ready for Lucas to review in ",
    linkText: "Webhook retry backoff",
    linkTargetWs: "greeting",
    afterLink: ".",
  },
];

const NOOP = () => {};

/** Row 2: Chief Showcase displaying multi-agent orchestration, status tables, and subagent updates. */
function ChiefShowcaseBand() {
  return (
    <section className="next-band next-sc-row">
      <div className="next-sc-copy">
        <h3 className="next-sc-h">Delegate to Chief.</h3>
        <p className="next-sc-p">
          Message Chief like a teammate to spin up workspaces, run agents on any model, and report
          back when checks go green or a run needs you.
        </p>
      </div>

      <DesktopStage
        wallpaper="/next/live/monet-cliff-pourville.avif"
        wallpaperPos="center 40%"
        label="cmux NEXT Chief assistant orchestrating agents across workspaces"
      >
        <MiniSidebar active="Chief" rows={CHIEF_SHOWCASE_ROWS} />
        <div className="sc-main cmux-demo sc-chief-embed">
          <ChiefPane
            items={CHIEF_SHOWCASE_ITEMS}
            typing={false}
            draft=""
            onDraftChange={NOOP}
            onSendMessage={NOOP}
            onJumpToWorkspace={NOOP}
            onUserInteract={NOOP}
          />
        </div>
      </DesktopStage>
    </section>
  );
}

/** Row 3: Clean Embedded Chromium Showcase (GitHub PR + X tabs). */
function BrowserShowcaseBand() {
  const [tab, setTab] = useState<"gh" | "x">("gh");

  return (
    <section className="next-band next-sc-row">
      <div className="next-sc-copy">
        <h3 className="next-sc-h">Browse the web</h3>
        <p className="next-sc-p">
          Sign in to GitHub, localhost, or any web app with your Chrome extensions and DevTools open
          next to the code that drives them.
        </p>
      </div>

      <DesktopStage
        wallpaper="/next/live/dahl-cloud-study.avif"
        wallpaperPos="center 45%"
        label="cmux NEXT embedded Chromium browser"
      >
        <MiniSidebar active="Fix rate limiter race" />
        <div className="sc-main">
          <div className="sc-pane">
            <div className="sc-tabbar">
              <button
                type="button"
                className={`sc-tab${tab === "gh" ? " on" : ""}`}
                onClick={() => setTab("gh")}
              >
                <GitHubMark size={11} />
                <span>PR #418 · rate-limit</span>
              </button>
              <button
                type="button"
                className={`sc-tab${tab === "x" ? " on" : ""}`}
                onClick={() => setTab("x")}
              >
                <XMark size={10} />
                <span>Home / X</span>
              </button>
              <span className="sc-plus" aria-hidden="true">
                <Plus size={12} strokeWidth={1.6} />
              </span>
            </div>
            <div className="sc-omnibar">
              <span className="sc-nav-arrows" aria-hidden="true">
                <NavBackIcon size={12.5} className="dim" />
                <NavForwardIcon size={12.5} className="dim" />
                <NavReloadIcon size={12} />
              </span>
              <span className="sc-bar-sep" aria-hidden="true" />
              <span className="sc-url-pill">
                <OmniboxTuneIcon size={12.5} />
                <span className="sc-url">
                  {tab === "gh" ? "github.com/manaflow-ai/cmux/pull/418" : "x.com"}
                </span>
                <span className="sc-url-right" aria-hidden="true">
                  <OmniboxCuIcon size={12.5} />
                  <OmniboxStarIcon size={12.5} />
                </span>
              </span>
              <span className="sc-bar-sep" aria-hidden="true" />
              <span className="sc-ext-badges" aria-hidden="true">
                <ExtensionsPuzzleIcon size={12.5} />
                <i className="sc-prof">D</i>
                <MoreVerticalIcon size={12.5} />
              </span>
            </div>

            <div className="sc-gh-body sc-gh-rich cmux-demo-embed">
              {tab === "gh" ? <GitHubPrPage /> : <XHomePage />}
            </div>
          </div>
        </div>
      </DesktopStage>
    </section>
  );
}

/**
 * Framed macOS Desktop Showcase rows for /next:
 * Centered display banner + 4 pixel-matched macOS desktop stages.
 */
export function FeatureShowcases() {
  return (
    <>
      <div className="next-band next-sc-banner">
        <h2 className="next-sc-banner-h">Everything in one place.</h2>
      </div>
      <SplitShowcaseBand />
      <ChiefShowcaseBand />
      <BrowserShowcaseBand />
      <ComputerUseShowcaseBand />
    </>
  );
}
