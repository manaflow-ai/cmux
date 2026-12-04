/**
 * A backend.yml job that checks out only some folders (a cone-mode `sparse-checkout`) and runs
 * `bun install --frozen-lockfile` in a folder must also check out every workspace that folder's
 * package.json lists, or bun stops with "listed in bun.lock but not on disk".
 *
 * Run 44764045780: journey-production's "Roll back the promote that turned the journey red" ran
 * `cd backend && bun install`; the job checked out backend but not ../workers/cmux-vm/sdk or
 * ../clients/ts, so the rollback failed and the promote it was meant to undo stayed live.
 */
import { describe, expect, it } from "bun:test"
import { existsSync, readdirSync, readFileSync, statSync } from "node:fs"
import { join, normalize, relative } from "node:path"

const root = normalize(join(import.meta.dir, "../../../.."))
const workflow = Bun.YAML.parse(readFileSync(join(root, ".github/workflows/backend.yml"), "utf8")) as any

/** The repo-relative folders `dir`'s package.json names as workspaces, with `*` expanded. */
function workspaceDirs(dir: string): string[] {
  const pkg = JSON.parse(readFileSync(join(root, dir, "package.json"), "utf8")) as { workspaces?: string[] | { packages?: string[] } }
  const globs = Array.isArray(pkg.workspaces) ? pkg.workspaces : pkg.workspaces?.packages ?? []
  return globs.flatMap((glob) => {
    if (!glob.endsWith("/*")) return [relative(root, join(root, dir, glob))]
    const parent = join(root, dir, glob.slice(0, -2))
    if (!existsSync(parent)) return []
    return readdirSync(parent)
      .filter((name) => existsSync(join(parent, name, "package.json")) && statSync(join(parent, name)).isDirectory())
      .map((name) => relative(root, join(parent, name)))
  })
}

/** The folders `bun install` runs in, for each step of a job (a `cd X && bun install`, or the step's or job's working-directory). */
function installDirs(job: any, step: any): string[] {
  const run = typeof step.run === "string" ? step.run : ""
  if (!run.includes("bun install")) return []
  const dirs = [...run.matchAll(/cd\s+([\w./-]+)\s*&&\s*bun install/g)].map((m) => m[1]!)
  if (dirs.length) return dirs
  const cwd = step["working-directory"] ?? job.defaults?.run?.["working-directory"] ?? "."
  return [cwd === "${{ github.workspace }}" ? "." : cwd]
}

const covered = (paths: string[], dir: string) => paths.some((p) => dir === p || dir.startsWith(`${p}/`))

describe("backend.yml sparse checkouts", () => {
  const jobs = Object.entries(workflow.jobs as Record<string, any>)
  const sparse = jobs.flatMap(([name, job]) => {
    const checkout = (job.steps ?? []).find((s: any) => String(s.uses ?? "").startsWith("actions/checkout@"))
    const w = checkout?.with ?? {}
    if (typeof w["sparse-checkout"] !== "string" || w["sparse-checkout-cone-mode"] === false) return []
    const paths = w["sparse-checkout"].split("\n").map((l: string) => l.trim()).filter(Boolean)
    return [{ name, job, paths }]
  })

  it("finds the cone-mode jobs (journey-production among them)", () => {
    expect(sparse.map((s) => s.name)).toContain("journey-production")
  })

  for (const { name, job, paths } of sparse) {
    it(`${name}: every folder it runs bun install in, and its workspaces, are checked out`, () => {
      const missing: string[] = []
      for (const step of job.steps ?? []) {
        for (const dir of installDirs(job, step)) {
          if (!covered(paths, dir)) missing.push(`${step.name ?? "a step"}: ${dir}`)
          for (const ws of workspaceDirs(dir)) if (!covered(paths, ws)) missing.push(`${step.name ?? "a step"}: ${dir} needs ${ws}`)
        }
      }
      expect(missing).toEqual([])
    })
  }
})

/**
 * journey-production runs every Cloud journey on the model stub (Leo, 2026-11-30: "id rather we just remove all the
 * true calls to models"). Its real-model leg was the job's only red on feat-cmux-next (run 47198097944, 2026-12-03):
 * the one login slot spent (HTTP 429), the team-mode fallback found no inference gateway online, and the reply read
 * "No cmux inference gateway is online for this team" after a good promote. The after-promote stub step continues on
 * error for the rollback step, so a verdict step carries its red into the job.
 */
describe("journey-production's journeys", () => {
  const steps = () => workflow.jobs["journey-production"].steps as any[]
  const journeys = () => steps().filter((s) => String(s.run ?? "").includes("cloud-journey-ci.sh"))

  it("every journey runs on the model stub with no Claude login or model secret", () => {
    expect(journeys().map((s) => s.name)).toEqual(["Cloud journey after the promote (model stub)", "Cloud journey (prod)"])
    for (const step of journeys()) {
      const env = (step.env ?? {}) as Record<string, string>
      expect(env.JOURNEY_MODEL).toBe("stub")
      expect(Object.keys(env).filter((k) => /OAUTH|CODEX_AUTH|ANTHROPIC|OPENAI/.test(k))).toEqual([])
      expect(Object.values(env).filter((v) => /secrets\.(\w*OAUTH\w*|CODEX_AUTH\w*|ANTHROPIC\w*|OPENAI\w*)/.test(String(v)))).toEqual([])
    }
  })

  it("journeys a deploy once: the prod step only when the after-promote one did not run, whose red fails the job", () => {
    const stub = steps().find((s) => s.id === "stub")
    expect(stub["continue-on-error"]).toBe(true)
    expect(steps().find((s) => s.name === "Cloud journey (prod)").if).toBe("always() && steps.stub.outcome == 'skipped'")
    const verdict = steps().find((s) => s.name === "Cloud journey after the promote (verdict)")
    expect(verdict.if).toBe("always() && steps.stub.outcome == 'failure'")
    expect(verdict.run).toContain("exit 1")
  })
})

/**
 * The hourly production journey (cloud-journey-prod.yml) runs only on the model stub on the claimed machine (#70065;
 * Leo, 2026-11-30: "id rather we just remove all the true calls to models"): no row calls a real model, so its journey
 * step takes no Claude login and no model secret at all. A real-model row coming back would need the journey's own
 * login first (CMUX_JOURNEY_CLAUDE_CODE_OAUTH_TOKEN): the shared one ran out of quota (run 44649399953).
 */
describe("cloud-journey-prod's Claude login", () => {
  const prod = Bun.YAML.parse(readFileSync(join(root, ".github/workflows/cloud-journey-prod.yml"), "utf8")) as any

  it("every row runs on the model stub", () => {
    const rows = prod.jobs.journey.strategy.matrix.include as any[]
    expect(rows.length).toBeGreaterThan(0)
    expect(rows.filter((r) => r.model !== "stub")).toEqual([])
  })

  it("the journey step passes no Claude login or model secret", () => {
    const step = (prod.jobs.journey.steps as any[]).find((s) => s.id === "journey")
    const env = (step.env ?? {}) as Record<string, string>
    expect(Object.keys(env).filter((k) => /OAUTH|CODEX_AUTH|ANTHROPIC|OPENAI/.test(k))).toEqual([])
    expect(Object.values(env).filter((v) => /secrets\.(\w*OAUTH\w*|CODEX_AUTH\w*|ANTHROPIC\w*|OPENAI\w*)/.test(String(v)))).toEqual([])
  })
})
