import { expect, test } from "bun:test";
import { railVisibility } from "./model";

test("the prompt rail remains painted while occlusion only removes interaction", () => {
  expect(railVisibility(true, false, false, false, false)).toEqual({
    rendered: true,
    interactive: false,
    occluded: true,
  });
  expect(railVisibility(true, true, false, false, false)).toEqual({
    rendered: true,
    interactive: true,
    occluded: false,
  });
  expect(railVisibility(true, false, true, false, false).interactive).toBe(true);
  expect(railVisibility(false, false, false, false, false)).toEqual({
    rendered: true,
    interactive: true,
    occluded: false,
  });
});
