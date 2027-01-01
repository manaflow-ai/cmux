// A one-line label that is cut short scrolls once to show its end while the pointer rests on it (or
// it has keyboard focus): the tabs' and the workspace sidebar's marquee (ui/titleFade.ts, the port of
// cmux-next's MotionMarquee), for labels that clip with an ellipsis in place. Leo, 2026-11-27, on
// "m5pro-24...." and a cut subagent title in the composer: "let's also just do a proper 'it shows all
// the way, and when you hover it pushes to the left maybe? we have any animations for that?".
//
// Nothing about the label changes at rest: it keeps its box, its ellipsis and its DOM. While it
// scrolls, `data-marquee` turns its ellipsis off (hoverMarquee.css) and one Web Animation moves its
// first line left by `text-indent`, so a label drawn by React (a TextRoll cell's words, a chip's name)
// needs no inner element. Same clock as the tabs: after 0.6 s at rest it scrolls at 40 px/s until its
// last glyph meets its end, holds 1.2 s, and comes back; leaving springs it back from where it is.
// Reduce Motion or the agent motion policy `off` never starts one. A label that fits never moves.
import { prefersReducedMotion } from "./mediaQuery";
import { observeRootAttributes } from "./rootAttributeObserver";
import { isPageHidden, onPageVisibilityChange } from "./visibleInterval";
import { useEffect, useEffectEvent, type RefObject } from "react";
import { MOTION_SPRINGS, springCurve } from "../files-panel-motion";
import { marqueeKeyframes, marqueeTiming } from "./titleFade";
import "./hoverMarquee.css";

/** Ambient: never holds a gallery step (gallery/frame/experimentRunner.ts), as the tree's marquee. */
export const HOVER_MARQUEE_ID = "cmux-ambient:marquee";

const MOTION_ATTRS = ["data-agent-motion"] as const;
const reducedMotion = (doc: Document) => prefersReducedMotion(doc.defaultView);
const motionOff = (doc: Document) => doc.documentElement.dataset.agentMotion === "off";

function removeRunning(list: { line: HTMLElement; animation: Animation }[], target: Animation): void {
  for (let i = 0; i < list.length; i += 1) {
    if (list[i]!.animation === target) {
      list.splice(i, 1);
      return;
    }
  }
}

function toTextIndentKeyframes(keyframes: Keyframe[]): Keyframe[] {
  const out: Keyframe[] = [];
  for (let i = 0; i < keyframes.length; i += 1) {
    const src = keyframes[i]!;
    const tr = String(src.translate);
    const space = tr.indexOf(" ");
    const dst: Keyframe = { textIndent: space < 0 ? tr : tr.slice(0, space) };
    for (const key in src) {
      if (key !== "translate" && Object.hasOwn(src, key)) dst[key] = src[key];
    }
    out.push(dst);
  }
  return out;
}

/** How far `line`'s words run past its box, in px (0 when they fit). */
export function marqueeTravel(line: HTMLElement): number {
  const over = line.scrollWidth - line.clientWidth;
  return over > 0.5 ? Math.ceil(over) : 0;
}

/**
 * Runs the marquee on the clipped labels `lines()` names while the pointer is on `target` or focus
 * is inside it. Returns the cleanup.
 */
export function attachHoverMarquee(target: HTMLElement, lines: () => readonly HTMLElement[]): () => void {
  const doc = target.ownerDocument;
  let running: { line: HTMLElement; animation: Animation }[] = [];
  let hovered = false;
  let focused = false;

  const settle = (line: HTMLElement, animation: Animation) => {
    animation.cancel();
    delete line.dataset.marquee;
  };

  const stop = (animated: boolean) => {
    const was = running;
    running = [];
    if (was.length === 0) return;
    const canAnimate = animated && !motionOff(doc) && !reducedMotion(doc);
    const readStyle = doc.defaultView?.getComputedStyle?.bind(doc.defaultView) ?? getComputedStyle;
    // Phase 1: read current textIndent across all running lines while layout is clean.
    const shownPositions = canAnimate
      ? was.map(({ line }) => Number.parseFloat(readStyle(line).textIndent) || 0)
      : null;
    const curve = canAnimate ? springCurve(MOTION_SPRINGS.disappear) : null;
    // Phase 2: cancel existing animations and start return springs without write -> read thrash.
    for (let i = 0; i < was.length; i += 1) {
      const { line, animation } = was[i]!;
      settle(line, animation);
      const shown = shownPositions ? shownPositions[i]! : 0;
      if (!curve || Math.abs(shown) <= 0.5) continue;
      line.dataset.marquee = "";
      const back = line.animate(
        curve.progress.map((value, index) => ({
          offset: index / (curve.progress.length - 1),
          textIndent: `${Math.round(shown * (1 - value) * 100) / 100}px`,
        })),
        { duration: curve.durationMs, easing: "linear", id: HOVER_MARQUEE_ID },
      );
      running.push({ line, animation: back });
      back.onfinish = () => {
        removeRunning(running, back);
        delete line.dataset.marquee;
      };
    }
  };

  const start = () => {
    stop(false);
    if (motionOff(doc)) return;
    const reduce = reducedMotion(doc);
    const candidates = lines();
    // Phase 1: measure all candidate lines before writing dataset.marquee or starting animations.
    const plans: Array<{
      line: HTMLElement;
      keyframes: Keyframe[];
      duration: number;
      delayMs: number;
    }> = [];
    for (let i = 0; i < candidates.length; i += 1) {
      const line = candidates[i]!;
      const travel = marqueeTravel(line);
      const timing = marqueeTiming(travel, reduce);
      if (!timing) continue;
      const { keyframes, duration } = marqueeKeyframes(travel, timing);
      plans.push({
        line,
        keyframes: toTextIndentKeyframes(keyframes),
        duration,
        delayMs: timing.delayMs,
      });
    }
    // Phase 2: apply dataset.marquee and start animations in one write pass.
    for (let i = 0; i < plans.length; i += 1) {
      const { line, keyframes, duration, delayMs } = plans[i]!;
      line.dataset.marquee = "";
      const animation = line.animate(keyframes, { duration, delay: delayMs, id: HOVER_MARQUEE_ID });
      animation.onfinish = () => {
        removeRunning(running, animation);
        delete line.dataset.marquee;
      };
      running.push({ line, animation });
    }
  };

  const update = () => (hovered || focused ? start() : stop(true));
  const onEnter = () => {
    hovered = true;
    update();
  };
  const onLeave = () => {
    hovered = false;
    update();
  };
  const onFocusIn = () => {
    focused = target.matches(":focus-within");
    if (focused && !hovered) update();
  };
  const onFocusOut = (event: FocusEvent) => {
    if (event.relatedTarget instanceof Node && target.contains(event.relatedTarget)) return;
    focused = false;
    if (!hovered) update();
  };
  let attached = false;
  let stopPolicy: (() => void) | undefined;
  const attach = () => {
    if (attached) return;
    attached = true;
    // A policy change mid-scroll (`ui.animationSpeed: off`) stops it at once.
    stopPolicy = observeRootAttributes(doc, MOTION_ATTRS, () => {
      if (motionOff(doc)) stop(false);
    });
    target.addEventListener("pointerenter", onEnter);
    target.addEventListener("pointerleave", onLeave);
    target.addEventListener("focusin", onFocusIn);
    target.addEventListener("focusout", onFocusOut);
  };
  const detach = () => {
    hovered = false;
    focused = false;
    stop(false);
    if (!attached) return;
    attached = false;
    stopPolicy?.();
    stopPolicy = undefined;
    target.removeEventListener("pointerenter", onEnter);
    target.removeEventListener("pointerleave", onLeave);
    target.removeEventListener("focusin", onFocusIn);
    target.removeEventListener("focusout", onFocusOut);
  };
  if (!isPageHidden(doc)) attach();
  const unsubscribe = onPageVisibilityChange((hidden) => {
    if (hidden) detach();
    else attach();
  }, doc);
  return () => {
    unsubscribe();
    detach();
  };
}

/** `attachHoverMarquee` on `target`'s element, for its lifetime. `lines` reads the labels from it. */
export function useHoverMarquee(
  target: RefObject<HTMLElement | null>,
  lines: (target: HTMLElement) => readonly HTMLElement[],
): void {
  const readLines = useEffectEvent(lines);
  useEffect(() => {
    const node = target.current;
    if (!node || typeof node.animate !== "function") return undefined;
    return attachHoverMarquee(node, () => readLines(node));
  }, [target]);
}
