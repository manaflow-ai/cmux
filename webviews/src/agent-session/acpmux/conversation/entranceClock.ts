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
  /** Runs `run` once this commit's layout effects are done, before the frame renders (a microtask).
   *  Absent: holds read the row's animations at once. */
  batch?: (run: () => void) => void;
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

export const windowFrames = (): Frames | undefined =>
  typeof requestAnimationFrame === "function"
    ? {
        request: (run) => requestAnimationFrame(() => run()),
        cancel: (handle) => cancelAnimationFrame(handle),
        post: postAfterFrame,
        batch: (run) => queueMicrotask(run),
      }
    : undefined;

/// Whether `animation` is the row's own finite entrance.
function isEntrance(animation: Animation): boolean {
  const name = (animation as Animation & { animationName?: string }).animationName;
  if (!name || !ENTRANCES.has(name)) return false;
  const end = animation.effect?.getComputedTiming?.().endTime;
  return end !== undefined && Number.isFinite(Number(end));
}

/// Holds `row`'s entrance at its start through the next frame, then plays it from there. Called in
/// the layout effect of the commit that mounts the row, before it paints. Returns the cancel.
/// `subtree`: also the row's descendants' entrances (a sent prompt's pop is on its presentation wrapper).
///
/// Every row a commit mounts is read in one batch after the commit's layout effects (Leo, 2026-11-30:
/// "i think the lag on the app is still proportional to teh amount of events happening on it"). Reading
/// `getAnimations()` per row resolved the whole page's style once per entering row, mid-commit, between
/// other layout effects' writes: under a 60 events/s stream that was the largest forced-style cost of
/// the rail hover sweep (bench/thread-rail-hover.bench.ts). One batch is one style resolution per commit.
export function holdEntranceForFirstFrame(
  row: Element,
  frames: Frames | undefined = windowFrames(),
  subtree = false,
): () => void {
  if (!frames || typeof row.getAnimations !== "function") return () => {};
  if (!frames.batch) return holdForFirstFrame(entrancesOf(row, subtree), frames);
  const entry: Pending = { row, subtree, frames, cancel: undefined, dropped: false };
  if (pending.length === 0) frames.batch(holdPending);
  pending.push(entry);
  return () => {
    entry.dropped = true;
    entry.cancel?.();
    entry.cancel = undefined;
  };
}

type Pending = {
  row: Element;
  subtree: boolean;
  frames: Frames;
  cancel: (() => void) | undefined;
  dropped: boolean;
};

let pending: Pending[] = [];

function entrancesOf(row: Element, subtree: boolean): Animation[] {
  return row
    .getAnimations(subtree ? { subtree: true } : undefined)
    .filter((animation) => animation.playState === "running" && isEntrance(animation));
}

/// The batch: one `document.getAnimations()` (one style resolution) for every row this commit mounted.
function holdPending(): void {
  const entries = pending.filter((entry) => !entry.dropped && entry.row.isConnected);
  pending = [];
  if (entries.length === 0) return;
  const document = entries[0]!.row.ownerDocument;
  if (entries.length === 1 || typeof document?.getAnimations !== "function") {
    for (const entry of entries) entry.cancel = holdForFirstFrame(entrancesOf(entry.row, entry.subtree), entry.frames);
    return;
  }
  const owners = new Map<Element, Pending>(entries.map((entry) => [entry.row, entry]));
  const found = new Map<Pending, Animation[]>();
  for (const animation of document.getAnimations()) {
    if (animation.playState !== "running") continue;
    const effect = animation.effect as KeyframeEffect | null;
    const target = effect?.target;
    if (!target) continue;
    // Element.getAnimations() without `subtree` leaves out the element's pseudo-elements; so does this.
    const own = owners.get(target);
    let owner = own && (own.subtree || !effect.pseudoElement) ? own : undefined;
    for (let node = target.parentElement; !owner && node; node = node.parentElement) {
      if (owners.get(node)?.subtree) owner = owners.get(node);
    }
    if (!owner || !isEntrance(animation)) continue;
    const list = found.get(owner);
    if (list) list.push(animation);
    else found.set(owner, [animation]);
  }
  for (const [entry, animations] of found) entry.cancel = holdForFirstFrame(animations, entry.frames);
}

/// Holds `animations` at time zero through the next frame's rendering and plays them from a task that
/// frame posts (the new chat's entrance, newChatEntrance.ts, holds its own Web Animations here). One
/// still paused when the task runs plays; one a page hide finished stays finished. Returns the cancel,
/// which drops the frame request and the posted task alike.
export function holdForFirstFrame(
  animations: readonly Animation[],
  frames: Frames | undefined = windowFrames(),
): () => void {
  if (!frames || animations.length === 0) return () => {};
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
