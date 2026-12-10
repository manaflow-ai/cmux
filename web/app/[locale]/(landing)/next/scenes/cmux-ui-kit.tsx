"use client";

import { useId, type ReactNode } from "react";
import {
  ClaudeMark,
  GeminiMark,
  HarnessTabIcon,
  OpenAIMark,
  OpenCodeMark,
} from "../live-demo/brand-marks";
import { PackIcon, TOOLBAR_GLYPH } from "../live-demo/browser-toolbar-icons";
import { Globe, Plus } from "../live-demo/icons";
import { SidebarToggleGlyph } from "../live-demo/interactive-sidebar";

export type SceneProvider = "claude" | "openai" | "gemini" | "opencode";

export type MentionKind = "computer-use" | "browser-use" | "chat";

const KITE_PATH =
  "M-0.46 2.40 A2.16 2.16 0 0 1 2.40 -0.38 L15.54 5.25 A1.08 1.08 0 0 1 15.66 7.17 L10.17 10.41 A0.81 0.81 0 0 0 9.83 10.79 L8.15 14.83 A2.03 2.03 0 0 1 4.39 14.79 Z";

export function ProviderMark({
  provider,
  size = 13,
}: {
  provider: SceneProvider;
  size?: number;
}) {
  const uid = useId();
  if (provider === "openai") return <OpenAIMark size={size} />;
  if (provider === "gemini") return <GeminiMark size={size} idSuffix={uid} />;
  if (provider === "opencode") return <OpenCodeMark size={size - 1} />;
  return <ClaudeMark size={size} />;
}

/** Exact cmux NEXT blue-cyan kite cursor with floating agent pill and click ripple. */
export function CmuxKiteCursor({
  x,
  y,
  z = 0,
  rippleKey = 0,
  pressing = false,
  tag = "cmux",
}: {
  x: number;
  y: number;
  z?: number;
  rippleKey?: number;
  pressing?: boolean;
  tag?: string;
}) {
  const uid = useId();
  return (
    <div
      className={`scn-kite-cursor${pressing ? " is-pressing" : ""}`}
      style={{ transform: `translate3d(${x}px, ${y}px, ${z}px)` }}
      aria-hidden="true"
    >
      {rippleKey > 0 && <span key={rippleKey} className="scn-kite-ripple" />}
      <svg className="scn-kite-svg" width="19" height="19" viewBox="-2 -2 20 20" fill="none">
        <defs>
          <linearGradient
            id={`${uid}-kite`}
            gradientUnits="userSpaceOnUse"
            x1="0"
            y1="0"
            x2="12"
            y2="15"
          >
            <stop offset="0" stopColor="#72e0ff" />
            <stop offset="0.45" stopColor="#2691fc" />
            <stop offset="1" stopColor="#2c58ef" />
          </linearGradient>
        </defs>
        <path
          d={KITE_PATH}
          fill={`url(#${uid}-kite)`}
          stroke="rgba(255, 255, 255, 0.92)"
          strokeWidth="1.25"
          strokeLinejoin="round"
        />
      </svg>
      <span className="scn-kite-tag">{tag}</span>
    </div>
  );
}

/** Pixel-matched cmux NEXT inline @mention pill for Computer Use, Browser Use, or linked chats. */
export function CmuxMentionPill({
  kind,
  label,
  provider = "gemini",
  compact = false,
}: {
  kind: MentionKind;
  label?: string;
  provider?: SceneProvider;
  compact?: boolean;
}) {
  const uid = useId();
  const text =
    label ??
    (kind === "computer-use"
      ? "Computer Use"
      : kind === "browser-use"
        ? "Browser Use"
        : "Linked chat");

  return (
    <span className={`scn-mention${compact ? " is-compact" : ""} is-${kind}`}>
      <span className="scn-mention-ic" aria-hidden="true">
        {kind === "computer-use" ? (
          <svg viewBox="-1.9 -2.2 19 19" width={compact ? 9.5 : 10.5} height={compact ? 9.5 : 10.5}>
            <defs>
              <linearGradient
                id={`${uid}-cu`}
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
            <path d={KITE_PATH} fill={`url(#${uid}-cu)`} />
          </svg>
        ) : kind === "browser-use" ? (
          <Globe size={compact ? 9.5 : 10.5} strokeWidth={1.9} />
        ) : (
          <ProviderMark provider={provider} size={compact ? 9.5 : 10.5} />
        )}
      </span>
      <span>{text}</span>
    </span>
  );
}

export type SidebarItem = {
  id: string;
  title: string;
  status?: "dot" | "spinner";
  glow?: "purple" | "amber";
  pinned?: boolean;
  entering?: boolean;
};

function HouseIcon() {
  return (
    <svg width="13" height="13" viewBox="0 0 16 16" fill="none" aria-hidden="true">
      <path
        d="M1.8 7.5 8 2.2l6.2 5.3"
        stroke="currentColor"
        strokeWidth="1.4"
        strokeLinecap="round"
        strokeLinejoin="round"
      />
      <path
        d="M3.6 6.3v6.5a1.1 1.1 0 0 0 1.1 1.1h1.9v-3.5a.55.55 0 0 1 .55-.55h1.7a.55.55 0 0 1 .55.55v3.5h1.9a1.1 1.1 0 0 0 1.1-1.1V6.3"
        stroke="currentColor"
        strokeWidth="1.4"
        strokeLinecap="round"
        strokeLinejoin="round"
      />
    </svg>
  );
}

/** Focused cmux NEXT sidebar for concentrated feature scenes. */
export function CmuxSidebarStrip({
  items,
  activeId,
  chiefActive = false,
  width = 204,
}: {
  items: readonly SidebarItem[];
  activeId?: string;
  chiefActive?: boolean;
  width?: number;
}) {
  return (
    <aside className="scn-sidebar" style={{ width }} aria-hidden="true">
      <div className="scn-sb-top">
        <span className="scn-lights">
          <i className="r" />
          <i className="y" />
          <i className="g" />
        </span>
        <span className="scn-sb-ctrl">
          <SidebarToggleGlyph />
        </span>
        <span className="scn-sb-plus">
          <Plus size={12} strokeWidth={1.65} />
        </span>
      </div>

      <div className={`scn-sb-chief${chiefActive ? " is-active" : ""}`}>
        <HouseIcon />
        <span>Chief</span>
      </div>

      <div className="scn-sb-rows">
        {items.map((item) => {
          const isSelected = !chiefActive && activeId === item.id;
          return (
            <div
              key={item.id}
              className={`scn-sb-row${isSelected ? " is-active" : ""}${item.glow ? ` glow-${item.glow}` : ""}${item.entering ? " is-entering" : ""}`}
            >
              <span className="scn-sb-label">{item.title}</span>
              {item.status === "dot" && <span className="scn-sb-dot" />}
              {item.status === "spinner" && <span className="scn-sb-spin" />}
            </div>
          );
        })}
      </div>

      <div className="scn-sb-foot">
        <span className="scn-sb-av">L</span>
        <svg width="13" height="13" viewBox="0 0 14 14" fill="none">
          <circle cx="5.8" cy="5.8" r="4.4" stroke="currentColor" strokeWidth="1.35" />
          <path d="M9.4 9.4 12.4 12.4" stroke="currentColor" strokeWidth="1.35" strokeLinecap="round" />
        </svg>
      </div>
    </aside>
  );
}

/** Focused cmux NEXT tab bar shared by chat, browser, and split scenes. */
export function CmuxPaneTabBar({
  title,
  provider,
  kind = "chat",
  spinning = false,
  badge,
  showLights = false,
}: {
  title: string;
  provider?: SceneProvider;
  kind?: "chat" | "browser";
  spinning?: boolean;
  badge?: string;
  showLights?: boolean;
}) {
  return (
    <div className="scn-tabbar" aria-hidden="true">
      {showLights && (
        <span className="scn-lights scn-tabbar-lights">
          <i className="r" />
          <i className="y" />
          <i className="g" />
        </span>
      )}
      <div className="scn-tab is-active">
        <span className="scn-tab-ic">
          {kind === "browser" ? (
            <Globe size={12} strokeWidth={1.8} />
          ) : (
            <HarnessTabIcon provider={provider ?? "claude"} size={12} />
          )}
        </span>
        <span className="scn-tab-title">{title}</span>
        {spinning && <span className="scn-sb-spin" />}
      </div>
      <span className="scn-tab-plus">
        <Plus size={13} strokeWidth={1.6} />
      </span>
      {badge && <span className="scn-pane-badge">{badge}</span>}
    </div>
  );
}

/** Reusable cmux NEXT 2-layer chat composer and model/permission footer. */
export function CmuxComposerFooter({
  provider,
  modelName,
  effort,
  permission = "Bypass permissions",
  draft,
  mention,
  working = false,
  placeholder = "Type / for commands",
}: {
  provider: SceneProvider;
  modelName: string;
  effort: string;
  permission?: string;
  draft?: string;
  mention?: { kind: MentionKind; label?: string; provider?: SceneProvider };
  working?: boolean;
  placeholder?: string;
}) {
  const hasContent = Boolean(draft || mention);
  return (
    <div className="scn-composer-wrap" aria-hidden="true">
      <div className="scn-composer-pill">
        <span className="scn-comp-plus">
          <Plus size={13} strokeWidth={1.55} />
        </span>
        {mention && (
          <CmuxMentionPill
            kind={mention.kind}
            label={mention.label}
            provider={mention.provider}
          />
        )}
        {draft ? (
          <span className="scn-comp-draft">
            {draft}
            <span className="scn-caret" />
          </span>
        ) : mention ? (
          <span className="scn-caret" />
        ) : (
          <span className="scn-comp-placeholder">{placeholder}</span>
        )}
        <span className="scn-comp-right">
          {working ? (
            <span className="scn-stop-btn">
              <span className="scn-stop-sq" />
            </span>
          ) : hasContent ? (
            <span className="scn-send-btn">
              <svg width="11" height="11" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2.1">
                <path d="M8 12.5V3.5M4 7.2 8 3.2l4 4" strokeLinecap="round" strokeLinejoin="round" />
              </svg>
            </span>
          ) : (
            <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.25" strokeLinecap="round" strokeLinejoin="round">
              <rect x="5.7" y="1.9" width="4.6" height="7.6" rx="2.3" />
              <path d="M3.5 7.4a4.5 4.5 0 0 0 9 0M8 11.9v2.2" />
            </svg>
          )}
        </span>
      </div>

      <div className="scn-composer-foot">
        <span className="scn-foot-perm">
          <svg width="11.5" height="11.5" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.35">
            <path d="M8 1.8 13 3.8v4.1c0 3-2.1 5.2-5 6.3-2.9-1.1-5-3.3-5-6.3V3.8l5-2Z" />
          </svg>
          <span>{permission}</span>
        </span>
        <span className="scn-foot-model">
          <span className="scn-ctx-ring" />
          <ProviderMark provider={provider} size={12} />
          <span className="scn-foot-model-name">{modelName}</span>
          <span className="scn-foot-effort">{effort}</span>
        </span>
      </div>
    </div>
  );
}

/** Authentic cmux NEXT Chromium toolbar with optional live agent-control indicator. */
export function CmuxBrowserToolbar({
  url,
  agentLabel,
}: {
  url: string;
  agentLabel?: string;
}) {
  return (
    <div className="scn-browser-bar" aria-hidden="true">
      <div className="scn-browser-nav">
        <span className="scn-bar-ic dim">
          <PackIcon name="back" size={TOOLBAR_GLYPH - 2} />
        </span>
        <span className="scn-bar-ic dim">
          <PackIcon name="forward" size={TOOLBAR_GLYPH - 2} />
        </span>
        <span className="scn-bar-ic">
          <PackIcon name="reload" size={TOOLBAR_GLYPH - 2} />
        </span>
      </div>

      <div className={`scn-omnibar${agentLabel ? " is-agent" : ""}`}>
        <span className="scn-bar-ic">
          <PackIcon name="pageInfo" size={14} />
        </span>
        <span className="scn-omni-url">{url}</span>
        {agentLabel && (
          <span className="scn-omni-agent-tag">
            <span className="scn-omni-agent-dot" />
            <span>{agentLabel}</span>
          </span>
        )}
      </div>

      <div className="scn-browser-trail">
        <span className="scn-bar-ic">
          <PackIcon name="extensions" size={22} />
        </span>
        <span className="scn-profile-badge">L</span>
      </div>
    </div>
  );
}

/** Framed painter's backdrop with concentrated full-bleed cmux window and optional desktop overlay. */
export function CmuxSceneStage({
  wallpaper,
  wallpaperPos = "center 45%",
  glass = false,
  windowClassName,
  overlay,
  children,
}: {
  wallpaper: string;
  wallpaperPos?: string;
  glass?: boolean;
  windowClassName?: string;
  overlay?: ReactNode;
  children: ReactNode;
}) {
  return (
    <div className="scn-stage">
      <div
        className="scn-wallpaper"
        style={{ backgroundImage: `url(${wallpaper})`, backgroundPosition: wallpaperPos }}
        aria-hidden="true"
      />
      <div className={`scn-window${glass ? " is-glass" : ""}${windowClassName ? ` ${windowClassName}` : ""}`}>
        {children}
      </div>
      {overlay}
    </div>
  );
}

/* ---------- Pixel-matched macOS Tahoe 26 Calculator (reusable Computer Use app) ---------- */

type CalcButton = {
  id: string;
  label: string;
  kind: "util" | "num" | "op";
  col: number;
  row: number;
};

const CALC_BUTTONS: readonly CalcButton[] = [
  { id: "bksp", label: "⌫", kind: "util", col: 0, row: 0 },
  { id: "ac", label: "AC", kind: "util", col: 1, row: 0 },
  { id: "pct", label: "%", kind: "util", col: 2, row: 0 },
  { id: "div", label: "÷", kind: "op", col: 3, row: 0 },
  { id: "7", label: "7", kind: "num", col: 0, row: 1 },
  { id: "8", label: "8", kind: "num", col: 1, row: 1 },
  { id: "9", label: "9", kind: "num", col: 2, row: 1 },
  { id: "mul", label: "×", kind: "op", col: 3, row: 1 },
  { id: "4", label: "4", kind: "num", col: 0, row: 2 },
  { id: "5", label: "5", kind: "num", col: 1, row: 2 },
  { id: "6", label: "6", kind: "num", col: 2, row: 2 },
  { id: "sub", label: "−", kind: "op", col: 3, row: 2 },
  { id: "1", label: "1", kind: "num", col: 0, row: 3 },
  { id: "2", label: "2", kind: "num", col: 1, row: 3 },
  { id: "3", label: "3", kind: "num", col: 2, row: 3 },
  { id: "add", label: "+", kind: "op", col: 3, row: 3 },
  { id: "sign", label: "+/−", kind: "num", col: 0, row: 4 },
  { id: "0", label: "0", kind: "num", col: 1, row: 4 },
  { id: "dot", label: ".", kind: "num", col: 2, row: 4 },
  { id: "eq", label: "=", kind: "op", col: 3, row: 4 },
];

export function calcKeyCenter(btnId: string): { x: number; y: number } {
  const b = CALC_BUTTONS.find((k) => k.id === btnId) ?? CALC_BUTTONS[19];
  return { x: b.col * 53 + 23, y: b.row * 53 + 23 };
}

function CalcKeyGlyph({ btn }: { btn: CalcButton }) {
  if (btn.id === "bksp") {
    return (
      <svg width="20" height="15" viewBox="0 0 22 16" fill="none" stroke="currentColor" strokeWidth="1.65" strokeLinecap="round" strokeLinejoin="round">
        <path d="M7.6 2.2h10.2a2.2 2.2 0 0 1 2.2 2.2v7.2a2.2 2.2 0 0 1-2.2 2.2H7.6a2 2 0 0 1-1.5-.7L2.1 8.6a1 1 0 0 1 0-1.2l4-4.5a2 2 0 0 1 1.5-.7Z" />
        <path d="m11 5.6 4.8 4.8M15.8 5.6 11 10.4" />
      </svg>
    );
  }
  if (btn.id === "sign") {
    return (
      <span className="sc-calc-sign">
        <sup className="sc-calc-sign-plus">+</sup>
        <span className="sc-calc-sign-slash">/</span>
        <sub className="sc-calc-sign-minus">−</sub>
      </span>
    );
  }
  if (btn.id === "div") {
    return (
      <svg width="16" height="16" viewBox="0 0 16 16" fill="none">
        <circle cx="8" cy="3.5" r="1.45" fill="currentColor" />
        <rect x="2.2" y="7.1" width="11.6" height="1.8" rx="0.9" fill="currentColor" />
        <circle cx="8" cy="12.5" r="1.45" fill="currentColor" />
      </svg>
    );
  }
  if (btn.id === "mul") {
    return (
      <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.95" strokeLinecap="round">
        <path d="M3.4 3.4 12.6 12.6M12.6 3.4 3.4 12.6" />
      </svg>
    );
  }
  if (btn.id === "sub") {
    return (
      <svg width="15" height="15" viewBox="0 0 16 16" fill="none">
        <rect x="2.2" y="7.1" width="11.6" height="1.8" rx="0.9" fill="currentColor" />
      </svg>
    );
  }
  if (btn.id === "add") {
    return (
      <svg width="15" height="15" viewBox="0 0 16 16" fill="none">
        <rect x="2.2" y="7.1" width="11.6" height="1.8" rx="0.9" fill="currentColor" />
        <rect x="7.1" y="2.2" width="1.8" height="11.6" rx="0.9" fill="currentColor" />
      </svg>
    );
  }
  if (btn.id === "eq") {
    return (
      <svg width="15" height="15" viewBox="0 0 16 16" fill="none">
        <rect x="2.2" y="4.9" width="11.6" height="1.8" rx="0.9" fill="currentColor" />
        <rect x="2.2" y="9.3" width="11.6" height="1.8" rx="0.9" fill="currentColor" />
      </svg>
    );
  }
  if (btn.id === "dot") return <span className="sc-calc-dot">.</span>;
  return <>{btn.label}</>;
}

/** Pixel-matched macOS Tahoe 26 Calculator window driven by Computer Use. */
export function CmuxMacCalculator({
  expr,
  display,
  targetBtnId,
  hovering = false,
  pressing = false,
  litOp,
  rippleKey = 0,
  className,
}: {
  expr: string;
  display: string;
  targetBtnId: string;
  hovering?: boolean;
  pressing?: boolean;
  litOp?: string;
  rippleKey?: number;
  className?: string;
}) {
  const pt = calcKeyCenter(targetBtnId);
  return (
    <div
      className={`sc-calc-win scn-calc-win${className ? ` ${className}` : ""}`}
      aria-label="macOS Calculator controlled by Computer Use"
    >
      <div className="sc-calc-head">
        <span className="sc-calc-lights" aria-hidden="true">
          <i className="r" />
          <i className="y" />
          <i className="d" />
        </span>
        <span className="sc-calc-tool-btn is-mid" aria-hidden="true">
          <svg width="14" height="14" viewBox="0 0 18 18" fill="none" stroke="currentColor" strokeWidth="1.45" strokeLinecap="round" strokeLinejoin="round">
            <rect x="2.2" y="3.4" width="13.6" height="11.2" rx="2.6" />
            <path d="M6.8 3.6v10.8" />
            <path d="M4.2 6.6h1M4.2 9h1M4.2 11.4h1" strokeWidth="1.25" />
          </svg>
        </span>
        <span className="sc-calc-tool-btn is-right" aria-hidden="true">
          <svg width="13" height="14" viewBox="0 0 16 18" fill="none" stroke="currentColor" strokeWidth="1.35" strokeLinecap="round" strokeLinejoin="round">
            <rect x="2.5" y="1.8" width="11" height="14.4" rx="2.2" />
            <rect x="4.5" y="3.7" width="7" height="2.4" rx="0.6" fill="currentColor" stroke="none" />
            <circle cx="5.2" cy="8.7" r="0.85" fill="currentColor" stroke="none" />
            <circle cx="8" cy="8.7" r="0.85" fill="currentColor" stroke="none" />
            <circle cx="10.8" cy="8.7" r="0.85" fill="currentColor" stroke="none" />
            <circle cx="5.2" cy="11.3" r="0.85" fill="currentColor" stroke="none" />
            <circle cx="8" cy="11.3" r="0.85" fill="currentColor" stroke="none" />
            <circle cx="10.8" cy="11.3" r="0.85" fill="currentColor" stroke="none" />
            <circle cx="5.2" cy="13.8" r="0.85" fill="currentColor" stroke="none" />
            <circle cx="8" cy="13.8" r="0.85" fill="currentColor" stroke="none" />
            <circle cx="10.8" cy="13.8" r="0.85" fill="currentColor" stroke="none" />
          </svg>
        </span>
      </div>

      <div className="sc-calc-display">
        <div className="sc-calc-expr">{expr || "\u00a0"}</div>
        <div className="sc-calc-val">{display}</div>
      </div>

      <div className="sc-calc-grid">
        {CALC_BUTTONS.map((btn) => {
          const isTarget = targetBtnId === btn.id;
          const isHovered = isTarget && hovering;
          const isPressed = isTarget && pressing;
          const isLit = litOp === btn.id && !isPressed;
          return (
            <div
              key={btn.id}
              className={`sc-calc-key is-${btn.kind}${isHovered ? " is-hover" : ""}${isPressed ? " is-pressed" : ""}${isLit ? " is-lit" : ""}`}
            >
              <CalcKeyGlyph btn={btn} />
            </div>
          );
        })}
        <CmuxKiteCursor x={pt.x} y={pt.y} rippleKey={rippleKey} pressing={pressing} />
      </div>
    </div>
  );
}
