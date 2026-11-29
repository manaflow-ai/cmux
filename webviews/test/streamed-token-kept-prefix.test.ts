// A streamed token the pane does not draw (streamingRow.ts fast path) leaves the pane's drawn rows
// several snapshots behind the client's newest. streamedOnly then asks keptPrefix(drawn, newest),
// two arrays the client noted a few hops apart (direct.ts `OrderedRows.sorted` notes each against
// the one before): the answer comes from the notes between them, not a walk over the chat
// (bench/transcript-replay.bench.ts PAIRED=1 PROFILE=1: streamedOnly cost the god chat 1.72 ms per
// token against the small chat's 0.03). Counts, not ms.
import { expect, test } from "bun:test";
import { keptPrefix, noteKeptPrefix, prefixWalks } from "../src/agent-session/acpmux/conversation/prefixFlatMap";

const ROWS = 35_000;

test("a snapshot a few tokens past the drawn one reads its kept prefix from the notes, no walk", () => {
  const drawn = Array.from({ length: ROWS }, (_, index) => ({ index }));
  let newest = drawn;
  for (let token = 0; token < 6; token += 1) {
    const next = newest.slice();
    next[ROWS - 1] = { index: ROWS - 1 };
    noteKeptPrefix(next, newest, ROWS - 1, true);
    newest = next;
  }
  const before = prefixWalks.rows;
  expect(keptPrefix(drawn, newest)).toBe(ROWS - 1);
  expect(prefixWalks.rows - before).toBe(0);
});

test("the least count along the chain wins, and an unnoted pair still walks", () => {
  const a = Array.from({ length: 100 }, (_, index) => ({ index }));
  const b = a.slice();
  b[40] = { index: 40 };
  noteKeptPrefix(b, a, 40, true);
  const c = b.slice();
  c[99] = { index: 99 };
  noteKeptPrefix(c, b, 99, true);
  expect(keptPrefix(a, c)).toBe(40);
  const stranger = a.slice();
  stranger[10] = { index: 10 };
  const before = prefixWalks.rows;
  expect(keptPrefix(a, stranger)).toBe(10);
  expect(prefixWalks.rows - before).toBe(10);
});
