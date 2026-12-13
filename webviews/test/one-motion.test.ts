import { expect, test } from "bun:test";
import { judgeOneMotion, ONE_MOTION_QUIET_FRAMES, ONE_MOTION_SLACK_PX, splitsOf } from "../src/layout/oneMotion";

// src/layout/oneMotion.ts: one change, one motion (Leo, 2026-12-12: "the layout moves as one, not
// multiple motions").

test("a box that glides one way and rests once is one motion", () => {
  expect(splitsOf("box", [100, 100, 86, 79, 77.5, 77.5, 77.5])).toEqual([]);
});

test("rows that rise with the composer and glide back down split the motion (Leo's recording)", () => {
  // Measured on the TanStack list under a short reply before the fix: up 14.1+6.9+1.5, then down 10.6+5.9+...
  const rows = [400, 385.9, 379, 377.5, 377.5, 377.5, 388.1, 394, 397, 398.6, 399.5, 399.5];
  const [split] = splitsOf("row", rows);
  expect(split?.kind).toBe("reversal");
  expect(split?.frame).toBe(6);
});

test("a box that stops and moves on the same way is a restart", () => {
  const [split] = splitsOf("controls", [500, 490, 490, 480, 480, 480, 480, 480]);
  expect(split?.kind).toBe("restart");
});

test("a render sooner than a display frame is judged on its share of the slack", () => {
  // WebKit, the rows under an opened "Worked for": an ease-out of 2.6, 3.5 px a frame, then a render 3 ms
  // after the last that moved 0.3 px, then 1.1 px in the next 15 ms. Frame by frame it read as a stop and
  // a restart; in time it is one glide.
  const row = [433.3, 472.6, 475.1, 478.6, 478.9, 480, 480.7, 481, 481.2, 481.2, 481.2, 481.2, 481.2];
  const times = [3615, 3675, 3685, 3707, 3710, 3725, 3741, 3757, 3773, 3789, 3805, 3821, 3838];
  expect(splitsOf("row", row)).toHaveLength(1);
  expect(splitsOf("row", row, undefined, undefined, times)).toEqual([]);
  // A real stop keeps its verdict with times given: a whole display frame still, then on the same way.
  const held = [500, 490, 490, 480, 480, 480, 480, 480];
  const even = held.map((_, frame) => frame * 16.7);
  expect(splitsOf("controls", held, undefined, undefined, even)[0]?.kind).toBe("restart");
});

test("a display frame's own jitter keeps the whole slack", () => {
  // Chromium, a reply under a timestamp: the row drifted 0.5 px (the list's whole-pixel scroll) in a
  // 16.6 ms frame, then glided once. The drift is no move.
  const row = [424, 423.5, 423.5, 410.4, 394.11, 393.3, 393.25, 393.25, 393.25, 393.25, 393.25];
  const times = [5220.9, 5237.5, 5370.8, 5437.6, 5487.5, 5520.8, 5537.5, 5554.2, 5570.9, 5587.5, 5604.2];
  expect(splitsOf("row", row, undefined, undefined, times)).toEqual([]);
});

test("two changes apart in time are two motions, not a split", () => {
  expect(splitsOf("box", [100, 90, 85, 85, 85, 85, 85, 95, 100, 100])).toEqual([]);
});

test("subpixel jitter is no move, and a box that leaves the view ends its track", () => {
  expect(splitsOf("box", [100, 100.3, 99.9, 100.2, undefined as unknown as number, 50, 50])).toEqual([]);
});

test("the verdict counts each split track once", () => {
  const verdict = judgeOneMotion(
    new Map([
      ["a", [0, 10, 0, 10, 0]],
      ["b", [0, 0, 0]],
    ]),
  );
  expect(verdict.split).toBe(1);
  expect(verdict.splits).toHaveLength(1);
});

test("one long render that held still for the quiet frames' time ends the burst", () => {
  // WebKit, two lines typed 400 ms apart: the renderer drew nothing for 526 ms between them.
  const top = [552, 529.25, 529.25, 506.5, 506.5, 506.5, 506.5, 506.5];
  const times = [12707, 12783, 13309, 13383, 13549, 13560, 13576, 13592];
  expect(splitsOf("composer.top", top).map((split) => split.kind)).toEqual(["restart"]);
  expect(splitsOf("composer.top", top, ONE_MOTION_SLACK_PX, ONE_MOTION_QUIET_FRAMES, times)).toEqual([]);
  // The same stop on display frames (16.7 ms) is a restart the eye sees.
  const even = top.map((_, frame) => frame * 16.7);
  expect(
    splitsOf("composer.top", top, ONE_MOTION_SLACK_PX, ONE_MOTION_QUIET_FRAMES, even).map((split) => split.kind),
  ).toEqual(["restart"]);
});

test("a short render's rounding under the slack never turns a motion back", () => {
  // WebKit, a group's header: 0.5 px of rounding in an 8 ms render, then the group opened under it.
  const head = [424, 423.5, 536.54, 550.92, 555.08, 555.93, 556, 556, 556, 556, 556, 556];
  const times = [4042, 4050, 4077, 4096, 4116, 4136, 4155, 4175, 4195, 4214, 4233, 4242];
  expect(splitsOf("head:6", head, ONE_MOTION_SLACK_PX, ONE_MOTION_QUIET_FRAMES, times)).toEqual([]);
});

test("a short render's eased step carries the glide", () => {
  // WebKit, a closed tool call's header easing in: 0.45 px in an 8 ms render, then 0.65 px in 21 ms.
  const head = [-61.5, -61.5, -61.5, 19.61, 29.59, 33.16, 33.61, 34.26, 34.4, 34.48, 34.5, 34.5, 34.5];
  const times = [10359, 10385, 10416, 10464, 10492, 10521, 10529, 10550, 10561, 10576, 10592, 10608, 10626];
  expect(splitsOf("head:0", head).map((split) => split.kind)).toEqual(["restart"]);
  expect(splitsOf("head:0", head, ONE_MOTION_SLACK_PX, ONE_MOTION_QUIET_FRAMES, times)).toEqual([]);
});

test("a motion drawn after the next change began is that change's", () => {
  // WebKit, two lines typed 400 ms apart, drawn 93 ms apart by a renderer running behind.
  const top = [529.25, 507.75, 506.5, 506.5, 506.5, 506.5, 484.19, 483.75, 483.75, 483.75, 483.75, 483.75];
  const times = [11192, 11229, 11254, 11279, 11284, 11300, 11347, 11640, 11670, 11672, 11687, 11703];
  const changes = [2, 2, 2, 2, 2, 3, 3, 3, 3, 3, 3, 3];
  expect(splitsOf("composer.top", top, ONE_MOTION_SLACK_PX, ONE_MOTION_QUIET_FRAMES, times)).toHaveLength(1);
  expect(splitsOf("composer.top", top, ONE_MOTION_SLACK_PX, ONE_MOTION_QUIET_FRAMES, times, changes)).toEqual([]);
  // A change's own motion that stops and goes on is still a restart.
  const same = changes.map(() => 2);
  expect(splitsOf("composer.top", top, ONE_MOTION_SLACK_PX, ONE_MOTION_QUIET_FRAMES, times, same)).toHaveLength(1);
});
