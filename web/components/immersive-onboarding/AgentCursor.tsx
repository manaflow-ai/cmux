"use client";

import React, { useEffect, useRef } from "react";

export interface AgentCursorTarget {
  visible: boolean;
  /** Target x in CSS px relative to the SimulatedCmuxWindow container */
  x: number;
  /** Target y in CSS px relative to the SimulatedCmuxWindow container */
  y: number;
  /** Incremented on every click to fire ripple + micro-press dip */
  clickNonce: number;
  /** Glide duration in ms (0 = instant place) */
  durationMs?: number;
  /** Arc bow sign (-1 or +1) */
  arcBias?: number;
}

/**
 * Pixel-faithful port of `AgentCursorLayer` / `CalculatorCursorOverlayView`
 * (`OnboardingCalculatorDemoWindow.swift` lines 429–680):
 * - Rounded brand-gradient dart (`#38D6FF -> #2484FF -> #305BFF`, tip at 0,0)
 * - 22px dark-glass `"cmux"` capsule at `(7, 14)` with top-down white rim hairline
 * - 120Hz curved-arc Bezier bow (`sin(pi*s) * bow`) + arrival cushion + aerodynamic banking
 * - Tip-centered click ripple + micro-press dip
 */
export function AgentCursor({ target }: { target: AgentCursorTarget }) {
  const rootRef = useRef<HTMLDivElement | null>(null);
  const headingRef = useRef<HTMLDivElement | null>(null);
  const tagRef = useRef<HTMLDivElement | null>(null);
  const rippleRef = useRef<HTMLSpanElement | null>(null);

  const curPosRef = useRef<{ x: number; y: number; initialized: boolean }>({
    x: target.x,
    y: target.y,
    initialized: false,
  });
  const rafRef = useRef<number>(0);

  useEffect(() => {
    if (!target.visible) {
      curPosRef.current.initialized = false;
      cancelAnimationFrame(rafRef.current);
      return;
    }

    const root = rootRef.current;
    const heading = headingRef.current;
    const tag = tagRef.current;
    if (!root || !heading || !tag) return;

    const dur = target.durationMs ?? 360;
    if (!curPosRef.current.initialized || dur <= 10) {
      curPosRef.current = { x: target.x, y: target.y, initialized: true };
      root.style.transform = `translate3d(${target.x.toFixed(2)}px, ${target.y.toFixed(2)}px, 0)`;
      heading.style.transform = "rotate(0deg)";
      tag.style.transform = "translate3d(7px, 14px, 0)";
      return;
    }

    cancelAnimationFrame(rafRef.current);
    const startX = curPosRef.current.x;
    const startY = curPosRef.current.y;
    const endX = target.x;
    const endY = target.y;
    const dx = endX - startX;
    const dy = endY - startY;
    const dist = Math.hypot(dx, dy);
    if (dist < 0.5) return;

    const nx = -dy / dist;
    const ny = dx / dist;
    const arcBias = target.arcBias ?? 1;
    const arcSign = Math.abs(dx) >= Math.abs(dy) ? (dx >= 0 ? -1 : 1) : arcBias;
    const bow = Math.min(13, Math.max(5.5, dist * 0.105)) * arcSign;
    const t0 = performance.now();

    const step = (now: number) => {
      const u = Math.min(1, (now - t0) / dur);
      // Smootherstep
      const s = u * u * u * (u * (u * 6 - 15) + 10);
      const arc = Math.sin(Math.PI * s) * bow;
      const x = startX + dx * s + nx * arc;
      const y = startY + dy * s + ny * arc;

      // Velocity-coupled aerodynamic banking + subtle tag inertia
      const speedEnvelope = Math.sin(Math.PI * u);
      const bankDeg = Math.max(-14, Math.min(14, (dx / Math.max(40, dist)) * 12 * speedEnvelope));
      const lagX = 7 - (dx / Math.max(40, dist)) * 3.2 * speedEnvelope;
      const lagY = 14 - (dy / Math.max(40, dist)) * 2.4 * speedEnvelope;

      curPosRef.current.x = x;
      curPosRef.current.y = y;

      root.style.transform = `translate3d(${x.toFixed(2)}px, ${y.toFixed(2)}px, 0)`;
      heading.style.transform = `rotate(${bankDeg.toFixed(2)}deg)`;
      tag.style.transform = `translate3d(${lagX.toFixed(2)}px, ${lagY.toFixed(2)}px, 0)`;

      if (u < 1) {
        rafRef.current = requestAnimationFrame(step);
      } else {
        curPosRef.current.x = endX;
        curPosRef.current.y = endY;
        root.style.transform = `translate3d(${endX.toFixed(2)}px, ${endY.toFixed(2)}px, 0)`;
        heading.style.transform = "rotate(0deg)";
        tag.style.transform = "translate3d(7px, 14px, 0)";
      }
    };

    rafRef.current = requestAnimationFrame(step);
    return () => cancelAnimationFrame(rafRef.current);
  }, [target.visible, target.x, target.y, target.durationMs, target.arcBias]);

  // Pulse click ripple + micro-press dip
  useEffect(() => {
    if (!target.visible || target.clickNonce === 0) return;
    const ripple = rippleRef.current;
    const heading = headingRef.current;
    if (ripple) {
      ripple.classList.remove("is-rippling");
      void ripple.offsetWidth;
      ripple.classList.add("is-rippling");
    }
    if (heading) {
      heading.classList.remove("is-dipping");
      void heading.offsetWidth;
      heading.classList.add("is-dipping");
    }
  }, [target.visible, target.clickNonce]);

  return (
    <div
      ref={rootRef}
      className="cmux-cu-cursor"
      style={{ opacity: target.visible ? 1 : 0 }}
      aria-hidden="true"
    >
      <span ref={rippleRef} className="cmux-cu-ripple" />
      <div ref={headingRef} className="cmux-cu-heading">
        {/* Exact rounded brand-gradient dart from AgentCursorLayer (tip at 0,0) */}
        <svg width="17" height="23" viewBox="0 0 17 23" fill="none">
          <defs>
            <linearGradient id="cmux-dart-grad" x1="0" y1="0" x2="15" y2="21" gradientUnits="userSpaceOnUse">
              <stop offset="0%" stopColor="#38D6FF" />
              <stop offset="52%" stopColor="#2484FF" />
              <stop offset="100%" stopColor="#305BFF" />
            </linearGradient>
            <filter id="cmux-dart-shadow" x="-40%" y="-30%" width="180%" height="180%">
              <feDropShadow dx="0" dy="2" stdDeviation="2.2" floodColor="#000" floodOpacity="0.38" />
            </filter>
          </defs>
          <path
            d="M1.1 1.0 C0.6 0.5 1.1 -0.1 1.7 0.3 L14.4 13.7 C15.2 14.5 14.6 15.8 13.5 15.6 L6.3 12.6 C5.2 12.1 4.1 12.7 3.7 13.7 L1.4 20.1 C1.0 21.1 -0.3 20.8 -0.3 19.7 L0.2 1.8 C0.2 1.3 0.7 1.0 1.1 1.0 Z"
            transform="translate(0.5, 0.5)"
            fill="url(#cmux-dart-grad)"
            filter="url(#cmux-dart-shadow)"
          />
        </svg>
      </div>
      <div ref={tagRef} className="cmux-cu-tag">
        cmux
      </div>
    </div>
  );
}
