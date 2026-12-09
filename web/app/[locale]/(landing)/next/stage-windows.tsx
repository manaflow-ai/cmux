"use client";

import { useRef, useState, type KeyboardEvent, type PointerEvent } from "react";
import { NextVideo } from "./next-video";

export type StageWindow = {
  /** Clip stem under /public/next (see NextVideo). */
  name: string;
  label: string;
  /** Position and size in the stage's 920x540 window space (DesktopStage). */
  x: number;
  y: number;
  width: number;
  height: number;
};

type Drag = {
  index: number;
  pointerX: number;
  pointerY: number;
  startX: number;
  startY: number;
  /** Screen px per stage px (DesktopStage scales its window space). */
  scale: number;
  /** How far the window may move on screen, in screen px. */
  minDx: number;
  maxDx: number;
  minDy: number;
  maxDy: number;
};

// Recordings are 3440x2160 captures: the composer demo is encoded at
// 2200x1382, the rest at 1720x1080 (see NextVideo for the files).
function clipSize(name: string) {
  return name === "demo" ? { width: 2200, height: 1382 } : { width: 1720, height: 1080 };
}

// The room a window has on the painted desktop: below the menu bar, above
// the Dock, inside the desktop's edges.
function dragBounds(win: HTMLElement) {
  const desktop = win.closest(".sc-desktop");
  if (!desktop) return null;
  const area = desktop.getBoundingClientRect();
  const top = desktop.querySelector(".sc-menubar")?.getBoundingClientRect().bottom ?? area.top;
  const bottom = desktop.querySelector(".sc-dock")?.getBoundingClientRect().top ?? area.bottom;
  const rect = win.getBoundingClientRect();
  return {
    scale: rect.width / win.offsetWidth,
    minDx: area.left - rect.left,
    maxDx: area.right - rect.right,
    minDy: top + 2 - rect.top,
    maxDy: bottom - 4 - rect.bottom,
  };
}

const clamp = (value: number, min: number, max: number) =>
  Math.min(Math.max(value, Math.min(min, 0)), Math.max(max, 0));

/**
 * Real cmux NEXT recordings as windows on a DesktopStage desktop. Drag a
 * window to move it (it stays between the menu bar and the Dock); clicking
 * or focusing one brings it to the front, like macOS.
 */
export function StageWindows({ windows }: { windows: StageWindow[] }) {
  const [positions, setPositions] = useState(() => windows.map(({ x, y }) => ({ x, y })));
  // Back to front: the last index is the focused window.
  const [order, setOrder] = useState(() => windows.map((_, index) => index));
  const drag = useRef<Drag | null>(null);
  const front = order[order.length - 1];

  const raise = (index: number) =>
    setOrder((current) =>
      current[current.length - 1] === index
        ? current
        : [...current.filter((i) => i !== index), index],
    );

  const onPointerDown = (index: number) => (event: PointerEvent<HTMLDivElement>) => {
    raise(index);
    // Under reduced motion each clip shows its controls; let them work.
    const target = event.target as HTMLElement;
    if (event.button !== 0 || (target instanceof HTMLVideoElement && target.controls)) return;
    const bounds = dragBounds(event.currentTarget);
    if (!bounds) return;
    event.preventDefault();
    event.currentTarget.setPointerCapture(event.pointerId);
    drag.current = {
      index,
      pointerX: event.clientX,
      pointerY: event.clientY,
      startX: positions[index].x,
      startY: positions[index].y,
      ...bounds,
    };
  };

  const onPointerMove = (event: PointerEvent<HTMLDivElement>) => {
    const current = drag.current;
    if (!current) return;
    const dx = clamp(event.clientX - current.pointerX, current.minDx, current.maxDx);
    const dy = clamp(event.clientY - current.pointerY, current.minDy, current.maxDy);
    setPositions((all) =>
      all.map((position, i) =>
        i === current.index
          ? { x: current.startX + dx / current.scale, y: current.startY + dy / current.scale }
          : position,
      ),
    );
  };

  const endDrag = () => {
    drag.current = null;
  };

  const onKeyDown = (index: number) => (event: KeyboardEvent<HTMLDivElement>) => {
    if (event.key === "Enter" || event.key === " ") {
      event.preventDefault();
      raise(index);
    }
  };

  return (
    <>
      {windows.map((win, index) => (
        <div
          key={win.name}
          role="button"
          tabIndex={0}
          aria-label={win.label}
          aria-pressed={index === front}
          className={`sc-win sc-win-video sc-win-drag${index === front ? "" : " is-back"}`}
          style={{
            left: positions[index].x,
            top: positions[index].y,
            width: win.width,
            height: win.height,
            zIndex: order.indexOf(index) + 1,
          }}
          onPointerDown={onPointerDown(index)}
          onPointerMove={onPointerMove}
          onPointerUp={endDrag}
          onPointerCancel={endDrag}
          onFocus={() => raise(index)}
          onKeyDown={onKeyDown(index)}
        >
          <NextVideo
            name={win.name}
            label={win.label}
            {...clipSize(win.name)}
            className="block h-full w-full object-cover"
          />
        </div>
      ))}
    </>
  );
}
