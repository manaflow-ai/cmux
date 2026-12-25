import { expect, test } from "bun:test";
import { keptPrefix, noteKeptPrefix, noteKeptSuffix } from "../src/agent-session/acpmux/conversation/prefixFlatMap";
import { firstChangedRow, unchangedRowSuffix } from "../src/agent-session/acpmux/transcript/firstChangedRow";

test("a committed tail change reuses the render comparison without reading the prefix", () => {
  let reads = 0;
  const first = {};
  const base = [first, {}];
  const rows = new Proxy([first, {}], {
    get(target, key, receiver) {
      if (key === "0") reads++;
      return Reflect.get(target, key, receiver);
    },
  });
  const change = { base, rows, from: firstChangedRow(base, rows) };
  expect(change.from).toBe(1);
  reads = 0;
  expect(firstChangedRow(base, rows, change)).toBe(1);
  expect(reads).toBe(0);
});

test("a dropped render or a new chat cannot hide rows from the drawn set", () => {
  const first = {};
  const base = [first, {}];
  const rows = [first, {}];
  const change = { base, rows, from: 1 };
  expect(firstChangedRow([{}, {}], rows, change)).toBe(0);
  expect(firstChangedRow(base, [{}, {}], change)).toBe(0);
  expect(firstChangedRow([], rows, change)).toBe(0);
  expect(firstChangedRow(rows, rows, change)).toBe(2);
  expect(firstChangedRow(base, [first])).toBe(1);
  expect(firstChangedRow(base, [...base, {}])).toBe(2);
});

test("producer notes skip the retained history for tail updates and older-page prepends", () => {
  const base = Array.from({ length: 100_000 }, () => ({}));
  let reads = 0;
  const counted = (items: object[]) =>
    new Proxy(items, {
      get(target, key, receiver) {
        if (typeof key === "string" && /^\d+$/.test(key)) reads++;
        return Reflect.get(target, key, receiver);
      },
    });
  const streamed = counted([...base.slice(0, -1), {}]);
  noteKeptPrefix(streamed, base, base.length - 1);
  expect(firstChangedRow(base, streamed)).toBe(base.length - 1);
  expect(reads).toBe(1);

  const prepended = counted([{}, ...base]);
  noteKeptSuffix(prepended, base, base.length);
  reads = 0;
  expect(unchangedRowSuffix(base, prepended, 0)).toBe(base.length);
  expect(reads).toBe(0);
});

test("exact boundaries extend conservative notes and never overlap the unchanged prefix", () => {
  const a = {};
  const b = {};
  const c = {};
  const base = [a, b, c, a, b];
  const changed = [a, b, {}, a, b];
  noteKeptPrefix(changed, base, 1);
  noteKeptSuffix(changed, base, 1);
  expect(firstChangedRow(base, changed)).toBe(2);
  expect(unchangedRowSuffix(base, changed, 2)).toBe(2);
  expect(unchangedRowSuffix(base, changed, 4)).toBe(1);
  expect(unchangedRowSuffix(base, [], 0)).toBe(0);
  expect(unchangedRowSuffix(base, base, base.length)).toBe(0);

  // Independent snapshots still compare by identity when no producer provided a note.
  expect(firstChangedRow(base, [a, b, {}])).toBe(2);
  expect(unchangedRowSuffix(base, [{}, a, b], 0)).toBe(2);
  expect(unchangedRowSuffix(base, [a, b, c], 3)).toBe(0);
});

test("a comparison already made by another consumer is reused for unannotated snapshots", () => {
  const base = Array.from({ length: 1024 }, () => ({}));
  let reads = 0;
  const rows = new Proxy([...base.slice(0, -1), {}], {
    get(target, key, receiver) {
      if (typeof key === "string" && /^\d+$/.test(key)) reads++;
      return Reflect.get(target, key, receiver);
    },
  });
  expect(keptPrefix(base, rows)).toBe(base.length - 1);
  reads = 0;
  expect(firstChangedRow(base, rows)).toBe(base.length - 1);
  expect(reads).toBe(1);

  const older = new Proxy([{}, ...base], {
    get(target, key, receiver) {
      if (typeof key === "string" && /^\d+$/.test(key)) reads++;
      return Reflect.get(target, key, receiver);
    },
  });
  expect(unchangedRowSuffix(base, older, 0)).toBe(base.length);
  reads = 0;
  expect(unchangedRowSuffix(base, older, 0)).toBe(base.length);
  // The shared helper checks the last row before consulting its cached walk.
  expect(reads).toBe(1);
});
