import { expect, test } from "bun:test";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { PromptHeads } from "../src/agent-session/acpmux/promptHeads";
import { minimapTurns } from "../src/agent-session/acpmux/threadMinimap/model";
import { RailRows, tickRows, turnRows, pendingTurn } from "../src/agent-session/acpmux/threadMinimap/railRows";
import { tickRanges } from "../src/agent-session/acpmux/threadMinimap/tickWindow";

const held = (count: number): AcpmuxRow[] =>
  Array.from({ length: count }, (_, index) => ({
    id: `user-${10000 - count + index}`,
    kind: "user",
    text: `Question ${index}`,
    version: 1,
    at: 1,
  }));

test("10,000 count-only turns allocate only the twelve held turns and ticks", () => {
  const read = minimapTurns(held(12), "allocation", undefined, undefined, PromptHeads.EMPTY, 10000);
  // These are the actual model objects retained before the rail renders, not DOM nodes.
  const objects = new Set([...read.turns, ...read.ticks]);
  console.log(`rail model objects at 10000 turns: ${objects.size}`);
  expect(objects.size).toBe(24);
  expect(read.pendingCount).toBe(9988);
  const turns = turnRows(read.turns, read.pendingCount!, "allocation");
  const ticks = tickRows(read.ticks, read.pendingCount!, "allocation");
  expect(turns.length).toBe(10000);
  expect(ticks.length).toBe(10000);
  expect(turns.at(9987)?.pending).toBe(true);
  expect(turns.at(9988)?.id).toBe(read.turns[0]!.id);
  expect(turns.at(-1)).toBe(read.turns.at(-1));
});

test("placeholder allocations follow the visible window, not the historical count", () => {
  const allocations = (count: number) => {
    let objects = 0;
    const rows = new RailRows([], count, "window", (session, index) => {
      objects += 1;
      return pendingTurn(session, index);
    });
    expect(rows.length).toBe(count);
    expect(rows.keyIndex(`window#pending:${count - 1}`)).toBe(count - 1);
    expect(rows.keyIndex("another#pending:1")).toBeUndefined();
    expect(rows.keyIndex(`window#pending:${count}`)).toBeUndefined();
    expect(objects).toBe(0);
    for (const [from, to] of tickRanges(rows.length, 0, 500, []))
      for (let index = from; index < to; index++) expect(rows.at(index)?.id).toBe(`pending:${index}`);
    return objects;
  };
  const small = allocations(100);
  expect(allocations(10000)).toBe(small);
  expect(small).toBeLessThan(100);
});

test("history replaces the pending prefix in place and streaming keeps ticks", () => {
  const rows = held(12);
  const initial = minimapTurns(rows, "pages", undefined, undefined, PromptHeads.EMPTY, 10000);
  const older = held(24);
  const page = minimapTurns(older, "pages", initial, undefined, PromptHeads.EMPTY, 10000);
  const initialRows = tickRows(initial.ticks, initial.pendingCount!, "pages");
  const pageRows = tickRows(page.ticks, page.pendingCount!, "pages");
  expect(pageRows.length).toBe(initialRows.length);
  for (const tick of initial.ticks) expect(pageRows.keyIndex(tick.key)).toBe(initialRows.keyIndex(tick.key));
  const reply: AcpmuxRow = { id: "reply", kind: "assistant", text: "A reply", at: 1, version: 1 };
  const streamed = minimapTurns([...older, reply], "pages", page, undefined, PromptHeads.EMPTY, 10000);
  expect(streamed.ticks).toBe(page.ticks);
  expect(streamed.pendingCount).toBe(page.pendingCount);
});

test("person-only counts survive a rail with no retained heads on either side", () => {
  const earlier = PromptHeads.withPrefix(PromptHeads.EMPTY, 4, 1);
  const later = PromptHeads.withPrefix(PromptHeads.EMPTY, 5, 3);
  const read = minimapTurns(held(2), "count-only", undefined, undefined, earlier, 11, later);
  expect(read.pendingCount).toBe(0);
  const rows = turnRows(
    read.turns,
    0,
    "count-only",
    PromptHeads.persons(read.earlier!),
    PromptHeads.persons(read.later!),
  );
  expect(rows.heldStart).toBe(3);
  expect(rows.length).toBe(7);
  expect(rows.at(3)).toBe(read.turns[0]);
  expect(rows.at(-1)?.pending).toBe(true);
});

test("count-only prefixes keep retained earlier and later heads at stable rail indices", () => {
  const read = minimapTurns(held(2), "bounded-rail");
  const earlier = {
    ...PromptHeads.of([
      { seq: 10, at: 1, text: "Older 10" },
      { seq: 11, at: 1, text: "Older 11" },
    ]),
    totalLength: 4,
  };
  const later = {
    ...PromptHeads.of([
      { seq: 20, at: 1, text: "Newer 20" },
      { seq: 21, at: 1, text: "Newer 21" },
    ]),
    totalLength: 5,
  };
  const rows = turnRows(read.turns, 0, "bounded-rail", earlier, later);
  expect(rows.length).toBe(4 + 2 + 5);
  expect(rows.heldStart).toBe(4);
  expect(rows.laterStart).toBe(9);
  expect(rows.at(0)?.pending).toBe(true);
  expect(rows.at(1)?.pending).toBe(true);
  expect(rows.at(2)?.id).toBe("user-10");
  expect(rows.at(3)?.id).toBe("user-11");
  expect(rows.at(4)).toBe(read.turns[0]);
  expect(rows.at(5)).toBe(read.turns[1]);
  expect(rows.at(6)?.pending).toBe(true);
  expect(rows.at(7)?.pending).toBe(true);
  expect(rows.at(8)?.pending).toBe(true);
  expect(rows.at(9)?.id).toBe("user-20");
  expect(rows.at(10)?.id).toBe("user-21");
  expect(rows.keyIndex("bounded-rail#pending:0")).toBe(0);
  expect(rows.keyIndex("bounded-rail#pending:8")).toBe(8);
  expect(rows.keyIndex("bounded-rail#user-10")).toBe(2);
  expect(rows.keyIndex("bounded-rail#user-11")).toBe(3);
  expect(rows.keyIndex("bounded-rail#user-20")).toBe(9);
  expect(rows.keyIndex("bounded-rail#user-21")).toBe(10);
});

test("bounded later prefixes keep compact identity keys after held rows", () => {
  const later = PromptHeads.tail(
    PromptHeads.of(
      Array.from({ length: 6 }, (_, index) => ({
        seq: index + 20,
        at: index,
        text: `Newer ${index}`,
        promptId: `new-${index}`,
      })),
    ),
    2,
  );
  const read = minimapTurns(held(1), "later-keys");
  const rows = turnRows(read.turns, read.pendingCount!, "later-keys", PromptHeads.EMPTY, later);
  expect(rows.at(rows.heldStart + read.turns.length)!.key).toBe("later-keys#prompt-new-0");
  expect(rows.keyIndex("later-keys#prompt-new-0")).toBe(rows.heldStart + read.turns.length);
});
