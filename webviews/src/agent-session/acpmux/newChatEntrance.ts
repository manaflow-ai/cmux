// A new chat settles in (Leo, 2026-11-22: "claude code has such a nice animation on startup... it's so
// smooth and nice... I want us to have stuff like that too"): the hero's question, the line under it,
// the home lists and the composer rise into place on one spring, a few tens of milliseconds apart.
//
// Nothing waits on it. The parts are mounted, laid out and focusable in the commit that mounts the
// hero; only their transform and opacity move, from Web Animations the hero's layout effect starts.
// The composer takes keys and focus at frame 0 (no pointer-events, no inert, no delayed focus or
// mount). The entrance holds at time zero through the next render and is released from a task that
// frame posts (conversation/entranceClock.ts holdForFirstFrame; handbook
// animation-releases-before-first-observed-frame.md), so the first frame drawn is the start state.
// An unmount cancels the hold and the animations, so a sent first message draws the composer at rest.
// Reduce Motion, the app's motion switch and a hidden page play nothing: everything is drawn at rest.
//
// The spring matches the iOS app's new chat (response 0.42 s, damping 0.82): sampled into a CSS
// `linear()` easing, with a cubic-bezier approximation where WebKit has no `linear()`.

import { declareMove } from "../../layout/motionContract";
import { springEasing, motionMode } from "../../ui/motion/motionMode";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { holdForFirstFrame, type Frames, windowFrames } from "./conversation/entranceClock";

export type NewChatEntrance = "rise" | "bloom" | "focus" | "off";

/** The default: the stagger the iOS new chat plays. */
export const NEW_CHAT_ENTRANCE: NewChatEntrance = "rise";

/**
 * A spring with response 0.42 s and damping 0.82 (SwiftUI `.spring(response: 0.42, dampingFraction:
 * 0.82)`), sampled every 20 ms over its 360 ms run: 1 - e^(-ζωt)(cos ω_d t + ζω/ω_d sin ω_d t). It
 * reaches its end at about 300 ms and passes it by 1% at most (a tenth of a pixel on the rise).
 */
export const NEW_CHAT_SPRING =
  "linear(0, 0.038 5.56%, 0.129 11.1%, 0.246 16.7%, 0.37 22.2%, 0.49 27.8%, 0.6 33.3%, 0.695 38.9%, 0.775 44.4%, 0.839 50%, 0.89 55.6%, 0.929 61.1%, 0.958 66.7%, 0.978 72.2%, 0.992 77.8%, 1 83.3%, 1.01 88.9%, 1.01 94.4%, 1)";
/** The same spring where `linear()` is missing (WebKit before Safari 17.2): within 2% of it throughout. */
export const NEW_CHAT_SPRING_FALLBACK = "cubic-bezier(0.3, 0.25, 0.2, 1.05)";
/** One part's run (ms); the last part starts two staggers in, so the whole entrance is at rest by 440 ms. */
export const NEW_CHAT_PART_MS = 360;
/** Between one part's start and the next (ms). */
export const NEW_CHAT_STAGGER_MS = 40;

/** What moves, top to bottom; the composer is outside the hero, in the pane's dock. */
const PARTS = {
  title: ".acpmux-empty-title-anchor",
  sub: ".acpmux-empty-choose",
} as const;
const DOCK_PARTS = {
  home: ".acpmux-dock > .acpmux-home-area",
  composer: ".acpmux-dock > .acpmux-composer",
} as const;

type Part = { element: Element; delay: number; from: Keyframe; to: Keyframe };

const rest: Keyframe = { opacity: 1, transform: "none" };
// The composer is never drawn invisible: a key typed at frame 0 shows in it at once.
const COMPOSER_FROM: Keyframe = { opacity: 0.4, transform: "translateY(8px)" };
const RISE_TITLE_FROM: Keyframe = { opacity: 0, transform: "translateY(10px) scale(0.985)" };
const RISE_BODY_FROM: Keyframe = { opacity: 0, transform: "translateY(10px)" };
const BLOOM_TITLE_FROM: Keyframe = { opacity: 0, transform: "scale(0.92)" };
const BLOOM_BODY_FROM: Keyframe = { opacity: 0, transform: "translateY(6px)" };
const FOCUS_TITLE_FROM: Keyframe = { opacity: 0, filter: "blur(8px)", transform: "scale(1.02)" };
const FOCUS_TITLE_TO: Keyframe = { opacity: 1, filter: "blur(0)", transform: "none" };
const FOCUS_BODY_FROM: Keyframe = { opacity: 0, filter: "blur(6px)" };
const FOCUS_BODY_TO: Keyframe = { opacity: 1, filter: "blur(0)" };

/** The parts `style` moves, read from the hero and the pane around it. */
export function newChatEntranceParts(hero: Element, style: Exclude<NewChatEntrance, "off">): Part[] {
  const pane = hero.closest(".acpmux-main") ?? hero.parentElement?.parentElement ?? undefined;
  const title = hero.querySelector(PARTS.title);
  const sub = hero.querySelector(PARTS.sub);
  const home = pane?.querySelector(DOCK_PARTS.home) ?? null;
  const composer = pane?.querySelector(DOCK_PARTS.composer) ?? null;
  const parts: Part[] = [];
  const step = NEW_CHAT_STAGGER_MS;
  if (style === "rise") {
    if (title) parts.push({ element: title, delay: 0, from: RISE_TITLE_FROM, to: rest });
    if (sub) parts.push({ element: sub, delay: step, from: RISE_BODY_FROM, to: rest });
    if (home) parts.push({ element: home, delay: step * 2, from: RISE_BODY_FROM, to: rest });
    if (composer) parts.push({ element: composer, delay: step * 2, from: COMPOSER_FROM, to: rest });
  } else if (style === "bloom") {
    // The question grows from its center, then the rest follows on the same spring.
    if (title) parts.push({ element: title, delay: 0, from: BLOOM_TITLE_FROM, to: rest });
    if (sub) parts.push({ element: sub, delay: step * 2, from: BLOOM_BODY_FROM, to: rest });
    if (home) parts.push({ element: home, delay: step * 2, from: BLOOM_BODY_FROM, to: rest });
    if (composer) parts.push({ element: composer, delay: step * 2, from: COMPOSER_FROM, to: rest });
  } else {
    // Out of focus to sharp: a blur on the hero only (the composer's text stays sharp to type into).
    if (title) parts.push({ element: title, delay: 0, from: FOCUS_TITLE_FROM, to: FOCUS_TITLE_TO });
    if (sub) parts.push({ element: sub, delay: step, from: FOCUS_BODY_FROM, to: FOCUS_BODY_TO });
    if (home) parts.push({ element: home, delay: step * 2, from: FOCUS_BODY_FROM, to: FOCUS_BODY_TO });
    if (composer) parts.push({ element: composer, delay: step * 2, from: COMPOSER_FROM, to: rest });
  }
  return parts;
}

/** Maximum chat keys retained in `played` (LRU) so long-lived sessions stay bounded. */
export const MAX_PLAYED_ENTRANCES = 256;

/** The chats (by key) whose entrance this document already played: a hero mounted again is at rest. */
const played = new Set<string>();

/**
 * Whether the hero of chat `key` should play its entrance now, and marks it played: once per chat,
 * so a hero remounted by the same chat (the harness picker closing, a reconnect, a switch back)
 * is drawn at rest. No key: every mount plays (the gallery, tests).
 */
export function claimNewChatEntrance(key: string | undefined): boolean {
  if (key === undefined) return true;
  if (played.has(key)) {
    played.delete(key);
    played.add(key);
    return false;
  }
  played.add(key);
  while (played.size > MAX_PLAYED_ENTRANCES) {
    const oldest = played.values().next().value;
    if (oldest === undefined) break;
    played.delete(oldest);
  }
  return true;
}

/** Tests only: forget which chats played. */
export function resetNewChatEntranceClaims(): void {
  played.clear();
}

/** Tests only: current `played` cache size. */
export const playedNewChatEntranceCountForTests = (): number => played.size;

export type NewChatEntrancePlay = { readonly animations: readonly Animation[]; stop(): void };

/**
 * Plays `style` on the hero `hero` (EmptyState's root) and the composer under it, held through the
 * next frame. Called in the hero's mount layout effect; the returned `stop` is its cleanup.
 */
export function playNewChatEntrance(
  hero: HTMLElement | null,
  style: NewChatEntrance = NEW_CHAT_ENTRANCE,
  frames: Frames | undefined = windowFrames(),
): NewChatEntrancePlay | undefined {
  if (!hero || style === "off" || typeof hero.animate !== "function") return undefined;
  const doc = hero.ownerDocument;
  if (isPageHidden(doc) || motionMode(doc, hero) !== "full") return undefined;
  const easing = springEasing(NEW_CHAT_SPRING, NEW_CHAT_SPRING_FALLBACK, doc);
  const parts = newChatEntranceParts(hero, style);
  const animations: Animation[] = [];
  let composerAt = -1;
  for (let i = 0; i < parts.length; i += 1) {
    const part = parts[i]!;
    if (composerAt < 0 && part.element.matches(DOCK_PARTS.composer)) composerAt = i;
    // motion-allow: the iOS new chat's spring (response 0.42 s) runs 360 ms, past the scale's large step; one entrance per new chat, matched across iOS and web (Leo 2026-11-22).
    const animation = part.element.animate([part.from, part.to], {
      duration: NEW_CHAT_PART_MS, // motion-allow: the iOS new chat's spring runs 360 ms (above).
      delay: part.delay,
      easing,
      // Before its delay a part is drawn at its start, so nothing shows whole and then jumps back.
      fill: "backwards",
    });
    animations.push(animation);
  }
  const rise = animations[composerAt];
  const undeclare = rise
    ? declareMove({ event: "enter", scope: "targets", targets: [parts[composerAt]!.element], by: "new chat entrance" })
    : undefined;
  let undeclared = false;
  const clearDeclaration = () => {
    if (undeclared) return;
    undeclared = true;
    undeclare?.();
  };
  if (rise && undeclare && rise.finished && typeof rise.finished.then === "function") {
    void rise.finished.then(clearDeclaration, clearDeclaration);
  }
  const release = holdForFirstFrame(animations, frames);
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
    release();
    for (let i = 0; i < animations.length; i += 1) animations[i]!.cancel();
    clearDeclaration();
  };
  if (animations.length > 0 && typeof doc?.addEventListener === "function") {
    stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) stop();
    }, doc);
    let finishedPromises: Promise<Animation>[] | undefined = [];
    for (let i = 0; i < animations.length; i += 1) {
      const fin = animations[i]!.finished;
      if (!fin || typeof fin.then !== "function") {
        finishedPromises = undefined;
        break;
      }
      finishedPromises.push(fin);
    }
    if (finishedPromises) {
      void Promise.allSettled(finishedPromises).then(clearVisibility);
    }
  }
  return {
    animations,
    stop,
  };
}
