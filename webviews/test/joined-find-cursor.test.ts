import { expect, test } from "bun:test";
import { joinedFindCursor } from "../src/agent-session/acpmux/conversation/joinedFindCursor";

test("adjacent Find matches keep their own side of a joined boundary", () => {
  const nodes = ["", "a", "", "😀", "b"].map((textContent) => ({ textContent }));
  const locate = joinedFindCursor(nodes);
  expect(locate(0, false)).toEqual([nodes[1], 0]);
  expect(locate(1, true)).toEqual([nodes[1], 1]);
  expect(locate(1, false)).toEqual([nodes[3], 0]);
  expect(locate(4, true)).toEqual([nodes[4], 1]);
});

test("joined matches visit a linear number of node lengths", () => {
  let reads = 0;
  const nodes = Array.from({ length: 128 }, () => ({
    get textContent() {
      reads++;
      return "x";
    },
  }));
  const locate = joinedFindCursor(nodes);
  for (let i = 0; i < nodes.length; i++) {
    expect(locate(i, false)[0]).toBe(nodes[i]!);
    expect(locate(i + 1, true)[0]).toBe(nodes[i]!);
  }
  expect(reads).toBeLessThanOrEqual(3 * nodes.length);
});
