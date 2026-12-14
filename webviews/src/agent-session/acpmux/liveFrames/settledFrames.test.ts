import { describe, expect, test } from "bun:test";
import { TurnFramesCache } from "./framesCache";
import { readSettledTurnFrames } from "./settledFrames";

const thumb = { mimeType: "image/png", data: "aW1hZ2U=" };
const start = { index: 0, trigger: "turn-start", thumb };
const end = { index: 1, trigger: "turn-end", thumb };

describe("settled turn frame history", () => {
  test("waits through empty and partial replies before caching the final list", async () => {
    const history = new TurnFramesCache();
    let calls = 0;
    const replies = [
      { pending: true, frames: [] },
      { pending: true, frames: [start] },
      { pending: false, frames: [start, end] },
    ];
    const load = () => readSettledTurnFrames(async () => replies[calls++]);
    const first = history.read("turn", load);
    expect(history.peek("turn")).toBeUndefined();
    expect(history.read("turn", load)).toBe(first);
    expect((await first).map((frame) => frame.trigger)).toEqual(["turn-start", "turn-end"]);
    expect(history.peek("turn")?.frames).toHaveLength(2);
    expect(calls).toBe(3);
  });

  test("a bounded pending result stays retryable", async () => {
    const history = new TurnFramesCache();
    let calls = 0;
    const load = () =>
      readSettledTurnFrames(async () => {
        calls += 1;
        return calls <= 3 ? { pending: true, frames: [start] } : { pending: false, frames: [start, end] };
      });
    expect(await history.read("turn", load)).toEqual([]);
    expect(history.peek("turn")).toBeUndefined();
    expect(await history.read("turn", load)).toHaveLength(2);
    expect(calls).toBe(4);
  });

  test("older daemons and truly empty settled histories need only one reply", async () => {
    for (const reply of [{ frames: [] }, { pending: false, frames: [] }]) {
      const history = new TurnFramesCache();
      let calls = 0;
      const load = () => readSettledTurnFrames(async () => (calls++, reply));
      expect(await history.read("turn", load)).toEqual([]);
      expect(history.peek("turn")).toEqual({ frames: [] });
      expect(await history.read("turn", load)).toEqual([]);
      expect(calls).toBe(1);
    }
  });
});
