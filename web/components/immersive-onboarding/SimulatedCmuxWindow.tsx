"use client";

import React, { forwardRef, useEffect, useImperativeHandle, useMemo, useRef } from "react";
import type { ImmersivePayload } from "./ImmersiveOnboardingUI";
import type { SimWindowState, SimulatedWindowHandle, WorkspaceId } from "./types";
import { DENSITY_BODY_POINTS } from "./textSize";
import { AgentCursor } from "./AgentCursor";
import {
  API_EXPLORER_HTML,
  SPLASH_CMUX_BROWSER_HTML,
  makeWebappPreviewHTML,
} from "./demoHtml";

interface SimulatedCmuxWindowProps {
  state: ImmersivePayload;
  sim: SimWindowState;
  viewport: { w: number; h: number };
  onSelectWorkspace: (ws: WorkspaceId) => void;
  onBrowserInputChange: (val: string) => void;
  onBrowserSubmit: (url: string) => void;
}

function renderInlineCode(text: string): React.ReactNode {
  const parts = text.split(/(`[^`]+`)/g);
  return parts.map((part, idx) =>
    part.startsWith("`") && part.endsWith("`") ? (
      <code key={idx}>{part.slice(1, -1)}</code>
    ) : (
      <React.Fragment key={idx}>{part}</React.Fragment>
    ),
  );
}

const WEBAPP_SUMMARY =
  "Added dark mode tokens to `src/styles/theme.css`, wired the theme switch in `src/components/Header.tsx`, and verified all 18 tests pass. Ready to check contrast in the live browser.";

// Exact 5x4 macOS Tahoe Dark Calculator keypad (`OnboardingCalculatorDemoWindow.swift` lines 293–324)
const TAHOE_CALC_ROWS: Array<
  Array<{ id: string; label?: string; icon?: "back" | "pm"; kind: "function" | "digit" | "op" }>
> = [
  [
    { id: "back", icon: "back", kind: "function" },
    { id: "C", label: "C", kind: "function" },
    { id: "%", label: "%", kind: "function" },
    { id: "÷", label: "÷", kind: "op" },
  ],
  [
    { id: "7", label: "7", kind: "digit" },
    { id: "8", label: "8", kind: "digit" },
    { id: "9", label: "9", kind: "digit" },
    { id: "×", label: "×", kind: "op" },
  ],
  [
    { id: "4", label: "4", kind: "digit" },
    { id: "5", label: "5", kind: "digit" },
    { id: "6", label: "6", kind: "digit" },
    { id: "−", label: "−", kind: "op" },
  ],
  [
    { id: "1", label: "1", kind: "digit" },
    { id: "2", label: "2", kind: "digit" },
    { id: "3", label: "3", kind: "digit" },
    { id: "+", label: "+", kind: "op" },
  ],
  [
    { id: "±", icon: "pm", kind: "digit" },
    { id: "0", label: "0", kind: "digit" },
    { id: ".", label: ".", kind: "digit" },
    { id: "=", label: "=", kind: "op" },
  ],
];

// Exact key coordinates inside the 254x436 Calculator card (`gridTop: 132, sidePad: 11, diameter: 52, gap: 8`)
const CALC_KEY_LOCAL_CENTER: Record<string, { x: number; y: number }> = {};
TAHOE_CALC_ROWS.forEach((row, r) => {
  row.forEach((key, c) => {
    CALC_KEY_LOCAL_CENTER[key.id] = {
      x: 11 + c * 60 + 26,
      y: 132 + r * 60 + 26,
    };
  });
});

export const SimulatedCmuxWindow = forwardRef<SimulatedWindowHandle, SimulatedCmuxWindowProps>(
  function SimulatedCmuxWindow(
    { state, sim, viewport, onSelectWorkspace, onBrowserInputChange, onBrowserSubmit },
    ref,
  ) {
    const windowRef = useRef<HTMLDivElement | null>(null);
    const webappIframeRef = useRef<HTMLIFrameElement | null>(null);
    const calcRef = useRef<HTMLDivElement | null>(null);
    const browserInputRef = useRef<HTMLInputElement | null>(null);

    const webappLightHtml = useMemo(() => makeWebappPreviewHTML(false), []);

    useImperativeHandle(
      ref,
      () => ({
        getWebappFrameRect() {
          const winEl = windowRef.current;
          const iframeEl = webappIframeRef.current;
          if (!winEl || !iframeEl) return null;
          const wr = winEl.getBoundingClientRect();
          const ir = iframeEl.getBoundingClientRect();
          const scaleX = wr.width / Math.max(1, winEl.offsetWidth);
          const scaleY = wr.height / Math.max(1, winEl.offsetHeight);
          return {
            x: (ir.left - wr.left) / Math.max(0.1, scaleX),
            y: (ir.top - wr.top) / Math.max(0.1, scaleY),
            width: ir.width / Math.max(0.1, scaleX),
            height: ir.height / Math.max(0.1, scaleY),
          };
        },
        getWebappElementPoint(elementId: string) {
          const winEl = windowRef.current;
          const iframeEl = webappIframeRef.current;
          if (!winEl || !iframeEl) return null;
          const cw = iframeEl.contentWindow as
            | (Window & { __cuGetCenter?: (id: string) => { x: number; y: number } | null })
            | null;
          const pt = cw?.__cuGetCenter?.(elementId);
          if (!pt) return null;
          const wr = winEl.getBoundingClientRect();
          const ir = iframeEl.getBoundingClientRect();
          const scaleX = wr.width / Math.max(1, winEl.offsetWidth);
          const scaleY = wr.height / Math.max(1, winEl.offsetHeight);
          return {
            x: (ir.left - wr.left) / Math.max(0.1, scaleX) + pt.x,
            y: (ir.top - wr.top) / Math.max(0.1, scaleY) + pt.y,
          };
        },
        runWebappHook(hook: string, ...args: unknown[]) {
          const cw = webappIframeRef.current?.contentWindow as Record<string, unknown> | null;
          const fn = cw?.[hook];
          if (typeof fn === "function") {
            (fn as (...a: unknown[]) => void)(...args);
          }
        },
        getCalcKeyPoint(keyId: string) {
          const winEl = windowRef.current;
          const local = CALC_KEY_LOCAL_CENTER[keyId];
          if (!winEl || !local) return null;
          const calcEl = calcRef.current;
          if (calcEl) {
            const wr = winEl.getBoundingClientRect();
            const cr = calcEl.getBoundingClientRect();
            const scaleX = wr.width / Math.max(1, winEl.offsetWidth);
            const scaleY = wr.height / Math.max(1, winEl.offsetHeight);
            return {
              x: (cr.left - wr.left) / Math.max(0.1, scaleX) + local.x,
              y: (cr.top - wr.top) / Math.max(0.1, scaleY) + local.y,
            };
          }
          // Fallback exact math matching OnboardingCalculatorDemoController (`appRect.width * 0.69`)
          const cardX = Math.round(winEl.offsetWidth * 0.69 - 254 * 0.5);
          const cardY = Math.round(winEl.offsetHeight * 0.5 - 436 * 0.5 + 4);
          return { x: cardX + local.x, y: cardY + local.y };
        },
      }),
      [],
    );

    useEffect(() => {
      if (
        state.stageIndex === 1 &&
        state.beat === 2 &&
        state.nextRequiredShortcutID === "visitWebsite"
      ) {
        const id = window.setTimeout(() => {
          browserInputRef.current?.focus();
          browserInputRef.current?.select();
        }, 90);
        return () => window.clearTimeout(id);
      }
    }, [state.stageIndex, state.beat, state.nextRequiredShortcutID]);

    if (!sim.visible) return null;

    const show = state.showcaseRect;
    const splash = state.splashWindowRect ?? show;
    const isAtSplashRect = state.stageIndex === 0 && !state.isExpandingFromSplash;

    const optScale = splash.width / Math.max(1, show.width);
    const targetScale = isAtSplashRect ? optScale : 1;

    const splashCx = splash.x + splash.width * 0.5;
    const splashCy = splash.y + splash.height * 0.5;
    const showCx = show.x + show.width * 0.5;
    const showCy = show.y + show.height * 0.5;

    const tx = isAtSplashRect ? splashCx - showCx : 0;
    const ty = isAtSplashRect ? splashCy - showCy : 0;

    const baseBody = DENSITY_BODY_POINTS[state.density] ?? 14;
    const fontPts = state.textSize ?? baseBody;
    const densityScale =
      state.density === "compact" ? 0.92 : state.density === "comfortable" ? 1.08 : 1;

    const selectedBg = state.backgrounds.find((b) => b.id && b.id === state.background);
    const showWallpaperTint = state.stageIndex === 5 && Boolean(selectedBg?.preview);

    const sidebarW = state.splashSidebarWidth || 240;
    const avatarInitial =
      (state.memberName || "L").trim().slice(0, 1).toUpperCase() || "L";

    const isSplashMode = state.stageIndex === 0;
    const isBeat1 = state.stageIndex === 1 && state.beat === 1;
    const isBeat2 = state.stageIndex === 1 && state.beat === 2;
    const isBeat3 = state.stageIndex === 1 && state.beat === 3;
    const isBeat4 = state.stageIndex === 1 && state.beat === 4;
    const isMakeYours = state.stageIndex === 5;

    const showThreePaneSplash = isSplashMode;
    const showThreePaneApi = sim.activeWorkspace === "checkout-api";
    const showRightSplit =
      showThreePaneSplash ||
      showThreePaneApi ||
      (isBeat2 && sim.splitRightOpen) ||
      isBeat3 ||
      (isBeat4 && sim.activeWorkspace === "webapp");
    const showBottomRightSplit =
      showThreePaneSplash ||
      showThreePaneApi ||
      (isBeat2 && sim.splitDownOpen) ||
      (isBeat3 && sim.splitDownOpen) ||
      (isBeat4 && sim.activeWorkspace === "webapp" && sim.splitDownOpen);

    // Exact macOS Tahoe Calculator anchor (`appRect.width * 0.69 - cardWidth/2`)
    const calcLeft = Math.max(sidebarW + 16, Math.round(show.width * 0.69 - 254 * 0.5));
    const calcTop = Math.max(16, Math.round(show.height * 0.5 - 436 * 0.5 + 4));

    return (
      <div
        ref={windowRef}
        className="sim-window-stage"
        style={{
          left: `${show.x}px`,
          top: `${show.y}px`,
          width: `${show.width}px`,
          height: `${show.height}px`,
          transform: `translate3d(${tx.toFixed(2)}px, ${ty.toFixed(2)}px, 0) scale(${targetScale.toFixed(5)})`,
          transition:
            state.isExpandingFromSplash || state.stageIndex === 1
              ? "transform 440ms cubic-bezier(0.22, 1, 0.36, 1), opacity 260ms ease"
              : "opacity 260ms ease",
          fontSize: `${fontPts}px`,
          ["--sim-density" as string]: String(densityScale),
        }}
        data-stage={state.stage}
        data-beat={state.beat}
      >
        {showWallpaperTint && selectedBg?.preview && (
          <div
            className="sim-win-wallpaper"
            style={{ backgroundImage: `url(${selectedBg.preview})` }}
            aria-hidden="true"
          />
        )}

        {/* Exact 0.0px Sidebar matching SplashBezelBounceStage DEFAULT_SIDEBAR_METRICS */}
        <aside className="sim-sidebar" style={{ width: `${sidebarW}px` }}>
          {/* Traffic lights pinned at exact SplashBezelBounceStage coordinates (14.8, 14.8, size 13.5, gap 9.1) */}
          <div className="sim-traffic-lights" aria-hidden="true">
            <span className="sim-dot sim-dot--close" />
            <span className="sim-dot sim-dot--min" />
            <span className="sim-dot sim-dot--max" />
          </div>

          {/* Exact Toolbar Icons: sidebar toggle (98), back (129), forward (158), plus (218) at y=20.5 */}
          <span className="sim-sb-icon-abs" style={{ left: 98, top: 20.5 }} aria-hidden="true">
            <svg width="18" height="18" viewBox="0 0 18 18" fill="none">
              <rect x="2.2" y="3.2" width="13.6" height="11.6" rx="2.4" stroke="currentColor" strokeWidth="1.25" />
              <path d="M6.4 3.2v11.6" stroke="currentColor" strokeWidth="1.25" />
            </svg>
          </span>
          <span className="sim-sb-icon-abs is-dim" style={{ left: 129, top: 20.5 }} aria-hidden="true">
            <svg width="16" height="16" viewBox="0 0 16 16" fill="none">
              <path d="M9.8 3.6 5.4 8l4.4 4.4" stroke="currentColor" strokeWidth="1.35" strokeLinecap="round" strokeLinejoin="round" />
            </svg>
          </span>
          <span className="sim-sb-icon-abs is-dim" style={{ left: 158, top: 20.5 }} aria-hidden="true">
            <svg width="16" height="16" viewBox="0 0 16 16" fill="none">
              <path d="M6.2 3.6 10.6 8l-4.4 4.4" stroke="currentColor" strokeWidth="1.35" strokeLinecap="round" strokeLinejoin="round" />
            </svg>
          </span>
          <span className="sim-sb-icon-abs" style={{ left: 218, top: 20.5 }} aria-hidden="true">
            <svg width="18" height="18" viewBox="0 0 18 18" fill="none">
              <path d="M9 3.8v10.4M3.8 9h10.4" stroke="currentColor" strokeWidth="1.35" strokeLinecap="round" />
            </svg>
          </span>

          {/* Chief row at exact top: 44, left: 8, width: 224, height: 30 with monochrome home icon */}
          <button
            type="button"
            className={`sim-ws-row-abs sim-ws-row--chief ${sim.activeWorkspace === "chief" ? "is-selected" : ""}`}
            style={{ top: 44, left: 8, width: 224, height: 30 }}
            onClick={() => onSelectWorkspace("chief")}
          >
            <svg className="sim-home-icon" width="15" height="15" viewBox="0 0 16 16" fill="none" aria-hidden="true">
              <path
                d="M2.6 7.4 8 2.8l5.4 4.6v5.2a1 1 0 0 1-1 1H9.7V9.8H6.3v3.8H3.6a1 1 0 0 1-1-1V7.4Z"
                stroke="currentColor"
                strokeWidth="1.25"
                strokeLinejoin="round"
              />
            </svg>
            <span className="sim-ws-label">Chief</span>
          </button>

          {/* Workspaces at exact top: 77, height: 30, stride: 32, left: 8, width: 224 */}
          {(
            [
              { id: "webapp", label: "webapp" },
              { id: "checkout-api", label: "checkout-api" },
              { id: "docs-site", label: "docs-site" },
            ] as const
          ).map((ws, idx) => {
            const selected = sim.activeWorkspace === ws.id;
            const notifyCheckout = ws.id === "checkout-api" && sim.checkoutNotified && !selected;
            return (
              <button
                key={ws.id}
                type="button"
                className={`sim-ws-row-abs sim-ws-row ${selected ? "is-selected" : ""} ${
                  notifyCheckout ? "is-notified" : ""
                }`}
                style={{ top: 77 + idx * 32, left: 8, width: 224, height: 30 }}
                data-shake-id={notifyCheckout ? sim.checkoutRingShakeId : 0}
                onClick={() => onSelectWorkspace(ws.id)}
              >
                <span className="sim-ws-label">{ws.label}</span>
                {notifyCheckout && (
                  <span className="sim-ws-notif-badge" aria-label="1 unread notification">
                    <span className="sim-ws-notif-dot" />1
                  </span>
                )}
                {ws.id === "webapp" &&
                  isBeat1 &&
                  sim.beat1Phase !== "done" &&
                  sim.beat1Phase !== "idle" && <span className="sim-ws-spinner" aria-hidden="true" />}
              </button>
            );
          })}

          {/* Exact bottom avatar (x=24, bottom=20, d=18) & search (x=218, bottom=20, 17px) */}
          <span className="sim-avatar-abs" style={{ left: 24, bottom: 20 }}>
            {avatarInitial}
          </span>
          <span className="sim-sb-icon-abs" style={{ left: 218, bottom: 20, top: "auto" }} aria-hidden="true">
            <svg width="17" height="17" viewBox="0 0 18 18" fill="none">
              <circle cx="8" cy="8" r="5" stroke="currentColor" strokeWidth="1.35" />
              <path d="m11.9 11.9 3.3 3.3" stroke="currentColor" strokeWidth="1.35" strokeLinecap="round" />
            </svg>
          </span>
        </aside>

        {/* Main workspace panes area */}
        <div className="sim-main">
          {isMakeYours ? (
            <MakeYoursPane
              workStyle={state.workStyle}
              density={state.density}
              fontPts={fontPts}
              hasWallpaper={showWallpaperTint}
            />
          ) : (
            <div className={`sim-panes ${showRightSplit ? "has-right" : ""}`}>
              {/* Left Primary Pane: Agent Chat / New Tab */}
              <section className="sim-pane sim-pane--left">
                <div className="sim-tabbar">
                  <div className="sim-tab is-active">
                    <TabAgentIcon />
                    <span className="sim-tab-title">
                      {sim.activeWorkspace === "checkout-api"
                        ? "Agent"
                        : isBeat1 && (sim.beat1Phase === "new-tab" || sim.beat1Phase === "typing")
                          ? "New Tab"
                          : "Agent"}
                    </span>
                  </div>
                  <span className="sim-tab-plus" aria-hidden="true">+</span>
                  <div className="sim-tabbar-right" aria-hidden="true">
                    <span className="sim-pane-action">⊞</span>
                    <span className="sim-pane-action">±</span>
                    <span className="sim-pane-action">&gt;_</span>
                    <span className="sim-pane-action">🌐</span>
                  </div>
                </div>

                <div className="sim-pane-body">
                  {sim.activeWorkspace === "checkout-api" ? (
                    <CheckoutApiChatView />
                  ) : isSplashMode ? (
                    <SplashSettledChatView />
                  ) : isBeat1 && (sim.beat1Phase === "new-tab" || sim.beat1Phase === "typing") ? (
                    <NewTabComposerView
                      text={sim.beat1ComposerText}
                      typing={sim.beat1Phase === "typing"}
                    />
                  ) : (
                    <WebappAgentChatView
                      isBeat1={isBeat1}
                      beat1Phase={sim.beat1Phase}
                      beat1StreamProgress={sim.beat1StreamProgress}
                      isBeat3={isBeat3}
                      sim={sim}
                    />
                  )}
                </div>
              </section>

              {/* Right Split Column */}
              {showRightSplit && (
                <div className={`sim-right-col ${showBottomRightSplit ? "has-bottom" : ""}`}>
                  {/* Top-Right Pane: Real Lucas HTML Browser */}
                  <section className="sim-pane sim-pane--right-top">
                    <div className="sim-tabbar">
                      <div className="sim-tab is-active">
                        <span className="sim-tab-glyph">
                          {showThreePaneSplash || showThreePaneApi || sim.browserOpen || isBeat3 || isBeat4
                            ? "🌐"
                            : "+"}
                        </span>
                        <span className="sim-tab-title">
                          {showThreePaneApi
                            ? "localhost:8080"
                            : showThreePaneSplash
                              ? "cmux.com"
                              : isBeat3
                                ? "localhost:5173"
                                : sim.browserOpen
                                  ? sim.browserVisited
                                    ? sim.browserUrl.replace(/^https?:\/\//, "")
                                    : "New Tab"
                                  : "New Tab"}
                        </span>
                      </div>
                      <span className="sim-tab-plus" aria-hidden="true">+</span>
                    </div>

                    {showThreePaneApi ? (
                      <div className="sim-browser">
                        <div className="sim-urlbar">
                          <span className="sim-nav-arrows">‹ › ↻</span>
                          <div className="sim-url-pill">localhost:8080/v1/checkout</div>
                        </div>
                        <iframe
                          title="checkout-api explorer"
                          srcDoc={API_EXPLORER_HTML}
                          className="sim-iframe"
                          sandbox="allow-scripts"
                        />
                      </div>
                    ) : showThreePaneSplash ? (
                      <div className="sim-browser">
                        <div className="sim-urlbar">
                          <span className="sim-nav-arrows">‹ › ↻</span>
                          <div className="sim-url-pill">cmux.com</div>
                        </div>
                        <iframe
                          title="cmux.com preview"
                          srcDoc={SPLASH_CMUX_BROWSER_HTML}
                          className="sim-iframe"
                        />
                      </div>
                    ) : isBeat3 ? (
                      <div className="sim-browser">
                        <div className="sim-urlbar">
                          <span className="sim-nav-arrows">‹ › ↻</span>
                          <div className="sim-url-pill">localhost:5173</div>
                        </div>
                        <iframe
                          ref={webappIframeRef}
                          title="localhost:5173 webapp theme"
                          srcDoc={webappLightHtml}
                          className="sim-iframe"
                          sandbox="allow-scripts allow-same-origin"
                        />
                      </div>
                    ) : sim.browserOpen ? (
                      <InteractiveBrowserPane
                        inputRef={browserInputRef}
                        inputVal={sim.browserInput}
                        visited={sim.browserVisited}
                        url={sim.browserUrl}
                        activePrompt={isBeat2 && state.nextRequiredShortcutID === "visitWebsite"}
                        onChange={onBrowserInputChange}
                        onSubmit={onBrowserSubmit}
                      />
                    ) : (
                      <div className="sim-empty-split">
                        <div className="sim-empty-split-card">
                          <span className="sim-empty-split-title">New Pane</span>
                          <span className="sim-empty-split-hint">
                            Press <kbd>⇧⌘L</kbd> to open Browser
                          </span>
                        </div>
                      </div>
                    )}
                  </section>

                  {/* Bottom-Right Pane: Exact Ghostty Terminal */}
                  {showBottomRightSplit && (
                    <section className="sim-pane sim-pane--right-bottom">
                      <div className="sim-tabbar">
                        <div className="sim-tab is-active">
                          <span className="sim-tab-glyph sim-mono">&gt;_</span>
                          <span className="sim-tab-title">
                            {showThreePaneApi
                              ? "~/checkout-api"
                              : showThreePaneSplash || sim.terminalOpen || isBeat3 || isBeat4
                                ? "~/webapp"
                                : "New Pane"}
                          </span>
                        </div>
                        <span className="sim-tab-plus" aria-hidden="true">+</span>
                      </div>
                      {showThreePaneApi ? (
                        <ApiTerminalView />
                      ) : showThreePaneSplash || isBeat3 || isBeat4 ? (
                        <WebappTerminalView />
                      ) : sim.terminalOpen ? (
                        <WelcomeTerminalView />
                      ) : (
                        <div className="sim-empty-split">
                          <div className="sim-empty-split-card">
                            <span className="sim-empty-split-title">Split Ready</span>
                            <span className="sim-empty-split-hint">
                              Press <kbd>⌃`</kbd> to open Terminal
                            </span>
                          </div>
                        </div>
                      )}
                    </section>
                  )}
                </div>
              )}
            </div>
          )}
        </div>

        {/* Exact Pixel-Faithful macOS Tahoe Dark Calculator (254x436, r=28, #1c1d1f) */}
        {sim.calc.visible && (
          <div
            ref={calcRef}
            className="tahoe-calc"
            style={{ left: `${calcLeft}px`, top: `${calcTop}px` }}
            role="region"
            aria-label="Calculator"
          >
            {/* Traffic lights (red, yellow, disabled grey) at x=17, y=23, gap=20 */}
            <div className="tahoe-calc-dots" aria-hidden="true">
              <span className="tahoe-calc-dot tahoe-calc-dot--r" />
              <span className="tahoe-calc-dot tahoe-calc-dot--y" />
              <span className="tahoe-calc-dot tahoe-calc-dot--off" />
            </div>
            {/* Two 34px circular glass header buttons at x=112 and x=206, y=12 */}
            <div className="tahoe-calc-hbtn" style={{ left: 112, top: 12 }} aria-hidden="true">
              <svg width="15" height="15" viewBox="0 0 18 18" fill="none">
                <rect x="2.2" y="3.2" width="13.6" height="11.6" rx="2.2" stroke="currentColor" strokeWidth="1.35" />
                <path d="M6.4 3.2v11.6" stroke="currentColor" strokeWidth="1.35" />
              </svg>
            </div>
            <div className="tahoe-calc-hbtn" style={{ left: 206, top: 12 }} aria-hidden="true">
              <svg width="14" height="14" viewBox="0 0 16 16" fill="none">
                <rect x="3" y="1.8" width="10" height="12.4" rx="2" stroke="currentColor" strokeWidth="1.35" />
                <rect x="5" y="3.8" width="6" height="2.4" rx="0.6" fill="currentColor" />
                <circle cx="5.8" cy="8.8" r="0.8" fill="currentColor" />
                <circle cx="8" cy="8.8" r="0.8" fill="currentColor" />
                <circle cx="10.2" cy="8.8" r="0.8" fill="currentColor" />
                <circle cx="5.8" cy="11.4" r="0.8" fill="currentColor" />
                <circle cx="8" cy="11.4" r="0.8" fill="currentColor" />
                <circle cx="10.2" cy="11.4" r="0.8" fill="currentColor" />
              </svg>
            </div>

            {/* LCD Readout */}
            <div className="tahoe-calc-expr">{sim.calc.expression || "\u00A0"}</div>
            <div className="tahoe-calc-display">{sim.calc.display}</div>

            {/* Exact 5x4 circular 52px keypad at gridTop: 132, sidePad: 11, gap: 8 */}
            <div className="tahoe-calc-grid">
              {TAHOE_CALC_ROWS.flat().map((key) => {
                const isActive =
                  sim.calc.pressedKey === key.id ||
                  (key.kind === "op" && sim.calc.activeOp === key.id);
                return (
                  <div
                    key={key.id}
                    className={`tahoe-calc-key tahoe-calc-key--${key.kind} ${
                      isActive ? "is-active" : ""
                    }`}
                  >
                    {key.icon === "back" ? (
                      <svg width="20" height="16" viewBox="0 0 22 16" fill="none">
                        <path
                          d="M7.6 1.6h11a2 2 0 0 1 2 2v8.8a2 2 0 0 1-2 2h-11l-5.4-5.4a1.4 1.4 0 0 1 0-2l5.4-5.4Z"
                          stroke="currentColor"
                          strokeWidth="1.5"
                          strokeLinejoin="round"
                        />
                        <path
                          d="m11.4 5.4 5.2 5.2m0-5.2-5.2 5.2"
                          stroke="currentColor"
                          strokeWidth="1.5"
                          strokeLinecap="round"
                        />
                      </svg>
                    ) : key.icon === "pm" ? (
                      <span className="tahoe-pm">⁺⁄₋</span>
                    ) : (
                      key.label
                    )}
                  </div>
                );
              })}
            </div>
          </div>
        )}

        {/* Exact Brand-Gradient cmux Agent Cursor (`AgentCursorLayer` / `CalculatorCursorOverlayView`) */}
        <AgentCursor target={sim.cursor} />

        {/* Beat 4 Notification Toast */}
        {isBeat4 && sim.checkoutNotified && sim.activeWorkspace !== "checkout-api" && (
          <button
            type="button"
            className="sim-notif-toast"
            onClick={() => onSelectWorkspace("checkout-api")}
          >
            <span className="sim-notif-toast-dot" />
            <span className="sim-notif-toast-body">
              <strong>checkout-api finished</strong>
              <span>Tax rounding fixed · 14 tests passed &amp; server up on :8080</span>
            </span>
            <kbd className="sim-notif-toast-kbd">⇧⌘U</kbd>
          </button>
        )}

        {/* In-window Shortcut HUD */}
        {sim.shortcutHud && (
          <div key={sim.shortcutHud.id} className="sim-shortcut-hud" aria-hidden="true">
            <span className="sim-shortcut-hud-keys">{sim.shortcutHud.keys}</span>
            <span className="sim-shortcut-hud-sep" />
            <span className="sim-shortcut-hud-label">{sim.shortcutHud.label}</span>
          </div>
        )}

        <span className="sr-only" data-vw={viewport.w} data-vh={viewport.h} />
      </div>
    );
  },
);

/* ── Native-Faithful cmux Agent Pane Sub-Views (matching hero-dark.webp & real-workflow-agents.png) ── */

function TabAgentIcon() {
  return (
    <svg width="13" height="13" viewBox="0 0 16 16" fill="none" className="sim-tab-svg" aria-hidden="true">
      <path
        d="M3 3.5h10a1.2 1.2 0 0 1 1.2 1.2v6.2a1.2 1.2 0 0 1-1.2 1.2H6.4L3.5 14v-1.9H3a1.2 1.2 0 0 1-1.2-1.2V4.7A1.2 1.2 0 0 1 3 3.5Z"
        stroke="currentColor"
        strokeWidth="1.25"
        strokeLinejoin="round"
      />
      <circle cx="6.2" cy="7.8" r="0.8" fill="currentColor" />
      <circle cx="9.8" cy="7.8" r="0.8" fill="currentColor" />
    </svg>
  );
}

function ClaudeSparkGlyph() {
  return (
    <svg width="13" height="13" viewBox="0 0 16 16" fill="none" aria-hidden="true">
      <path
        d="M8 2v12M2 8h12M3.8 3.8l8.4 8.4M12.2 3.8l-8.4 8.4"
        stroke="#D97757"
        strokeWidth="1.5"
        strokeLinecap="round"
      />
    </svg>
  );
}

function NewTabComposerView({ text, typing }: { text: string; typing: boolean }) {
  return (
    <div className="sim-newtab">
      <div className="sim-newtab-inner">
        <div className="sim-newtab-meta-row">
          <span className="sim-newtab-meta-chip">
            <svg width="13" height="13" viewBox="0 0 16 16" fill="none">
              <path d="M2 4.5a1 1 0 0 1 1-1h3.2l1.2 1.4H13a1 1 0 0 1 1 1v6a1 1 0 0 1-1 1H3a1 1 0 0 1-1-1v-7.4Z" stroke="currentColor" strokeWidth="1.2" />
            </svg>
            webapp <span className="sim-chev-down">⌄</span>
          </span>
          <span className="sim-newtab-meta-chip">
            <svg width="13" height="13" viewBox="0 0 16 16" fill="none">
              <rect x="2.5" y="3.5" width="11" height="7.5" rx="1.2" stroke="currentColor" strokeWidth="1.2" />
              <path d="M1.5 12.5h13" stroke="currentColor" strokeWidth="1.2" strokeLinecap="round" />
            </svg>
            This Mac <span className="sim-chev-down">⌄</span>
          </span>
        </div>

        <div className={`sim-composer-box ${typing ? "is-focused" : ""}`}>
          <div className="sim-composer-text">
            {text ? (
              <>
                {text}
                {typing && <span className="sim-caret" />}
              </>
            ) : (
              <span className="sim-composer-placeholder">Type a question, command, or URL</span>
            )}
          </div>
          <div className="sim-composer-footer">
            <div className="sim-composer-left">
              <span className="sim-composer-icon">+</span>
              <span className="sim-composer-perm">
                ⛨ Bypass permissions <span className="sim-chev-down">⌄</span>
              </span>
            </div>
            <div className="sim-composer-right">
              <span className="sim-composer-model">
                <ClaudeSparkGlyph />
                <strong>Opus 4.6</strong> <span>Medium</span>
              </span>
              <span className="sim-composer-mic">🎙</span>
              <span className={`sim-composer-send ${text ? "is-ready" : ""}`}>↑</span>
            </div>
          </div>
        </div>
      </div>
    </div>
  );
}

function EditedFilesCard({
  files,
}: {
  files: Array<{ name: string; add: number; del: number }>;
}) {
  const totalAdd = files.reduce((s, f) => s + f.add, 0);
  const totalDel = files.reduce((s, f) => s + f.del, 0);
  return (
    <div className="sim-edited-card">
      <div className="sim-edited-head">
        <span className="sim-edited-title">
          <span className="sim-edited-pm">±</span> Edited {files.length} files{" "}
          <span className="sim-stat-add">+{totalAdd}</span>{" "}
          <span className="sim-stat-del">-{totalDel}</span>
        </span>
        <span className="sim-view-changes">View changes</span>
      </div>
      <div className="sim-edited-rows">
        {files.map((f) => (
          <div key={f.name} className="sim-edited-row">
            <code>{f.name}</code>
            <span className="sim-edited-stats">
              <span className="sim-stat-add">+{f.add}</span>
              <span className="sim-stat-del">-{f.del}</span>
            </span>
          </div>
        ))}
      </div>
    </div>
  );
}

function ChatBottomComposer({
  mentionOpen,
  mentionTag,
  liveText,
  placeholder = "Review the latest changes",
}: {
  mentionOpen?: "browser" | "computer" | null;
  mentionTag?: "Browser Use" | "Computer Use" | null;
  liveText?: string;
  placeholder?: string;
}) {
  return (
    <div className="sim-chat-composer-wrap">
      {mentionOpen && (
        <div className="sim-mention-menu" role="listbox">
          <div className={`sim-mention-item ${mentionOpen === "browser" ? "is-highlighted" : ""}`}>
            <img src="/onboarding/assets/browserUseTile.png" alt="" />
            <div>
              <strong>Browser Use</strong>
              <span>Inspect &amp; click inside built-in browser tabs</span>
            </div>
          </div>
          <div className={`sim-mention-item ${mentionOpen === "computer" ? "is-highlighted" : ""}`}>
            <img src="/onboarding/assets/computerUseTile.png" alt="" />
            <div>
              <strong>Computer Use</strong>
              <span>Drive any native macOS app in the background</span>
            </div>
          </div>
        </div>
      )}
      <div className="sim-chat-composer-bar">
        <span className="sim-composer-icon">+</span>
        <div className="sim-chat-composer-input">
          {mentionTag && (
            <span
              className={`sim-mention-pill ${
                mentionTag === "Browser Use"
                  ? "sim-mention-pill--browser"
                  : "sim-mention-pill--computer"
              }`}
            >
              <img
                src={
                  mentionTag === "Browser Use"
                    ? "/onboarding/assets/browserUseTile.png"
                    : "/onboarding/assets/computerUseTile.png"
                }
                alt=""
              />
              {mentionTag === "Browser Use" ? "@browser-use" : "@computer-use"}
            </span>
          )}
          {liveText ? (
            <span className="sim-composer-live">
              {liveText}
              <span className="sim-caret" />
            </span>
          ) : !mentionTag ? (
            <span className="sim-composer-placeholder">{placeholder}</span>
          ) : null}
        </div>
        <span className="sim-composer-enter">↵</span>
        <span className="sim-composer-mic">🎙</span>
      </div>
      <div className="sim-chat-composer-sub">
        <span className="sim-composer-perm">
          ⛨ Bypass permissions <span className="sim-chev-down">⌄</span>
        </span>
        <span className="sim-composer-model">
          <ClaudeSparkGlyph />
          <strong>Opus 4.6</strong> <span>Medium</span>
        </span>
      </div>
    </div>
  );
}

function SplashSettledChatView() {
  return (
    <div className="sim-chat">
      <div className="sim-chat-scroll">
        <div className="sim-msg-user">
          Add dark mode support across the dashboard and verify contrast in the live browser.
        </div>
        <div className="sim-worked-row">Worked for 4s ›</div>
        <EditedFilesCard
          files={[
            { name: "src/styles/theme.css", add: 14, del: 3 },
            { name: "src/components/Header.tsx", add: 9, del: 1 },
          ]}
        />
        <div className="sim-msg-assistant">
          <p>{renderInlineCode(WEBAPP_SUMMARY)}</p>
        </div>
        <div className="sim-msg-user">
          <span className="sim-mention-pill sim-mention-pill--browser">
            <img src="/onboarding/assets/browserUseTile.png" alt="" />
            @browser-use
          </span>{" "}
          verify dark mode and tokens on localhost:5173
        </div>
        <div className="sim-msg-assistant">
          <p>
            Switched <code>localhost:5173</code> to Dark mode, audited all 3 token checks, and
            approved the build with <strong>Browser Use</strong>.
          </p>
        </div>
      </div>
      <ChatBottomComposer />
    </div>
  );
}

function WebappAgentChatView({
  isBeat1,
  beat1Phase,
  beat1StreamProgress,
  isBeat3,
  sim,
}: {
  isBeat1: boolean;
  beat1Phase: SimWindowState["beat1Phase"];
  beat1StreamProgress: number;
  isBeat3: boolean;
  sim: SimWindowState;
}) {
  const showThinking =
    isBeat1 &&
    (beat1Phase === "thinking" ||
      beat1Phase === "read-theme" ||
      beat1Phase === "edit-theme" ||
      beat1Phase === "edit-header" ||
      beat1Phase === "run-tests");
  const showRead =
    isBeat1 &&
    (beat1Phase === "read-theme" ||
      beat1Phase === "edit-theme" ||
      beat1Phase === "edit-header" ||
      beat1Phase === "run-tests");
  const showEditTheme =
    isBeat1 &&
    (beat1Phase === "edit-theme" || beat1Phase === "edit-header" || beat1Phase === "run-tests");
  const showEditHeader = isBeat1 && (beat1Phase === "edit-header" || beat1Phase === "run-tests");
  const showTests = isBeat1 && beat1Phase === "run-tests";

  const beat1Collapsed =
    !isBeat1 || beat1Phase === "worked" || beat1Phase === "streaming" || beat1Phase === "done";

  const summaryText = !isBeat1
    ? WEBAPP_SUMMARY
    : beat1Phase === "done"
      ? WEBAPP_SUMMARY
      : beat1Phase === "streaming"
        ? WEBAPP_SUMMARY.slice(0, Math.round(WEBAPP_SUMMARY.length * beat1StreamProgress))
        : "";

  const showBrowTurn =
    isBeat3 &&
    (sim.beat3Phase === "brow-working" ||
      sim.beat3Phase === "brow-done" ||
      sim.beat3Phase === "type-comp" ||
      sim.beat3Phase === "mention-comp" ||
      sim.beat3Phase === "type-comp-prompt" ||
      sim.beat3Phase === "calc-open" ||
      sim.beat3Phase === "calc-typing" ||
      sim.beat3Phase === "calc-done");

  const browDone = isBeat3 && sim.beat3Phase !== "brow-working" && showBrowTurn;

  const showCalcTurn =
    isBeat3 &&
    (sim.beat3Phase === "calc-open" ||
      sim.beat3Phase === "calc-typing" ||
      sim.beat3Phase === "calc-done");

  return (
    <div className="sim-chat">
      <div className="sim-chat-scroll">
        <div className="sim-msg-user">
          Add dark mode support across the dashboard and verify contrast in the live browser.
        </div>

        {showThinking && (
          <div className="sim-activity-stream">
            <div className="sim-thinking-line">
              <span className="sim-shimmer-text">
                {beat1Phase === "thinking"
                  ? "Thinking…"
                  : beat1Phase === "run-tests"
                    ? "Running contrast & unit tests…"
                    : "Inspecting dashboard theme tokens…"}
              </span>
            </div>
            {showRead && (
              <div className="sim-tool-row">
                <span className="sim-tool-verb">Read</span>
                <code>src/styles/theme.css</code>
                <span className="sim-tool-state">{beat1Phase === "read-theme" ? "…" : "✓"}</span>
              </div>
            )}
            {showEditTheme && (
              <div className="sim-tool-card">
                <div className="sim-tool-row">
                  <span className="sim-tool-verb">Edit</span>
                  <code>src/styles/theme.css</code>
                  <span className="sim-tool-state">
                    {beat1Phase === "edit-theme" ? (
                      "…"
                    ) : (
                      <>
                        <span className="sim-stat-add">+14</span>{" "}
                        <span className="sim-stat-del">-3</span>
                      </>
                    )}
                  </span>
                </div>
                <pre className="sim-diff-block">
                  <span className="diff-del">− --bg-canvas: #fbfbfa;</span>
                  <span className="diff-add">
                    + html.dark &#123; --bg-canvas: #101113; &#125;
                  </span>
                  <span className="diff-add">
                    + html.dark &#123; --text-primary: #ededef; &#125;
                  </span>
                </pre>
              </div>
            )}
            {showEditHeader && (
              <div className="sim-tool-card">
                <div className="sim-tool-row">
                  <span className="sim-tool-verb">Edit</span>
                  <code>src/components/Header.tsx</code>
                  <span className="sim-tool-state">
                    {beat1Phase === "edit-header" ? (
                      "…"
                    ) : (
                      <>
                        <span className="sim-stat-add">+9</span>{" "}
                        <span className="sim-stat-del">-1</span>
                      </>
                    )}
                  </span>
                </div>
                <pre className="sim-diff-block">
                  <span className="diff-add">
                    + &lt;ThemeToggle mode=&#123;theme&#125; onToggle=&#123;setTheme&#125; /&gt;
                  </span>
                </pre>
              </div>
            )}
            {showTests && (
              <div className="sim-tool-row">
                <span className="sim-tool-verb">Bash</span>
                <code>bun test</code>
                <span className="sim-stat-add" style={{ marginLeft: "auto" }}>
                  18 pass · 0 fail
                </span>
              </div>
            )}
          </div>
        )}

        {beat1Collapsed && (
          <>
            <div className="sim-worked-row">Worked for 4s ›</div>
            <EditedFilesCard
              files={[
                { name: "src/styles/theme.css", add: 14, del: 3 },
                { name: "src/components/Header.tsx", add: 9, del: 1 },
              ]}
            />
            {summaryText && (
              <div className="sim-msg-assistant">
                <p>
                  {renderInlineCode(summaryText)}
                  {isBeat1 && beat1Phase === "streaming" && <span className="sim-caret" />}
                </p>
              </div>
            )}
          </>
        )}

        {showBrowTurn && (
          <>
            <div className="sim-msg-user">
              <span className="sim-mention-pill sim-mention-pill--browser">
                <img src="/onboarding/assets/browserUseTile.png" alt="" />
                @browser-use
              </span>{" "}
              verify dark mode and tokens on localhost:5173
            </div>
            <div className="sim-worked-row">
              {browDone ? "Browser Use · 3 / 3 verified ›" : "Driving localhost:5173…"}
            </div>
            {browDone && (
              <div className="sim-msg-assistant">
                <p>
                  Switched <code>localhost:5173</code> to <strong>Dark</strong>, checked{" "}
                  <strong>Tokens</strong>, verified focus &amp; keyboard contrast (3/3), and
                  clicked <strong>Approve build</strong>.
                </p>
              </div>
            )}
          </>
        )}

        {showCalcTurn && (
          <>
            <div className="sim-msg-user">
              <span className="sim-mention-pill sim-mention-pill--computer">
                <img src="/onboarding/assets/computerUseTile.png" alt="" />
                @computer-use
              </span>{" "}
              calculate 1283 × 213 in Calculator
            </div>
            <div className="sim-worked-row">
              {sim.beat3Phase === "calc-done"
                ? "Computer Use · Calculator.app ›"
                : "Driving Calculator.app…"}
            </div>
            {sim.beat3Phase === "calc-done" && (
              <div className="sim-msg-assistant">
                <p>
                  Calculated <code>1,283 × 213</code> in Calculator with Computer Use: result is{" "}
                  <strong>273,279</strong>.
                </p>
              </div>
            )}
          </>
        )}
      </div>

      <ChatBottomComposer
        mentionOpen={isBeat3 ? sim.beat3MentionOpen : null}
        mentionTag={sim.beat3MentionTag}
        liveText={sim.beat3ComposerText}
      />
    </div>
  );
}

function CheckoutApiChatView() {
  return (
    <div className="sim-chat">
      <div className="sim-chat-scroll">
        <div className="sim-msg-user">
          Fix the 1-cent tax rounding bug on multi-item carts and verify with cargo test.
        </div>
        <div className="sim-new-msg-divider">
          <span>1 new message</span>
        </div>
        <div className="sim-worked-row">Worked for 3s ›</div>
        <EditedFilesCard
          files={[
            { name: "src/tax/rounding.rs", add: 18, del: 4 },
            { name: "tests/checkout_test.rs", add: 26, del: 0 },
          ]}
        />
        <div className="sim-msg-assistant">
          <p>
            Updated <code>src/tax/rounding.rs</code> to apply <strong>half-up rounding</strong> on
            the aggregated subtotal before truncation. All 14 workspace tests pass and{" "}
            <code>checkout-api</code> is live on <code>:8080</code>.
          </p>
        </div>
      </div>
      <ChatBottomComposer />
    </div>
  );
}

function InteractiveBrowserPane({
  inputRef,
  inputVal,
  visited,
  url,
  activePrompt,
  onChange,
  onSubmit,
}: {
  inputRef: React.RefObject<HTMLInputElement | null>;
  inputVal: string;
  visited: boolean;
  url: string;
  activePrompt: boolean;
  onChange: (val: string) => void;
  onSubmit: (url: string) => void;
}) {
  return (
    <div className="sim-browser">
      <form
        className={`sim-urlbar sim-urlbar--interactive ${activePrompt ? "is-highlighted" : ""}`}
        onSubmit={(e) => {
          e.preventDefault();
          onSubmit(inputVal.trim() || "cmux.com");
        }}
      >
        <span className="sim-nav-arrows">‹ › ↻</span>
        <div className="sim-url-pill sim-url-pill--input">
          <input
            ref={inputRef}
            type="text"
            className="sim-urlbar-input"
            value={inputVal}
            placeholder="Type any URL (e.g. cmux.com) and press Enter"
            onChange={(e) => onChange(e.target.value)}
          />
          <button type="submit" className="sim-urlbar-go">
            ↵
          </button>
        </div>
      </form>
      {visited ? (
        <iframe
          title={url}
          srcDoc={SPLASH_CMUX_BROWSER_HTML}
          className="sim-iframe"
        />
      ) : (
        <div className="sim-browser-blank">
          <div className="sim-browser-blank-title">Built-in Browser</div>
          <p>Type any URL above and press Enter (or click ↵) to load a page.</p>
          <button
            type="button"
            className="sim-browser-quick-btn"
            onClick={() => onSubmit(inputVal.trim() || "cmux.com")}
          >
            Load cmux.com ↵
          </button>
        </div>
      )}
    </div>
  );
}

function WebappTerminalView() {
  return (
    <div className="sim-terminal">
      <div className="sim-term-line">
        <span className="sim-term-dim">$</span> <strong className="sim-term-bold">bun test</strong>
      </div>
      <div className="sim-term-line">
        {"  "}
        <span className="sim-term-ok">✓</span> theme.tokens.test.ts{" "}
        <span className="sim-term-dim">(6)   28ms</span>
      </div>
      <div className="sim-term-line">
        {"  "}
        <span className="sim-term-ok">✓</span> Header.test.tsx{"      "}
        <span className="sim-term-dim">(7)   64ms</span>
      </div>
      <div className="sim-term-line">
        {"  "}
        <span className="sim-term-ok">✓</span> contrast.wcag.test.ts{" "}
        <span className="sim-term-dim">(5)   50ms</span>
      </div>
      <div className="sim-term-line">
        {"  "}
        <strong className="sim-term-ok">18 pass</strong>{" "}
        <span className="sim-term-dim">· 0 fail · 142ms</span>
      </div>
      <div className="sim-term-line" style={{ marginTop: 8 }}>
        <span className="sim-term-dim">$</span> <strong className="sim-term-bold">bun dev</strong>
      </div>
      <div className="sim-term-line">
        {"  "}
        <strong className="sim-term-cyan">VITE v6.2</strong>{"  "}
        <span className="sim-term-dim">ready in</span>{" "}
        <strong className="sim-term-bold">118 ms</strong>
      </div>
      <div className="sim-term-line">
        {"  "}
        <span className="sim-term-ok">➜</span>{"  "}
        <span className="sim-term-dim">Local:</span>{"   "}
        <span className="sim-term-cyan">http://localhost:5173/</span>
      </div>
    </div>
  );
}

function WelcomeTerminalView() {
  return (
    <div className="sim-terminal">
      <div className="sim-term-line">
        <strong className="sim-term-cyan">✦ Welcome to cmux</strong>
      </div>
      <div className="sim-term-line">Agents, Browser &amp; Terminal in one place.</div>
      <div className="sim-term-line" style={{ marginTop: 8 }}>
        <span className="sim-term-dim">~/webapp %</span> <span className="sim-term-block-cursor" />
      </div>
    </div>
  );
}

function ApiTerminalView() {
  return (
    <div className="sim-terminal">
      <div className="sim-term-line">
        <span className="sim-term-dim">$</span>{" "}
        <strong className="sim-term-bold">cargo test --workspace</strong>
      </div>
      <div className="sim-term-line">
        {"  "}tax_rounding_half_up{"  "}
        <span className="sim-term-ok">PASS</span>
      </div>
      <div className="sim-term-line">
        {"  "}idempotency_key{"       "}
        <span className="sim-term-ok">PASS</span>
      </div>
      <div className="sim-term-line">
        {"  "}stripe_webhook{"        "}
        <span className="sim-term-ok">PASS</span>
      </div>
      <div className="sim-term-line" style={{ marginTop: 8 }}>
        {"  "}
        <strong className="sim-term-ok">✓ 14 passed</strong>{" "}
        <span className="sim-term-dim">(0.18s)</span>
      </div>
      <div className="sim-term-line">
        {"  "}
        <span className="sim-term-cyan">checkout-api</span>{" "}
        <span style={{ textDecoration: "underline" }}>http://127.0.0.1:8080</span>
      </div>
    </div>
  );
}

function MakeYoursPane({
  workStyle,
  density,
  fontPts,
  hasWallpaper,
}: {
  workStyle: "gui" | "terminal";
  density: string;
  fontPts: number;
  hasWallpaper: boolean;
}) {
  return (
    <div className={`sim-makeyours-pane ${hasWallpaper ? "has-wallpaper" : ""}`}>
      <div className="sim-tabbar">
        <div className="sim-tab is-active">
          <span className="sim-tab-glyph">{workStyle === "gui" ? "+" : ">_"}</span>
          <span className="sim-tab-title">
            {workStyle === "gui" ? "New Tab" : "zsh"}
          </span>
        </div>
        <span className="sim-tab-plus" aria-hidden="true">+</span>
        <span className="sim-makeyours-meta">
          {density} · {fontPts} pt
        </span>
      </div>
      {workStyle === "gui" ? (
        <NewTabComposerView text="" typing={false} />
      ) : (
        <div className="sim-terminal sim-terminal--full">
          <div className="sim-term-line">
            <span className="sim-term-cyan">~/Developer/webapp</span>{" "}
            <span className="sim-term-dim">main %</span> git status -sb
          </div>
          <div className="sim-term-line">
            {" "}
            <span style={{ color: "#e5c07b" }}>M</span> src/styles/theme.css
          </div>
          <div className="sim-term-line">
            {" "}
            <span style={{ color: "#e5c07b" }}>M</span> src/components/Header.tsx
          </div>
          <div className="sim-term-line" style={{ marginTop: 10 }}>
            <span className="sim-term-cyan">~/Developer/webapp</span>{" "}
            <span className="sim-term-dim">main %</span> bun test
          </div>
          <div className="sim-term-line">
            <span className="sim-term-ok">✓</span> src/styles/theme.tokens.test.ts (6){" "}
            <span className="sim-term-dim">28ms</span>
          </div>
          <div className="sim-term-line">
            <span className="sim-term-ok">✓</span> src/components/Header.test.tsx (7){" "}
            <span className="sim-term-dim">64ms</span>
          </div>
          <div className="sim-term-line">
            <span className="sim-term-ok">✓</span> src/styles/contrast.wcag.test.ts (5){" "}
            <span className="sim-term-dim">50ms</span>
          </div>
          <div className="sim-term-line sim-term-dim">
            18 pass · 0 fail · Ran 18 tests [142ms]
          </div>
          <div className="sim-term-line" style={{ marginTop: 10 }}>
            <span className="sim-term-cyan">~/Developer/webapp</span>{" "}
            <span className="sim-term-dim">main %</span>{" "}
            <span className="sim-term-block-cursor" />
          </div>
        </div>
      )}
    </div>
  );
}
