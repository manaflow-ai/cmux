import { expect, test } from "bun:test";
import { effortStopCenterX, effortStopShare } from "./effortTrackModel";

test("effort stops include both track endpoints", () => {
  expect(effortStopShare(0, 4)).toBe(0);
  expect(effortStopShare(3, 4)).toBe(1);
  expect(effortStopCenterX(12, 240, 0, 4)).toBe(12);
  expect(effortStopCenterX(12, 240, 3, 4)).toBe(252);
});

test("a one-stop effort stays at the track start", () => {
  expect(effortStopShare(0, 1)).toBe(0);
  expect(effortStopCenterX(18, 160, 0, 1)).toBe(18);
});
