import { expect, test } from "bun:test";
import { laneWorking } from "../apps/cmux-bridge/src/acpmux.ts";

// A chat whose last turn failed (lane `failed`) was read as running a turn, so every move of it was
// refused "busy: a turn is running in this chat" for good. Only a running turn, a question waiting
// for the person, or a queued prompt is busy.
test("only a working or waiting lane, or a queued prompt, is a running turn", () => {
  expect(laneWorking({ lane: { state: "working" } })).toBe(true);
  expect(laneWorking({ lane: { state: "input" } })).toBe(true);
  expect(laneWorking({ lane: { state: "idle" }, queued: 1 })).toBe(true);
  expect(laneWorking({ lane: { state: "failed" } })).toBe(false);
  expect(laneWorking({ lane: { state: "lost" } })).toBe(false);
  expect(laneWorking({ lane: { state: "idle" } })).toBe(false);
  expect(laneWorking({})).toBe(false);
});
