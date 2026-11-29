import { describe, expect, test } from "bun:test";
import { PIN_STEP, pinStepVerdict } from "./cloud-journey";

// RFD 0214 section 9, "A chosen size is pinned": the journey's break-glass pin step.
describe(PIN_STEP, () => {
  test("passes when the answer carries size_pinned with the reason sent", () => {
    const body = { value: { machine: { id: "m1", size_pinned: { at: 5, by: "u1", for: "cloud journey" } } } };
    expect(pinStepVerdict(body, "cloud journey")).toEqual({ status: "pass", detail: "pinned by u1 at 5" });
  });
  test("skips when a person must approve, or the platform has no pin yet", () => {
    expect(pinStepVerdict({ error: { code: "approval.pending" } }, "x").status).toBe("skip");
    expect(pinStepVerdict({ value: { machine: { id: "m1" } } }, "x").status).toBe("skip");
  });
  test("fails on another refusal or a pin without the reason", () => {
    expect(pinStepVerdict({ error: { code: "validation.invalid", message: "bad" } }, "x").status).toBe("fail");
    expect(pinStepVerdict({ value: { machine: { size_pinned: { at: 1, by: "u" } } } }, "x").status).toBe("fail");
  });
});
