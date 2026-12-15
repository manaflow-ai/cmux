import { expect, test } from "bun:test";
import { exactKeptPrefix, noteKeptPrefix } from "../src/agent-session/acpmux/conversation/prefixFlatMap";

test("height changes keep the full placement prefix without reading any rows", () => {
  const rows = new Proxy([{}, {}], {
    get(target, key, receiver) {
      if (key === "0") throw new Error("scanned unchanged rows");
      return Reflect.get(target, key, receiver);
    },
  });
  expect(exactKeptPrefix(rows, rows)).toBe(2);
});

test("placement extends conservative snapshot notes up to the first changed object", () => {
  const base = [{}, {}, {}];
  const rows = [base[0], base[1], {}];
  noteKeptPrefix(rows, base, 1);
  expect(exactKeptPrefix(base, rows)).toBe(2);
  expect(exactKeptPrefix(base, base.slice(0, 1))).toBe(1);
  expect(exactKeptPrefix(base, [...base, {}])).toBe(3);
  expect(exactKeptPrefix(base, [{}, ...base])).toBe(0);
});
