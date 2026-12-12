// The diff's selection and annotation wash (solidAnnotationFills.ts): opaque, so a selection that starts
// in a changed word shows one even fill, not the word's tint under a see-through one.
import { expect, test } from "bun:test";
import { solidFills } from "./solidAnnotationFills";

const page = { r: 30, g: 30, b: 30, a: 1 };
const ink = { r: 236, g: 236, b: 236, a: 1 };
const base = { r: 64, g: 132, b: 230, a: 0.4 };
const wash = { r: 255, g: 200, b: 0, a: 0.25 };

test("both fills are opaque", () => {
  const fills = solidFills(page, base, ink, wash);
  expect(fills.selection).toMatch(/^rgb\(\d+ \d+ \d+ \/ 0\.99\)$/);
  expect(fills.wash).toMatch(/^rgb\(\d+ \d+ \d+ \/ 0\.99\)$/);
});

test("the wash is the chat's wash laid on the page", () => {
  // 25% of (255, 200, 0) over (30, 30, 30).
  expect(solidFills(page, base, ink, wash).wash).toBe("rgb(86 73 22 / 0.99)");
});
