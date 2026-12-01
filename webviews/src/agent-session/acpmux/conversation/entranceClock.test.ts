import { describe, expect, test } from "bun:test";
import { holdEntranceForFirstFrame } from "../../../chat/transcript/conversation/entranceClock";

type Fake = {
  animationName?: string;
  playState: AnimationPlayState;
  currentTime: number | null;
  effect: { getComputedTiming: () => { endTime: number } };
  pause: () => void;
  play: () => void;
};

function fake(name: string | undefined, endTime = 80, currentTime = 40): Fake {
  const animation: Fake = {
    playState: "running",
    currentTime,
    effect: { getComputedTiming: () => ({ endTime }) },
    pause: () => void (animation.playState = "paused"),
    play: () => void (animation.playState = "running"),
  };
  if (name) animation.animationName = name;
  return animation;
}

function frames() {
  const queued = new Map<number, () => void>();
  const posted = new Map<number, () => void>();
  let next = 1;
  return {
    queued,
    posted,
    request: (run: () => void) => {
      queued.set(next, run);
      return next++;
    },
    cancel: (handle: number) => void queued.delete(handle),
    post: (run: () => void) => {
      const handle = next++;
      posted.set(handle, run);
      return () => void posted.delete(handle);
    },
    flush: () => {
      const runs = [...queued.values()];
      queued.clear();
      for (const run of runs) run();
    },
    paint: () => {
      const runs = [...posted.values()];
      posted.clear();
      for (const run of runs) run();
    },
  };
}

const row = (animations: Fake[]) => ({ getAnimations: () => animations }) as unknown as Element;

describe("holdEntranceForFirstFrame", () => {
  test("holds the entrance through the frame's rendering, then plays it", () => {
    const fade = fake("cv-enter-fade");
    const clock = frames();
    holdEntranceForFirstFrame(row([fade]), clock);
    expect(fade.playState).toBe("paused");
    expect(fade.currentTime).toBe(0);
    clock.flush();
    expect(fade.playState).toBe("paused");
    expect(fade.currentTime).toBe(0);
    clock.paint();
    expect(fade.playState).toBe("running");
    expect(fade.currentTime).toBe(0);
  });

  test("leaves other animations alone: infinite ones, unnamed ones, other keyframes", () => {
    const shimmer = fake("cv-enter", Infinity);
    const waapi = fake(undefined);
    const other = fake("cv-fold");
    const clock = frames();
    holdEntranceForFirstFrame(row([shimmer, waapi, other]), clock);
    expect([shimmer, waapi, other].map((animation) => animation.playState)).toEqual(["running", "running", "running"]);
    expect(clock.queued.size).toBe(0);
  });

  test("an unmount before the frame cancels the request", () => {
    const fade = fake("cv-enter");
    const clock = frames();
    const cancel = holdEntranceForFirstFrame(row([fade]), clock);
    cancel();
    expect(clock.queued.size).toBe(0);
  });

  test("an unmount after the frame callback cancels the posted release", () => {
    const fade = fake("cv-enter");
    const clock = frames();
    const cancel = holdEntranceForFirstFrame(row([fade]), clock);
    clock.flush();
    expect(clock.posted.size).toBe(1);
    cancel();
    expect(clock.posted.size).toBe(0);
    clock.paint();
    expect(fade.playState).toBe("paused");
  });

  test("a page hide that finishes the held entrance is not replayed", () => {
    const fade = fake("cv-enter");
    const clock = frames();
    holdEntranceForFirstFrame(row([fade]), clock);
    clock.flush();
    fade.playState = "finished";
    clock.paint();
    expect(fade.playState).toBe("finished");
  });

  test("a sent prompt's pop on its presentation wrapper is held through the frame with subtree", () => {
    const pop = fake("cv-send-pop", 450, 120);
    const clock = frames();
    let asked: GetAnimationsOptions | undefined;
    const sent = {
      getAnimations: (options?: GetAnimationsOptions) => {
        asked = options;
        return options?.subtree ? [pop] : [];
      },
    } as unknown as Element;
    holdEntranceForFirstFrame(sent, clock, true);
    expect(asked).toEqual({ subtree: true });
    expect(pop.playState).toBe("paused");
    expect(pop.currentTime).toBe(0);
    clock.flush();
    clock.paint();
    expect(pop.playState).toBe("running");
  });

  test("without subtree a row's descendants' animations are left alone", () => {
    const pop = fake("cv-send-pop", 450, 120);
    const clock = frames();
    const sent = {
      getAnimations: (options?: GetAnimationsOptions) => (options?.subtree ? [pop] : []),
    } as unknown as Element;
    holdEntranceForFirstFrame(sent, clock);
    expect(pop.playState).toBe("running");
    expect(clock.queued.size).toBe(0);
  });
});
