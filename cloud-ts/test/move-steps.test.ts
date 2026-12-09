import { expect, test } from "bun:test";
import { stepper } from "../apps/cmux-bridge/src/moves.ts";

// A move's stages are timed in the order they ran, and a stage that threw says so.
test("stepper records each stage in order with its time, and marks a failed one", async () => {
  let t = 0;
  const { step, steps } = stepper(() => t);
  await step("snapshot", async () => void (t += 40));
  await expect(step("to_cloud", async () => { t += 7; throw new Error("boom"); })).rejects.toThrow("boom");
  expect(steps).toEqual([{ step: "snapshot", ms: 40 }, { step: "to_cloud", ms: 7, failed: true }]);
});
