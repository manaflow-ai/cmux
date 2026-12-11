// A row whose reveal frame throws stops only itself: the other replies on the shared reveal clock
// keep revealing (chat-instant-under-load.md piece 4).
import { afterEach, expect, test } from "bun:test";
import { revealClock, revealFrames } from "./revealedMarkdownModel";

const saved = { ...revealFrames };
afterEach(() => {
  for (const tick of revealClock.rows) revealClock.remove(tick);
  Object.assign(revealFrames, saved);
});

test("with no display frame, the backstop timer does the frame's work", () => {
  // WebKit holding back the frames of a page that still reads visible: no frame ever runs.
  revealFrames.request = () => 1;
  revealFrames.cancel = () => {};
  let clock = 1_000;
  revealFrames.now = () => clock;
  const timers: { run: () => void; at: number }[] = [];
  revealFrames.later = (run, ms) => timers.push({ run, at: clock + ms });
  revealFrames.clear = () => {};
  let fading = true;
  revealClock.add(() => (fading = false));
  expect(timers).toHaveLength(1);
  clock = timers[0]!.at;
  timers.shift()!.run();
  // The fade ended (its span goes with it), and the clock let go of the row.
  expect(fading).toBe(false);
  expect(revealClock.rows.size).toBe(0);
});

test("frames that come do the work, and the backstop only waits again", () => {
  const queued: ((now: number) => void)[] = [];
  revealFrames.request = (callback) => queued.push(callback);
  revealFrames.cancel = () => {};
  let clock = 1_000;
  revealFrames.now = () => clock;
  const timers: { run: () => void; at: number }[] = [];
  revealFrames.later = (run, ms) => timers.push({ run, at: clock + ms });
  revealFrames.clear = () => {};
  let ticks = 0;
  revealClock.add(() => (ticks += 1) < 100);
  let frames = 0;
  for (; clock < 1_300; clock += 16) {
    const frame = queued.shift();
    if (frame) {
      frames += 1;
      frame(clock);
    }
    if (timers[0] && timers[0].at <= clock) timers.shift()!.run();
  }
  // The row ran once a frame; the timer never ran it besides.
  expect(frames).toBeGreaterThan(10);
  expect(ticks).toBe(frames);
});

test("a row whose frame throws leaves the rows after it on the clock", () => {
  const queued: ((now: number) => void)[] = [];
  revealFrames.request = (callback) => queued.push(callback);
  revealFrames.cancel = () => {};
  let later = 0;
  const broken = (): boolean => {
    throw new Error("broken row");
  };
  const next = (): boolean => {
    later += 1;
    return later < 3;
  };
  revealClock.add(broken);
  revealClock.add(next);
  expect(() => queued.shift()!(16)).toThrow("broken row");
  expect(revealClock.rows.has(next)).toBe(true);
  revealClock.remove(broken);
  // The clock asks for another frame for the rows still revealing, and runs them to their end.
  for (let now = 32; queued.length && now < 1_000; now += 16) queued.shift()!(now);
  expect(later).toBe(3);
  expect(revealClock.rows.size).toBe(0);
});
