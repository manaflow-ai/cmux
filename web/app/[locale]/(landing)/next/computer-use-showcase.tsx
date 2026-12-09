"use client";

import { useEffect, useId, useRef, useState } from "react";
import { ClaudeMark } from "./live-demo/brand-marks";
import { ComputerUseKiteCursor, DesktopStage, MiniSidebar } from "./feature-showcases";

type CalcButton = {
  id: string;
  label: string;
  kind: "util" | "num" | "op";
  col: number;
  row: number;
};

const CALC_BUTTONS: CalcButton[] = [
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

type CalcStep = {
  btnId: string;
  expr: string;
  display: string;
  opLit?: string;
  sec: number;
  stepSec: number;
  done?: boolean;
  ms: number;
};

const CALC_STEPS: CalcStep[] = [
  { btnId: "4", expr: "", display: "4", sec: 1, stepSec: 1, ms: 260 },
  { btnId: "8", expr: "", display: "48", sec: 2, stepSec: 1, ms: 260 },
  { btnId: "mul", expr: "48×", display: "48", opLit: "mul", sec: 2, stepSec: 2, ms: 300 },
  { btnId: "2", expr: "48×", display: "2", sec: 3, stepSec: 2, ms: 260 },
  { btnId: "4", expr: "48×", display: "24", sec: 4, stepSec: 3, ms: 300 },
  { btnId: "eq", expr: "48×24", display: "1,152", sec: 5, stepSec: 4, done: true, ms: 2400 },
  { btnId: "ac", expr: "", display: "0", sec: 1, stepSec: 0, ms: 280 },
];

type CalcAnimPhase = "glide" | "hover" | "press" | "release";

function keyCenter(btnId: string): { x: number; y: number } {
  const b = CALC_BUTTONS.find((k) => k.id === btnId) ?? CALC_BUTTONS[19];
  return { x: b.col * 53 + 23, y: b.row * 53 + 23 };
}

/** Pixel-matched cmux NEXT "@Computer Use" inline mention pill (8.15.14 PM & 8.15.09 PM). */
function ComputerUseMentionChip({ compact = false }: { compact?: boolean }) {
  const uid = useId();
  return (
    <span className={`sc-cu-mention${compact ? " is-compact" : ""}`}>
      <span className="sc-cu-mention-ic" aria-hidden="true">
        <svg viewBox="-1.9 -2.2 19 19" width={compact ? 9.5 : 10.5} height={compact ? 9.5 : 10.5}>
          <defs>
            <linearGradient
              id={`${uid}-cu-chip`}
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
            fill={`url(#${uid}-cu-chip)`}
          />
        </svg>
      </span>
      <span>Computer Use</span>
    </span>
  );
}

function CalcToolbarIcons() {
  return (
    <>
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
    </>
  );
}

function CalcKeyGlyph({ btn }: { btn: CalcButton }) {
  if (btn.id === "bksp") {
    return (
      <svg width="20" height="15" viewBox="0 0 22 16" fill="none" stroke="currentColor" strokeWidth="1.65" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
        <path d="M7.6 2.2h10.2a2.2 2.2 0 0 1 2.2 2.2v7.2a2.2 2.2 0 0 1-2.2 2.2H7.6a2 2 0 0 1-1.5-.7L2.1 8.6a1 1 0 0 1 0-1.2l4-4.5a2 2 0 0 1 1.5-.7Z" />
        <path d="m11 5.6 4.8 4.8M15.8 5.6 11 10.4" />
      </svg>
    );
  }
  if (btn.id === "sign") {
    return (
      <span className="sc-calc-sign" aria-hidden="true">
        <sup className="sc-calc-sign-plus">+</sup>
        <span className="sc-calc-sign-slash">/</span>
        <sub className="sc-calc-sign-minus">−</sub>
      </span>
    );
  }
  if (btn.id === "div") {
    return (
      <svg width="16" height="16" viewBox="0 0 16 16" fill="none" aria-hidden="true">
        <circle cx="8" cy="3.5" r="1.45" fill="currentColor" />
        <rect x="2.2" y="7.1" width="11.6" height="1.8" rx="0.9" fill="currentColor" />
        <circle cx="8" cy="12.5" r="1.45" fill="currentColor" />
      </svg>
    );
  }
  if (btn.id === "mul") {
    return (
      <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.95" strokeLinecap="round" aria-hidden="true">
        <path d="M3.4 3.4 12.6 12.6M12.6 3.4 3.4 12.6" />
      </svg>
    );
  }
  if (btn.id === "sub") {
    return (
      <svg width="15" height="15" viewBox="0 0 16 16" fill="none" aria-hidden="true">
        <rect x="2.2" y="7.1" width="11.6" height="1.8" rx="0.9" fill="currentColor" />
      </svg>
    );
  }
  if (btn.id === "add") {
    return (
      <svg width="15" height="15" viewBox="0 0 16 16" fill="none" aria-hidden="true">
        <rect x="2.2" y="7.1" width="11.6" height="1.8" rx="0.9" fill="currentColor" />
        <rect x="7.1" y="2.2" width="1.8" height="11.6" rx="0.9" fill="currentColor" />
      </svg>
    );
  }
  if (btn.id === "eq") {
    return (
      <svg width="15" height="15" viewBox="0 0 16 16" fill="none" aria-hidden="true">
        <rect x="2.2" y="4.9" width="11.6" height="1.8" rx="0.9" fill="currentColor" />
        <rect x="2.2" y="9.3" width="11.6" height="1.8" rx="0.9" fill="currentColor" />
      </svg>
    );
  }
  if (btn.id === "dot") {
    return <span className="sc-calc-dot">.</span>;
  }
  return <>{btn.label}</>;
}

/** Pixel-matched macOS Tahoe 26 Calculator window driven live by cmux Computer Use (8.15.40 PM). */
function NativeMacCalculator({
  targetBtnId,
  displayStep,
  phase,
  rippleKey,
}: {
  targetBtnId: string;
  displayStep: CalcStep;
  phase: CalcAnimPhase;
  rippleKey: number;
}) {
  const pt = keyCenter(targetBtnId);
  const isHovering = phase === "hover" || phase === "release";
  const isPressing = phase === "press";

  return (
    <div className="sc-calc-win" aria-label="macOS Calculator controlled by Computer Use">
      <div className="sc-calc-head">
        <span className="sc-calc-lights" aria-hidden="true">
          <i className="r" />
          <i className="y" />
          <i className="d" />
        </span>
        <CalcToolbarIcons />
      </div>

      <div className="sc-calc-display">
        <div className="sc-calc-expr">{displayStep.expr || "\u00a0"}</div>
        <div className="sc-calc-val">{displayStep.display}</div>
      </div>

      <div className="sc-calc-grid">
        {CALC_BUTTONS.map((btn) => {
          const isTarget = targetBtnId === btn.id;
          const hovered = isTarget && isHovering;
          const pressed = isTarget && isPressing;
          const lit = displayStep.opLit === btn.id && !pressed;
          return (
            <div
              key={btn.id}
              className={`sc-calc-key is-${btn.kind}${hovered ? " is-hover" : ""}${pressed ? " is-pressed" : ""}${lit ? " is-lit" : ""}`}
            >
              <CalcKeyGlyph btn={btn} />
            </div>
          );
        })}

        <ComputerUseKiteCursor x={pt.x} y={pt.y} rippleKey={rippleKey} pressing={isPressing} />
      </div>
    </div>
  );
}

function ComposerControls() {
  return (
    <div className="sc-cu-comp-wrap" aria-hidden="true">
      <div className="sc-cu-composer">
        <span className="sc-cu-comp-plus">
          <svg width="11.5" height="11.5" viewBox="0 0 12 12" fill="none" stroke="currentColor" strokeWidth="1.3" strokeLinecap="round">
            <path d="M6 1.5v9M1.5 6h9" />
          </svg>
        </span>
        <ComputerUseMentionChip />
        <span className="sc-cu-caret" />
        <span className="sc-cu-comp-right">
          <svg width="13" height="13" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" strokeLinejoin="round">
            <path d="M12.8 4.4v3.4a1.8 1.8 0 0 1-1.8 1.8H3.4" />
            <path d="M6.2 6.8 3.4 9.6l2.8 2.8" />
          </svg>
          <svg width="13" height="13" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.45" strokeLinecap="round" strokeLinejoin="round">
            <rect x="5.8" y="2.2" width="4.4" height="7.4" rx="2.2" />
            <path d="M3.6 7.8a4.4 4.4 0 0 0 8.8 0M8 12.2v1.9" />
          </svg>
        </span>
      </div>
      <div className="sc-cu-foot">
        <span className="sc-cu-foot-left">
          <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.4" strokeLinecap="round" strokeLinejoin="round">
            <path d="M8 1.8 13.2 4v3.8c0 3.2-2.2 5.4-5.2 6.4-3-1-5.2-3.2-5.2-6.4V4L8 1.8Z" />
            <path d="M8 5.4v3M8 10.6h.01" />
          </svg>
          <span>Bypass permissions</span>
          <span className="sc-cu-foot-ch">⌄</span>
        </span>
        <span className="sc-cu-foot-right">
          <span className="sc-cu-ring" />
          <ClaudeMark size={11.5} fill="#d97757" />
          <span>Opus 5.5 Medium</span>
        </span>
      </div>
    </div>
  );
}

/** Row 4: Computer Use Showcase driving macOS Calculator from a cmux chat. */
export function ComputerUseShowcaseBand() {
  const sectionRef = useRef<HTMLElement>(null);
  const [inView, setInView] = useState(false);
  const [cursorIdx, setCursorIdx] = useState(5);
  const [displayIdx, setDisplayIdx] = useState(5);
  const [phase, setPhase] = useState<CalcAnimPhase>("release");
  const [rippleKey, setRippleKey] = useState(0);

  useEffect(() => {
    const el = sectionRef.current;
    if (!el || typeof IntersectionObserver === "undefined") {
      const id = setTimeout(() => setInView(true), 0);
      return () => clearTimeout(id);
    }
    const io = new IntersectionObserver(
      (entries) => setInView(entries.some((e) => e.isIntersecting)),
      { rootMargin: "120px" },
    );
    io.observe(el);
    return () => io.disconnect();
  }, []);

  useEffect(() => {
    if (!inView) return;
    if (
      typeof window !== "undefined" &&
      window.matchMedia("(prefers-reduced-motion: reduce)").matches
    ) {
      return;
    }
    let idx = 0;
    let cancelled = false;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const wait = (ms: number, fn: () => void) => {
      timer = setTimeout(() => {
        if (!cancelled) fn();
      }, ms);
    };

    const runStep = () => {
      const target = idx;
      setCursorIdx(target);
      setPhase("glide");
      // Cursor glides smoothly onto the button, then illuminates hover before clicking.
      wait(260, () => {
        setPhase("hover");
        wait(150, () => {
          setPhase("press");
          setDisplayIdx(target);
          setRippleKey((k) => k + 1);
          wait(170, () => {
            setPhase("release");
            wait(CALC_STEPS[target].ms, () => {
              idx = (target + 1) % CALC_STEPS.length;
              runStep();
            });
          });
        });
      });
    };

    wait(0, () => {
      setDisplayIdx(6);
      runStep();
    });
    return () => {
      cancelled = true;
      clearTimeout(timer);
    };
  }, [inView]);

  const targetStep = CALC_STEPS[cursorIdx];
  const step = CALC_STEPS[displayIdx];

  return (
    <section ref={sectionRef} className="next-band next-sc-row">
      <div className="next-sc-copy">
        <h3 className="next-sc-h">Computer Use, built in.</h3>
        <p className="next-sc-p">
          Mention <code>@Computer Use</code> in any chat to let an agent inspect, click, and type in
          native Mac apps in the background while you keep working.
        </p>
      </div>

      <DesktopStage
        wallpaper="/next/live/monet-impression-sunrise.avif"
        wallpaperPos="center 50%"
        label="cmux NEXT Computer Use driving macOS Calculator"
        winClassName="sc-win-cu"
        desktopOverlay={
          <NativeMacCalculator
            targetBtnId={targetStep.btnId}
            displayStep={step}
            phase={phase}
            rippleKey={rippleKey}
          />
        }
      >
        <MiniSidebar active="pricing-tiers" />
        <div className="sc-main">
          <div className="sc-pane sc-cu-chat-pane">
            <div className="sc-tabbar">
              <span className="sc-tab on">
                <ClaudeMark size={11} fill="currentColor" />
                <span>Team budget check</span>
              </span>
            </div>

            <div className="sc-chat sc-cu-chat">
              <div className="sc-bubble-u sc-cu-user-bubble">
                <ComputerUseMentionChip compact />{" "}
                calculate 48 × 24 in Calculator
              </div>

              <div className="sc-cu-turn">
                <div className="sc-cu-worked-rule">
                  <span>{step.done ? "Worked for 5s" : `Working for ${step.sec}s`}</span>
                </div>

                <div className="sc-cu-step-plain">
                  <span>Click 48 × 24 = in macOS Calculator</span>
                  {step.stepSec > 0 && <span className="sc-cu-step-sec">{step.stepSec}s</span>}
                </div>

                {step.done && (
                  <p className="sc-prose sc-cu-reply">
                    48 × 24 = <strong>1,152</strong>.
                  </p>
                )}
              </div>

              <ComposerControls />
            </div>
          </div>
        </div>
      </DesktopStage>
    </section>
  );
}
