// A prompt or reply that arrived live fades in on its presentation wrapper (conversation.css
// `cv-message-enter`, SEND-POP), an animation that starts at opacity 0 and holds it (`backwards`) until
// its clock runs. The wrapper stays for the row's life (RowFrame), so before this the animation stayed
// declared on it for good: whenever the engine started it again, or left it at its first keyframe, the
// reply's text drew at opacity 0 in a row that kept its height. Tool rows have no wrapper and drew on.
// Leo, on a long chat: "this chat your messages unloaded for some reason even though your tool calls
// were kept" (ask-d6ce8760ec).
//
// The paths that left it there: a row mounted away from the view (offscreen rows,
// `content-visibility: auto`) or shelved above it (`content-visibility: hidden`) keeps the wrapper in
// skipped content, where the engine does not advance its animation; and a page whose animations are
// suspended (a hidden or occluded pane) holds it at its start.
//
// The entrance is a one-time event, not a state: once it has had its time, or ended or been cancelled,
// the row is marked `data-message-entered` (a DOM write, kept across renders like `data-send-morphed`)
// and conversation.css drops every message entrance under the mark, so the text rests at full ink
// whatever the engine's clock does. Stop condition: the mark is set once; unmount cancels the timer.

/// The message entrance keyframes (conversation.css); the row's other animations are not its entrance.
const MESSAGE_ENTRANCES = new Set([
  "cv-message-enter",
  "cv-enter-fade",
  "cv-send-reveal",
  "cv-send-grow",
  "cv-send-slide",
  "cv-send-pop",
  "cv-send-pop-fade",
  "cv-send-pop-spring",
]);

/// The mark conversation.css reads: the row's entrance is over, its message draws at rest.
export const MESSAGE_ENTERED_ATTRIBUTE = "data-message-entered";

/// The longest a message entrance may take before the row is marked regardless: the longest entrance
/// (SEND-POP, 450 ms) with room for a slowed motion setting. Past it the clock has stalled.
export const MESSAGE_ENTRANCE_SETTLE_MS = 2_000;

export type SettleTimers = {
  set: (run: () => void, ms: number) => unknown;
  clear: (handle: unknown) => void;
};

const windowTimers: SettleTimers = {
  set: (run, ms) => setTimeout(run, ms),
  clear: (handle) => clearTimeout(handle as ReturnType<typeof setTimeout>),
};

const animationName = (animation: Animation) => (animation as Animation & { animationName?: string }).animationName;

/// Whether `row` still plays a message entrance that runs (or is held to run on its first frame).
function entranceLive(row: Element): boolean {
  if (typeof row.getAnimations !== "function") return false;
  return row
    .getAnimations({ subtree: true })
    .some(
      (animation) =>
        MESSAGE_ENTRANCES.has(animationName(animation) ?? "") &&
        (animation.playState === "running" || animation.playState === "paused"),
    );
}

/// Marks `row` entered once its message entrance has ended (or been cancelled), or after
/// MESSAGE_ENTRANCE_SETTLE_MS at the latest. Called on the mount of a row that enters as a message.
/// Returns the cancel.
export function settleMessageEntrance(
  row: HTMLElement,
  timers: SettleTimers = windowTimers,
  settleMs = MESSAGE_ENTRANCE_SETTLE_MS,
): () => void {
  if (row.hasAttribute(MESSAGE_ENTERED_ATTRIBUTE)) return () => {};
  let handle: unknown;
  const mark = () => {
    cancel();
    row.setAttribute(MESSAGE_ENTERED_ATTRIBUTE, "");
  };
  const ended = (event: Event) => {
    const name = (event as AnimationEvent).animationName;
    if (!MESSAGE_ENTRANCES.has(name)) return;
    // A cancelled entrance (its wrapper skipped, or the row moved) would start over from opacity 0.
    if (event.type === "animationcancel" || !entranceLive(row)) mark();
  };
  function cancel() {
    if (handle !== undefined) timers.clear(handle);
    handle = undefined;
    row.removeEventListener("animationend", ended);
    row.removeEventListener("animationcancel", ended);
  }
  row.addEventListener("animationend", ended);
  row.addEventListener("animationcancel", ended);
  handle = timers.set(mark, settleMs);
  return cancel;
}
