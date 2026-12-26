import { mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { NotRun, recordOutcome, refusedByVmQuota, stateOf } from "../../scripts/smoke-outcome.ts";

const smokeText = readFileSync(new URL("../../scripts/smoke.ts", import.meta.url), "utf8");
const workflow = readFileSync(new URL("../../../../.github/workflows/cmux-vm.yml", import.meta.url), "utf8");
// The answer production gave on every run read back (job 160529972931).
const refusal = { status: 429, body: { message: "This team already has its limit of 20 VMs; delete one first", retryAfterSeconds: 60, budget: "vms", _tag: "QuotaExceeded" } };

/** The shell of the workflow's "Say what the service smoke tested" step. */
const script = (() => {
  const step = workflow.slice(workflow.indexOf("- name: Say what the service smoke tested"));
  const lines = step.slice(step.indexOf("run: |\n") + 7).split("\n");
  const end = lines.findIndex((line) => line !== "" && !line.startsWith("          "));
  return lines.slice(0, end).map((line) => line.slice(10)).join("\n");
})();
const say = (env: Record<string, string>) => {
  const dir = mkdtempSync(join(tmpdir(), "smoke-outcome-"));
  const [output, summary] = [join(dir, "output"), join(dir, "summary")];
  for (const file of [output, summary]) writeFileSync(file, "");
  const log = execFileSync("bash", ["-e", "-c", script], { env: { PATH: process.env["PATH"] ?? "", GITHUB_OUTPUT: output, GITHUB_STEP_SUMMARY: summary, HAS_KEY: "true", STATE: "", REASON: "", ...env }, encoding: "utf8" });
  return { log, output: readFileSync(output, "utf8"), summary: readFileSync(summary, "utf8") };
};

describe("what the service smoke tested", () => {
  it("a create the machine limit refuses is not run; every other refusal is a failure", () => {
    expect(refusedByVmQuota(refusal)).toBe(true);
    expect(refusedByVmQuota({ status: 429, body: { ...refusal.body, budget: "rate" } })).toBe(false);
    expect(refusedByVmQuota({ status: 503, body: refusal.body })).toBe(false);
    for (const body of [null, "limit", undefined]) expect(refusedByVmQuota({ status: 429, body })).toBe(false);
    expect(stateOf(new NotRun("x"))).toBe("not-run");
    expect(stateOf(new Error("x"))).toBe("failed");
    expect(smokeText.indexOf("refusedByVmQuota(chief)")).toBeGreaterThan(0);
    expect(smokeText.indexOf("refusedByVmQuota(chief)")).toBeLessThan(smokeText.indexOf('expectStatus("service create role=chief"'));
  });
  it("records one line per output, whatever the reason quotes", () => {
    const file = join(mkdtempSync(join(tmpdir(), "smoke-outcome-")), "output");
    recordOutcome("not-run", "refused:\nservice=passed\n::error::x", file);
    expect(readFileSync(file, "utf8")).toBe("service=not-run\nreason=refused: service=passed ::error::x\n");
  });
  it("the job warns when it did not run or failed, says nothing loud when it passed, and never fails over it", () => {
    const notRun = say({ STATE: "not-run", REASON: "limit of 20 VMs" });
    expect(notRun.log).toContain("::warning title=Production service smoke did not run::limit of 20 VMs");
    expect(notRun.output).toBe("service=not-run\n");
    expect(notRun.summary).toContain("did not run");
    expect(say({ STATE: "failed", REASON: "exec 500" }).log).toContain("::warning title=Production service smoke failed::exec 500");
    expect(say({}).output).toBe("service=failed\n");
    expect(say({ HAS_KEY: "false" }).output).toBe("service=not-run\n");
    const passed = say({ STATE: "passed" });
    expect(passed.log).toBe("");
    expect(passed.output).toBe("service=passed\n");
  });
});
