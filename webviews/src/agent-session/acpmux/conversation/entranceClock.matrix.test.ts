import { test } from "bun:test";
import { type Frames, holdForFirstFrame, sampleStalledEntrances } from "./entranceClock";

// Every ordering through depth five, including repeated or out-of-order callbacks.
// A frame and its posted task are distinct steps; the watchdog is sampled
// explicitly to exercise the production hold and recovery without a clock wait.
const events = ["frame", "post", "hide", "cancel", "sample", "advance"] as const;
type TraceEvent = (typeof events)[number];
type Phase = "frame" | "post" | "done";
type State = "paused" | "running" | "finished";

function replay(trace: readonly TraceEvent[]) {
  let next = 0;
  const frames = new Map<number, () => void>();
  const tasks = new Map<number, () => void>();
  const scheduler: Frames = {
    request: (run) => (frames.set(++next, run), next),
    cancel: (id) => void frames.delete(id),
    post: (run) => {
      const id = ++next;
      tasks.set(id, run);
      return () => void tasks.delete(id);
    },
  };
  const drain = (queue: Map<number, () => void>) => {
    const pending = [...queue.values()];
    queue.clear();
    for (const run of pending) run();
  };
  let plays = 0;
  let finishes = 0;
  let pauses = 0;
  let mounted = true;
  let state: AnimationPlayState = "running";
  const fade = {
    animationName: "cv-enter",
    currentTime: 40,
    get playState(): AnimationPlayState {
      return state;
    },
    effect: { getComputedTiming: () => ({ endTime: 80 }), target: { closest: () => ({}) } },
    pause: () => {
      pauses++;
      state = "paused";
    },
    play: () => {
      plays++;
      state = "running";
    },
    finish: () => {
      finishes++;
      state = "finished";
      fade.currentTime = 80;
    },
  };
  const doc = { getAnimations: () => (mounted ? [fade] : []) } as unknown as Document;
  const cancel = holdForFirstFrame([fade as unknown as Animation], scheduler);

  // Reference model: a three-stage release protocol, an independently finished
  // animation, and a watchdog that can observe only mounted animations.
  let phase: Phase = "frame";
  let expectedState: State = "paused";
  let expectedTime = 0;
  let expectedMounted = true;
  let lastSample: number | undefined;
  let expectedPlays = 0;
  let expectedFinishes = 0;
  const check = (actual: unknown[], expected: unknown[], step: number) => {
    if (JSON.stringify(actual) !== JSON.stringify(expected)) {
      throw new Error(
        "entrance trace " +
          JSON.stringify(trace.slice(0, step)) +
          ": expected " +
          JSON.stringify(expected) +
          ", got " +
          JSON.stringify(actual),
      );
    }
  };
  const snapshot = (step: number) =>
    check(
      [fade.playState, fade.currentTime, frames.size, tasks.size, pauses, plays, finishes],
      [
        expectedState,
        expectedTime,
        Number(phase === "frame"),
        Number(phase === "post"),
        1,
        expectedPlays,
        expectedFinishes,
      ],
      step,
    );

  snapshot(0);
  for (const [index, event] of trace.entries()) {
    switch (event) {
      case "frame":
        drain(frames);
        if (phase === "frame") phase = "post";
        break;
      case "post":
        drain(tasks);
        if (phase === "post") {
          phase = "done";
          if (expectedState === "paused") {
            expectedState = "running";
            expectedPlays++;
          }
        }
        break;
      case "hide":
        if (mounted && fade.playState !== "finished") fade.finish();
        if (expectedMounted && expectedState !== "finished") {
          expectedState = "finished";
          expectedTime = 80;
          expectedFinishes++;
        }
        break;
      case "cancel":
        cancel();
        mounted = false;
        phase = "done";
        expectedMounted = false;
        break;
      case "sample": {
        const sample = sampleStalledEntrances(doc);
        let watching = 0;
        let finished = 0;
        if (expectedMounted && expectedState !== "finished") {
          if (lastSample === expectedTime) {
            expectedState = "finished";
            expectedTime = 80;
            expectedFinishes++;
            finished = 1;
          } else {
            lastSample = expectedTime;
            watching = 1;
          }
        }
        check([sample.watching, sample.finished], [watching, finished], index + 1);
        break;
      }
      case "advance":
        if (mounted && fade.playState === "running") fade.currentTime++;
        if (expectedMounted && expectedState === "running") expectedTime++;
        break;
    }
    snapshot(index + 1);
  }
}

test("entrance hold and stalled recovery: every event trace through depth five", () => {
  // Breadth first: the first failing trace is a shortest counterexample in this alphabet.
  let frontier: TraceEvent[][] = [[]];
  let traces = 0;
  let transitions = 0;
  for (let depth = 0; depth <= 5; depth++) {
    for (const trace of frontier) {
      replay(trace);
      traces++;
      transitions += trace.length;
    }
    if (depth < 5) frontier = frontier.flatMap((trace) => events.map((event) => [...trace, event]));
  }
  if (traces !== 9_331 || transitions !== 44_790) throw new Error("incomplete entrance trace matrix");
});
