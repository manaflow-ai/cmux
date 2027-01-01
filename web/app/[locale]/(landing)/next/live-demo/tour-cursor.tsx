"use client";

export const DEMO_STAGE_W = 1180;
export const DEMO_STAGE_H = 710;

export type TourCamera = {
  tx: number;
  ty: number;
  zoom: number;
};

export const CAMERA_REST: TourCamera = { tx: 0, ty: 0, zoom: 1 };

/**
 * Computes a clamped Screen-Studio-style zoom/pan transform in 1180x710 stage coordinates.
 * Clamping guarantees zoomed frames never expose empty borders outside the window.
 */
export function computeTourCamera(cx: number, cy: number, zoom: number): TourCamera {
  const z = Math.max(1, Math.min(1.5, zoom));
  if (z <= 1.001) return CAMERA_REST;
  const rawTx = DEMO_STAGE_W / 2 - cx * z;
  const rawTy = DEMO_STAGE_H / 2 - cy * z;
  const minTx = DEMO_STAGE_W * (1 - z);
  const minTy = DEMO_STAGE_H * (1 - z);
  return {
    tx: Math.round(Math.max(minTx, Math.min(0, rawTx)) * 10) / 10,
    ty: Math.round(Math.max(minTy, Math.min(0, rawTy)) * 10) / 10,
    zoom: z,
  };
}

/**
 * Measures any DOM element inside the camera rig and maps it to invariant 1180x710
 * coordinates, independent of responsive stage scale or active camera zoom/pan.
 */
export function measureTourTarget(
  rigEl: HTMLElement | null,
  selector: string,
  fx = 0.5,
  fy = 0.5,
): { x: number; y: number } | null {
  if (!rigEl) return null;
  const el = rigEl.querySelector<HTMLElement>(selector);
  if (!el) return null;
  const rigRect = rigEl.getBoundingClientRect();
  if (rigRect.width <= 0 || rigRect.height <= 0) return null;
  const rect = el.getBoundingClientRect();
  return {
    x: ((rect.left + rect.width * fx - rigRect.left) / rigRect.width) * DEMO_STAGE_W,
    y: ((rect.top + rect.height * fy - rigRect.top) / rigRect.height) * DEMO_STAGE_H,
  };
}

export type TourCursorState = {
  visible: boolean;
  x: number;
  y: number;
  pressing: boolean;
  rippleKey: number;
  durationMs: number;
};

export const INITIAL_CURSOR: TourCursorState = {
  visible: false,
  x: 620,
  y: 380,
  pressing: false,
  rippleKey: 0,
  durationMs: 420,
};

/** Authentic macOS pointer cursor + tactile click ripple for the interactive tour. */
export function TourCursor({ cursor }: { cursor: TourCursorState }) {
  return (
    <div
      className={`cm-tour-cursor${cursor.visible ? " visible" : ""}${cursor.pressing ? " pressing" : ""}`}
      style={{
        transform: `translate3d(${cursor.x}px, ${cursor.y}px, 0)`,
        transitionDuration: `${cursor.durationMs}ms, 220ms`,
      }}
      aria-hidden="true"
    >
      {cursor.rippleKey > 0 && <span key={cursor.rippleKey} className="cm-tour-ripple" />}
      <svg
        className="cm-tour-arrow"
        width="24"
        height="28"
        viewBox="0 0 24 28"
        fill="none"
      >
        <path
          d="M3.2 2.2 3.2 21.8 8.3 17.1 11.7 24.4 14.9 22.9 11.5 15.8 18.2 15.8 3.2 2.2Z"
          fill="#0d0e11"
          stroke="#ffffff"
          strokeWidth="1.65"
          strokeLinejoin="round"
        />
      </svg>
    </div>
  );
}
