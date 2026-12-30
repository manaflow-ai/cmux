// The chat header's top-right icons with motion that carries state (Thunderdome B, "animated and
// expressive"; Leo 2026-11-05 asked whether the top-right icons should be "a little more animated").
// Debug Settings `agentChat.headerMotion` picks a style; `still`, the default, is the shipped header
// with no change at all. The three others build on each other, subtle to bold:
//
// - `animated-cue`: a pressed plate that grows out of its glyph when its panel opens and shrinks back
//   into it when the panel closes, and an activity dot on Changes while the turn runs or changes wait.
//   The dot is still, as every status dot is (Leo 2026-10-21: "we need to guarantee the breathing dot
//   doesnt come back"; no-breathing-dots.test.ts).
// - `animated-spring`: the cue, plus an icon that becomes relevant (Changes after the first edit,
//   Preview when a page appears) arrives with the one spring, and the icons beside it glide over to
//   make room instead of jumping.
// - `animated-morph`: the spring, plus a click that opens a panel sends the glyph to the pane's right
//   edge, where it widens into a tab with the button's name: the diff icon becomes the Changes tab.
//   Hovering an icon previews what it opens: where the panel goes and what it shows.
//
// Every motion is transform and opacity only (composited: full refresh rate, no layout per frame),
// interruptible (a new change starts from what is on screen), and idle costs nothing: no timer, no
// frame loop, and no loop. Every motion asks
// `motionMode()`, the pane's motion gate (the host's Motion switch for the agent pane, which sets
// `--agent-motion-in` to 0 when its animations are off, `data-agent-motion`, Reduce Motion and a
// hidden page): off draws every end state at once; Reduce Motion keeps the fades and drops the travel.
import { useEffect, useLayoutEffect, useRef, type RefObject } from "react";
import { motionMode, springEasing } from "../../../ui/motion/motionMode";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { MOTION_EASE_OUT, MOTION_MS, MOTION_SPRING } from "../../../motion/scale.generated";

/** The header motion styles, in Debug Settings order. */
export const HEADER_MOTION_STYLES = ["still", "animated-cue", "animated-spring", "animated-morph"] as const;
export type HeaderMotionStyle = (typeof HEADER_MOTION_STYLES)[number];

/** The App's value, or `still` for anything else (an older App sends none). */
export function headerMotionOf(value: unknown): HeaderMotionStyle {
  return value === "still" || value === "animated-cue" || value === "animated-spring" || value === "animated-morph"
    ? value
    : "still";
}

const FULL_ARRIVAL_KEYFRAMES: Keyframe[] = [
  { transform: "scale(0.4)", opacity: 0 },
  { transform: "scale(1)", opacity: 1 },
];
const REDUCED_ARRIVAL_KEYFRAMES: Keyframe[] = [{ opacity: 0 }, { opacity: 1 }];

export const motionCues = (style: HeaderMotionStyle) => style !== "still";
export const motionSprings = (style: HeaderMotionStyle) => style === "animated-spring" || style === "animated-morph";
export const motionMorphs = (style: HeaderMotionStyle) => style === "animated-morph";

/**
 * Whether the activity dot shows, and why: on Changes while the turn runs (`working`) or changes wait
 * (`pending`); the dot looks the same for both and never moves. Nothing while there is no work or
 * Changes is not drawn.
 */
export function activityCue(
  ids: readonly string[],
  { working, hasChanges }: { working: boolean; hasChanges: boolean },
): { on: "changes"; cue: "working" | "pending" } | undefined {
  if ((!working && !hasChanges) || !ids.includes("changes")) return undefined;
  return { on: "changes", cue: working ? "working" : "pending" };
}

/** The x translation a running animation leaves on `element` (0 when none). */
function translateXOf(element: HTMLElement): number {
  const transform = getComputedStyle(element).transform;
  if (!transform || transform === "none") return 0;
  try {
    return new DOMMatrixReadOnly(transform).m41;
  } catch {
    return 0;
  }
}

/**
 * Arrivals and room-making for the icons in `host` (each `[data-quick-action]` button): a new icon
 * springs in from a dot, the ones it pushes glide from where they were drawn. Runs after each
 * render, reads only the buttons' boxes, and starts nothing when nothing moved.
 */
export function useIconArrivals(host: RefObject<HTMLElement | null>, style: HeaderMotionStyle, ids: readonly string[]) {
  // Where each icon was laid out at the last render, relative to the host (allocated lazily).
  const lefts = useRef<Map<string, number> | null>(null);
  const mounted = useRef(false);
  const activeAnimations = useRef<Set<Animation> | null>(null);
  const stopVisibility = useRef<(() => void) | undefined>(undefined);
  const clearVisibility = () => {
    stopVisibility.current?.();
    stopVisibility.current = undefined;
  };
  const cancelAllActive = () => {
    clearVisibility();
    const activeSet = activeAnimations.current;
    if (!activeSet || activeSet.size === 0) return;
    const active = Array.from(activeSet);
    activeSet.clear();
    for (let i = 0; i < active.length; i += 1) active[i]!.cancel();
  };
  const ensureVisibilityWatch = (doc: Document | undefined) => {
    const activeSet = activeAnimations.current;
    if (stopVisibility.current || !activeSet || activeSet.size === 0 || typeof doc?.addEventListener !== "function")
      return;
    stopVisibility.current = onPageVisibilityChange((hidden) => {
      if (!hidden) return;
      cancelAllActive();
      lefts.current?.clear();
      mounted.current = false;
    }, doc);
  };
  const trackAnimation = (animation: Animation, doc: Document | undefined) => {
    let activeSet = activeAnimations.current;
    if (!activeSet) {
      activeSet = new Set();
      activeAnimations.current = activeSet;
    }
    activeSet.add(animation);
    const done = () => {
      activeSet.delete(animation);
      if (activeSet.size === 0) clearVisibility();
    };
    animation.onfinish = done;
    animation.oncancel = done;
    if (animation.finished && typeof animation.finished.then === "function") {
      void animation.finished.then(done, done);
    }
    ensureVisibilityWatch(doc);
  };
  const springs = motionSprings(style);
  const key = springs ? ids.join(" ") : "";
  useLayoutEffect(() => {
    const root = host.current;
    const doc = root?.ownerDocument;
    // `still`, `animated-cue`, and hidden tabs read no boxes at all: the shipped header pays nothing.
    if (!root || !springs || isPageHidden(doc)) {
      cancelAllActive();
      lefts.current?.clear();
      mounted.current = false;
      return;
    }
    const origin = root.getBoundingClientRect().left;
    const buttons = root.querySelectorAll<HTMLElement>("[data-quick-action]");
    const before = lefts.current;
    const after = new Map<string, number>();
    const mode = mounted.current ? motionMode(doc) : "none";
    // Phase 1: read every button's computed transform and rect before mutating any animations.
    let pending: Array<{ button: HTMLElement; from?: number }> | undefined;
    for (let i = 0; i < buttons.length; i += 1) {
      const button = buttons[i]!;
      const id = button.dataset.quickAction!;
      // The box includes a running glide's offset; the layout position is without it.
      const offset = translateXOf(button);
      const laidOut = button.getBoundingClientRect().left - origin - offset;
      after.set(id, laidOut);
      if (mode === "none") continue;
      const was = before?.get(id);
      if (was === undefined) {
        if (!pending) pending = [];
        pending.push({ button });
        continue;
      }
      // Drawn at `was + offset` a moment ago; glide from there to the new place. Reduce Motion: no travel.
      const from = was + offset - laidOut;
      if (mode !== "full" || Math.abs(from) < 0.5) continue;
      if (!pending) pending = [];
      pending.push({ button, from });
    }
    // Phase 2: cancel prior animations and launch new ones with shared easing and keyframes.
    if (pending) {
      const easing = mode === "full" ? springEasing(MOTION_SPRING, MOTION_EASE_OUT, doc) : MOTION_EASE_OUT;
      const arrivalDuration = mode === "full" ? MOTION_MS.large : MOTION_MS.micro;
      const arrivalKeyframes = mode === "full" ? FULL_ARRIVAL_KEYFRAMES : REDUCED_ARRIVAL_KEYFRAMES;
      for (let i = 0; i < pending.length; i += 1) {
        const { button, from } = pending[i]!;
        const runningList = button.getAnimations();
        for (let j = 0; j < runningList.length; j += 1) runningList[j]!.cancel();
        if (from === undefined) {
          trackAnimation(button.animate(arrivalKeyframes, { duration: arrivalDuration, easing }), doc);
        } else {
          trackAnimation(
            button.animate([{ transform: `translateX(${from}px)` }, { transform: "translateX(0)" }], {
              duration: MOTION_MS.standard,
              easing,
            }),
            doc,
          );
        }
      }
    }
    lefts.current = after;
    mounted.current = true;
    ensureVisibilityWatch(doc);
    // `key` stands for `ids`: rerun only when the icons change.
    // oxlint-disable-next-line react-hooks/exhaustive-deps
  }, [key, springs, host]);

  useEffect(
    () => () => {
      cancelAllActive();
    },
    [],
  );
}

/** The ghost a morph is drawing, so a second click finishes it before starting its own. */
let ghost: { element: HTMLElement; animation: Animation; stopVisibility?: () => void } | undefined;

/**
 * Sends `button`'s glyph to the right edge of the page, where it widens into a tab named `label`
 * and fades: the panel the click opened lands there, beside the chat. Only with full motion.
 */
export function morphIntoTab(button: HTMLElement, label: string): void {
  const doc = button.ownerDocument;
  if (isPageHidden(doc) || motionMode(doc, button) !== "full") return;
  const view = doc.defaultView;
  if (!view || typeof button.animate !== "function") return;
  if (ghost) {
    ghost.stopVisibility?.();
    ghost.animation.cancel();
    ghost.element.remove();
    ghost = undefined;
  }
  const box = button.getBoundingClientRect();
  const width = 112;
  const element = doc.createElement("div");
  element.className = "acpmux-header-morph";
  element.setAttribute("aria-hidden", "true");
  const glyph = button.querySelector("[data-icon]")?.cloneNode(true);
  if (glyph) element.append(glyph);
  const name = doc.createElement("span");
  name.className = "acpmux-header-morph-label";
  name.textContent = label;
  element.append(name);
  element.style.left = `${box.left}px`;
  element.style.top = `${box.top}px`;
  element.style.width = `${width}px`;
  element.style.height = `${box.height}px`;
  doc.body.append(element);
  // To the page's right edge, the inset of the tab row's own tabs.
  const travel = Math.max(0, doc.documentElement.clientWidth - 8 - width - box.left);
  const square = `inset(0 ${width - box.width}px 0 0 round 6px)`;
  const tab = "inset(0 0 0 0 round 6px)";
  const animation = element.animate(
    [
      { transform: "translateX(0)", clipPath: square, opacity: 1, offset: 0 },
      { transform: `translateX(${travel}px)`, clipPath: tab, opacity: 1, offset: 0.7 },
      { transform: `translateX(${travel}px)`, clipPath: tab, opacity: 0, offset: 1 },
    ],
    { duration: MOTION_MS.large, easing: MOTION_EASE_OUT },
  );
  const current: { element: HTMLElement; animation: Animation; stopVisibility?: () => void } = { element, animation };
  ghost = current;
  const done = () => {
    current.stopVisibility?.();
    current.stopVisibility = undefined;
    element.remove();
    if (ghost === current) ghost = undefined;
  };
  animation.onfinish = done;
  animation.oncancel = done;
  if (typeof doc.addEventListener === "function") {
    current.stopVisibility = onPageVisibilityChange((hidden) => {
      if (!hidden) return;
      done();
      animation.cancel();
    }, doc);
  }
}
