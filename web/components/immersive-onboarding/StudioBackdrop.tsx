"use client";

import React, { useEffect, useRef } from "react";
import type { DemoRect } from "./types";

interface StudioBackdropProps {
  /** 0 = dark Splash studio backdrop, 1 = Sequoia Tour Aurora */
  auroraMix: number;
  /** Splash window rect for exact studio key-light / floor-wash anchoring */
  winRect?: DemoRect;
  /** Optional Stage 5 selected wallpaper URL */
  wallpaperUrl?: string | null;
}

interface RayBand {
  a0: number;
  a1: number;
  top: [number, number, number];
  mid: [number, number, number];
  bottom: [number, number, number];
  opacity: number;
}

// Exact 13 Sequoia Dark faceted ray bands from `TourAuroraRenderer`
// (`ImmersiveOnboardingViews.swift` lines 693–707, manaflow-ai/cmux#75091).
const SEQUOIA_BANDS: RayBand[] = [
  { a0: 179, a1: 146, top: [0.13, 0.08, 0.36], mid: [0.10, 0.07, 0.30], bottom: [0.07, 0.05, 0.22], opacity: 0.96 },
  { a0: 147, a1: 128, top: [0.18, 0.12, 0.46], mid: [0.14, 0.10, 0.38], bottom: [0.10, 0.07, 0.28], opacity: 0.92 },
  { a0: 129, a1: 117, top: [0.23, 0.17, 0.58], mid: [0.18, 0.14, 0.48], bottom: [0.12, 0.10, 0.36], opacity: 0.90 },
  { a0: 118, a1: 106, top: [0.17, 0.20, 0.60], mid: [0.13, 0.16, 0.50], bottom: [0.10, 0.12, 0.39], opacity: 0.92 },
  { a0: 107, a1: 96, top: [0.10, 0.26, 0.72], mid: [0.09, 0.22, 0.62], bottom: [0.07, 0.16, 0.48], opacity: 0.92 },
  { a0: 97, a1: 89, top: [0.09, 0.35, 0.80], mid: [0.08, 0.30, 0.72], bottom: [0.07, 0.21, 0.56], opacity: 0.94 },
  { a0: 89.5, a1: 82.5, top: [0.10, 0.47, 0.78], mid: [0.08, 0.40, 0.71], bottom: [0.06, 0.29, 0.57], opacity: 0.94 },
  { a0: 83, a1: 76.5, top: [0.22, 0.59, 0.68], mid: [0.15, 0.49, 0.65], bottom: [0.09, 0.35, 0.55], opacity: 0.92 },
  { a0: 77, a1: 71.5, top: [0.39, 0.58, 0.50], mid: [0.25, 0.52, 0.57], bottom: [0.14, 0.41, 0.55], opacity: 0.84 },
  { a0: 72, a1: 66.5, top: [0.29, 0.58, 0.63], mid: [0.16, 0.47, 0.65], bottom: [0.09, 0.34, 0.56], opacity: 0.88 },
  { a0: 67, a1: 58, top: [0.11, 0.42, 0.76], mid: [0.09, 0.32, 0.68], bottom: [0.07, 0.22, 0.53], opacity: 0.92 },
  { a0: 58.5, a1: 40, top: [0.11, 0.25, 0.68], mid: [0.09, 0.19, 0.56], bottom: [0.07, 0.13, 0.41], opacity: 0.94 },
  { a0: 40.5, a1: 1, top: [0.09, 0.16, 0.50], mid: [0.07, 0.12, 0.40], bottom: [0.05, 0.08, 0.28], opacity: 0.96 },
];

const SHEEN_ANGLES = [117.5, 106.5, 96.5, 89.2, 82.8, 76.8, 71.8, 66.8, 59.2];

function rgbStr(rgb: [number, number, number], alpha = 1): string {
  return `rgba(${Math.round(rgb[0] * 255)}, ${Math.round(rgb[1] * 255)}, ${Math.round(rgb[2] * 255)}, ${alpha})`;
}

function drawSplashStudio(
  canvas: HTMLCanvasElement,
  w: number,
  h: number,
  winRect?: DemoRect,
): void {
  const ctx = canvas.getContext("2d");
  if (!ctx) return;

  ctx.fillStyle = "rgb(8, 9, 14)";
  ctx.fillRect(0, 0, w, h);

  const hasWin = Boolean(winRect && winRect.width > 300 && winRect.height > 200);
  const keyCenterX = hasWin ? (winRect!.x + winRect!.width * 0.5) / w : 0.5;
  const keyCenterY = hasWin ? Math.max(0.18, (winRect!.y - 24) / h) : 0.34;

  const drawRadial = (
    stops: Array<[number, number, number, number, number]>,
    cx: number,
    cy: number,
    startR: number,
    endR: number,
  ) => {
    const grad = ctx.createRadialGradient(cx, cy, startR, cx, cy, endR);
    for (const [r, g, b, a, loc] of stops) {
      grad.addColorStop(loc, `rgba(${Math.round(r * 255)}, ${Math.round(g * 255)}, ${Math.round(b * 255)}, ${a})`);
    }
    ctx.fillStyle = grad;
    ctx.fillRect(0, 0, w, h);
  };

  // Eased wide studio key light behind the upper bezel & cmux logo
  drawRadial(
    [
      [0.16, 0.28, 0.56, 0.24, 0.0],
      [0.13, 0.23, 0.46, 0.16, 0.22],
      [0.10, 0.17, 0.35, 0.09, 0.46],
      [0.07, 0.11, 0.22, 0.04, 0.70],
      [0.05, 0.07, 0.14, 0.012, 0.88],
      [0.0, 0.0, 0.0, 0.0, 1.0],
    ],
    keyCenterX * w,
    keyCenterY * h,
    20,
    Math.max(w, h) * 0.62,
  );

  // Cool-cyan floor wash behind the lower window shoulders
  const floorY = hasWin ? Math.min(0.86, (winRect!.y + winRect!.height + 12) / h) : 0.76;
  drawRadial(
    [
      [0.10, 0.34, 0.54, 0.11, 0.0],
      [0.08, 0.22, 0.38, 0.05, 0.42],
      [0.0, 0.0, 0.0, 0.0, 1.0],
    ],
    keyCenterX * w,
    floorY * h,
    30,
    Math.max(w, h) * 0.48,
  );

  // Soft studio vignette anchoring attention to the center product stage
  drawRadial(
    [
      [0, 0, 0, 0.0, 0.45],
      [0, 0, 0, 0.32, 0.82],
      [0, 0, 0, 0.56, 1.0],
    ],
    w * 0.5,
    h * 0.5,
    Math.min(w, h) * 0.25,
    Math.hypot(w, h) * 0.58,
  );
}

function drawSequoiaAurora(canvas: HTMLCanvasElement, w: number, h: number): void {
  const ctx = canvas.getContext("2d");
  if (!ctx) return;

  // Pass 1: draw rays + sheen lines on offscreen canvas so Gaussian blur (7.5px) matches CoreImage
  const rayCanvas = document.createElement("canvas");
  rayCanvas.width = w;
  rayCanvas.height = h;
  const rctx = rayCanvas.getContext("2d");
  if (!rctx) return;

  const ox = w * 0.56;
  const oy = -h * 0.34;
  const reach = Math.hypot(w, h) * 1.48;

  for (const band of SEQUOIA_BANDS) {
    const r0 = (band.a0 * Math.PI) / 180;
    const r1 = (band.a1 * Math.PI) / 180;
    const p0x = ox + Math.cos(r0) * reach;
    const p0y = oy + Math.sin(r0) * reach;
    const p1x = ox + Math.cos(r1) * reach;
    const p1y = oy + Math.sin(r1) * reach;
    const midAngle = (r0 + r1) * 0.5;
    const gx = ox + Math.cos(midAngle) * (h * 1.42);
    const gy = oy + Math.sin(midAngle) * (h * 1.42);

    rctx.save();
    rctx.globalAlpha = band.opacity;
    rctx.beginPath();
    rctx.moveTo(ox, oy);
    rctx.lineTo(p0x, p0y);
    rctx.lineTo(p1x, p1y);
    rctx.closePath();
    rctx.clip();

    const grad = rctx.createLinearGradient(ox, oy, gx, gy);
    grad.addColorStop(0.18, rgbStr(band.top));
    grad.addColorStop(0.56, rgbStr(band.mid));
    grad.addColorStop(1.0, rgbStr(band.bottom));
    rctx.fillStyle = grad;
    rctx.fillRect(0, 0, w, h);
    rctx.restore();
  }

  for (const deg of SHEEN_ANGLES) {
    const rad = (deg * Math.PI) / 180;
    rctx.save();
    rctx.strokeStyle = "rgba(255, 255, 255, 0.05)";
    rctx.lineWidth = 1.5;
    rctx.beginPath();
    rctx.moveTo(ox, oy);
    rctx.lineTo(ox + Math.cos(rad) * (h * 1.3), oy + Math.sin(rad) * (h * 1.3));
    rctx.stroke();
    rctx.restore();
  }

  // Pass 2: midnight gradient base + 7.5px Gaussian blurred rays + exposure veil + vignette
  const baseGrad = ctx.createLinearGradient(0, 0, w, h);
  baseGrad.addColorStop(0.0, rgbStr([0.055, 0.052, 0.165]));
  baseGrad.addColorStop(0.5, rgbStr([0.048, 0.068, 0.195]));
  baseGrad.addColorStop(1.0, rgbStr([0.038, 0.050, 0.140]));
  ctx.fillStyle = baseGrad;
  ctx.fillRect(0, 0, w, h);

  ctx.save();
  ctx.filter = "blur(7.5px)";
  ctx.drawImage(rayCanvas, 0, 0, w, h);
  ctx.restore();

  const veilGrad = ctx.createLinearGradient(0, 0, 0, h);
  veilGrad.addColorStop(0.0, rgbStr([0.03, 0.04, 0.10], 0.68));
  veilGrad.addColorStop(0.17, rgbStr([0.03, 0.04, 0.10], 0.28));
  veilGrad.addColorStop(0.35, "rgba(0, 0, 0, 0)");
  veilGrad.addColorStop(0.74, "rgba(0, 0, 0, 0)");
  veilGrad.addColorStop(1.0, rgbStr([0.02, 0.03, 0.08], 0.54));
  ctx.fillStyle = veilGrad;
  ctx.fillRect(0, 0, w, h);

  const scaleFactor = Math.max(w, h) / 1440;
  const vigGrad = ctx.createRadialGradient(
    w * 0.5,
    h * 0.48,
    340 * scaleFactor,
    w * 0.5,
    h * 0.48,
    1120 * scaleFactor,
  );
  vigGrad.addColorStop(0.0, "rgba(0, 0, 0, 0)");
  vigGrad.addColorStop(1.0, rgbStr([0.02, 0.02, 0.07], 0.38));
  ctx.fillStyle = vigGrad;
  ctx.fillRect(0, 0, w, h);
}

export function StudioBackdrop({ auroraMix, winRect, wallpaperUrl }: StudioBackdropProps) {
  const studioCanvasRef = useRef<HTMLCanvasElement | null>(null);
  const auroraCanvasRef = useRef<HTMLCanvasElement | null>(null);

  useEffect(() => {
    const render = () => {
      const studio = studioCanvasRef.current;
      const aurora = auroraCanvasRef.current;
      const parent = studio?.parentElement;
      const w = Math.max(360, Math.round(parent?.clientWidth ?? window.innerWidth));
      const h = Math.max(240, Math.round(parent?.clientHeight ?? window.innerHeight));

      if (studio) {
        if (studio.width !== w || studio.height !== h) {
          studio.width = w;
          studio.height = h;
        }
        drawSplashStudio(studio, w, h, winRect);
      }

      if (aurora) {
        const aw = Math.max(360, Math.round(w * 0.75));
        const ah = Math.max(240, Math.round(h * 0.75));
        if (aurora.width !== aw || aurora.height !== ah) {
          aurora.width = aw;
          aurora.height = ah;
        }
        drawSequoiaAurora(aurora, aw, ah);
      }
    };

    render();
    window.addEventListener("resize", render);
    return () => window.removeEventListener("resize", render);
  }, [winRect]);

  return (
    <div className="imm-studio-backdrop" aria-hidden="true">
      <canvas ref={studioCanvasRef} className="imm-studio-canvas" />
      <canvas
        ref={auroraCanvasRef}
        className="imm-studio-aurora"
        style={{ opacity: Math.max(0, Math.min(1, auroraMix)) }}
      />
      {wallpaperUrl && (
        <div
          className="imm-studio-wallpaper"
          style={{ backgroundImage: `url(${wallpaperUrl})` }}
        />
      )}
    </div>
  );
}
