import { expect, test } from "bun:test";
import { selectionBounds } from "../src/agent-session/acpmux/transcript/selectionBounds";

test("keyboard selection keeps the first occurrence of both IDs in either direction", () => {
  const rows = ["a", "b", "b", "c", "a"].map((id) => ({ id }));
  expect(selectionBounds(rows, "b", "c")).toEqual({ first: 1, last: 3 });
  expect(selectionBounds(rows, "c", "b")).toEqual({ first: 1, last: 3 });
  expect(selectionBounds(rows, "a", "a")).toEqual({ first: 0, last: 0 });
  expect(selectionBounds(rows, "gone", "b")).toBe(undefined);
  expect(selectionBounds(rows, "b", "gone")).toBe(undefined);
  expect(selectionBounds([], "a", "b")).toBe(undefined);
});

test("a selection near the tail reads each row ID at most once", () => {
  let reads = 0;
  const rows = Array.from({ length: 1000 }, (_, index) => ({
    get id() {
      reads++;
      return String(index);
    },
  }));
  expect(selectionBounds(rows, "999", "998")).toEqual({ first: 998, last: 999 });
  expect(reads).toBeLessThanOrEqual(rows.length);
});
