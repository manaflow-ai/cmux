import { expect, test } from "bun:test";
import { firstChangedRow } from "../src/agent-session/acpmux/transcript/firstChangedRow";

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
