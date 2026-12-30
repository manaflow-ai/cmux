// Chat switch choreography (chatSwitch.experiment.ts; Leo, 2026-11-01: "honestly i just want to be
// able to be able to eventually play full-on animations like this"). When the pane opens another
// chat, the transcript's visible rows, the chat title and Session Info's body move as one short
// performance on one spring, instead of the transcript fading alone (a cold open) or nothing moving
// (a cached one).
//
// Rules it keeps (leo-workspace design/motion-and-polish.md): transform and opacity only, so every
// frame is the compositor's; everything settled within the 240 ms ceiling; the switch itself is not
// delayed (the new chat is in the DOM on the frame the switch lands, the motion plays over it);
// interruptible: a switch during a switch starts each element from where it is now. No timer,
// observer or frame loop: Web Animations that finish on their own, and stop() cancels them (the
// transcript calls it on the next switch and on unmount). Motion off or a zero motion token: nothing.
// Reduce Motion: the same elements fade, with no travel.
import { prefersReducedMotion } from "../../ui/mediaQuery";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { MOTION_MS, MOTION_SPRING } from "../../motion/scale.generated";
import { springEasing } from "../../ui/motion/motionMode";
import { motionToken } from "../../ui/motion/motionTokens";
import { entranceAllowed } from "../shared/pageReveal";
import type { ChatSwitchArm } from "./chatSwitch.experiment";

/** One spring for every part (critically damped, a touch of settle): the motion scale's spring. */
export const SWITCH_SPRING = MOTION_SPRING;
/** Rows staggered at most: past that the remaining rows move with the last. */
const MAX_STAGGERED_ROWS = 8;
const STAGGER_MS = 16;
const RISE_PX = 6;
const SIDE_PX = 8;

const FADE_FROM: Keyframe = { opacity: 0 };
const FADE_TO: Keyframe = { opacity: 1 };
const DEPTH_FROM: Keyframe = { opacity: 0, transform: "scale(0.985)" };
const TRANSFORM_TO: Keyframe = { opacity: 1, transform: "none" };
const RISE_FROM: Keyframe = { opacity: 0, transform: `translateY(${RISE_PX}px)` };
const TITLE_RISE_FROM: Keyframe = { opacity: 0, transform: `translateY(${-RISE_PX / 2}px)` };
const SIDE_FROM: Keyframe = { opacity: 0, transform: `translateX(${SIDE_PX}px)` };

function compareMeasuredDesc(a: { top: number }, b: { top: number }): number {
  return b.top - a.top;
}

export type ChatSwitchPlay = { stop(): void; readonly animations: readonly Animation[] };

type Part = { element: Element; delay: number; duration: number; from: Keyframe; to: Keyframe };

/** Whether the host lets the pane move: not off, not a zero fade-in token, page shown. */
function motionMode(doc: Document): "full" | "reduced" | "none" {
  const root = doc.documentElement;
  const view = doc.defaultView;
  if (!view || isPageHidden(doc) || !entranceAllowed(doc)) return "none";
  if (root.dataset.cmuxMotion === "off") return "none";
  const token = motionToken(root, "--agent-motion-in", doc);
  if (token && !(Number.parseFloat(token) > 0)) return "none";
  if (root.dataset.cmuxMotion === "reduced" || prefersReducedMotion(view)) return "reduced";
  return "full";
}

/** The rows on screen in the scroller, bottom first (the reading position settles first). */
function visibleRows(scroller: HTMLElement): { row: HTMLElement; top: number }[] {
  const view = scroller.getBoundingClientRect();
  const measured: { row: HTMLElement; top: number }[] = [];
  const nodes = scroller.querySelectorAll<HTMLElement>(".acpmux-row");
  for (let i = 0; i < nodes.length; i += 1) {
    const row = nodes[i]!;
    const box = row.getBoundingClientRect();
    if (box.height > 0 && box.bottom > view.top && box.top < view.bottom) {
      measured.push({ row, top: box.top });
    }
  }
  if (measured.length > 1) measured.sort(compareMeasuredDesc);
  return measured;
}

/** The parts each arm moves, read in one pass (no layout writes until every rect is read). */
export function chatSwitchParts(scroller: HTMLElement, arm: Exclude<ChatSwitchArm, "off">, reduced: boolean): Part[] {
  const doc = scroller.ownerDocument;
  const title = doc.querySelector(".acpmux-thread-title");
  const info = doc.querySelector("aside.acpmux-session-info .acpmux-session-info__body");
  const parts: Part[] = [];
  if (arm === "fade" || reduced) {
    parts.push({ element: scroller, delay: 0, duration: MOTION_MS.micro, from: FADE_FROM, to: FADE_TO });
    if (title) parts.push({ element: title, delay: 0, duration: MOTION_MS.micro, from: FADE_FROM, to: FADE_TO });
    if (info) parts.push({ element: info, delay: 0, duration: MOTION_MS.micro, from: FADE_FROM, to: FADE_TO });
    return parts;
  }
  if (arm === "depth") {
    const duration = MOTION_MS.standard;
    parts.push({ element: scroller, delay: 0, duration, from: DEPTH_FROM, to: TRANSFORM_TO });
    if (title) parts.push({ element: title, delay: 0, duration, from: FADE_FROM, to: FADE_TO });
    if (info) parts.push({ element: info, delay: 0, duration, from: SIDE_FROM, to: TRANSFORM_TO });
    return parts;
  }
  // Stagger: the title at once, the rows from the bottom up, Session Info after the first rows.
  const duration = MOTION_MS.standard;
  if (title)
    parts.push({
      element: title,
      delay: 0,
      duration: MOTION_MS.micro,
      from: TITLE_RISE_FROM,
      to: TRANSFORM_TO,
    });
  const rows = visibleRows(scroller);
  for (let index = 0; index < rows.length; index += 1) {
    const delay = Math.min(index, MAX_STAGGERED_ROWS - 1) * STAGGER_MS;
    parts.push({
      element: rows[index]!.row,
      delay,
      // Every row lands on the move step's last frame, however late it started: the eighth row's
      // 112 ms start and 124 ms run ended at 236 ms, 56 ms after the first (Leo 2026-11-10: "the slow
      // animations"; 2026-11-05: "everything moves as one").
      duration: duration - delay,
      from: RISE_FROM,
      to: TRANSFORM_TO,
    });
  }
  if (info)
    parts.push({
      element: info,
      delay: STAGGER_MS * 2,
      duration: duration - STAGGER_MS,
      from: SIDE_FROM,
      to: TRANSFORM_TO,
    });
  return parts;
}

/** The value an element is drawn at now (mid-animation included), for an interrupted start. */
function current(element: Element, from: Keyframe): Keyframe {
  const style = element.ownerDocument.defaultView!.getComputedStyle(element);
  const now: Keyframe = {};
  if ("opacity" in from) now.opacity = Number(style.opacity);
  if ("transform" in from) now.transform = style.transform === "none" ? "none" : style.transform;
  return now;
}

/**
 * Plays the switch on `scroller` (the transcript's `.acpmux-scroll`) and the pane around it. `previous`
 * is the last play, still running or not: an element it moves starts from where it is drawn now.
 */
export function playChatSwitch(
  scroller: HTMLElement | null,
  arm: ChatSwitchArm,
  previous?: ChatSwitchPlay,
): ChatSwitchPlay | undefined {
  if (!scroller || arm === "off" || typeof scroller.animate !== "function") {
    previous?.stop();
    return undefined;
  }
  const mode = motionMode(scroller.ownerDocument);
  if (mode === "none") {
    previous?.stop();
    return undefined;
  }
  const parts = chatSwitchParts(scroller, arm, mode === "reduced");
  // Read where a part still moving is drawn before anything is cancelled (no write between reads).
  // Only a part still in flight starts from its drawn value; one whose motion finished (or never
  // started) is drawn at rest, so reading it would animate between equal values: no motion.
  let moving: Set<Element | null | undefined> | undefined;
  const prevAnimations = previous?.animations;
  if (prevAnimations && prevAnimations.length > 0) {
    for (let i = 0; i < prevAnimations.length; i += 1) {
      const animation = prevAnimations[i]!;
      if (animation.playState === "running" || animation.playState === "paused") {
        if (moving === undefined) moving = new Set();
        moving.add((animation.effect as KeyframeEffect | null)?.target);
      }
    }
  }
  const starts: Keyframe[] = [];
  for (let i = 0; i < parts.length; i += 1) {
    const part = parts[i]!;
    starts.push(moving?.has(part.element) ? current(part.element, part.from) : part.from);
  }
  previous?.stop();
  const easing = mode === "reduced" ? "ease-out" : springEasing(SWITCH_SPRING, "ease-out", scroller.ownerDocument);
  const animations: Animation[] = [];
  for (let i = 0; i < parts.length; i += 1) {
    const part = parts[i]!;
    animations.push(
      part.element.animate([starts[i]!, part.to], {
        duration: part.duration,
        delay: part.delay,
        easing,
        // Before its delay a part is drawn at its start, so nothing shows whole and then jumps back.
        fill: "backwards",
      }),
    );
  }
  let stopped = false;
  let stopVisibility: (() => void) | undefined;
  const clearVisibility = () => {
    stopVisibility?.();
    stopVisibility = undefined;
  };
  const stop = () => {
    if (stopped) return;
    stopped = true;
    clearVisibility();
    for (let i = 0; i < animations.length; i += 1) animations[i]!.cancel();
  };
  const doc = scroller.ownerDocument;
  if (animations.length > 0 && typeof doc?.addEventListener === "function") {
    stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) stop();
    }, doc);
    let allFinished = true;
    const finishedPromises: Promise<Animation>[] = [];
    for (let i = 0; i < animations.length; i += 1) {
      const finished = animations[i]!.finished;
      if (!finished || typeof finished.then !== "function") {
        allFinished = false;
        break;
      }
      finishedPromises.push(finished);
    }
    if (allFinished) void Promise.allSettled(finishedPromises).then(clearVisibility);
  }
  return {
    animations,
    stop,
  };
}
