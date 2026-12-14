// One change, one clock (Leo, 2026-12-12: "adding and removing attachments need to get the memo that the
// layout moves as one, not multiple motions. get the motion working as a unit, and look for how we can fix
// these entire classes of bugs").
//
// The class: a change of layout drawn by two animations that are meant to run together. Two Web Animations
// given the same keyframe curve and even the same `startTime` are still two clocks: WebKit resolves a new
// animation's start a frame after Chromium does, a retarget restarts one and not the other, and a stalled
// frame advances them unequally. Each frame they disagree, one box leads another by a few px and then
// corrects (oneMotion.ts judges that as a `reversal` or a `restart`). Measured on the composer in WebKit:
// the text 1 to 1.7 px off for a frame after each key, 9 to 20 px of drop before an attachment's growth,
// the shipped list's rows in two steps (22.4 px, then 1.2 px).
//
// The rule, made structural here:
// - A change has exactly one owner: the one box whose size changes on an animation (the prompt field's
//   height, composer/fieldGrowth.ts). Only the owner has keyframes, a duration, a curve or a start time.
// - Whatever moves with it is placed from what the owner draws in that same frame, never from a timing
//   of its own: by layout (the text and caret are anchored in the field, the composer's top and controls
//   sit on the dock's flow), or, for a box layout cannot carry (the transcript's rows, which a separate
//   scroller places), by `followDrawn` below: the follower's offset is a pure function of the owner's
//   drawn size, read in the observer that runs after the frame's layout and before its paint, and
//   written as one transform. A follower has no animation, so there is nothing to start a frame late.
// - A listener of the owner's motion gets its endpoints and its Animation (to know when it lands or to
//   take it over whole, as the send's transaction does), not its curve: FieldGrowthDetail carries no
//   keyframes, duration or easing to rebuild a second clock from.
// - `scripts/check-one-clock.ts` fails a change that copies one animation's start time onto another or
//   reads a growth's curve, the two ways a second clock was built before (VirtualTranscript `playRise`,
//   listDockMotion `playRise`, the text's own lift on the field's clock).

/** A follower of an owner's drawn size: `update` re-reads it (each frame the owner moves), `offset` is
 *  what it draws now, `cancel` puts the follower's style back. */
export type DrawnFollower = { update: () => void; offset: () => number; cancel: () => void };

/**
 * Draws `follower` at `start` px when the owner reads `from` and at `end` px when it reads `to`, linearly in
 * between, on `transform` (a follow chase may own `translate`). `drawn()` reads the owner's size as this
 * frame lays it out. Call `update` from the observer that sees the owner change (a ResizeObserver on its
 * container): it runs after layout and before paint, so the follower is drawn with the owner in that frame.
 */
export function followDrawn(
  follower: HTMLElement,
  drawn: () => number,
  from: number,
  to: number,
  start: number,
  end: number,
): DrawnFollower {
  const prior = follower.style.transform;
  const suffix = prior && prior !== "none" ? ` ${prior}` : "";
  let y = start;
  const update = () => {
    const progress = from === to ? 1 : (drawn() - from) / (to - from);
    y = start + (end - start) * progress;
    follower.style.transform = `translateY(${y}px)${suffix}`;
  };
  update();
  return {
    update,
    offset: () => y,
    cancel() {
      follower.style.transform = prior;
    },
  };
}
