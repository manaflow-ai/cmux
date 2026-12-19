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
// An entrance rests visible until a frame starts it (Leo, 2026-12-09: "Make entrances end visible by
// default"). WebKit can hold a page's frames and its animation timeline while the page still reads
// visible, and not give them back. An entrance stalled at its start sits on its first keyframe
// (opacity 0, ink transparent) whatever its fill, so a reply kept its height and painted nothing
// (Leo, 2026-12-08: "this chat your messages unloaded for some reason even though your tool calls were
// kept"). So no entrance is put at its start until the page renders a frame:
// - `holdEntranceForFirstFrame` holds a row's entrance at its end (visible) from the commit, puts it
//   at its start in the next rendering update, before that frame paints, and plays it in a task after
//   the frame renders. A frame callback is before rendering: releasing there let the short fade reach
//   98% opacity before the first observed WebKit frame under load.
// - `enterOnFrame` gates a streamed block's and streamed text's entrance (`.cv-enter`, `.cv-fresh`):
//   conversation.css runs none on an element without `data-enter-play`, which the next rendering
//   update sets, before it paints.
// A page whose frames never come keeps every entrance at its visible rest, with no timer. A timeline
// that stops mid-fade, after a frame started it, is a milder form of the same stall (part ink): each
// entrance that started is finished by wall time once its end has passed (`finishByEnd`), one timer
// per batch, only while it plays. CSS alone cannot do this: a frozen timeline holds the fade's value
// over any base style.
//
// The rendering update is read from a ResizeObserver, not a frame callback: it reports in the same
// update as the frame callbacks, after them, so a row mounted from a frame callback (direct.ts
// `emitInFrame`) is put at its start before that same frame paints; a frame callback requested there
// would run a frame late, after the row painted once whole.
//
// Stop condition: the hold ends after the next frame; a page that hides first has its held animations
// finished by pageReveal.ts (finishPageAnimations finishes paused ones too), and an unmount cancels
// the frame or posted task. One observer per page, observing only while something waits.

import { entranceAllowed } from "../../shared/pageReveal";

/// The entrance keyframes a row's own animation plays (conversation.css). A message's plays on its
/// presentation wrapper and its bubble, inside the row (a sent prompt's pop, SEND-POP; SEND-ENTRANCE).
const ENTRANCES = new Set([
  "cv-enter",
  "cv-message-enter",
  "cv-send-reveal",
  "cv-send-grow",
  "cv-send-slide",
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
  /// Runs `run` after `ms` of wall time, frames or not; returns the cancel. Absent: entrances that
  /// started are not finished by time (finishByEnd).
  later?: (run: () => void, ms: number) => () => void;
};

const laterByTimer = (run: () => void, ms: number): (() => void) => {
  const timer = setTimeout(run, ms);
  return () => clearTimeout(timer);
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

type Rendering = { observer: ResizeObserver; target: Element; runs: Map<number, () => void> };
const renderings = new WeakMap<Document, Rendering>();
let renderingIds = 0;

/// Runs `run` in the document's next rendering update, after its frame callbacks and layout, before it
/// paints: a ResizeObserver reports a target it starts observing in the next update that gathers
/// observations, which is this one when called from a frame callback. Returns the handle.
function requestRendering(doc: Document, run: () => void): number {
  let rendering = renderings.get(doc);
  if (!rendering) {
    const target = doc.documentElement;
    const runs = new Map<number, () => void>();
    const observer = new (doc.defaultView?.ResizeObserver ?? ResizeObserver)(() => {
      observer.unobserve(target);
      const due = [...runs.values()];
      runs.clear();
      for (const each of due) each();
    });
    rendering = { observer, target, runs };
    renderings.set(doc, rendering);
  }
  const id = (renderingIds += 1);
  if (rendering.runs.size === 0) rendering.observer.observe(rendering.target);
  rendering.runs.set(id, run);
  return id;
}

function cancelRendering(doc: Document, id: number): void {
  const rendering = renderings.get(doc);
  if (!rendering?.runs.delete(id) || rendering.runs.size) return;
  rendering.observer.unobserve(rendering.target);
}

/// The page's rendering updates. Without ResizeObserver, its frame callbacks; without either, none,
/// and every entrance rests visible.
export const windowFrames = (
  doc: Document | undefined = typeof document === "undefined" ? undefined : document,
): Frames | undefined => {
  if (doc?.documentElement && typeof (doc.defaultView?.ResizeObserver ?? globalThis.ResizeObserver) === "function")
    return {
      request: (run) => requestRendering(doc, run),
      cancel: (handle) => cancelRendering(doc, handle),
      post: postAfterFrame,
      later: laterByTimer,
    };
  return typeof requestAnimationFrame === "function"
    ? {
        request: (run) => requestAnimationFrame(() => run()),
        cancel: (handle) => cancelAnimationFrame(handle),
        post: postAfterFrame,
        later: laterByTimer,
      }
    : undefined;
};

/// Whether `animation` is the row's own finite entrance.
function isEntrance(animation: Animation): boolean {
  const name = (animation as Animation & { animationName?: string }).animationName;
  if (!name || !ENTRANCES.has(name)) return false;
  const end = animation.effect?.getComputedTiming?.().endTime;
  return end !== undefined && Number.isFinite(Number(end));
}

/// Holds `row`'s entrance at its visible end until the next rendering update, then plays it from its
/// start. Called in the layout effect of the commit that mounts the row, before it paints. Returns the
/// cancel. `subtree`: also the row's descendants' entrances (a message's presentation wrapper).
export function holdEntranceForFirstFrame(
  row: Element,
  frames: Frames | undefined = windowFrames(),
  subtree = false,
): () => void {
  if (!frames || typeof row.getAnimations !== "function") return () => {};
  return holdForFirstFrame(
    row
      .getAnimations(subtree ? { subtree: true } : undefined)
      .filter((animation) => animation.playState === "running" && isEntrance(animation)),
    frames,
  );
}

/// Holds `animations` at their end (their visible rest) until the next rendering update, which puts them
/// at their start before it paints, and plays them from a task that frame posts (the new chat's
/// entrance, newChatEntrance.ts, holds its own Web Animations here). A page that renders no frame
/// keeps them at the end. One a page hide finished stays finished. Returns the cancel, which drops the
/// frame request and the posted task alike.
export function holdForFirstFrame(
  animations: readonly Animation[],
  frames: Frames | undefined = windowFrames(),
): () => void {
  if (!frames || animations.length === 0) return () => {};
  for (const animation of animations) {
    animation.pause();
    animation.currentTime = endOf(animation);
  }
  let cancelPosted: (() => void) | undefined;
  let cancelFinish: (() => void) | undefined;
  let handle: number | undefined = frames.request(() => {
    handle = undefined;
    const held = animations.filter((animation) => animation.playState === "paused");
    for (const animation of held) animation.currentTime = 0;
    cancelPosted = frames.post(() => {
      cancelPosted = undefined;
      for (const animation of held) if (animation.playState === "paused") animation.play();
      cancelFinish = finishByEnd(held, frames);
    });
  });
  return () => {
    if (handle !== undefined) frames.cancel(handle);
    handle = undefined;
    cancelPosted?.();
    cancelPosted = undefined;
    cancelFinish?.();
    cancelFinish = undefined;
  };
}

function endOf(animation: Animation): number {
  const end = Number(animation.effect?.getComputedTiming?.().endTime);
  return Number.isFinite(end) ? end : 0;
}

/// An entrance this long past its end that has not finished sits on a timeline the page stopped.
export const ENTRANCE_FINISH_SLACK_MS = 250;

/// Finishes each of `animations` still short of its end once its end plus ENTRANCE_FINISH_SLACK_MS
/// has passed in wall time. WebKit can stop a page's animation timeline mid-fade and not resume it: a
/// fade frozen part way leaves the reply at part ink, and only a task, not a frame, still runs there.
/// One timer per batch, only while an entrance plays. Returns the cancel.
export function finishByEnd(animations: readonly Animation[], frames: Frames | undefined): () => void {
  if (!frames?.later || animations.length === 0) return () => {};
  let longest = 0;
  for (const animation of animations)
    longest = Math.max(longest, endOf(animation) - Number(animation.currentTime ?? 0));
  return frames.later(
    () => {
      for (const animation of animations) {
        if (animation.playState === "finished" || animation.playState === "idle") continue;
        if (Number(animation.currentTime ?? 0) >= endOf(animation)) continue;
        try {
          animation.finish();
        } catch {
          // An animation with no finite end cannot finish; it was never an entrance.
        }
      }
    },
    Math.max(0, longest) + ENTRANCE_FINISH_SLACK_MS,
  );
}

/// `element`'s finite animations, its own and its descendants' (a table block's rows).
function finiteAnimations(element: Element): Animation[] {
  if (typeof element.getAnimations !== "function") return [];
  return element
    .getAnimations({ subtree: true })
    .filter((animation) => Number.isFinite(endOf(animation)) && endOf(animation) > 0);
}

/// The attribute that lets a gated entrance play (conversation.css `[data-enter-play]`).
export const ENTER_PLAY_ATTRIBUTE = "data-enter-play";
/// An element whose first rendering update came this long after it was gated draws at its rest: a page
/// that held its frames gives them back with the text long since arrived, and it does not fade in late.
export const ENTER_STALE_MS = 500;

type Gate = { waiting: Map<Element, number>; requested: boolean };
const gates = new WeakMap<Document, Gate>();
const gated = new WeakSet<Element>();

/// Lets `element`'s gated entrance play from the next rendering update, unless the page is away by
/// then or that update came ENTER_STALE_MS late. Once per element; one rendering update per page.
export function enterOnFrame(
  element: Element,
  frames: Frames | undefined = windowFrames(element.ownerDocument),
  now: () => number = () => performance.now(),
): void {
  if (!frames || gated.has(element)) return;
  gated.add(element);
  const doc = element.ownerDocument;
  const gate = gates.get(doc) ?? { waiting: new Map<Element, number>(), requested: false };
  gates.set(doc, gate);
  gate.waiting.set(element, now());
  if (gate.requested) return;
  gate.requested = true;
  frames.request(() => {
    gate.requested = false;
    const at = now();
    const allowed = entranceAllowed(doc);
    const played: Element[] = [];
    for (const [waiting, since] of gate.waiting)
      if (allowed && waiting.isConnected && at - since < ENTER_STALE_MS) {
        waiting.setAttribute(ENTER_PLAY_ATTRIBUTE, "");
        played.push(waiting);
      }
    gate.waiting.clear();
    // Read after the attribute starts them, in this rendering update, which resolves style anyway.
    if (frames.later && played.length) finishByEnd(played.flatMap(finiteAnimations), frames);
  });
}

/// Gates every streamed entrance under `root` not gated yet (Markdown.tsx, in the commit that draws it).
export function enterOnFrameUnder(root: Element | null, frames?: Frames): void {
  if (!root) return;
  for (const element of root.querySelectorAll(
    `.cv-enter:not([${ENTER_PLAY_ATTRIBUTE}]), .cv-fresh:not([${ENTER_PLAY_ATTRIBUTE}])`,
  ))
    enterOnFrame(element, frames);
}
