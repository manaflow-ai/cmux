// One change, one motion (Leo, 2026-12-12: "adding and removing attachments need to get the memo that the
// layout moves as one, not multiple motions. get the motion working as a unit, and look for how we can fix
// these entire classes of bugs").
//
// The undeclared-move judge (motionJudge.ts) asks whether a box may move at all. This asks how it moved:
// a box that a change moves goes one way, without stopping, and comes to rest once. Two shapes break that,
// and both read as several motions for one change:
// - a reversal: the box goes one way and then comes back (the transcript's rows rose with the composer's
//   growth and then glided back down, because the room under the turn took the growth instead);
// - a restart: the box stops, holds still for a frame or more, and moves on the same way (the composer's
//   box grew, then the controls row followed in a second step).
// Pure, so a browser test, the gallery and the dev-build audit judge the same way. The tracks are where
// each box was drawn on each painted frame (its top, or any one coordinate), in frame order.

/** A coordinate change under this is no move (subpixel rounding, one device pixel at 2x). */
export const ONE_MOTION_SLACK_PX = 0.5;
/** Still frames that end a burst: a change's next motion after this many is another change's. */
export const ONE_MOTION_QUIET_FRAMES = 4;
/** A display frame at 60 Hz (ms). */
export const ONE_MOTION_DISPLAY_FRAME_MS = 1000 / 60;

export type SplitKind = "reversal" | "restart";

export type SplitMotion = {
  /** The box's track name. */
  label: string;
  kind: SplitKind;
  /** The frame the second motion starts in. */
  frame: number;
  /** How far the first motion went, and the second (signed px). */
  first: number;
  second: number;
};

/** The burst-level verdict: how many tracks split a motion, and the first split of each. */
export type OneMotionVerdict = { split: number; splits: SplitMotion[] };

const round = (value: number) => Math.round(value * 10) / 10;

/**
 * Splits in one track. A burst is a run of frames in which the box moves, ending after
 * `quiet` still frames. Inside a burst, each move that turns back against the burst's way past `slack`,
 * or starts again after a still frame, is a split. A restart after a stop shorter than `quiet` is a split
 * too: the eye sees the stop.
 *
 * `times`, when given, are the frames' times (ms): a render sooner than a display frame after the last
 * carries a burst on its way with a step over its share of `slack` (its time over a display frame's),
 * though never starts or turns one. A glide easing out at 1.1 px a frame moved 0.3 px in a 3 ms render,
 * and 0.45 px in an 8 ms one; judged on the whole slack each read as a stop (a restart the eye never saw:
 * WebKit, the rows under an opened "Worked for", a closed tool call's headers). A stop that held still for
 * `quiet` display frames' time ends the burst too, however few renders drew it: WebKit's headless renderer
 * drew nothing for 526 ms between two lines typed 400 ms apart, and the eye sees that one long frame as the
 * rest between two changes, not a restart. `changes`, when given, count the changes the test made by each
 * frame: a frame drawn after a new one began starts a new burst, however soon it comes (WebKit's renderer,
 * running 400 ms behind under load, drew two lines typed 400 ms apart 93 ms apart).
 */
export function splitsOf(
  label: string,
  track: readonly number[],
  slack = ONE_MOTION_SLACK_PX,
  quiet = ONE_MOTION_QUIET_FRAMES,
  times?: readonly (number | undefined)[],
  changes?: readonly (number | undefined)[],
): SplitMotion[] {
  const splits: SplitMotion[] = [];
  let way = 0; // the burst's way: -1, 0 (no burst), 1
  let went = 0; // how far the current motion went
  let still = quiet; // still frames since the last move
  let stillMs = 0; // how long those frames held (ms), when `times` are given
  let anchor = track[0];
  for (let frame = 1; frame < track.length; frame++) {
    const now = track[frame];
    const was = track[frame - 1];
    if (now === undefined || was === undefined || anchor === undefined) {
      way = 0;
      still = quiet;
      stillMs = 0;
      anchor = now;
      continue;
    }
    // A frame drawn after the next change began (`changes`, a count the test raises before each
    // change) starts a new burst: that motion is the next change's, however soon it comes.
    const change = changes?.[frame];
    if (change !== undefined && changes?.[frame - 1] !== undefined && change !== changes[frame - 1]) {
      way = 0;
      still = quiet;
      stillMs = 0;
    }
    const step = now - was;
    const at = times?.[frame];
    const before = times?.[frame - 1];
    const gap = at === undefined || before === undefined ? undefined : Math.max(0, at - before);
    const share = gap === undefined ? 1 : Math.min(1, gap / ONE_MOTION_DISPLAY_FRAME_MS);
    // A short render's step under the slack only carries a burst on its way: it never starts a burst or
    // turns one back (a 0.5 px rounding in an 8 ms render read as a reversal: WebKit, a group's header).
    const carries = way !== 0 && Math.sign(step) === way && still === 0 && Math.abs(step) > slack * share;
    if (Math.abs(step) <= slack && !carries) {
      still += 1;
      stillMs += gap ?? 0;
      if (still >= quiet || stillMs >= quiet * ONE_MOTION_DISPLAY_FRAME_MS) way = 0;
      continue;
    }
    const sign = Math.sign(step);
    if (way === 0) {
      way = sign;
      went = step;
    } else if (sign !== way) {
      splits.push({ label, kind: "reversal", frame, first: round(went), second: round(step) });
      way = sign;
      went = step;
    } else if (still > 0) {
      splits.push({ label, kind: "restart", frame, first: round(went), second: round(step) });
      went = step;
    } else went += step;
    still = 0;
    stillMs = 0;
  }
  return splits;
}

/** Judges every track: `tracks` maps a box's name to where it was drawn on each frame; `times`, the
 *  frames' times (ms), and `changes`, the changes made by each frame, if known (`splitsOf`). */
export function judgeOneMotion(
  tracks: ReadonlyMap<string, readonly number[]>,
  times?: readonly (number | undefined)[],
  changes?: readonly (number | undefined)[],
): OneMotionVerdict {
  const splits: SplitMotion[] = [];
  let split = 0;
  for (const [label, track] of tracks) {
    const found = splitsOf(label, track, ONE_MOTION_SLACK_PX, ONE_MOTION_QUIET_FRAMES, times, changes);
    if (found.length === 0) continue;
    split += 1;
    splits.push(found[0]!);
  }
  return { split, splits };
}
