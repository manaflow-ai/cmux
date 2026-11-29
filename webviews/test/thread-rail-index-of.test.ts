import { expect, test } from "bun:test";
import { PromptHeads } from "../src/agent-session/acpmux/promptHeads";
import { tickRows } from "../src/agent-session/acpmux/threadMinimap/railRows";
import { prependedBy, tickIndex } from "../src/agent-session/acpmux/threadMinimap/threadMinimapModel";

// Leo, 2026-11-29: "ya ok i'd like us to aim for smooth 120hz tbh". A switch back to a long chat hands the rail its
// indexed prompts in one frame: finding the anchor tick must not read every indexed prompt as a turn.
const held = (seqs: number[]) =>
  seqs.map((seq, index) => ({ id: `user-${seq}`, key: `s#user-${seq}`, index, prompt: `held ${seq}` }) as never);

test("a rail with a large index finds a held tick without reading the indexed prompts", () => {
  const n = 200_000;
  const heads = PromptHeads.of(Array.from({ length: n }, (_, i) => ({ seq: i * 4 + 1, at: i, text: `p${i}` })));
  const rows = tickRows(held([n * 4 + 1, n * 4 + 5, n * 4 + 9]), 0, "s", heads);
  let reads = 0;
  const at = rows.at.bind(rows);
  rows.at = (index: number) => {
    reads += 1;
    return at(index);
  };
  const anchor = {
    first: { id: "pending:0", key: "s#pending:0" },
    tick: { id: `user-${n * 4 + 5}`, key: "x" },
    index: 3,
  };
  expect(prependedBy(anchor as never, rows)).toBe(n + 1 - 3);
  expect(reads).toBeLessThan(10);
});

test("indexOf keeps tickIndex's order: pending, indexed, held, newer; by id, then key", () => {
  const earlier = PromptHeads.of([
    { seq: 1, at: 1, text: "a" },
    { seq: 5, at: 2, text: "b", promptId: "pb" },
  ]);
  const later = PromptHeads.of([{ seq: 100, at: 9, text: "z" }]);
  const rows = tickRows(held([20, 24]), 2, "s", earlier, later);
  expect(tickIndex(rows, { id: "pending:1", key: "s#pending:1" })).toBe(1);
  expect(tickIndex(rows, { id: "user-1", key: "s#user-1" })).toBe(2);
  expect(tickIndex(rows, { id: "nope", key: "s#prompt-pb" })).toBe(3);
  expect(tickIndex(rows, { id: "user-24", key: "s#user-24" })).toBe(5);
  expect(tickIndex(rows, { id: "local", key: "s#user-20" })).toBe(4);
  expect(tickIndex(rows, { id: "user-100", key: "s#user-100" })).toBe(6);
  expect(tickIndex(rows, { id: "user-1", key: "s#user-1" }, 3)).toBe(-1);
  expect(tickIndex(rows, { id: "user-24", key: "s#user-24" }, 5)).toBe(5);
  expect(tickIndex(rows, { id: "gone", key: "gone" })).toBe(-1);
});
