// RFD 0167 orchestrator-16: the follow pass reads the glide's inputs (the fold's duration, the live line's
// words in its row) before the chase writes the thread's translate, and `place` reads neither again.
// After that write each read was a forced style recalc or layout of its own (bench/orchestrator-16.bench.ts
// ORCH_LAYOUT=1: `foldMs` 9.8 ms/s of style, `placement` 7.7 ms/s of layout).
import { afterEach, expect, test } from "bun:test";
import { foldMotion } from "../src/agent-session/acpmux/conversation/fold";
import { createTailGlide, type PlacedRows } from "../src/agent-session/acpmux/conversation/tailGlide";
import { LIVE_THINKING } from "../src/agent-session/acpmux/conversation/turns";

const realDuration = foldMotion.duration;
afterEach(() => {
  foldMotion.duration = realDuration;
});

function fixture() {
  const reads: string[] = [];
  foldMotion.duration = () => {
    reads.push("fold");
    return 180;
  };
  const words = {
    get offsetTop() {
      reads.push("words");
      return 12;
    },
    offsetParent: null as unknown,
  };
  const live = { querySelector: () => words } as unknown as HTMLElement;
  words.offsetParent = live;
  const thread = { animate: () => undefined } as unknown as HTMLElement;
  const ids = ["a", "b", LIVE_THINKING];
  const placedRows = (): PlacedRows => ({
    idAt: (index) => ids[index],
    indexOf: (id) => ids.indexOf(id),
    topAt: (index) => index * 40,
    heightAt: () => 40,
    rowAt: (index) => (ids[index] === LIVE_THINKING ? live : undefined),
    mounted: [{ first: 0, last: ids.length }],
  });
  return { reads, thread, placedRows };
}

test("place uses what read took for the same pass, reading nothing after the chase's write", () => {
  const { reads, thread, placedRows } = fixture();
  const glide = createTailGlide();
  const placed = placedRows();
  glide.read(thread, placed, true);
  expect(reads).toEqual(["fold", "words"]);
  // The chase writes the thread's translate here; place must not read after it.
  glide.place(thread, false, undefined, true, undefined, undefined, placed);
  expect(reads).toEqual(["fold", "words"]);
});

test("a later pass with other rows reads for itself", () => {
  const { reads, thread, placedRows } = fixture();
  const glide = createTailGlide();
  glide.read(thread, placedRows(), true);
  glide.place(thread, false, undefined, true, undefined, undefined, placedRows());
  expect(reads).toEqual(["fold", "words", "fold", "words"]);
});

test("what read took serves one place only", () => {
  const { reads, thread, placedRows } = fixture();
  const glide = createTailGlide();
  const placed = placedRows();
  glide.read(thread, placed, true);
  glide.place(thread, false, undefined, true, undefined, undefined, placed);
  glide.place(thread, false, undefined, true, undefined, undefined, placed);
  expect(reads).toEqual(["fold", "words", "fold", "words"]);
});

test("an untracked pass with no glide playing reads nothing early, as place would not", () => {
  const { reads, thread, placedRows } = fixture();
  const glide = createTailGlide();
  glide.read(thread, placedRows(), false);
  expect(reads).toEqual([]);
});
