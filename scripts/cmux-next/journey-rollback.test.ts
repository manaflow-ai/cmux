// When the Cloud journey after a production deploy may roll it back (cmux-vm.yml). No network, no secret.
import { describe, expect, it } from "bun:test"
import { mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { brokenByDeploy, decide, main, record, type Facts, type Result } from "./journey-rollback.ts"

const old = "a".repeat(40)
const now = "b".repeat(40)
const version = "7eff4401-0b5d-4c66-9be8-79d961a1c2b7"
const run = (over: Record<string, Result> = {}): Record<string, Result> => ({ "create machine": "pass", reply: "pass", "paused after idle": "pass", ...over })
const journeys = (commit: string, ...runs: Record<string, Result>[]) => ({ commit, teams: { "test-team": runs } })
const facts = (over: Partial<Facts> = {}): Facts => ({
  before: journeys(old, run()), after: journeys(now, run({ reply: "fail" }), run({ reply: "fail" })),
  replacedCommit: old, previousVersion: version, deployedCommit: now, servingCommit: now, migrations: [], ...over,
})

describe("decide", () => {
  it("rolls back a step that was green before the deploy and red in both runs after it", () => {
    const d = decide(facts())
    expect(d.action).toBe("rollback")
    expect(d.reason).toContain("test-team: reply")
  })
  it("leaves a step alone that was already red before the deploy, in any of its runs", () => {
    expect(decide(facts({ before: journeys(old, run({ reply: "fail" }), run({ reply: "fail" })) })).action).toBe("report")
    expect(decide(facts({ before: journeys(old, run({ reply: "fail" }), run()) })).action).toBe("report")
  })
  it("needs the step red in both runs after the deploy", () => {
    expect(decide(facts({ after: journeys(now, run({ reply: "fail" }), run({ "create machine": "fail" })) })).action).toBe("report")
    expect(decide(facts({ after: journeys(now, run({ reply: "fail" })) })).action).toBe("report") // no second run
    expect(decide(facts({ after: journeys(now, run({ reply: "fail" }), run()) })).action).toBe("report")
  })
  it("never rolls back over a step about a machine that pauses or wakes", () => {
    for (const step of ["paused after idle", "pause", "resume", "turn after resume", "resume by a message", "wakes by a message", "asleep in the machine list", "team idle pause policy", "wake-echo probe setup"]) {
      const red = run({ [step]: "fail" })
      const d = decide(facts({ before: journeys(old, run({ [step]: "pass" })), after: journeys(now, red, red) }))
      expect({ step, action: d.action }).toEqual({ step, action: "report" })
      expect(d.reason).toContain(`never a reason for a rollback: test-team: ${step}`)
    }
  })
  it("a machine shortage is not the deploy's", () => {
    const short = run({ "create machine": "capacity" })
    expect(decide(facts({ after: journeys(now, short, short) })).action).toBe("report")
  })
  it("says so and does nothing when the journey before the deploy could not run", () => {
    for (const before of [null, { commit: old, teams: {} }]) {
      const d = decide(facts({ before }))
      expect(d).toEqual({ action: "report", reason: "no rollback: the journey before the deploy did not run, so nothing shows what was green before it" })
    }
  })
  it("never goes back past a database migration, nor when that could not be read", () => {
    const d = decide(facts({ migrations: ["workers/cmux-vm/migrations/0021_x.sql"] }))
    expect(d.action).toBe("report")
    expect(d.reason).toContain("0021_x.sql")
    expect(decide(facts({ migrations: null })).action).toBe("report")
  })
  it("needs the journey before to have run on the very version the deploy replaced", () => {
    expect(decide(facts({ replacedCommit: "c".repeat(40) })).action).toBe("report")
    expect(decide(facts({ before: journeys("", run()), replacedCommit: "" })).action).toBe("report")
  })
  it("leaves a newer deploy alone, and needs the version to go back to", () => {
    expect(decide(facts({ servingCommit: "c".repeat(40) })).action).toBe("report")
    expect(decide(facts({ servingCommit: "" })).action).toBe("report")
    expect(decide(facts({ previousVersion: "" })).action).toBe("report")
    expect(decide(facts({ previousVersion: "x; rm" })).action).toBe("report")
  })
  it("compares each team with its own journey before", () => {
    const red = run({ reply: "fail" })
    expect(brokenByDeploy(journeys(old, run()), { commit: now, teams: { "product-team": [red, red] } }).broken).toEqual([])
  })
})

describe("record", () => {
  it("keeps step names and results of both runs, and no details", () => {
    const dir = mkdtempSync(join(tmpdir(), "journey-record-"))
    const put = (name: string, steps: unknown[]) => { mkdirSync(join(dir, name)); writeFileSync(join(dir, name, "journey.json"), JSON.stringify({ steps })) }
    put("test-team.first", [{ step: "reply", status: "fail", ms: 1, detail: "timeout on vm_secret" }, { step: "create machine", status: "fail", ms: 1, detail: "HTTP 429" }])
    put("test-team", [{ step: "reply", status: "pass", ms: 1, detail: "ok" }, { step: "reply", status: "fail", ms: 1, detail: "x" }])
    put("baseline-test-team", [{ step: "reply", status: "pass", ms: 1, detail: "ok" }])
    const got = record(dir, "", now)
    expect(got).toEqual({ commit: now, teams: { "test-team": [{ reply: "fail", "create machine": "capacity" }, { reply: "fail" }] } })
    expect(JSON.stringify(got)).not.toContain("vm_secret")
    expect(record(dir, "baseline", "not a sha")).toEqual({ commit: "", teams: { "test-team": [{ reply: "pass" }] } })
    expect(record(join(dir, "missing"), "", now).teams).toEqual({})
  })
  it("decide reads the two job outputs and writes its action", () => {
    const out = join(mkdtempSync(join(tmpdir(), "journey-decide-")), "out")
    const f = facts()
    const env = { BASELINE: JSON.stringify(f.before), AFTER: JSON.stringify(f.after), REPLACED_COMMIT: old, PREVIOUS_VERSION: version, DEPLOYED_COMMIT: now, SERVING_COMMIT: now, GITHUB_OUTPUT: out }
    expect(main(["decide"], { ...env, MIGRATIONS: "" })).toBe(0)
    expect(main(["decide"], { ...env, MIGRATIONS: "unread" })).toBe(0)
    expect(main(["decide"], env)).toBe(0) // never set: unread
    expect(main(["decide"], { ...env, MIGRATIONS: "", BASELINE: "" })).toBe(0)
    expect(readFileSync(out, "utf8")).toBe("action=rollback\naction=report\naction=report\naction=report\n")
  })
})

describe("cmux-vm.yml", () => {
  const workflow = Bun.YAML.parse(readFileSync(join(import.meta.dir, "../../.github/workflows/cmux-vm.yml"), "utf8")) as any
  const { jobs } = workflow
  const text = (job: any) => JSON.stringify(job)
  const environment = (job: any) => (typeof job.environment === "string" ? job.environment : job.environment?.name)

  it("reads the test account only where it already lives, and nowhere near the deploy's credentials", () => {
    for (const name of ["journey-baseline-production", "journey-production"]) {
      expect(environment(jobs[name])).toBe("cmux-next-cloud-journey")
      expect(text(jobs[name])).not.toContain("CLOUDFLARE")
    }
    expect(text(jobs["deploy-production"])).not.toContain("STACK_PASSWORD")
    expect(environment(jobs["journey-rollback-decision"])).toBeUndefined()
    expect(text(jobs["journey-rollback-decision"])).not.toContain("secrets.")
    expect(text(jobs["journey-rollback-production"])).not.toContain("STACK_")
  })
  it("the journey before the deploy finishes first, and its failure never holds the deploy", () => {
    expect(jobs["deploy-production"].needs).toContain("journey-baseline-production")
    expect(jobs["deploy-production"].if).toContain("!cancelled()")
    expect(jobs["deploy-production"].if).not.toContain("journey-baseline-production")
  })
  it("the acting job runs only on the decision, and only one step of it holds a secret: the rollback itself", () => {
    const job = jobs["journey-rollback-production"]
    expect(job.if).toContain("needs.journey-rollback-decision.outputs.action == 'rollback'")
    expect(job.permissions).toEqual({ contents: "read" })
    const holding = job.steps.filter((s: any) => text(s).includes("secrets."))
    expect(holding.length).toBe(1)
    expect(holding[0].run).toContain('wrangler rollback "$PREVIOUS" --name cmux-vm-production')
    // the one wrangler call of the whole job
    expect(text(job).match(/\bwrangler [a-z]+/g)).toEqual(["wrangler rollback"])
  })
})
