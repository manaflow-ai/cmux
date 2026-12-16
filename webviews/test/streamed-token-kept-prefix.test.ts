// A streamed token the pane does not draw (streamingRow.ts fast path) leaves the pane's drawn rows
// several snapshots behind the client's newest. streamedOnly then asks keptPrefix(drawn, newest),
// two arrays the client noted a few hops apart (direct.ts `OrderedRows.sorted` notes each against
// the one before): the answer comes from the notes between them, not a walk over the chat
// (bench/transcript-replay.bench.ts PAIRED=1 PROFILE=1: streamedOnly cost the god chat 1.72 ms per
// token against the small chat's 0.03). Counts, not ms.
import { expect, test } from "bun:test";
import {
  keptPrefix,
  noteKeptPrefix,
  PrefixFlatCache,
  prefixWalks,
} from "../src/agent-session/acpmux/conversation/prefixFlatMap";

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

test("a noted live predecessor survives more interleaved views than the fallback cache holds", () => {
  type Row = { chat: number; index: number; include: boolean };
  const none: readonly Row[] = [];
  let reads = 0;
  const cache = new PrefixFlatCache<Row, Row>((row) => {
    reads += 1;
    return row.include ? [row] : none;
  });
  const histories = Array.from({ length: 8 }, (_, chat) =>
    Array.from({ length: 10000 }, (_, index) => ({ chat, index, include: index % 1000 === 0 })),
  );
  const before = histories.map((rows) => cache.read(rows));
  reads = 0;
  for (let chat = 0; chat < histories.length; chat += 1) {
    const previous = histories[chat]!;
    const next = previous.slice();
    next[next.length - 1] = { chat, index: -1, include: false };
    noteKeptPrefix(next, previous, next.length - 1, true);
    const pass = cache.read(next);
    expect(pass.items).toBe(before[chat]!.items);
    expect(pass.from).toBe(before[chat]!.from);
    expect(pass.rows).toBe(next);
    histories[chat] = next;
  }
  expect(reads).toBe(histories.length);

  // A real changed item still invalidates this view's result, without changing another view.
  const previous = histories[0]!;
  const next = previous.slice();
  next[next.length - 1] = { chat: 0, index: -2, include: true };
  noteKeptPrefix(next, previous, next.length - 1);
  reads = 0;
  const changed = cache.read(next);
  expect(reads).toBe(1);
  expect(changed.items).toEqual(next.filter((row) => row.include));
  expect(changed.items).not.toBe(before[0]!.items);
  expect(before[0]!.items).toHaveLength(10);
  expect(cache.read(histories[1]!).items).toBe(before[1]!.items);
});

test("a noted predecessor with no cached pass still falls back correctly", () => {
  const cache = new PrefixFlatCache<number, number>((row) => [row]);
  const before = [1, 2, 3];
  cache.read(before);
  const unread = [1, 2, 4];
  const next = [1, 2, 5];
  noteKeptPrefix(next, unread, 2);
  expect(cache.read(next).items).toEqual(next);
});
