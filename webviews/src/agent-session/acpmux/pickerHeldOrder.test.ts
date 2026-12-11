import { expect, test } from "bun:test";
import { heldRanks, inHeldOrder, mergedLadder } from "./pickerHeldOrder";

const key = (row: string) => row;

test("rows keep the order the opening drew, whatever order the fresh list has", () => {
  const held = heldRanks(["a", "b", "c", "d"], key);
  expect(inHeldOrder(["a", "b", "d", "c"], held, key)).toEqual(["a", "b", "c", "d"]);
  expect(inHeldOrder(["d", "c", "b", "a"], held, key)).toEqual(["a", "b", "c", "d"]);
});

test("a row new since the opening joins after the held row it follows; a gone row leaves", () => {
  const held = heldRanks(["a", "b", "c"], key);
  expect(inHeldOrder(["new", "c", "a", "late", "b"], held, key)).toEqual(["new", "a", "late", "b", "c"]);
  expect(inHeldOrder(["c", "a"], held, key)).toEqual(["a", "c"]);
});

test("no held order is the fresh list", () => {
  expect(inHeldOrder(["b", "a"], new Map(), key)).toEqual(["b", "a"]);
});

test("ladders merge in their own order, each level once", () => {
  const ids = (ladder: { id: string }[]) => ladder.map((choice) => choice.id);
  const of = (...levels: string[]) => levels.map((id) => ({ id }));
  expect(ids(mergedLadder([of("low", "high"), of("low", "medium", "high", "xhigh", "max", "ultra")]))).toEqual([
    "low",
    "medium",
    "high",
    "xhigh",
    "max",
    "ultra",
  ]);
  expect(ids(mergedLadder([of("low", "medium", "high", "xhigh", "ultracode"), of("low", "xhigh", "max")]))).toEqual([
    "low",
    "medium",
    "high",
    "xhigh",
    "max",
    "ultracode",
  ]);
});
