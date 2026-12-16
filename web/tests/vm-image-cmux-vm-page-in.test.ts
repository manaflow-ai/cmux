import { describe, expect, test } from "bun:test";
import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { baseStepPlan } from "../scripts/cmux-vm-image/bake";
import { PAGE_IN_BINS, PAGE_IN_SCRIPT, PAGE_IN_UNIT, pageInEnableCommand, pageInScript, pageInUnit } from "../scripts/cmux-vm-image/page-in";
import { runChild } from "./helpers/run-child";

describe("cmux-page-in in the cmux VM image", () => {
  test("the script is valid bash and reads every harness, Claude first", async () => {
    const dir = mkdtempSync(path.join(tmpdir(), "page-in-"));
    const file = path.join(dir, "cmux-page-in");
    writeFileSync(file, pageInScript());
    const result = await runChild("bash", ["-n", file], { timeout: 10_000 });
    expect(result.status).toBe(0);
    expect(PAGE_IN_BINS[0]).toBe("claude");
    for (const harness of ["codex", "opencode", "cursor-agent", "gemini", "pi", "agy", "grok"]) expect(PAGE_IN_BINS).toContain(harness);
  });

  test("it only reads, at idle priority, and sleeps between gaps", () => {
    const script = pageInScript();
    expect(script).toContain("> /dev/null");
    expect(script).not.toMatch(/\brm\b|\bmv\b|>>?\s*\/opt|echo 3 > \/proc/);
    const unit = pageInUnit();
    for (const line of ["CPUSchedulingPolicy=idle", "IOSchedulingClass=idle", "Nice=19", "ProtectSystem=strict", "ProtectHome=yes", `ExecStart=${PAGE_IN_SCRIPT}`]) expect(unit).toContain(line);
  });

  test("the bake starts it now (a clone resumes, it never boots) and waits for its first pass", () => {
    const cmd = pageInEnableCommand();
    expect(cmd).toContain(`systemctl enable --now --quiet ${PAGE_IN_UNIT}`);
    expect(cmd).toContain("page-in (start)");
  });

  test("the system layer installs it after sshd", () => {
    for (const layered of [true, false]) {
      const plan = baseStepPlan({ agentTools: true, teamVm: false, devTree: false, layered });
      expect(plan.indexOf("installPageIn")).toBe(plan.indexOf("configureSshd") + 1);
    }
  });
});
