import { describe, expect, test } from "bun:test";
import { inputFirstFrames, KEY_FRAME_MS } from "./inputFirst";

function harness() {
  let t = 0;
  let key: (() => void) | undefined;
  const frames: (() => void)[] = [];
  const schedule = inputFirstFrames(
    { addEventListener: (_type: string, fn: () => void) => void (key = fn) } as unknown as Document,
    (run) => {
      frames.push(run);
      return () => void frames.splice(frames.indexOf(run), 1);
    },
    () => t,
  );
  const frame = (at: number) => {
    t = at;
    const due = frames.splice(0);
    for (const run of due) run();
  };
  return { schedule, frames, frame, key: (at: number) => ((t = at), key!()) };
}

describe("inputFirstFrames", () => {
  test("no key: the snapshot runs in the next frame", () => {
    const h = harness();
    let ran = 0;
    h.schedule(() => ran++);
    h.frame(16);
    expect(ran).toBe(1);
  });

  test("a key just before the frame: the snapshot waits one frame, never two", () => {
    const h = harness();
    let ran = 0;
    h.key(10);
    h.schedule(() => ran++);
    h.frame(16);
    expect(ran).toBe(0);
    h.key(30);
    h.frame(32);
    expect(ran).toBe(1);
  });

  test("an older key doesn't hold the frame", () => {
    const h = harness();
    let ran = 0;
    h.key(0);
    h.schedule(() => ran++);
    h.frame(KEY_FRAME_MS);
    expect(ran).toBe(1);
  });

  test("cancel works before and after the yield", () => {
    const h = harness();
    let ran = 0;
    h.schedule(() => ran++)();
    h.frame(16);
    h.key(30);
    const cancel = h.schedule(() => ran++);
    h.frame(32);
    cancel();
    h.frame(48);
    expect(ran).toBe(0);
    expect(h.frames.length).toBe(0);
  });
});
