import { describe, expect, it } from "vitest";
import { NotRun, outcomeLines, refusedByVmQuota, stateOf } from "../../scripts/smoke-outcome.ts";

const smokeText = Object.values(import.meta.glob("../../scripts/smoke.ts", { query: "?raw", import: "default", eager: true }))[0] as string;
// The answer production gave on every run read back (job 160529972931).
const refusal = { status: 429, body: { message: "This team already has its limit of 20 VMs; delete one first", retryAfterSeconds: 60, budget: "vms", _tag: "QuotaExceeded" } };

describe("what the service smoke tested", () => {
  it("a create the machine limit refuses is not run; every other refusal is a failure", () => {
    expect(refusedByVmQuota(refusal)).toBe(true);
    expect(refusedByVmQuota({ status: 429, body: { ...refusal.body, budget: "rate" } })).toBe(false);
    expect(refusedByVmQuota({ status: 503, body: refusal.body })).toBe(false);
    for (const body of [null, "limit", undefined]) expect(refusedByVmQuota({ status: 429, body })).toBe(false);
    expect(stateOf(new NotRun("x"))).toBe("not-run");
    expect(stateOf(new Error("x"))).toBe("failed");
  });
  it("the smoke asks before it calls the create a failure", () => {
    expect(smokeText.indexOf("refusedByVmQuota(chief)")).toBeGreaterThan(0);
    expect(smokeText.indexOf("refusedByVmQuota(chief)")).toBeLessThan(smokeText.indexOf('expectStatus("service create role=chief"'));
  });
  it("records one line per output, whatever the reason quotes", () => {
    expect(outcomeLines("not-run", "refused:\nservice=passed\n::error::x")).toBe("service=not-run\nreason=refused: service=passed ::error::x\n");
  });
});
