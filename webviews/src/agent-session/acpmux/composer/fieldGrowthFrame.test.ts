import { afterEach, beforeEach, expect, test } from "bun:test";
import { deferFieldGrowth } from "./fieldGrowthFrame";

let frames: FrameRequestCallback[] = [];
let tasks: (() => void)[] = [];
const savedRequestAnimationFrame = globalThis.requestAnimationFrame;
const savedCancelAnimationFrame = globalThis.cancelAnimationFrame;
const savedSetTimeout = globalThis.setTimeout;

beforeEach(() => {
  frames = [];
  tasks = [];
  globalThis.requestAnimationFrame = (callback) => {
    frames.push(callback);
    return frames.length;
  };
  globalThis.cancelAnimationFrame = () => {};
  globalThis.setTimeout = ((callback: TimerHandler) => {
    tasks.push(callback as () => void);
    return tasks.length as unknown as ReturnType<typeof setTimeout>;
  }) as unknown as typeof setTimeout;
});

afterEach(() => {
  if (savedRequestAnimationFrame) globalThis.requestAnimationFrame = savedRequestAnimationFrame;
  else delete (globalThis as { requestAnimationFrame?: unknown }).requestAnimationFrame;
  if (savedCancelAnimationFrame) globalThis.cancelAnimationFrame = savedCancelAnimationFrame;
  else delete (globalThis as { cancelAnimationFrame?: unknown }).cancelAnimationFrame;
  globalThis.setTimeout = savedSetTimeout;
});

const growth = (from: number) => ({
  target: {} as HTMLElement,
  detail: { from, to: from + 1, easing: "linear", duration: 1, animation: {} as Animation },
});

const nextFrame = () => {
  const callbacks = frames.splice(0);
  for (const callback of callbacks) callback(0);
};

const nextTask = () => {
  const callbacks = tasks.splice(0);
  for (const callback of callbacks) callback();
};

test("a growth scheduled during run is flushed after the release callback", () => {
  const seen: number[] = [];
  let controller!: ReturnType<typeof deferFieldGrowth>;
  controller = deferFieldGrowth(
    ({ detail }) => {
      seen.push(detail.from);
      if (detail.from === 1) controller.schedule(growth(2));
    },
    () => {},
  );

  controller.schedule(growth(1));
  nextFrame();
  expect(seen).toEqual([]);
  nextTask();
  expect(seen).toEqual([1]);
  nextFrame();
  expect(seen).toEqual([1]);
  nextTask();
  expect(seen).toEqual([1, 2]);
});

test("the latest growth is coalesced and a held resize replays once", () => {
  const seen: number[] = [];
  let resized = 0;
  const controller = deferFieldGrowth(
    ({ detail }) => {
      seen.push(detail.from);
    },
    () => {
      resized++;
    },
  );

  controller.schedule(growth(1));
  controller.schedule(growth(2));
  expect(controller.holdResize()).toBe(true);
  nextFrame();
  expect(seen).toEqual([]);
  nextTask();
  expect(seen).toEqual([2]);
  expect(resized).toBe(0);
  nextFrame();
  expect(resized).toBe(0);
  nextTask();
  expect(resized).toBe(1);
  nextFrame();
  nextTask();
  expect(resized).toBe(1);
});

test("stop after growth cancels the held resize replay", () => {
  const events: string[] = [];
  const controller = deferFieldGrowth(
    () => events.push("growth"),
    () => events.push("resize"),
  );
  controller.schedule(growth(1));
  expect(controller.holdResize()).toBe(true);
  nextFrame();
  nextTask();
  controller.stop();
  nextFrame();
  nextTask();
  expect(events).toEqual(["growth"]);
});

test("stop cancels pending growth and held-release callbacks", () => {
  let seen = 0;
  let resized = 0;
  const controller = deferFieldGrowth(
    () => {
      seen++;
    },
    () => {
      resized++;
    },
  );

  controller.schedule(growth(1));
  controller.holdResize();
  controller.stop();
  nextFrame();
  nextTask();
  nextFrame();
  nextTask();
  expect(seen).toBe(0);
  expect(resized).toBe(0);
});

test("a dropped growth leaves the frame to a held resize, and later growths do not join it", () => {
  const events: string[] = [];
  const controller = deferFieldGrowth(
    ({ detail }) => events.push(`growth ${detail.from}`),
    () => events.push("resize"),
  );
  controller.schedule(growth(1));
  controller.schedule(growth(2));
  expect(controller.holdResize()).toBe(true);
  const latest = controller.waiting()!;
  expect(latest.detail.from).toBe(2);
  controller.drop(latest);
  expect(controller.busy()).toBe(false);
  // Still held: the frame that would have run the growth replays the resize.
  expect(controller.holdResize()).toBe(true);
  nextFrame();
  nextTask();
  expect(events).toEqual(["resize"]);
  nextFrame();
  nextTask();
  expect(events).toEqual(["resize"]);
});

test("a dropped growth without a held resize cancels the empty frame", () => {
  const events: string[] = [];
  const controller = deferFieldGrowth(
    () => events.push("growth"),
    () => events.push("resize"),
  );
  const one = growth(1);
  controller.schedule(one);
  controller.drop(one);
  nextFrame();
  nextTask();
  expect(events).toEqual([]);
});
