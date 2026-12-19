import { expect, test } from "bun:test";
import { transcriptSelection } from "../src/agent-session/acpmux/transcript/transcriptSelection";

test("a transcript range includes both endpoints and copies in transcript order", () => {
  const rows = ["a", "b", "c", "d"].map((id) => ({ id }));
  const range = transcriptSelection({ first: 1, last: 2 });
  expect(rows.map((_, index) => range.has(index))).toEqual([false, true, true, false]);
  expect(range.copyIds(rows, 2)).toEqual(["b", "c"]);
  expect(transcriptSelection({ first: 0, last: 0 }).copyIds(rows, 2)).toEqual(["a"]);
  const empty = transcriptSelection(undefined);
  expect(empty.has(0)).toBe(false);
  expect(empty.copyIds(rows, 3)).toEqual(["d"]);
});

test("checking a mounted row never enumerates a long selection", () => {
  let reads = 0;
  const range = transcriptSelection({
    first: 0,
    get last() {
      reads++;
      return 99_999;
    },
  });
  expect(range.has(99_999)).toBe(true);
  expect(reads).toBeLessThan(4);
});
