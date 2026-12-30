// What cmux-vm.yml's smoke-production says about the service smoke: runs the step's own shell. No network, no secret.
import { describe, expect, it } from "bun:test"
import { mkdtempSync, readFileSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"

const workflow = Bun.YAML.parse(readFileSync(join(import.meta.dir, "../../.github/workflows/cmux-vm.yml"), "utf8")) as any
const { steps, outputs } = workflow.jobs["smoke-production"]
const step = steps.find((s: any) => s.id === "service-state")

function say(env: Record<string, string>) {
  const dir = mkdtempSync(join(tmpdir(), "service-smoke-"))
  const [output, summary] = [join(dir, "output"), join(dir, "summary")]
  for (const file of [output, summary]) writeFileSync(file, "")
  const ran = Bun.spawnSync(["bash", "-e", "-c", step.run], {
    env: { PATH: process.env.PATH, GITHUB_OUTPUT: output, GITHUB_STEP_SUMMARY: summary, HAS_KEY: "true", STATE: "", REASON: "", ...env },
  })
  return { exit: ran.exitCode, log: ran.stdout.toString(), output: readFileSync(output, "utf8"), summary: readFileSync(summary, "utf8") }
}

describe("smoke-production's service smoke", () => {
  it("warns when it did not run or failed, is quiet when it passed, and never fails the job", () => {
    const notRun = say({ STATE: "not-run", REASON: "limit of 20 VMs" })
    expect(notRun).toMatchObject({ exit: 0, output: "service=not-run\n" })
    expect(notRun.log).toContain("::warning title=Production service smoke did not run::limit of 20 VMs")
    expect(notRun.summary).toContain("did not run")
    const failed = say({ STATE: "failed", REASON: "exec 500" })
    expect(failed).toMatchObject({ exit: 0, output: "service=failed\n" })
    expect(failed.log).toContain("::warning title=Production service smoke failed::exec 500")
    expect(say({ STATE: "passed" })).toMatchObject({ exit: 0, log: "", output: "service=passed\n" })
  })
  it("a missing key is not run, and a smoke that ended without a word failed", () => {
    expect(say({ HAS_KEY: "false" })).toMatchObject({ exit: 0, output: "service=not-run\n" })
    expect(say({})).toMatchObject({ exit: 0, output: "service=failed\n" })
  })
  it("reads the smoke's own outputs after it, and hands the state on", () => {
    const smoke = steps.findIndex((s: any) => s.id === "service")
    expect(steps[smoke].run).toContain("scripts/smoke.ts")
    expect(steps.indexOf(step)).toBeGreaterThan(smoke)
    expect(step.env).toMatchObject({ STATE: "${{ steps.service.outputs.service }}", REASON: "${{ steps.service.outputs.reason }}" })
    expect(outputs.service).toBe("${{ steps.service-state.outputs.service }}")
  })
})
