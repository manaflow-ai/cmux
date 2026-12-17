import { expect, test } from "bun:test";
import { OrderedRows } from "./direct";
import { keptPrefix, keptSuffix, noteKeptPrefix, suffixWalks } from "./conversation/prefixFlatMap";
import { turnViewFrom } from "./conversation/turns";

const EVENT_COUNT = 192_000;

const row = (index: number) => ({
  id: `row-${index}`,
  version: 1,
  at: index,
  kind: "assistant" as const,
  text: "fixture",
});

test("a long transcript reuses its ordered snapshot between metadata emissions", () => {
  const rows = new OrderedRows();
  for (let index = 0; index < EVENT_COUNT; index += 1) {
    rows.current = index + 1;
    rows.set(`row-${index}`, row(index));
    rows.current = undefined;
  }

  const first = rows.sorted();
  const viewRows = first.map((item, index) => (index % 2 === 0 ? { ...item, kind: "user" as const } : item));
  const expanded = new Set<string>();
  const previous = turnViewFrom(viewRows, expanded);
  const viewStarted = performance.now();
  const views = Array.from({ length: 20 }, () => turnViewFrom(viewRows, expanded, {}, previous));
  const viewElapsed = performance.now() - viewStarted;
  const started = performance.now();
  const snapshots = Array.from({ length: 20 }, () => rows.sorted());
  const elapsed = performance.now() - started;
  console.log(
    `transcript-perf rows=${EVENT_COUNT} repeatedSnapshots=20 elapsedMs=${elapsed.toFixed(2)} repeatedTurns=20 turnViewElapsedMs=${viewElapsed.toFixed(2)}`,
  );

  expect(views.every((view) => view === previous)).toBe(true);
  expect(snapshots.every((snapshot) => snapshot === first)).toBe(true);
  expect(first).toHaveLength(EVENT_COUNT);
  // This is an allocation guard as well as an identity check: metadata heartbeats must not copy
  // every transcript row while no transcript row changed.
  expect(elapsed).toBeLessThan(50);
  expect(viewElapsed).toBeLessThan(100);

  rows.current = EVENT_COUNT + 1;
  rows.set(`row-${EVENT_COUNT}`, row(EVENT_COUNT));
  rows.current = undefined;
  const changed = rows.sorted();
  expect(changed).not.toBe(first);
  expect(changed).toHaveLength(EVENT_COUNT + 1);
});

test("each snapshot says how many leading rows it kept, so a pass over a long chat starts at the change", () => {
  const rows = new OrderedRows();
  const COUNT = 5_000;
  for (let index = 0; index < COUNT; index += 1) {
    rows.current = index + 1;
    rows.set(`row-${index}`, row(index));
    rows.current = undefined;
  }
  const first = rows.sorted();
  // A tool call starts: a new row at the end. The rows before it are the same objects.
  rows.current = COUNT + 1;
  rows.set("call", { ...row(COUNT), id: "call" });
  rows.current = undefined;
  const started = rows.sorted();
  expect(keptPrefix(first, started)).toBe(COUNT);
  // The call ends: its slot is written in place, and only the rows before it are kept.
  rows.current = COUNT + 2;
  rows.set("call", { ...row(COUNT), id: "call", version: 2 });
  rows.current = undefined;
  const ended = rows.sorted();
  expect(keptPrefix(started, ended)).toBe(COUNT);
  // Two writes, the earlier one first in the order: the prefix ends at the earlier.
  rows.current = COUNT + 3;
  rows.set("row-10", { ...row(10), version: 2 });
  rows.set("row-4000", { ...row(4000), version: 2 });
  rows.current = undefined;
  const two = rows.sorted();
  expect(keptPrefix(ended, two)).toBe(10);
  // A row taken out reorders the rest: no claim, so the walk answers, and answers right.
  rows.delete("row-20");
  const removed = rows.sorted();
  expect(keptPrefix(two, removed)).toBe(20);
  expect(removed[20]!.id).toBe("row-21");
});

test("a noted kept prefix answers for its own pair only, without a walk", () => {
  const a = [{}, {}, {}, {}, {}];
  const b = [...a, {}];
  // A maker may claim less than the true prefix (5 here): keptPrefix takes its word, no walk.
  noteKeptPrefix(b, a, 2);
  expect(keptPrefix(a, b)).toBe(2);
  // Another array with the same rows was not named: it is walked.
  expect(keptPrefix(a.slice(), b)).toBe(5);
  // A claim past either array's end is cut to it.
  const c = a.slice(0, 3);
  noteKeptPrefix(c, a, 99);
  expect(keptPrefix(a, c)).toBe(3);
});

test("beginPrepend/endPrepend publishes keptSuffix with zero suffix walks and preserves exact ordering", () => {
  const prevVerify = OrderedRows.verifyRowSeq;
  OrderedRows.verifyRowSeq = true;
  try {
    const rows = new OrderedRows();
    const HELD = 1_000;
    for (let i = 0; i < HELD; i += 1) {
      rows.current = 5_000 + i;
      rows.set(`row-${5_000 + i}`, row(5_000 + i));
      rows.current = undefined;
    }
    const snap0 = rows.sorted();

    // Pure older-page prepend (strictly before held head -> fast concat path)
    rows.beginPrepend(5_000);
    for (let i = 0; i < 60; i += 1) {
      rows.current = 4_000 + i;
      rows.set(`row-${4_000 + i}`, row(4_000 + i));
      rows.current = undefined;
    }
    rows.endPrepend();
    const snap1 = rows.sorted();
    expect(snap1).toHaveLength(HELD + 60);
    const walksBefore = suffixWalks.rows;
    expect(keptSuffix(snap0, snap1)).toBe(HELD);
    expect(suffixWalks.rows - walksBefore).toBe(0);
    for (let i = 0; i < HELD; i += 1) expect(snap1[60 + i]).toBe(snap0[i]);

    // Prepend followed by an in-place mutation inside the held suffix trims keptSuffix safely
    rows.beginPrepend(4_000);
    for (let i = 0; i < 20; i += 1) {
      rows.current = 3_000 + i;
      rows.set(`row-${3_000 + i}`, row(3_000 + i));
      rows.current = undefined;
    }
    rows.endPrepend();
    // Mutate slot 20 + 5 (row-4005) in place before sorted()
    rows.set("row-4005", { ...row(4_005), version: 2 });
    const snap2 = rows.sorted();
    const suffix2 = keptSuffix(snap1, snap2);
    expect(suffix2).toBe(snap1.length - 6);
    for (let offset = 1; offset <= suffix2; offset += 1) {
      expect(snap2[snap2.length - offset]).toBe(snap1[snap1.length - offset]);
    }

    // Prepend followed by a live tail append invalidates keptSuffix so stale claims never leak
    rows.beginPrepend(3_000);
    rows.current = 2_000;
    rows.set("row-2000", row(2_000));
    rows.current = undefined;
    rows.endPrepend();
    rows.current = 9_999;
    rows.set("row-9999", row(9_999));
    rows.current = undefined;
    const snap3 = rows.sorted();
    expect(keptSuffix(snap2, snap3)).toBe(0);
    expect(snap3[0]!.id).toBe("row-2000");
    expect(snap3.at(-1)!.id).toBe("row-9999");

    // Interleaved boundary prepend (equal seq, differing at) keeps exact tie-break order and suffix
    const interleaved = new OrderedRows();
    interleaved.current = 100;
    interleaved.set("held-early", { ...row(100), id: "held-early", at: 1_000 });
    interleaved.current = 100;
    interleaved.set("held-late", { ...row(100), id: "held-late", at: 3_000 });
    interleaved.current = 200;
    interleaved.set("held-tail", { ...row(200), id: "held-tail", at: 4_000 });
    interleaved.current = undefined;
    const iSnap0 = interleaved.sorted();

    interleaved.beginPrepend(101);
    interleaved.current = 50;
    interleaved.set("page-old", { ...row(50), id: "page-old", at: 500 });
    interleaved.current = 100;
    interleaved.set("page-mid", { ...row(100), id: "page-mid", at: 2_000 });
    interleaved.current = undefined;
    interleaved.endPrepend();
    const iSnap1 = interleaved.sorted();
    expect(iSnap1.map((r) => r.id)).toEqual(["page-old", "held-early", "page-mid", "held-late", "held-tail"]);
    expect(keptSuffix(iSnap0, iSnap1)).toBe(2);
  } finally {
    OrderedRows.verifyRowSeq = prevVerify;
  }
});
