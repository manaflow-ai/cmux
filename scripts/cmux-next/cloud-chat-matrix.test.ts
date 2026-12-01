import { describe, expect, test } from "bun:test";
import { appStartCell, CELLS, exitCode, judge, type Row, STAGING_TURNED_AWAY } from "./cloud-chat-matrix.ts";
import { CAPACITY_RED } from "./cloud-journey.ts";

const ok = (step: string, ms = 1000) => ({ step, status: "pass" as const, ms });
const red = (step: string, detail: string) => ({ step, status: "fail" as const, ms: 1000, detail });
const codeword = CELLS.find((c) => c.id === "claude-memory-codeword")!;

// Details verbatim from the Cloud harness start matrix runs on feat-cmux-next that failed on staging, not the product.
const STAGING_503 = "machine failed: cloud.provider.unavailable VM API: HTTP 503 ServiceUnavailable (vm-provider.createPastDeadline)"; // 46562810105
const OVERDUE = "machine failed: cloud.machine.create_overdue: did not settle within 300 s (8 failed tries, the last cloud.provider.unavailable)"; // 46513476084
const STUCK = "timed out after 300000 ms; last status provisioning host null; platform verdict none within 15 s"; // 46207723849

describe("cloud-chat-matrix: staging turning a cell away is not a product red", () => {
  test("a create the VM provider refused or never settled is staging", () => {
    expect(judge(appStartCell("gemini"), [ok("create machine"), red("cold create (asked size)", STAGING_503)], 1).verdict).toBe("staging");
    expect(judge(appStartCell("claude"), [ok("create machine"), red("running (status)", OVERDUE)], 1).verdict).toBe("staging");
    expect(judge(codeword, [ok("create machine"), red("running (status)", STUCK)], 1).verdict).toBe("staging");
    expect(judge(appStartCell("codex"), [red("cold create (asked size)", OVERDUE)], 1).why).toMatch(/^staging turned the cell away/);
  });

  test("a red after the machine, or a create red that is not staging's, stays a failure", () => {
    // 46505215251 and 46207642038: real reds after a machine ran.
    expect(judge(codeword, [ok("create machine"), ok("running (status)"), red("reply", "API Error: 400 No cmux inference gateway is online for this team")], 1).verdict).toBe("fail");
    expect(judge(appStartCell("claude"), [ok("running (status)"), red("start agent (claude)", "acp wait exit 1: Not logged in · Please run /login")], 1).verdict).toBe("fail");
    // Staging at create plus a product red: the product red decides.
    expect(judge(codeword, [red("running (status)", STUCK), red("reply", "no reply")], 1).verdict).toBe("fail");
    // A capacity word outside the create steps is not staging's.
    expect(judge(codeword, [red("reply", "HTTP 503 from the gateway")], 1).verdict).toBe("fail");
    // The asked size path itself failing is the product's.
    expect(judge(appStartCell("gemini"), [red("cold create (asked size)", "booted at another size than asked: cpu 2 (asked 4)")], 1).verdict).toBe("fail");
  });

  test("the staging words cover every capacity word the journey knows", () => {
    for (const d of ["HTTP 429", "out of capacity", "cloud.quota.headroom", "createQueueFull", "cloud.provider.unavailable"]) {
      expect(CAPACITY_RED.test(d)).toBe(true);
      expect(STAGING_TURNED_AWAY.test(d)).toBe(true);
    }
  });

  test("exit: 1 on a red, 4 when staging stopped every cell that ran, else 0", () => {
    const row = (verdict: Row["verdict"]): Row => ({ cell: codeword, verdict, why: "", ms: {} });
    expect(exitCode([row("staging"), row("fail")])).toBe(1);
    expect(exitCode([row("staging"), row("skip")])).toBe(4);
    expect(exitCode([row("staging"), row("pass")])).toBe(0);
    expect(exitCode([row("pass"), row("skip")])).toBe(0);
  });
});
