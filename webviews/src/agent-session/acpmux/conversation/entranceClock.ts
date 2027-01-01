// A row's entrance starts on the frame that first draws it (Leo, 2026-11-11, on his NIGHTLY's end of
// a turn: "the animation system is so borked and unintegrated"; a UI change is a state transition,
// so every affected element moves together, with no pop-in).
//
// A row that enters fades in on a CSS animation (conversation.css `.acpmux-row--enter`, 180 ms).
// WebKit starts a CSS animation's clock when the row's style is first resolved, which is the commit
// that mounts it (the transcript measures each new row there), not the frame that paints it. With a
// busy main thread the first frame after that commit came 130 ms or more later, so the fade had
// already ended before anything was drawn: the "Received 2 messages" line and the next turn's
// Thinking line popped in whole at a turn's end (agent-pane-turn-end-motion.test.ts, WebKit with a
// busy main thread). Chromium resolves the start at the frame, so there the two agree.
//
// `holdEntranceForFirstFrame` holds the row's entrance at its first keyframe from the commit and
// plays it in a task after the next frame renders. A frame callback is before rendering: releasing
// there let the short fade reach 98% opacity before the first observed WebKit frame under load. The slim
// follow arm places the row in view at once, exposing that premature start. One frame request and
// one posted task per entering row, none at rest; the motion's duration and follow mode stay the same.
//
// Stop condition: the hold ends after the next frame; a page that hides first has its held animations
// finished by pageReveal.ts (finishPageAnimations finishes paused ones too), and an unmount cancels
// the frame or posted task.

import { isPageHidden } from "../../../ui/visibleInterval";

/// The entrance keyframes a generic row's own animation plays (conversation.css).
/// A sent prompt's pop (conversation.css SEND-POP) plays on its presentation wrapper, inside the row.
const ENTRANCES = new Set([
  "cv-enter",
  "cv-enter-fade",
  "cv-send-pop",
  "cv-send-pop-fade",
  "cv-send-pop-spring",
  "cv-recap-rise",
  "cv-recap-unfurl",
  "cv-recap-bead",
]);

export type Frames = {
  request: (run: () => void) => number;
  cancel: (handle: number) => void;
  post: (run: () => void) => () => void;
};

/// Posted from a frame callback: runs after that frame's rendering, with no fixed delay.
function postAfterFrame(run: () => void): () => void {
  const channel = new MessageChannel();
  const cancel = () => {
    channel.port1.onmessage = null;
    channel.port1.close();
    channel.port2.close();
  };
  channel.port1.onmessage = () => {
    cancel();
    run();
  };
  channel.port2.postMessage(null);
  return cancel;
}

const NOOP = () => {};
const SUBTREE_OPT = { subtree: true } as const;
const WINDOW_FRAMES: Frames = {
  request: (run) => requestAnimationFrame(() => run()),
  cancel: (handle) => cancelAnimationFrame(handle),
  post: postAfterFrame,
};

export const windowFrames = (): Frames | undefined =>
  typeof requestAnimationFrame === "function" ? WINDOW_FRAMES : undefined;

/// Whether `animation` is the row's own finite entrance.
function isEntrance(animation: Animation): boolean {
  const name = (animation as Animation & { animationName?: string }).animationName;
  if (!name || !ENTRANCES.has(name)) return false;
  const end = animation.effect?.getComputedTiming?.().endTime;
  return end !== undefined && Number.isFinite(Number(end));
}

/// The mark `holdRowEntranceForFirstFrame` puts on a row (conversation.css pauses the row's own
/// animations under it).
export const ENTRANCE_HOLD = "data-entrance-hold";

/// Holds `row`'s own entrance at its start through the next frame, then plays it from there, as
/// `holdEntranceForFirstFrame` does, without reading the row: the layout effect marks it
/// (`data-entrance-hold`, `animation-play-state: paused` in conversation.css) before its first style
/// is resolved, so the entrance starts paused at its first keyframe, and the task after the next
/// frame takes the mark off. `getAnimations()` there resolved the whole page's dirty style in the
/// commit, about 8 ms a turn's end under a streaming chat, once per entering row (Leo, 2026-11-30:
/// "we should be abel to get a buttry 120hz even when s***'s going terribly"). Returns the
/// cancel, which also takes the mark off.
export function holdRowEntranceForFirstFrame(row: Element, frames: Frames | undefined = windowFrames()): () => void {
  if (!frames) return () => {};
  row.setAttribute(ENTRANCE_HOLD, "");
  const release = () => row.removeAttribute(ENTRANCE_HOLD);
  let cancelPosted: (() => void) | undefined;
  let handle: number | undefined = frames.request(() => {
    handle = undefined;
    cancelPosted = frames.post(() => {
      cancelPosted = undefined;
      release();
    });
  });
  return () => {
    if (handle !== undefined) frames.cancel(handle);
    handle = undefined;
    cancelPosted?.();
    cancelPosted = undefined;
    release();
  };
}

/// Holds `row`'s entrance at its start through the next frame, then plays it from there. Called in
/// the layout effect of the commit that mounts the row, before it paints. Returns the cancel.
/// `subtree`: also the row's descendants' entrances (a sent prompt's pop is on its presentation wrapper).
export function holdEntranceForFirstFrame(
  row: Element,
  frames: Frames | undefined = windowFrames(),
  subtree = false,
): () => void {
  if (!frames || typeof row.getAnimations !== "function") return NOOP;
  const all = row.getAnimations(subtree ? SUBTREE_OPT : undefined);
  let matched: Animation[] | undefined;
  for (let i = 0; i < all.length; i += 1) {
    const animation = all[i]!;
    if (animation.playState === "running" && isEntrance(animation)) {
      if (!matched) matched = [];
      matched.push(animation);
    }
  }
  return matched ? holdForFirstFrame(matched, frames) : NOOP;
}

/// Holds `animations` at time zero through the next frame's rendering and plays them from a task that
/// frame posts (the new chat's entrance, newChatEntrance.ts, holds its own Web Animations here). One
/// still paused when the task runs plays; one a page hide finished stays finished. Returns the cancel,
/// which drops the frame request and the posted task alike.
export function holdForFirstFrame(
  animations: readonly Animation[],
  frames: Frames | undefined = windowFrames(),
): () => void {
  if (!frames || animations.length === 0) return NOOP;
  for (const animation of animations) {
    animation.pause();
    animation.currentTime = 0;
  }
  let cancelPosted: (() => void) | undefined;
  let handle: number | undefined = frames.request(() => {
    handle = undefined;
    cancelPosted = frames.post(() => {
      cancelPosted = undefined;
      for (const animation of animations) if (animation.playState === "paused") animation.play();
    });
  });
  return () => {
    if (handle !== undefined) frames.cancel(handle);
    handle = undefined;
    cancelPosted?.();
    cancelPosted = undefined;
  };
}

// A stalled entrance is finished, not left at its first keyframe (Leo, 2026-12-08, on a chat idle
// for hours: "this chat your messages unloaded for some reason even though your tool calls were
// kept"). WebKit can stop advancing a page's animation timeline, and its display frames, while the
// page still reads visible, and not start them again. A reply's entrance
// (`.acpmux-row__message-presentation`, `cv-message-enter`, opacity 0 with `backwards` fill) then
// held the reply at opacity 0 at its full height, while tool and notice rows, which have no such
// wrapper, kept drawing. `finishPageAnimations` (shared/pageReveal.ts) only runs on a visibility
// change, which never came, and the hold above only plays on a frame, which never came either.
//
// The watch: while a transcript row has a finite CSS animation that has not finished, one timer
// samples each one every STALL_SAMPLE_MS. One whose time has not moved since the last sample is
// stalled (a running timeline always moves; a first-frame hold lasts one frame) and is finished,
// which is where every entrance ends anyway. Web Animations a frame loop drives itself
// (motionTransaction.ts, tailGlide.ts) are not CSS animations and are left alone. Stop condition: the
// timer is not re-armed once no such animation is left; it starts again when a row enters or a
// reply streams (`watchStalledEntrances`). Cost: one `getAnimations` per sample, only while one runs.

export const STALL_SAMPLE_MS = 250;

export type Timers = {
  later: (run: () => void, ms: number) => unknown;
};

const windowTimers: Timers = { later: (run, ms) => setTimeout(run, ms) };

type Watch = { armed: boolean; seen: WeakMap<Animation, number | null> };
const watches = new WeakMap<Document, Watch>();

function rowCssAnimation(animation: Animation): boolean {
  if (typeof (animation as Animation & { animationName?: string }).animationName !== "string") return false;
  if (animation.playState === "finished" || animation.playState === "idle") return false;
  const end = animation.effect?.getComputedTiming?.().endTime;
  if (end === undefined || !Number.isFinite(Number(end))) return false;
  const target = (animation.effect as KeyframeEffect | null)?.target as Element | null | undefined;
  return typeof target?.closest === "function" && target.closest(".acpmux-row") !== null;
}

function timeOf(animation: Animation): number | null {
  const time = animation.currentTime;
  return time === null || time === undefined ? null : Number(time);
}

/// One sample: finishes the row CSS animations that have not moved since the last sample, records
/// the rest. Returns how many are still unfinished (and so still watched), and how many it finished.
export function sampleStalledEntrances(doc: Document): { watching: number; finished: number } {
  let watch = watches.get(doc);
  if (!watch) {
    watch = { armed: false, seen: new WeakMap() };
    watches.set(doc, watch);
  }
  const all = (doc as Document & { getAnimations?: () => Animation[] }).getAnimations?.();
  if (!all || all.length === 0) return { watching: 0, finished: 0 };
  let watching = 0;
  let finished = 0;
  for (let i = 0; i < all.length; i += 1) {
    const animation = all[i]!;
    if (!rowCssAnimation(animation)) continue;
    const now = timeOf(animation);
    const prev = watch.seen.get(animation);
    if ((prev !== undefined || watch.seen.has(animation)) && prev === now) {
      try {
        animation.finish();
        finished += 1;
        continue;
      } catch {
        // One that cannot finish stays watched.
      }
    }
    watch.seen.set(animation, now);
    watching += 1;
  }
  return { watching, finished };
}

/// Arms the page's stalled-entrance watch (idempotent): a row that enters and a reply that streams
/// call it from their commit. Samples until no row CSS animation is left unfinished.
export function watchStalledEntrances(
  doc: Document | undefined = typeof document === "undefined" ? undefined : document,
  timers: Timers = windowTimers,
): void {
  if (!doc || typeof (doc as Document & { getAnimations?: unknown }).getAnimations !== "function") return;
  if (isPageHidden(doc)) return;
  let watch = watches.get(doc);
  if (!watch) {
    watch = { armed: false, seen: new WeakMap() };
    watches.set(doc, watch);
  }
  if (watch.armed) return;
  watch.armed = true;
  const tick = () => {
    watch.armed = false;
    if (isPageHidden(doc)) return;
    if (sampleStalledEntrances(doc).watching > 0) {
      watch.armed = true;
      timers.later(tick, STALL_SAMPLE_MS);
    }
  };
  timers.later(tick, STALL_SAMPLE_MS);
}
