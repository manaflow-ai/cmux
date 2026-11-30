// Settings > Cloud > Slots' model: the slot count, the pool bar's segments and the notice each state gets. The
// thresholds are the server's (`state`); the model only words them.
import { expect, test } from "bun:test";
import { type SlotsStanding, slotsModel } from "./slots";

const read: SlotsStanding = {
  slots: 5,
  slots_used: 3,
  pool_hours: 1000,
  used_hours: 412,
  state: "under",
  ceiling_choice: "move_local",
  period_end: Date.UTC(2026, 11, 1, 8),
  by_agent: [
    { name: "a", hours: 180 },
    { name: "b", hours: 120 },
    { name: "c", hours: 70 },
    { name: "d", hours: 30 },
    { name: "e", hours: 12 },
  ],
};

test("the slot count and one dot a slot", () => {
  const model = slotsModel(read, "en");
  expect(model.slotsLabel).toBe("3 of 5 slots in use");
  expect(model.slotDots).toEqual([true, true, true, false, false]);
  expect(slotsModel({ ...read, slots: 1, slots_used: 1 }, "en").slotsLabel).toBe("1 of 1 slot in use");
});

test("the bar shows three agents, folds the rest, and sums to the pool used", () => {
  const model = slotsModel(read, "en");
  expect(model.segments.map((s) => s.name)).toEqual(["a", "b", "c", "Other agents"]);
  const sum = model.segments.reduce((total, s) => total + s.fraction, 0);
  expect(sum).toBeCloseTo(0.412, 5);
  expect(model.poolLabel).toStartWith("412 of 1,000 hours this month, resets ");
});

test("the bar never passes full", () => {
  const model = slotsModel({ ...read, used_hours: 5000, by_agent: [{ name: "a", hours: 5000 }] }, "en");
  expect(model.fraction).toBe(1);
  expect(model.segments.reduce((total, s) => total + s.fraction, 0)).toBeLessThanOrEqual(1);
});

test("under: no notice", () => {
  expect(slotsModel(read, "en").notice).toBeNull();
});

test("near: a warning that offers the other choice", () => {
  const notice = slotsModel({ ...read, used_hours: 824, state: "near" }, "en").notice!;
  expect(notice.kind).toBe("near");
  expect(notice.title).toBe("82% of this month's Cloud pool used");
  expect(notice.action.choice).toBe("continue");
});

test("at the ceiling, by choice: moved to this machine, or billing at the usage rate", () => {
  const moved = slotsModel({ ...read, used_hours: 1000, state: "at_ceiling" }, "en").notice!;
  expect(moved.kind).toBe("moved");
  expect(moved.message).toContain("No work is lost");
  expect(moved.action.choice).toBe("continue");
  const billing = slotsModel(
    { ...read, used_hours: 1000, state: "at_ceiling", ceiling_choice: "continue", past_ceiling_usd: 7.4 },
    "en",
  ).notice!;
  expect(billing.kind).toBe("billing");
  expect(billing.message).toContain("$0.148 an awake hour");
  expect(billing.action.choice).toBe("move_local");
});

test("an unknown choice reads as the default", () => {
  expect(slotsModel({ ...read, ceiling_choice: "bogus" as never }, "en").choice).toBe("move_local");
});
