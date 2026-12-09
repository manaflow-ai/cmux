import { describe, expect, test } from "bun:test";
import {
  ENTER_PLAY_ATTRIBUTE,
  ENTER_STALE_MS,
  enterOnFrame,
  holdEntranceForFirstFrame,
  holdForFirstFrame,
} from "./entranceClock";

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
  test("rests the entrance at its visible end until the frame's rendering puts it at its start, then plays it", () => {
    const fade = fake("cv-enter-fade");
    const clock = frames();
    holdEntranceForFirstFrame(row([fade]), clock);
    expect(fade.playState).toBe("paused");
    expect(fade.currentTime).toBe(80);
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
    expect(pop.currentTime).toBe(450);
    clock.flush();
    expect(pop.currentTime).toBe(0);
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

// WebKit can hold a page's frames and its animation timeline while the page reads visible, and not
// give them back (Leo, 2026-12-08: "this chat your messages unloaded for some reason even though your
// tool calls were kept"). An entrance must then rest visible, with no timer to rescue it (Leo,
// 2026-12-09: "Make entrances end visible by default").
describe("an entrance whose page renders no frame", () => {
  test("a held entrance stays at its visible end, never at its start", () => {
    const reply = fake("cv-message-enter", 80, 0);
    const pop = fake("cv-send-pop", 450, 0);
    const clock = frames();
    holdEntranceForFirstFrame(row([reply, pop]), clock);
    // No frame and no paint, ever.
    expect([reply.currentTime, pop.currentTime]).toEqual([80, 450]);
    expect([reply.playState, pop.playState]).toEqual(["paused", "paused"]);
  });

  test("a Web Animation held for the first frame rests at its end, delay included", () => {
    const web = fake(undefined, 520, 0);
    holdForFirstFrame([web as unknown as Animation], frames());
    expect(web.currentTime).toBe(520);
  });
});

describe("enterOnFrame", () => {
  function page(hidden = false) {
    return {
      visibilityState: hidden ? "hidden" : "visible",
      addEventListener: () => {},
      documentElement: { dataset: {} },
    } as unknown as Document;
  }
  function element(doc: Document) {
    const attributes = new Map<string, string>();
    return {
      ownerDocument: doc,
      isConnected: true,
      attributes,
      setAttribute: (name: string, value: string) => void attributes.set(name, value),
    };
  }
  const gate = (node: ReturnType<typeof element>, clock: ReturnType<typeof frames>, now: () => number) =>
    enterOnFrame(node as unknown as Element, clock, now);

  test("with no frame the element never gets to play, so it draws at its rest", () => {
    const clock = frames();
    const block = element(page());
    gate(block, clock, () => 0);
    expect(block.attributes.has(ENTER_PLAY_ATTRIBUTE)).toBe(false);
  });

  test("the next rendering update lets every gated element play, from one request", () => {
    const clock = frames();
    const doc = page();
    const block = element(doc);
    const words = element(doc);
    gate(block, clock, () => 0);
    gate(words, clock, () => 0);
    expect(clock.queued.size).toBe(1);
    clock.flush();
    expect(block.attributes.has(ENTER_PLAY_ATTRIBUTE)).toBe(true);
    expect(words.attributes.has(ENTER_PLAY_ATTRIBUTE)).toBe(true);
  });

  test("an element is gated once", () => {
    const clock = frames();
    const block = element(page());
    gate(block, clock, () => 0);
    clock.flush();
    block.attributes.clear();
    gate(block, clock, () => 0);
    expect(clock.queued.size).toBe(0);
  });

  test("a frame that comes late or to a hidden page leaves the element at its rest", () => {
    let now = 0;
    const late = frames();
    const block = element(page());
    gate(block, late, () => now);
    now = ENTER_STALE_MS;
    late.flush();
    expect(block.attributes.has(ENTER_PLAY_ATTRIBUTE)).toBe(false);
    const hidden = frames();
    const away = element(page(true));
    gate(away, hidden, () => 0);
    hidden.flush();
    expect(away.attributes.has(ENTER_PLAY_ATTRIBUTE)).toBe(false);
  });
});
