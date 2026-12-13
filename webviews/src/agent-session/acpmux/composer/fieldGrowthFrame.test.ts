import { expect, test } from "bun:test";
import { deferFieldGrowth } from "./fieldGrowthFrame";
import type { FieldGrowthDetail } from "./fieldGrowthEvent";

type Runtime = typeof globalThis & {
  scheduler?: { postTask?: (task: () => void, options: { priority: string }) => unknown };
};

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
  const runtime = globalThis as Runtime;
  const frames: FrameRequestCallback[] = [];
  const tasks: (() => void)[] = [];
  const originalRequestAnimationFrame = runtime.requestAnimationFrame;
  const originalScheduler = runtime.scheduler;
  Object.defineProperty(runtime, "requestAnimationFrame", {
    configurable: true,
    value: (callback: FrameRequestCallback) => {
      frames.push(callback);
      return frames.length;
    },
  });
  Object.defineProperty(runtime, "scheduler", {
    configurable: true,
    value: { postTask: (task: () => void) => void tasks.push(task) },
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

    while (frames.length > 0) {
      frames.shift()!(0);
      tasks.shift()!();
    }

    expect(seen).toEqual([62, 84]);
    controller.stop();
  } finally {
    Object.defineProperty(runtime, "requestAnimationFrame", {
      configurable: true,
      value: originalRequestAnimationFrame,
    });
    Object.defineProperty(runtime, "scheduler", {
      configurable: true,
      value: originalScheduler,
    });
  }
});
