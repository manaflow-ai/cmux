import { expect, test } from "bun:test";
import { disclosureRows } from "../src/agent-session/acpmux/conversation/disclosureRows";

test("a disclosure declares every row after the first anchor in order", () => {
  const rows = ["a", "b", "c", "b", "d"].map((id) => ({ id }));
  expect(disclosureRows(rows, "a")).toEqual(["b", "c", "b", "d"]);
  expect(disclosureRows(rows, "b")).toEqual(["c", "b", "d"]);
  expect(disclosureRows(rows, "d")).toEqual([]);
  expect(disclosureRows(rows, "gone")).toEqual([]);
  expect(disclosureRows([], "a")).toEqual([]);
});

test("a disclosure near the end avoids projecting the full transcript", () => {
  const rows = Array.from({ length: 10_000 }, (_, i) => ({ id: String(i) }));
  const tracked = new Proxy(rows, {
    get(target, key, receiver) {
      if (key === "map" || key === "slice") throw new Error("whole transcript projection");
      return Reflect.get(target, key, receiver);
    },
  });
  expect(disclosureRows(tracked, "9997")).toEqual(["9998", "9999"]);
});
