import { expect, test } from "bun:test";
import { deferFieldGrowth } from "./fieldGrowthFrame";
import type { FieldGrowthDetail } from "./fieldGrowthEvent";

const growth = (to: number) =>
  ({
    target: {} as HTMLElement,
    detail: {
      from: to - 22,
      to,
      easing: "ease-out",
      duration: 60,
      animation: {} as Animation,
    } satisfies FieldGrowthDetail,
  }) as const;

test("keeps a growth scheduled re-entrantly while the deferred callback runs", () => {
  const runtime = globalThis;
  const frames: FrameRequestCallback[] = [];
  const timers: (() => void)[] = [];
  const hadRequestAnimationFrame = Object.prototype.hasOwnProperty.call(runtime, "requestAnimationFrame");
  const hadSetTimeout = Object.prototype.hasOwnProperty.call(runtime, "setTimeout");
  const originalRequestAnimationFrame = runtime.requestAnimationFrame;
  const originalSetTimeout = runtime.setTimeout;
  Object.defineProperty(runtime, "requestAnimationFrame", {
    configurable: true,
    value: (callback: FrameRequestCallback) => {
      frames.push(callback);
      return frames.length;
    },
  });
  Object.defineProperty(runtime, "setTimeout", {
    configurable: true,
    value: (task: () => void) => {
      timers.push(task);
      return timers.length;
    },
  });

  try {
    const seen: number[] = [];
    let controller!: ReturnType<typeof deferFieldGrowth>;
    controller = deferFieldGrowth(
      ({ detail }) => {
        seen.push(detail.to);
        if (seen.length === 1) controller.schedule(growth(84));
      },
      () => {},
    );
    controller.schedule(growth(62));

    while (frames.length > 0 || timers.length > 0) {
      frames.shift()?.(0);
      timers.shift()?.();
    }

    expect(seen).toEqual([62, 84]);
    controller.stop();
  } finally {
    if (hadRequestAnimationFrame)
      Object.defineProperty(runtime, "requestAnimationFrame", {
        configurable: true,
        value: originalRequestAnimationFrame,
      });
    else Reflect.deleteProperty(runtime, "requestAnimationFrame");
    if (hadSetTimeout)
      Object.defineProperty(runtime, "setTimeout", {
        configurable: true,
        value: originalSetTimeout,
      });
    else Reflect.deleteProperty(runtime, "setTimeout");
  }
});

test("replays a held resize even when the next growth is already queued", () => {
  const runtime = globalThis;
  const frames: FrameRequestCallback[] = [];
  const timers: (() => void)[] = [];
  const hadRequestAnimationFrame = Object.prototype.hasOwnProperty.call(runtime, "requestAnimationFrame");
  const hadSetTimeout = Object.prototype.hasOwnProperty.call(runtime, "setTimeout");
  const originalRequestAnimationFrame = runtime.requestAnimationFrame;
  const originalSetTimeout = runtime.setTimeout;
  Object.defineProperty(runtime, "requestAnimationFrame", {
    configurable: true,
    value: (callback: FrameRequestCallback) => {
      frames.push(callback);
      return frames.length;
    },
  });
  Object.defineProperty(runtime, "setTimeout", {
    configurable: true,
    value: (task: () => void) => {
      timers.push(task);
      return timers.length;
    },
  });

  try {
    let resized = 0;
    let controller!: ReturnType<typeof deferFieldGrowth>;
    controller = deferFieldGrowth(
      ({ detail }) => {
        if (detail.to === 62) {
          expect(controller.holdResize()).toBe(true);
          controller.schedule(growth(84));
        }
      },
      () => {
        resized += 1;
      },
    );
    controller.schedule(growth(62));

    const runOne = () => {
      frames.shift()?.(0);
      timers.shift()?.();
    };
    runOne();
    runOne();
    runOne();

    expect(resized).toBe(1);
    while (frames.length > 0 || timers.length > 0) {
      runOne();
    }
    controller.stop();
  } finally {
    if (hadRequestAnimationFrame)
      Object.defineProperty(runtime, "requestAnimationFrame", {
        configurable: true,
        value: originalRequestAnimationFrame,
      });
    else Reflect.deleteProperty(runtime, "requestAnimationFrame");
    if (hadSetTimeout)
      Object.defineProperty(runtime, "setTimeout", {
        configurable: true,
        value: originalSetTimeout,
      });
    else Reflect.deleteProperty(runtime, "setTimeout");
  }
});
