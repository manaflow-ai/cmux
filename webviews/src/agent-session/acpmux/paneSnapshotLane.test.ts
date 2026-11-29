import { expect, test } from "bun:test";
import { FrameDraws, type RequestFrame } from "./paneSnapshotLane";

/// A manual frame: `tick()` runs what was asked for.
function manualFrame() {
  let pending: (() => void) | undefined;
  let asked = 0;
  const requestFrame: RequestFrame = (cb) => {
    asked += 1;
    pending = cb;
    return () => {
      if (pending === cb) pending = undefined;
    };
  };
  return {
    requestFrame,
    asked: () => asked,
    tick: () => {
      const cb = pending;
      pending = undefined;
      cb?.();
    },
  };
}

test("snapshots queued within one frame draw once, the newest", () => {
  const frame = manualFrame();
  const frames = new FrameDraws(frame.requestFrame);
  const drawn: string[] = [];
  frames.queue(() => drawn.push("a"));
  frames.queue(() => drawn.push("b"));
  frames.queue(() => drawn.push("c"));
  expect(frame.asked()).toBe(1);
  expect(frames.waiting).toBe(true);
  expect(drawn).toEqual([]);
  frame.tick();
  expect(drawn).toEqual(["c"]);
  expect(frames.waiting).toBe(false);
  // The next frame's snapshot asks for a frame of its own.
  frames.queue(() => drawn.push("d"));
  expect(frame.asked()).toBe(2);
  frame.tick();
  expect(drawn).toEqual(["c", "d"]);
});

test("an urgent draw drops the queued one, which is older", () => {
  const frame = manualFrame();
  const frames = new FrameDraws(frame.requestFrame);
  const drawn: string[] = [];
  frames.queue(() => drawn.push("older"));
  frames.drop();
  expect(frames.waiting).toBe(false);
  frame.tick();
  expect(drawn).toEqual([]);
  // A snapshot after the urgent one is queued again.
  frames.queue(() => drawn.push("newer"));
  frame.tick();
  expect(drawn).toEqual(["newer"]);
});
