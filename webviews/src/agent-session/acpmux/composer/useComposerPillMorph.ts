import { useCallback, useLayoutEffect, useRef, useState } from "react";
import { springCurve, type SpringParameters } from "../../../files-panel-motion";
import { motionMode } from "../../../ui/motion/motionMode";

/**
 * Critically damped springs tuned to the 120fps reference pill-to-card morph:
 * - Expand (`52px -> 125px`): ~220ms visible rest, fast initial impulse (~50% by 50ms), zero bounce.
 * - Collapse (`125px -> 52px`): ~195ms visible rest, slightly crisper return, zero bounce.
 */
export const PILL_MORPH_EXPAND_SPRING: SpringParameters = { response: 0.165, dampingFraction: 1 };
export const PILL_MORPH_COLLAPSE_SPRING: SpringParameters = { response: 0.145, dampingFraction: 1 };

const MIN_DELTA_PX = 0.5;
/** Threshold ratio of editor content height to single-line height that promotes the pill to a card. */
const MULTILINE_LINE_RATIO = 1.55;
/** Hysteresis ratio below which a wrapped draft returns to single-line pill mode. */
const SINGLELINE_LINE_RATIO = 1.3;

const MORPH_PART_SELECTORS = [
  ".acpmux-composer-field-menu",
  ".nt-field-slot",
  ".acpmux-composer-plus",
  ".nt-split-plus",
  ".acpmux-composer-foot",
  ".nt-foot",
  ".acpmux-composer-actions",
  ".nt-pickers",
] as const;

type RectSnapshot = {
  boxHeight: number;
  parts: Map<HTMLElement, DOMRect>;
};

function snapshotParts(box: HTMLElement): RectSnapshot {
  const parts = new Map<HTMLElement, DOMRect>();
  for (const selector of MORPH_PART_SELECTORS) {
    const found = box.querySelectorAll<HTMLElement>(selector);
    for (const el of found) {
      if (parts.has(el)) continue;
      const rect = el.getBoundingClientRect();
      if (rect.width > 0 || rect.height > 0) parts.set(el, rect);
    }
  }
  return {
    boxHeight: box.getBoundingClientRect().height,
    parts,
  };
}

/**
 * Plays a synchronized critically damped FLIP spring across the composer box height and its
 * gliding inner parts (field, `+`, chips, actions) when crossing the single-line <-> multi-line
 * boundary. Everything shares `document.timeline.currentTime` so the container and inner toolbar
 * move as one rigid motion with zero frame drift.
 */
export function playPillMorphFlip(
  box: HTMLElement,
  before: RectSnapshot,
  expanding: boolean,
): (() => void) | undefined {
  if (typeof box.animate !== "function") return undefined;
  if (motionMode(box.ownerDocument) !== "full") return undefined;
  const afterBoxHeight = box.getBoundingClientRect().height;
  const heightDelta = afterBoxHeight - before.boxHeight;
  const spring = expanding ? PILL_MORPH_EXPAND_SPRING : PILL_MORPH_COLLAPSE_SPRING;
  const { durationMs, progress } = springCurve(spring);
  const animations: Animation[] = [];
  const startTime = box.ownerDocument.timeline?.currentTime;

  if (Math.abs(heightDelta) >= MIN_DELTA_PX) {
    const heightFrames: Keyframe[] = progress.map((value, index) => ({
      offset: index / (progress.length - 1),
      height: `${Math.round((before.boxHeight + heightDelta * value) * 100) / 100}px`,
    }));
    const boxAnim = box.animate(heightFrames, { duration: durationMs, easing: "linear" });
    if (typeof startTime === "number") boxAnim.startTime = startTime;
    animations.push(boxAnim);
  }

  for (const [el, prev] of before.parts) {
    if (!el.isConnected || typeof el.animate !== "function") continue;
    const next = el.getBoundingClientRect();
    const dx = prev.left - next.left;
    const dy = prev.top - next.top;
    if (Math.abs(dx) < MIN_DELTA_PX && Math.abs(dy) < MIN_DELTA_PX) continue;
    const partFrames: Keyframe[] = progress.map((value, index) => {
      const remain = 1 - value;
      return {
        offset: index / (progress.length - 1),
        transform: `translate3d(${Math.round(dx * remain * 100) / 100}px, ${Math.round(dy * remain * 100) / 100}px, 0)`,
      };
    });
    const partAnim = el.animate(partFrames, { duration: durationMs, easing: "linear" });
    if (typeof startTime === "number") partAnim.startTime = startTime;
    animations.push(partAnim);
  }

  if (animations.length === 0) return undefined;
  box.setAttribute("data-pill-morphing", "true");
  let active = animations.length;
  const finishOne = () => {
    active -= 1;
    if (active <= 0) box.removeAttribute("data-pill-morphing");
  };
  for (const anim of animations) {
    anim.addEventListener("finish", finishOne, { once: true });
    anim.addEventListener("cancel", finishOne, { once: true });
  }
  return () => {
    for (const anim of animations) {
      try {
        anim.cancel();
      } catch {
        // Already settled.
      }
    }
    box.removeAttribute("data-pill-morphing");
  };
}

export type ComposerPillMorphOptions = {
  /** Whether Variants B / C pill-to-card morph is active. */
  enabled: boolean;
  /** The composer card element (`.acpmux-composer-box` or `.nt-box`). */
  box: HTMLElement | null;
  /** Current draft text (used strictly to check `\n` and emptiness — zero per-keystroke layout reads). */
  value: string;
  /** Forces multi-line card mode when attachments, banners, or overlays are present. */
  forceCard: boolean;
};

export type ComposerPillMorphState = {
  /** True when rendered as a multi-line card; false when rendered as a compact single-line pill. */
  multiline: boolean;
  /** True when the user clicked the top-right expand (`⤢`) affordance. */
  expanded: boolean;
  toggleExpanded: () => void;
};

/**
 * Tracks single-line pill <-> multi-line card state with zero per-keystroke forced layout reads
 * and runs a synchronized FLIP spring whenever the composer crosses the pill <-> card boundary.
 */
export function useComposerPillMorph({
  enabled,
  box,
  value,
  forceCard,
}: ComposerPillMorphOptions): ComposerPillMorphState {
  const hasNewline = value.includes("\n");
  const isEmpty = !/\S/.test(value) && !hasNewline;
  const [wrapped, setWrapped] = useState(false);
  const [expanded, setExpanded] = useState(false);

  const multiline = enabled ? forceCard || hasNewline || wrapped || expanded : true;
  const effectiveExpanded = enabled && multiline && !isEmpty ? expanded : false;

  const prevMultilineRef = useRef<boolean | null>(null);
  const snapshotRef = useRef<RectSnapshot | null>(null);
  const cancelRef = useRef<(() => void) | undefined>(undefined);

  // Reset wrap and expanded flags once the draft clears back to empty.
  useLayoutEffect(() => {
    if (!enabled || !isEmpty) return;
    setWrapped(false);
    setExpanded(false);
  }, [enabled, isEmpty]);

  // Observe the ProseMirror root via ResizeObserver (never synchronous layout on keystroke) so
  // soft line-wraps also smoothly promote the single-line pill to a multi-line card.
  useLayoutEffect(() => {
    if (!enabled || !box || typeof ResizeObserver !== "function") return;
    const editorRoot = box.querySelector<HTMLElement>(".acpmux-md-root");
    if (!editorRoot) return;
    const checkWrap = () => {
      const view = editorRoot.ownerDocument?.defaultView;
      if (!view) return;
      const style = view.getComputedStyle(editorRoot);
      const lineHeight = Number.parseFloat(style.lineHeight) || 20;
      const height = editorRoot.getBoundingClientRect().height;
      setWrapped((prev) => {
        if (!prev && height >= lineHeight * MULTILINE_LINE_RATIO) {
          snapshotRef.current = snapshotParts(box);
          return true;
        }
        if (prev && height <= lineHeight * SINGLELINE_LINE_RATIO) {
          snapshotRef.current = snapshotParts(box);
          return false;
        }
        return prev;
      });
    };
    const observer = new ResizeObserver(checkWrap);
    observer.observe(editorRoot);
    return () => observer.disconnect();
  }, [enabled, box]);

  // Capture geometry immediately before a newline/attachment-driven state flip paints, and play
  // the synchronized FLIP spring once `data-composer-multiline` updates in DOM.
  useLayoutEffect(() => {
    if (!enabled || !box) {
      prevMultilineRef.current = null;
      snapshotRef.current = null;
      cancelRef.current?.();
      cancelRef.current = undefined;
      return;
    }
    const prev = prevMultilineRef.current;
    prevMultilineRef.current = multiline;
    if (prev === null || prev === multiline) {
      snapshotRef.current = snapshotParts(box);
      return;
    }
    cancelRef.current?.();
    const before = snapshotRef.current;
    if (before) {
      cancelRef.current = playPillMorphFlip(box, before, multiline);
    }
    snapshotRef.current = snapshotParts(box);
  }, [enabled, box, multiline]);

  // Clean up any in-flight animations on unmount.
  useLayoutEffect(
    () => () => {
      cancelRef.current?.();
      cancelRef.current = undefined;
    },
    [],
  );

  const toggleExpanded = useCallback(() => {
    if (box) snapshotRef.current = snapshotParts(box);
    setExpanded((prev) => !prev);
  }, [box]);

  return {
    multiline,
    expanded: effectiveExpanded,
    toggleExpanded,
  };
}
