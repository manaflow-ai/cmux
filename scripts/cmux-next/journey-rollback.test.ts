// When the Cloud journey after a production deploy may roll it back (cmux-vm.yml). No network, no secret.
import { describe, expect, it } from "bun:test"
import { mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { age, before, brokenByDeploy, configChanges, decide, main, record, results, type Facts, type Result } from "./journey-rollback.ts"
import { stripJsonc } from "./release/worker-release.ts"

const old = "a".repeat(40)
const now = "b".repeat(40)
const version = "7eff4401-0b5d-4c66-9be8-79d961a1c2b7"
const run = (over: Record<string, Result> = {}): Record<string, Result> => ({ "create machine": "pass", reply: "pass", "paused after idle": "pass", ...over })
const journeys = (commit: string, ...runs: Record<string, Result>[]) => ({ commit, teams: { "test-team": runs } })
const facts = (over: Partial<Facts> = {}): Facts => ({
  before: journeys(old, run()), after: journeys(now, run({ reply: "fail" }), run({ reply: "fail" })),
  replacedCommit: old, previousVersion: version, deployedCommit: now, servingCommit: now, migrations: [], config: [], ...over,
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
      expect(d.reason).toContain(`never a reason for a rollback, nor is any step after it: test-team: ${step}`)
    }
  })
  // The steps of a real red production journey, in order (2026-12-26 07:09Z, no deploy involved): "wakes by a message ::
  // wake 1: the machine did not stay paused (ready)". Its later steps passed that day; `after` turns them red too.
  const real = (wake: "pass" | "fail", after: "pass" | "fail" = "pass") => results([
    ...["health", "sign in (agent test account)", "user.ensure", "sweep leaked journey installs", "install token", "team-scoped install token",
      "team gateway mode (before create)", "sweep leaked journey machines", "capacity preflight (quota headroom)"].map((step) => ({ step, status: "pass" })),
    ...["preclaim login (spare.ready)", "home chat warmed ahead (warm-home)"].map((step) => ({ step, status: "skip" })),
    ...["team gateway mode (right before create)", "v2 standby (prewarm)", "create machine", "model stub on the machine", "send chat", "reply", "start via"].map((step) => ({ step, status: "pass" })),
    { step: "wakes by a message", status: wake, detail: "wake 1: the machine did not stay paused (ready)" },
    { step: "delete", status: after, detail: "HTTP 500" }, { step: "guest updater (before-cleanup)", status: "skip" }, { step: "revoke install (cleanup)", status: after, detail: "HTTP 500" },
  ].map((s) => ({ ms: 1, detail: "", ...s })) as Parameters<typeof results>[0])
  it("the machine that did not stay paused is never the deploy's, nor is what fails after it", () => {
    const before = journeys(old, real("pass"))
    for (const after of ["pass", "fail"] as const) {
      const d = decide(facts({ before, after: journeys(now, real("fail", after), real("fail", after)) }))
      expect(d.action).toBe("report")
      expect(d.reason).toContain("test-team: wakes by a message")
    }
    // The same later steps red with a green wake are the deploy's.
    expect(decide(facts({ before, after: journeys(now, real("pass", "fail"), real("pass", "fail")) })).reason).toContain("test-team: delete, test-team: revoke install (cleanup)")
    // One run with a red wake leaves only one that says anything about the later steps.
    expect(decide(facts({ before, after: journeys(now, real("fail", "fail"), real("pass", "fail")) })).action).toBe("report")
    // Steps before the wake still count.
    const earlier = { ...real("fail", "fail"), reply: "fail" as const }
    expect(brokenByDeploy(before, journeys(now, earlier, earlier)).broken).toEqual(["test-team: reply"])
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
  it("never goes back over a changed Worker configuration, nor when that could not be read", () => {
    const d = decide(facts({ config: ["migrations"] }))
    expect(d.action).toBe("report")
    expect(d.reason).toContain("configuration differs (migrations)")
    expect(decide(facts({ config: null })).action).toBe("report")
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
    const got = record(dir, now)
    expect(got).toEqual({ commit: now, teams: { "test-team": [{ reply: "fail", "create machine": "capacity" }, { reply: "fail" }] } })
    expect(JSON.stringify(got)).not.toContain("vm_secret")
    expect(record(dir, "not a sha").commit).toBe("")
    expect(record(join(dir, "missing"), now).teams).toEqual({})
  })
  it("decide reads the two job outputs and writes its action", () => {
    const out = join(mkdtempSync(join(tmpdir(), "journey-decide-")), "out")
    const f = facts()
    const env = { BASELINE: JSON.stringify(f.before), AFTER: JSON.stringify(f.after), REPLACED_COMMIT: old, PREVIOUS_VERSION: version, DEPLOYED_COMMIT: now, SERVING_COMMIT: now, GITHUB_OUTPUT: out }
    const same = { MIGRATIONS: "", CONFIG: "" }
    expect(main(["decide"], { ...env, ...same })).toBe(0)
    for (const over of [{ MIGRATIONS: "unread" }, { CONFIG: "unread" }, { CONFIG: "durable_objects\nmigrations" }, { BASELINE: "" }]) expect(main(["decide"], { ...env, ...same, ...over })).toBe(0)
    expect(main(["decide"], env)).toBe(0) // never set: unread
    expect(readFileSync(out, "utf8")).toBe(`action=rollback\n${"action=report\n".repeat(5)}`)
  })
  it("a measurement says what it would have done and never answers rollback", () => {
    const out = join(mkdtempSync(join(tmpdir(), "journey-measure-")), "out")
    const f = facts()
    const env = { BASELINE: JSON.stringify(f.before), AFTER: JSON.stringify(f.after), REPLACED_COMMIT: old, PREVIOUS_VERSION: version, DEPLOYED_COMMIT: now, SERVING_COMMIT: now, MIGRATIONS: "", CONFIG: "", GITHUB_OUTPUT: out }
    const said: string[] = []
    const log = console.log
    console.log = (line: string) => { said.push(line) }
    try { expect(main(["decide", "--measure"], env)).toBe(0) } finally { console.log = log }
    expect(said.join()).toStartWith("::warning title=Production journey rollback::measured only, nothing is rolled back: would be rolling back to aaaaaaaaaa")
    expect(readFileSync(out, "utf8")).toBe("action=report\n")
  })
})

describe("the journey before", () => {
  const older = "c".repeat(40)
  it("is the newest one recorded on the replaced version, and none when there is none", () => {
    const on = (commit: string, at: string, reply: Result) => ({ commit, at, run: 1, teams: { "test-team": [run({ reply })] } })
    const recorded = [on(old, "2026-12-26T08:10:00Z", "pass"), on(old, "2026-12-26T08:40:00Z", "fail"), on(older, "2026-12-26T09:00:00Z", "pass")]
    expect(before(recorded, old)?.at).toBe("2026-12-26T08:40:00Z")
    expect(before(recorded, now)).toBeNull()
    for (const unread of [null, {}, [null], [{ commit: old }]]) expect(before(unread, old)).toBeNull()
    expect(before(recorded, "")).toBeNull()
  })
  it("its age stands in the line", () => {
    const at = Date.parse("2026-12-26T09:00:00Z")
    expect(age("2026-12-26T08:37:20Z", at)).toBe(" (the journey before is 23 min old)")
    for (const unknown of [undefined, "", "x", "2026-12-26T09:00:01Z"]) expect(age(unknown, at)).toBe("")
    const said: string[] = []
    const log = console.log
    console.log = (line: string) => { said.push(line) }
    try { main(["decide", "--measure"], { BASELINE: JSON.stringify({ ...journeys(old, run()), at: "2026-12-26T08:37:20Z" }) }, at) } finally { console.log = log }
    expect(said.join()).toContain("(the journey before is 23 min old)")
  })
  it("the record keeps names and results only, on the deployed version, and the comparison reads them back", async () => {
    const dir = mkdtempSync(join(tmpdir(), "journey-proof-"))
    const sh = (cmd: string[], env: Record<string, string> = {}, stdin = "") => {
      const p = Bun.spawnSync(cmd, { cwd: dir, env: { ...process.env, ...env }, stdin: Buffer.from(stdin) })
      return { code: p.exitCode, out: p.stdout.toString(), err: p.stderr.toString() }
    }
    expect(sh(["git", "init", "-q", "--bare", "remote.git"]).code).toBe(0)
    const put = (sha: string, at: string, steps: string) => sh(["bash", join(import.meta.dir, "cloud-journey-proof-record.sh"), "production", "pass", at],
      { TOKEN: "unused", GITHUB_REPOSITORY: "remote", GITHUB_SERVER_URL: `file://${dir}`, GITHUB_SHA: sha, GITHUB_RUN_ID: "7", STEPS: steps, CMUX_JOURNEY_PROOF_KEEP: "2" })
    const show = (file: string) => sh(["git", "-C", "remote.git", "show", `cloud-journey-proofs:proofs/${file}`])
    expect(put(old, "2026-12-26T08:10:00Z", JSON.stringify(journeys(old, run()))).code).toBe(0)
    // Another version's steps, an unknown result or a detail: the verdict is recorded, the steps are not.
    const bads = [JSON.stringify(journeys(older, run())), JSON.stringify(journeys(now, { reply: "secret" as Result })), "{", ""]
    for (const [i, bad] of bads.entries()) {
      expect(put(now, `2026-12-26T08:2${i}:00Z`, bad).code).toBe(0)
      expect(JSON.parse(show("production-steps.json").out)).toEqual([{ ...journeys(old, run()), at: "2026-12-26T08:10:00Z", run: 7 }])
    }
    expect(JSON.parse(show("production.json").out).map((e: any) => e.commit)).toEqual([now, now])
    put(now, "2026-12-26T08:30:00Z", JSON.stringify(journeys(now, run())))
    put(older, "2026-12-26T08:40:00Z", JSON.stringify(journeys(older, run())))
    const kept = show("production-steps.json").out
    expect(JSON.parse(kept).map((e: any) => e.commit)).toEqual([now, older]) // KEEP newest
    const read = sh(["bun", join(import.meta.dir, "journey-rollback.ts"), "before", "--commit", now], {}, kept)
    expect(JSON.parse(read.out)).toMatchObject({ commit: now, at: "2026-12-26T08:30:00Z", teams: { "test-team": [run()] } })
    expect(sh(["bun", join(import.meta.dir, "journey-rollback.ts"), "before", "--commit", old], {}, kept).out).toBe("")
  }, 60_000)
})

describe("configChanges", () => {
  const live = readFileSync(join(import.meta.dir, "../../workers/cmux-vm/wrangler.jsonc"), "utf8")
  const changed = (edit: (production: any) => void): string => {
    const doc = JSON.parse(stripJsonc(live))
    edit(doc.env.production)
    return JSON.stringify(doc)
  }
  it("sees a new Durable Object migration and a changed, new or removed binding in the real configuration", () => {
    expect(configChanges(live, changed((p) => p.migrations.push({ tag: "v3-x", new_sqlite_classes: ["X"] })))).toEqual(["migrations"])
    expect(configChanges(live, changed((p) => p.durable_objects.bindings.push({ name: "X", class_name: "X" })))).toEqual(["durable_objects"])
    expect(configChanges(live, changed((p) => { p.durable_objects.bindings[0].class_name = "Y" }))).toEqual(["durable_objects"])
    expect(configChanges(live, changed((p) => { p.some_new_binding = [{ binding: "X" }] }))).toEqual(["some_new_binding"])
    expect(configChanges(changed((p) => { p.some_new_binding = [{ binding: "X" }] }), live)).toEqual(["some_new_binding"])
  })
  it("ignores comments, vars (an image roll's only change) and the other environments", () => {
    expect(configChanges(live, changed((p) => { p.vars.VM_BOOT_IMAGES = "other" }))).toEqual([])
    const doc = JSON.parse(stripJsonc(live))
    doc.env.staging.migrations = []
    expect(configChanges(live, JSON.stringify(doc))).toEqual([])
  })
  it("reads migrations the environment inherits, and refuses a configuration without production", () => {
    const inherits = (tag: string) => JSON.stringify({ migrations: [{ tag }], env: { production: {} } })
    expect(configChanges(inherits("v1"), inherits("v2"))).toEqual(["migrations"])
    expect(() => configChanges(live, "{}")).toThrow()
  })
})

describe("cmux-vm.yml", () => {
  const workflow = Bun.YAML.parse(readFileSync(join(import.meta.dir, "../../.github/workflows/cmux-vm.yml"), "utf8")) as any
  const { jobs } = workflow
  const text = (job: any) => JSON.stringify(job)
  const environment = (job: any) => (typeof job.environment === "string" ? job.environment : job.environment?.name)

  it("reads the test account only where it already lives, and nowhere near the deploy's credentials", () => {
    for (const name of ["journey-production"]) {
      expect(environment(jobs[name])).toBe("cmux-next-cloud-journey")
      expect(text(jobs[name])).not.toContain("CLOUDFLARE")
    }
    expect(environment(jobs["journey-compare-production"])).toBeUndefined()
    expect(text(jobs["journey-compare-production"])).not.toContain("secrets.")
  })
  it("the deploy waits for no journey, and the one before comes from the record", () => {
    expect(jobs["deploy-production"].needs).toEqual(["check", "migrate-production"])
    expect(Object.keys(jobs)).not.toContain("journey-baseline-production")
    expect(jobs["journey-compare-production"].steps.at(-1).run).toContain("proofs/production-steps.json")
    expect(jobs["journey-proof-production"].steps.at(-1).env.STEPS).toBe("${{ needs.journey-production.outputs.journeys }}")
  })
  it("only measures: no job reads the comparison, and the comparison can change nothing", () => {
    const job = jobs["journey-compare-production"]
    expect(job.outputs).toBeUndefined()
    expect(job.permissions).toEqual({ contents: "read" })
    expect(job.steps.at(-1).run).toContain("journey-rollback.ts decide --measure")
    expect(text(job)).not.toContain("wrangler rollback")
    for (const [name, other] of Object.entries<any>(jobs)) expect({ name, needs: [other.needs ?? []].flat().includes("journey-compare-production") }).toEqual({ name, needs: false })
  })
})
