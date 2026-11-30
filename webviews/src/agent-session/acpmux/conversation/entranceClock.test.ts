import { describe, expect, test } from "bun:test";
import { holdEntranceForFirstFrame } from "./entranceClock";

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

describe("holdEntranceForFirstFrame batched per commit", () => {
  test("rows one commit mounts are read with one document.getAnimations()", () => {
    const batches: Array<() => void> = [];
    let reads = 0;
    const animations: Fake[] = [];
    const doc = { getAnimations: () => (reads++, animations) };
    const element = (parent?: object) =>
      ({ isConnected: true, ownerDocument: doc, parentElement: parent ?? null, getAnimations: () => [] }) as object;
    const a = element();
    const b = element();
    const child = element(b);
    const on = (target: object, name: string, pseudo?: string) =>
      Object.assign(fake(name), { effect: { ...fake(name).effect, target, pseudoElement: pseudo ?? null } });
    const fadeA = on(a, "cv-enter-fade");
    const popChild = on(child, "cv-send-pop");
    const pseudoA = on(a, "cv-enter", "::before");
    const spinner = on(a, "cv-spin");
    animations.push(fadeA, popChild, pseudoA, spinner);
    const clock = { ...frames(), batch: (run: () => void) => void batches.push(run) };
    holdEntranceForFirstFrame(a as Element, clock);
    const cancelB = holdEntranceForFirstFrame(b as Element, clock, true);
    expect(batches.length).toBe(1);
    expect(fadeA.playState).toBe("running");
    batches[0]!();
    expect(reads).toBe(1);
    expect(fadeA.playState).toBe("paused");
    expect(popChild.playState).toBe("paused");
    expect(pseudoA.playState).toBe("running");
    expect(spinner.playState).toBe("running");
    cancelB();
    clock.flush();
    clock.paint();
    expect(fadeA.playState).toBe("running");
    expect(popChild.playState).toBe("paused");
  });
});
