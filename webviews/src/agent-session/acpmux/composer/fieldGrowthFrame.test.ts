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

type ManualRuntime = {
  frames: FrameRequestCallback[];
  timers: (() => void)[];
  restore: () => void;
};

function installManualRuntime(): ManualRuntime {
  const runtime = globalThis;
  const frames: FrameRequestCallback[] = [];
  const timers: (() => void)[] = [];
  const hadRequestAnimationFrame = Object.prototype.hasOwnProperty.call(runtime, "requestAnimationFrame");
  const hadSetTimeout = Object.prototype.hasOwnProperty.call(runtime, "setTimeout");
  const hadMessageChannel = Object.prototype.hasOwnProperty.call(runtime, "MessageChannel");
  const originalRequestAnimationFrame = runtime.requestAnimationFrame;
  const originalSetTimeout = runtime.setTimeout;
  const originalMessageChannel = runtime.MessageChannel;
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
  Object.defineProperty(runtime, "MessageChannel", {
    configurable: true,
    value: class ManualMessageChannel {
      port1 = {
        onmessage: undefined as ((event: unknown) => void) | undefined,
        close() {},
      };
      port2 = {
        postMessage: () => {
          timers.push(() => this.port1.onmessage?.(undefined));
        },
      };
    },
  });
  return {
    frames,
    timers,
    restore() {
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
      if (hadMessageChannel)
        Object.defineProperty(runtime, "MessageChannel", {
          configurable: true,
          value: originalMessageChannel,
        });
      else Reflect.deleteProperty(runtime, "MessageChannel");
    },
  };
}

test("keeps a growth scheduled re-entrantly while the deferred callback runs", () => {
  const manual = installManualRuntime();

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

    while (manual.frames.length > 0 || manual.timers.length > 0) {
      manual.frames.shift()?.(0);
      manual.timers.shift()?.();
    }

    expect(seen).toEqual([62, 84]);
    controller.stop();
  } finally {
    manual.restore();
  }
});

test("replays a held resize even when the next growth is already queued", () => {
  const manual = installManualRuntime();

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
      manual.frames.shift()?.(0);
      manual.timers.shift()?.();
    };
    while (manual.frames.length > 0 || manual.timers.length > 0) {
      runOne();
    }

    expect(resized).toBe(1);
    controller.stop();
  } finally {
    manual.restore();
  }
});

test("does not hold a resize owned by another dock clock", () => {
  const manual = installManualRuntime();

  try {
    let resized = 0;
    let controller!: ReturnType<typeof deferFieldGrowth>;
    controller = deferFieldGrowth(
      () => {
        expect(controller.holdResize(false)).toBe(false);
      },
      () => {
        resized += 1;
      },
    );
    controller.schedule(growth(62));

    while (manual.frames.length > 0 || manual.timers.length > 0) {
      manual.frames.shift()?.(0);
      manual.timers.shift()?.();
    }

    expect(resized).toBe(0);
    controller.stop();
  } finally {
    manual.restore();
  }
});
