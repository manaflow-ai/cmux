import { describe, expect, test } from "bun:test";
import {
  RISKY_STEP,
  checkpointKept,
  notFound,
  retryableFork,
  dirtyCommand,
  facts,
  parity,
  parityCommand,
  setupCommand,
  verdict,
  workCommand,
  type RunRow,
  p95,
  divergenceVerdict,
  divergenceWriteCommand,
  deadDrill,
  DEAD_DRILL_RUNS,
  mergeApplyCommand,
  mergeBaseCommand,
  mergePackCommand,
  mergeVerdict,
} from "./cloud-fork-placement.ts";

const row = (over: Partial<RunRow>): RunRow => ({
  run: 1, parent: "vm_p", child: "vm_c", parent_ready_ms: 1, fork_call_ms: 6000, fork_status: 200,
  fork_to_first_exec_ms: 7000, parity: { marker: true, head: true, process_alive: true, process_counting: true },
  child_cost: null, agent: "", error: null, cleanup: [], ...over,
});

describe("cloud fork placement", () => {
  test("p95 is the nearest-rank 95th percentile", () => {
    expect(p95([])).toBeNull();
    expect(p95([5])).toBe(5);
    expect(p95([1, 2, 3, 4, 5, 6, 7, 8, 9, 10])).toBe(10);
    expect(p95(Array.from({ length: 20 }, (_, i) => i + 1))).toBe(19);
  });
  test("facts reads key=value lines", () => {
    expect(facts("marker=abc\nhead=123\nnoise\ncount=4:7")).toEqual({ marker: "abc", head: "123", count: "4:7" });
  });

  test("parity needs the same marker and head and a live, counting process", () => {
    const parent = { marker: "m", head: "h" };
    expect(parity(parent, { marker: "m", head: "h", alive: "1", count: "3:6" })).toEqual({ marker: true, head: true, process_alive: true, process_counting: true });
    expect(parity(parent, { marker: "x", head: "h", alive: "0", count: "3:3" })).toEqual({ marker: false, head: true, process_alive: false, process_counting: false });
    expect(parity({}, {}).marker).toBe(false);
  });

  test("the verdict passes only when every run kept parity", () => {
    expect(verdict([row({}), row({ run: 2, fork_call_ms: 5000 })], {}).pass).toBe(true);
    const v = verdict([row({}), row({ run: 2, parity: null, error: "fork: HTTP 403" })], {});
    expect(v.pass).toBe(false);
    expect(v.parity_ok).toBe(1);
    expect(v.fork_call_ms.median).toBe(6000);
    expect(verdict([], {}).pass).toBe(false);
  });

  test("the commands name the marker, repo and counter", () => {
    expect(setupCommand("n1")).toContain("printf '%s' 'n1'");
    expect(setupCommand("n1")).toContain("setsid");
    expect(parityCommand()).toContain("kill -0");
  });

  test("--risky: the checkpoint held only when the parent lost the work and the copy kept it", () => {
    expect(checkpointKept("w", "", "w")).toEqual({ parent_lost_work: true, copy_kept_work: true });
    expect(checkpointKept("w", "w", "")).toEqual({ parent_lost_work: false, copy_kept_work: false });
    expect(checkpointKept(undefined, "", "")).toEqual({ parent_lost_work: false, copy_kept_work: false });
    const held = { step_exit: 0, parent_lost_work: true, copy_kept_work: true };
    expect(verdict([row({ risky: held })], {}).pass).toBe(true);
    expect(verdict([row({ risky: { ...held, copy_kept_work: false } })], {}).pass).toBe(false);
    expect(verdict([row({ risky: null, error: "fork: HTTP 500" })], {}).pass).toBe(false);
    expect(RISKY_STEP).toContain("git reset -q --hard");
    expect(dirtyCommand("n1")).toContain("work-n1");
    expect(workCommand()).toContain("sha256sum");
  });

  test("a fork that answers machine.not_found is asked again; other errors are not", () => {
    expect(notFound(404, { _tag: "MachineNotFound", code: "machine.not_found" })).toBe(true);
    expect(notFound(404, { code: "route.not_found" })).toBe(false);
    expect(notFound(401, { code: "machine.not_found" })).toBe(false);
  });
  test("a fork that answers a retryable 503 is asked again with the same key; a 503 of another code is not", () => {
    expect(retryableFork(503, { _tag: "MachineUnavailable", code: "mutation.indeterminate", message: "the machine is still pending; retry with the same client key" })).toBe(true);
    expect(retryableFork(503, { _tag: "MachineUnavailable", code: "machine.unavailable", message: "machine service unavailable" })).toBe(true);
    expect(retryableFork(404, { code: "machine.not_found" })).toBe(true);
    expect(retryableFork(503, { code: "quota.exceeded" })).toBe(false);
    expect(retryableFork(500, { code: "machine.unavailable" })).toBe(false);
  });
  test("divergence: billed as diverged only when the paused copy is cheaper than its parent", () => {
    const parent = { paused_hourly_rate_usd: 0.002 };
    const d = divergenceVerdict(1024, 9000, { paused_hourly_rate_usd: 0.002 }, { status: "paused", paused_hourly_rate_usd: 0.0001 }, parent);
    expect(d.ratio).toBe(0.05);
    expect(d.billed_as_diverged).toBe(true);
    // Whole disk billed (the meter off, or never read): same rate as the parent.
    expect(divergenceVerdict(1024, 9000, null, { status: "paused", paused_hourly_rate_usd: 0.002 }, parent).billed_as_diverged).toBe(false);
    // Not paused, or no rate, proves nothing.
    expect(divergenceVerdict(1024, 9000, null, { status: "running", paused_hourly_rate_usd: 0.0001 }, parent).billed_as_diverged).toBe(false);
    expect(divergenceVerdict(1024, null, null, null, parent).ratio).toBe(null);
  });

  test("divergence: the verdict fails a run whose copy was not billed as diverged", () => {
    const off = divergenceVerdict(1024, 1, null, { status: "paused", paused_hourly_rate_usd: 0.002 }, { paused_hourly_rate_usd: 0.002 });
    const on = divergenceVerdict(1024, 1, null, { status: "paused", paused_hourly_rate_usd: 0.0001 }, { paused_hourly_rate_usd: 0.002 });
    expect(verdict([row({ divergence: on })], {}).pass).toBe(true);
    expect(verdict([row({ divergence: off })], {}).pass).toBe(false);
    expect(verdict([row({ divergence: null })], {}).pass).toBe(false);
  });

  test("divergence: the write is random bytes, synced, sized as asked", () => {
    const c = divergenceWriteCommand(64);
    expect(c).toContain("if=/dev/urandom");
    expect(c).toContain("count=64");
    expect(c).toContain("conv=fsync");
  });

  test("a drill whose first runs all failed stops; one that forked once keeps every run", () => {
    // Jobs 140215233872 and 140362817873: 404 machine.not_found, then 401, every run, into the job's timeout.
    const dead = (fork_status: number | null) => row({ child: null, parity: null, fork_status, fork_to_first_exec_ms: null, error: "fork: HTTP 404" });
    expect(DEAD_DRILL_RUNS).toBe(2);
    expect(deadDrill([dead(404)], 10)).toBeNull();
    expect(deadDrill([dead(404), dead(null)], 10)).toBe("stopped after 2 of 10 runs: every run so far failed (fork HTTP 404, no fork call)");
    expect(deadDrill([dead(404), dead(401), dead(404)], 10)).toContain("stopped after 3 of 10");
    expect(deadDrill([row({}), dead(404), dead(404)], 10)).toBeNull();
    expect(deadDrill([dead(404), dead(404)], 2)).toBeNull(); // every asked run ran: nothing left to stop
    expect(verdict([dead(404), dead(401)], { runs_asked: 10, stopped: "x" }).pass).toBe(false);
  });
});

describe("--merge (RFD 0168 row 7)", () => {
  const good = { merged: JSON.stringify({ branch: "fork/p/c", files: 2, conflicts: ["shared.txt"] }), from_fork: "fork-n1", markers: "2", parent_line: "1", fork_line: "1", branch_kept: "1" };

  test("the fork's commit applied and the shared line a merge pass", () => {
    const v = mergeVerdict("n1", good);
    expect(v).toEqual({ applied: true, conflict_shown: true, parent_edit_kept: true, branch_kept: true, files: 2, conflicts: ["shared.txt"] });
    const row = { run: 1, parent: "a", child: "b", parent_ready_ms: 1, fork_call_ms: 1, fork_status: 200, fork_to_first_exec_ms: 1, parity: { marker: true, head: true, process_alive: true, process_counting: true }, child_cost: null, agent: "", error: null, cleanup: [], merge: v } as RunRow;
    expect(verdict([row], {}).pass).toBe(true);
    expect(verdict([{ ...row, merge: { error: "no fork-merge" } }], {}).pass).toBe(false);
  });

  test("an overwrite of the parent's line, or no conflict named, fails", () => {
    expect(mergeVerdict("n1", { ...good, parent_line: "0" }).parent_edit_kept).toBe(false);
    expect(mergeVerdict("n1", { ...good, merged: JSON.stringify({ files: 2, conflicts: [] }) }).conflict_shown).toBe(false);
    expect(mergeVerdict("n1", { ...good, markers: "0" }).conflict_shown).toBe(false);
    expect(mergeVerdict("n2", good).applied).toBe(false);
    expect(mergeVerdict("n1", { ...good, merged: "not json" }).conflicts).toEqual([]);
  });

  test("the commands run the guest's acp fork-merge and refuse odd input", () => {
    expect(mergeBaseCommand("c1")).toContain("acp fork-merge base --checkout /tmp/cmux-fork-repo --child c1");
    expect(mergePackCommand("n", "abc", "p", "c")).toContain("acp fork-merge pack");
    expect(mergeApplyCommand("fork/p/c", "QUJD")).toContain("acp fork-merge apply");
    expect(() => mergeApplyCommand("fork/p/c", "x'; rm -rf /")).toThrow();
    expect(() => mergeApplyCommand("fork/p c;x", "QUJD")).toThrow();
  });
});
