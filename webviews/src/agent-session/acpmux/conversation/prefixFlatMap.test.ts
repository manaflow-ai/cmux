import { describe, expect, test } from "bun:test";
import {
  keptSuffix,
  noteKeptPrefix,
  noteKeptSuffix,
  PrefixFilter,
  PrefixFlatCache,
  PrefixFold,
  prefixFlatMap,
  suffixWalks,
} from "./prefixFlatMap";

type Row = { id: string; tag: "a" | "b" | "c"; text: string };

function oracle<R, T>(rows: readonly R[], each: (row: R, index: number, rows: readonly R[]) => readonly T[]) {
  const items: T[] = [];
  const from: number[] = [];
  for (let index = 0; index < rows.length; index += 1) {
    for (const item of each(rows[index]!, index, rows)) {
      items.push(item);
      from.push(index);
    }
  }
  return { items, from };
}

function makeRows(count: number, offset = 0): Row[] {
  return Array.from({ length: count }, (_, i) => {
    const id = offset + i;
    const tag = id % 7 === 0 ? "a" : id % 3 === 0 ? "b" : "c";
    return { id: `r-${id}`, tag, text: `row ${id}` };
  });
}

describe("keptSuffix and noteKeptSuffix", () => {
  test("answers in O(1) without walking when noted, and chains across multiple prepends", () => {
    const base = makeRows(500, 1_000);
    const page1 = makeRows(50, 950);
    const snap1 = [...page1, ...base];
    noteKeptSuffix(snap1, base, base.length, true);
    const page2 = makeRows(40, 910);
    const snap2 = [...page2, ...snap1];
    noteKeptSuffix(snap2, snap1, snap1.length, true);

    const beforeWalks = suffixWalks.rows;
    expect(keptSuffix(base, snap1)).toBe(base.length);
    expect(keptSuffix(snap1, snap2)).toBe(snap1.length);
    expect(keptSuffix(base, snap2)).toBe(base.length);
    expect(suffixWalks.rows - beforeWalks).toBe(0);
  });

  test("rejects in O(1) when last element differs and walks otherwise", () => {
    const a = makeRows(100, 100);
    const b = [...a.slice(0, -1), { ...a[a.length - 1]!, text: "changed" }];
    const before = suffixWalks.rows;
    expect(keptSuffix(a, b)).toBe(0);
    expect(suffixWalks.rows - before).toBe(0);

    const c = [...makeRows(25, 0), ...a];
    expect(keptSuffix(a, c)).toBe(100);
    // Clamping: over-large claim is cut to min(a.length, c.length).
    const d = [...makeRows(10, 0), ...a];
    noteKeptSuffix(d, a, 99_999);
    expect(keptSuffix(a, d)).toBe(100);
  });
});

describe("prefixFlatMap suffix reuse on older-page prepends", () => {
  test("evaluates each only on prepended rows and preserves exact items and shifted from indices", () => {
    const base = makeRows(2_000, 500);
    let calls = 0;
    const each = (row: Row) => {
      calls += 1;
      return row.tag === "a" ? [row.id, `${row.id}:dup`] : [];
    };

    const first = prefixFlatMap(base, each);
    expect(calls).toBe(2_000);
    expect({ items: first.items, from: first.from }).toEqual(oracle(base, each));

    const older = makeRows(80, 420);
    const prepended = [...older, ...base];
    noteKeptSuffix(prepended, base, base.length, true);

    calls = 0;
    const second = prefixFlatMap(prepended, each, first);
    expect(calls).toBe(80);
    expect({ items: second.items, from: second.from }).toEqual(oracle(prepended, each));
  });

  test("reuses previous.items reference and skips PrefixFold re-fold when older page yields zero items", () => {
    const base = makeRows(1_000, 500);
    let eachCalls = 0;
    let foldCalls = 0;
    const fold = new PrefixFold<Row, string, string>(
      (row) => {
        eachCalls += 1;
        return row.tag === "a" ? [row.id] : [];
      },
      (items) => {
        foldCalls += 1;
        return items.join(",");
      },
    );

    const firstResult = fold.read(base);
    expect(eachCalls).toBe(1_000);
    expect(foldCalls).toBe(1);

    // Older page with zero tag === "a" rows.
    const emptyYieldPage: Row[] = Array.from({ length: 60 }, (_, i) => ({
      id: `old-${i}`,
      tag: "c",
      text: `old ${i}`,
    }));
    const prepended = [...emptyYieldPage, ...base];
    noteKeptSuffix(prepended, base, base.length, true);

    eachCalls = 0;
    const secondResult = fold.read(prepended);
    expect(eachCalls).toBe(60);
    expect(foldCalls).toBe(1);
    expect(secondResult).toBe(firstResult);
  });

  test("PrefixFilter reuses kept suffix for single-arg predicates and falls back for index/neighbor predicates", () => {
    const base = makeRows(1_000, 200);
    let pureCalls = 0;
    const pureFilter = new PrefixFilter<Row>((row) => {
      pureCalls += 1;
      return row.tag === "a";
    });
    const r1 = pureFilter.read(base);
    expect(pureCalls).toBe(1_000);

    const older = makeRows(50, 150);
    const prepended = [...older, ...base];
    noteKeptSuffix(prepended, base, base.length, true);

    pureCalls = 0;
    const r2 = pureFilter.read(prepended);
    expect(pureCalls).toBe(50);
    expect({ items: r2.items, from: r2.from }).toEqual(oracle(prepended, (row) => (row.tag === "a" ? [row] : [])));
    expect(r2.items.slice(r2.items.length - r1.items.length)).toEqual([...r1.items]);

    // Index/neighbor-aware predicate: must NOT reuse suffix across index shift.
    const neighborPred = (row: Row, index: number, rows: readonly Row[]) =>
      index > 0 && row.tag === "a" && rows[index - 1]!.tag === "c";
    const neighborFilter = new PrefixFilter<Row>(neighborPred);
    const nBase: Row[] = [
      { id: "n0", tag: "a", text: "" }, // index 0 -> false
      { id: "n1", tag: "c", text: "" },
    ];
    expect(neighborFilter.read(nBase).items).toEqual([]);
    // Prepending a "c" row shifts n0 to index 1 with rows[0].tag === "c", making n0 now match!
    const nNext: Row[] = [{ id: "pre", tag: "c", text: "" }, ...nBase];
    noteKeptSuffix(nNext, nBase, nBase.length, true);
    const nRes = neighborFilter.read(nNext);
    expect(nRes.items.map((r) => r.id)).toEqual(["n0"]);
    expect(nRes.from).toEqual([1]);
  });

  test("PrefixFlatCache skips suffix reuse for index-dependent callbacks", () => {
    const base: Row[] = [
      { id: "u0", tag: "a", text: "first" },
      { id: "u1", tag: "a", text: "second" },
    ];
    const cache = new PrefixFlatCache<Row, string>((row, index) => (row.tag === "a" && index > 0 ? [row.id] : []));
    expect(cache.read(base).items).toEqual(["u1"]);
    const next: Row[] = [{ id: "u-pre", tag: "c", text: "older" }, ...base];
    noteKeptSuffix(next, base, base.length, true);
    const res = cache.read(next);
    expect(res.items).toEqual(["u0", "u1"]);
    expect(res.from).toEqual([1, 2]);
  });

  test("handles combined kept prefix and kept suffix on middle insertion or edit", () => {
    const base = makeRows(500, 100);
    let calls = 0;
    const each = (row: Row) => {
      calls += 1;
      return row.tag === "a" ? [row.id] : [];
    };
    const first = prefixFlatMap(base, each);
    // Edit a single row in the middle (index 50)
    const edited = base.slice();
    edited[50] = { id: "r-mid-new", tag: "a", text: "edited" };
    noteKeptPrefix(edited, base, 50);
    noteKeptSuffix(edited, base, base.length - 51);
    calls = 0;
    const second = prefixFlatMap(edited, each, first);
    expect(calls).toBe(1);
    expect({ items: second.items, from: second.from }).toEqual(oracle(edited, each));
  });

  test("randomized equivalence across 300 mixed prepends, live streaming appends, edits, and deletions", () => {
    let seed = 0x5eed1234;
    const rand = () => {
      seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
      return seed / 0x100000000;
    };
    const nextInt = (max: number) => Math.floor(rand() * max);

    const each = (row: Row) => (row.tag === "a" ? [row.id] : row.tag === "b" ? [row.id, `${row.id}:b`] : []);
    const cache = new PrefixFlatCache<Row, string>(each);
    const filter = new PrefixFilter<Row>((row) => row.tag === "a");
    const fold = new PrefixFold<Row, string, string>(
      each,
      (items) => `${items.length}:${items[0] ?? ""}:${items.at(-1) ?? ""}`,
    );

    let nextId = 10_000;
    let prevId = 9_999;
    let rows = makeRows(80, 5_000);
    cache.read(rows);
    filter.read(rows);
    fold.read(rows);

    for (let step = 0; step < 300; step += 1) {
      const op = nextInt(5);
      const prev = rows;
      if (op === 0) {
        // Older-page prepend
        const count = 1 + nextInt(25);
        const page = Array.from({ length: count }, () => {
          const id = prevId--;
          const tag = id % 5 === 0 ? "a" : id % 3 === 0 ? "b" : "c";
          return { id: `p-${id}`, tag, text: `old ${id}` } as Row;
        });
        rows = [...page, ...prev];
        noteKeptSuffix(rows, prev, prev.length, true);
      } else if (op === 1) {
        // Live streaming tail update or append
        if (prev.length > 0 && rand() < 0.6) {
          rows = prev.slice();
          const last = prev[prev.length - 1]!;
          rows[rows.length - 1] = { ...last, tag: rand() < 0.5 ? "a" : "c", text: `${last.text}+` };
          noteKeptPrefix(rows, prev, prev.length - 1, true);
        } else {
          const id = nextId++;
          rows = [...prev, { id: `l-${id}`, tag: id % 4 === 0 ? "a" : "c", text: `live ${id}` }];
          noteKeptPrefix(rows, prev, prev.length, true);
        }
      } else if (op === 2 && prev.length > 5) {
        // Middle edit
        const at = nextInt(prev.length);
        rows = prev.slice();
        rows[at] = { id: `e-${step}`, tag: step % 2 === 0 ? "a" : "b", text: `edit ${step}` };
        noteKeptPrefix(rows, prev, at);
      } else if (op === 3 && prev.length > 10) {
        // Head or tail shed
        const drop = 1 + nextInt(Math.min(10, prev.length - 5));
        if (rand() < 0.5) {
          rows = prev.slice(drop);
          noteKeptSuffix(rows, prev, rows.length);
        } else {
          rows = prev.slice(0, prev.length - drop);
          noteKeptPrefix(rows, prev, rows.length);
        }
      } else {
        // Concurrent prepend + tail streaming chunk in one snapshot (no full prefix or suffix)
        const id = prevId--;
        const tailId = nextId++;
        rows = [
          { id: `cp-${id}`, tag: "a", text: "pre" },
          ...prev.slice(0, Math.max(0, prev.length - 1)),
          { id: `cl-${tailId}`, tag: "b", text: "tail" },
        ];
      }

      const expected = oracle(rows, each);
      const gotCache = cache.read(rows);
      expect(gotCache.items).toEqual(expected.items);
      expect(gotCache.from).toEqual(expected.from);

      const expectedFilter = oracle(rows, (row) => (row.tag === "a" ? [row] : []));
      const gotFilter = filter.read(rows);
      expect(gotFilter.items).toEqual(expectedFilter.items);
      expect(gotFilter.from).toEqual(expectedFilter.from);

      const expectedFold = `${expected.items.length}:${expected.items[0] ?? ""}:${expected.items.at(-1) ?? ""}`;
      expect(fold.read(rows)).toBe(expectedFold);
    }
  });
});
