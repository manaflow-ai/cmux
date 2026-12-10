"use client";

import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  useSyncExternalStore,
  type CSSProperties,
  type ReactNode,
  type RefObject,
} from "react";
import { WallpaperPicker } from "./wallpaper";

export type SceneStep<T> = {
  id: string;
  durationMs: number;
  state: T;
};

export type SceneSpec<T> = {
  id: string;
  title: string;
  width: number;
  height: number;
  /** Rich keyframe shown on SSR and under prefers-reduced-motion. */
  staticStepIndex: number;
  steps: readonly SceneStep<T>[];
};

export type MacroCamera = {
  perspective?: number;
  rotateX?: number;
  rotateY?: number;
  rotateZ?: number;
  scale?: number;
  translateX?: number;
  translateY?: number;
  origin?: string;
  /**
   * A point on the plane (canvas px) the camera centers on and turns around,
   * so it stays in focus while the rest falls off. Changing it between steps
   * glides the camera there.
   */
  focusX?: number;
  focusY?: number;
};

const REDUCED_MOTION_QUERY = "(prefers-reduced-motion: reduce)";

function subscribeReducedMotion(onChange: () => void) {
  const query = window.matchMedia(REDUCED_MOTION_QUERY);
  query.addEventListener("change", onChange);
  return () => query.removeEventListener("change", onChange);
}

function readReducedMotion() {
  return window.matchMedia(REDUCED_MOTION_QUERY).matches;
}

function readServerReducedMotion(): boolean | null {
  return null;
}

export type ScenePlayback<T> = {
  stageRef: RefObject<HTMLDivElement | null>;
  step: SceneStep<T>;
  stepIndex: number;
  totalSteps: number;
  isPlaying: boolean;
  paused: boolean;
  togglePause: () => void;
  replay: () => void;
  jumpTo: (index: number) => void;
};

/**
 * Declarative timeline runner for component-built cmux snippets and macro shots.
 * Auto-plays only while visible in the viewport, freezes on staticStepIndex
 * during SSR and under prefers-reduced-motion, and supports pause/replay.
 */
export function useScenePlayer<T>(
  spec: SceneSpec<T>,
  /** Called each time the last step finishes, before the run starts over. */
  onEnd?: () => void,
): ScenePlayback<T> {
  const onEndRef = useRef(onEnd);
  useEffect(() => {
    onEndRef.current = onEnd;
  });
  const stageRef = useRef<HTMLDivElement>(null);
  const reducedMotion = useSyncExternalStore<boolean | null>(
    subscribeReducedMotion,
    readReducedMotion,
    readServerReducedMotion,
  );
  const canAnimate = reducedMotion === false;

  const [inView, setInView] = useState(false);
  const [paused, setPaused] = useState(false);
  const [hasStarted, setHasStarted] = useState(false);
  const [stepIndex, setStepIndex] = useState(spec.staticStepIndex);
  const [runNonce, setRunNonce] = useState(0);

  useEffect(() => {
    const el = stageRef.current;
    if (!el || typeof IntersectionObserver === "undefined") {
      return;
    }
    const observer = new IntersectionObserver(
      (entries) => {
        const visible = entries.some((entry) => entry.isIntersecting);
        setInView(visible);
        if (visible) {
          setHasStarted((started) => {
            if (!started) {
              setStepIndex(0);
              return true;
            }
            return started;
          });
        }
      },
      { rootMargin: "140px 0px" },
    );
    observer.observe(el);
    return () => observer.disconnect();
  }, []);

  const isPlaying = canAnimate && inView && !paused;
  const effectiveIndex = canAnimate && hasStarted ? stepIndex : spec.staticStepIndex;

  useEffect(() => {
    if (!isPlaying || spec.steps.length <= 1) return;
    const current = spec.steps[effectiveIndex] ?? spec.steps[0];
    const timer = setTimeout(() => {
      if (effectiveIndex === spec.steps.length - 1) onEndRef.current?.();
      setStepIndex((idx) => (idx + 1) % spec.steps.length);
    }, current.durationMs);
    return () => clearTimeout(timer);
  }, [isPlaying, effectiveIndex, runNonce, spec.steps]);

  const togglePause = useCallback(() => {
    setHasStarted(true);
    setPaused((prev) => !prev);
  }, []);

  const replay = useCallback(() => {
    setHasStarted(true);
    setPaused(false);
    setStepIndex(0);
    setRunNonce((n) => n + 1);
  }, []);

  const jumpTo = useCallback(
    (index: number) => {
      const clamped = Math.max(0, Math.min(spec.steps.length - 1, index));
      setHasStarted(true);
      setStepIndex(clamped);
      setRunNonce((n) => n + 1);
    },
    [spec.steps.length],
  );

  return {
    stageRef,
    step: spec.steps[effectiveIndex] ?? spec.steps[0],
    stepIndex: effectiveIndex,
    totalSteps: spec.steps.length,
    isPlaying,
    paused,
    togglePause,
    replay,
    jumpTo,
  };
}

function PauseGlyph() {
  return (
    <svg width="8" height="10" viewBox="0 0 10 12" fill="currentColor" aria-hidden="true">
      <rect x="1.2" y="1" width="2.5" height="10" rx="0.9" />
      <rect x="6.3" y="1" width="2.5" height="10" rx="0.9" />
    </svg>
  );
}

function PlayGlyph() {
  return (
    <svg width="8" height="10" viewBox="0 0 11 12" fill="currentColor" aria-hidden="true">
      <path d="M1.6 1.15a.8.8 0 0 1 1.2-.68l7.2 4.85a.8.8 0 0 1 0 1.36L2.8 11.53a.8.8 0 0 1-1.2-.68V1.15Z" />
    </svg>
  );
}

/** Height per width of a stage on a phone (see Macro3DStage). */
const TALL_RATIO = 0.82;

/**
 * Viewport for component-built cmux UI snippets. Scales an invariant
 * width x height canvas with zero CLS and shows all of it, flat and still:
 * no camera zoom, tilt, pan or blur, so what changes between steps is the
 * UI itself and it stays easy to read. Scenes may still pass a camera; it
 * is ignored. A single subtle pause control sits bottom-right.
 */
export function Macro3DStage({
  stageRef,
  width,
  height,
  label,
  tone = "dark",
  paused,
  onTogglePause,
  className,
  children,
}: {
  stageRef: RefObject<HTMLDivElement | null>;
  width: number;
  height: number;
  label: string;
  tone?: "dark" | "light";
  /** Ignored: the stage stays flat and still. */
  camera?: MacroCamera;
  focalPoint?: string;
  paused: boolean;
  onTogglePause: () => void;
  className?: string;
  children: ReactNode;
}) {
  // Wide stages show the whole canvas. On a phone the canvas would shrink
  // past reading, so the stage gets a taller frame and crops the sides
  // around the middle, where each scene keeps what matters.
  const [fit, setFit] = useState({ scale: 1, offsetX: 0, tall: false });

  useLayoutEffect(() => {
    const el = stageRef.current;
    if (!el) return;
    const measure = () => {
      const w = el.clientWidth;
      if (w <= 0) return;
      const tall = w < 640;
      const scale = tall ? (w * TALL_RATIO) / height : w / width;
      setFit({ scale, offsetX: tall ? (w - width * scale) / 2 : 0, tall });
    };
    measure();
    const ro = new ResizeObserver(measure);
    ro.observe(el);
    return () => ro.disconnect();
  }, [stageRef, width, height]);

  return (
    <div
      ref={stageRef}
      className={`macro-viewport is-${tone}${className ? ` ${className}` : ""}`}
      style={{ aspectRatio: fit.tall ? `1 / ${TALL_RATIO}` : `${width} / ${height}` }}
      role="region"
      aria-label={label}
    >
      <div
        className="macro-canvas"
        style={{
          width,
          height,
          transform: `translateX(${fit.offsetX}px) scale(${fit.scale})`,
        }}
      >
        <div className="macro-plane">{children}</div>
      </div>

      <WallpaperPicker className="macro-wall-picker" />
      <button
        type="button"
        className="macro-pause-btn"
        aria-label={paused ? "Play animation" : "Pause animation"}
        aria-pressed={paused}
        title={paused ? "Play" : "Pause"}
        onClick={onTogglePause}
      >
        {paused ? <PlayGlyph /> : <PauseGlyph />}
      </button>
    </div>
  );
}
