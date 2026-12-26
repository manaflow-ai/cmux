#!/usr/bin/env bun
/**
 * Whether production goes back to the version it served before a deploy, from the Cloud journeys before and after it
 * (cmux-vm.yml: journey-production, journey-compare-production). Nothing rolls back on it.
 *
 *   journey-rollback.ts record --dir RUNNER_TEMP/cloud-journey [--commit SHA]
 *       one line of JSON for a job output: each run's steps by name and result, never their details
 *   journey-rollback.ts before --commit SHA < proofs/production-steps.json
 *       the newest journey recorded on that version (cloud-journey-proof-record.sh), as record printed it, with its time
 *   journey-rollback.ts decide [--measure]
 *       reads BASELINE, AFTER, REPLACED_COMMIT, PREVIOUS_VERSION, DEPLOYED_COMMIT, SERVING_COMMIT, MIGRATIONS and
 *       CONFIG from the environment, says why, and writes action=rollback|report to GITHUB_OUTPUT;
 *       with --measure it only says what it would have done: action is always report
 *   journey-rollback.ts config OLD.jsonc NEW.jsonc...
 *       one line per part of the production Worker's wrangler configuration that differs from OLD in any NEW
 *
 * It decides only.
 */
import { appendFileSync, existsSync, readFileSync, readdirSync } from "node:fs"
import { join } from "node:path"
import { capacityOnly, type Step } from "./cloud-journey.ts"
import { stripJsonc } from "./release/worker-release.ts"

/** A step's result in one run. `capacity`: red because the platform had no room, which no version causes. */
export type Result = "pass" | "fail" | "skip" | "capacity"
/** A team's runs of the journey in order: the first, and the second when the first one failed. */
export type Runs = Record<string, Result>[]
export type Journeys = { commit: string; teams: Record<string, Runs>; at?: string }

const SHA = /^[0-9a-f]{40}$/
const VERSION = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/

/**
 * Steps about a machine that pauses, sleeps or wakes. They go red in production with no deploy at all ("the machine
 * did not stay paused"), so a green one before the deploy proves nothing about a red one after it.
 */
export const NEVER_ROLLS_BACK = /pause|resume|wake|asleep|idle/i

const worst: Result[] = ["skip", "pass", "capacity", "fail"]

/**
 * One run's steps, up to and with the first red one about a pause or a wake: a machine that slept or did not come back
 * can turn every later step red, whatever its name. A name recorded twice counts as its worst result.
 */
export function results(steps: Step[]): Record<string, Result> {
  const out: Record<string, Result> = {}
  for (const s of steps) {
    const now: Result = s.status === "fail" ? (capacityOnly([s]) ? "capacity" : "fail") : s.status === "pass" ? "pass" : "skip"
    const before = out[s.step]
    out[s.step] = before && worst.indexOf(before) > worst.indexOf(now) ? before : now
    if (s.status === "fail" && NEVER_ROLLS_BACK.test(s.step)) break
  }
  return out
}

/** The runs under cloud-journey-ci.sh's output folder: LABEL.first is the failed first run, LABEL the last one. */
export function record(dir: string, commit: string): Journeys {
  const teams: Record<string, Runs> = {}
  for (const label of ["test-team", "product-team"]) {
    const runs: Runs = []
    for (const name of [`${label}.first`, label]) {
      const file = join(dir, name, "journey.json")
      if (!existsSync(file)) continue
      try {
        const steps = JSON.parse(readFileSync(file, "utf8")).steps
        if (Array.isArray(steps) && steps.length) runs.push(results(steps))
      } catch {} // an unread run is no run: it can only keep a rollback from happening
    }
    if (runs.length) teams[label] = runs
  }
  return { commit: SHA.test(commit) ? commit : "", teams }
}

/** The newest recorded journey on `commit`, or null: every deploy's journey is recorded with the version it ran on. */
export function before(recorded: unknown, commit: string): Journeys | null {
  if (!SHA.test(commit) || !Array.isArray(recorded)) return null
  const on = recorded.filter((r) => r?.commit === commit && typeof r.at === "string" && r.teams && typeof r.teams === "object")
  return on.sort((a, b) => (a.at < b.at ? -1 : 1)).at(-1) ?? null
}

/** How old the journey before is, for the one line a person reads; "" when its time is unknown. */
export function age(at: string | undefined, now: number): string {
  const ms = now - Date.parse(at ?? "")
  return Number.isFinite(ms) && ms >= 0 ? ` (the journey before is ${Math.round(ms / 60_000)} min old)` : ""
}

/** Steps green in every run before the deploy and red in both runs after it. */
export function brokenByDeploy(before: Journeys, after: Journeys): { broken: string[]; ignored: string[] } {
  const broken: string[] = []
  const ignored: string[] = []
  for (const [team, runs] of Object.entries(after.teams)) {
    const baseline = before.teams[team]
    if (!baseline?.length || runs.length < 2) continue
    for (const step of Object.keys(runs[0]!)) {
      if (!runs.every((r) => r[step] === "fail") || !baseline.every((r) => r[step] === "pass")) continue
      ;(NEVER_ROLLS_BACK.test(step) ? ignored : broken).push(`${team}: ${step}`)
    }
  }
  return { broken, ignored }
}

/**
 * The parts of env.production that differ between two wrangler configurations, by key. A rollback cannot undo a Durable
 * Object migration, and brings back bindings whose resource may be gone. Every key counts, so a new kind of binding
 * does too, except `vars`: they belong to the version and come back with it (an image roll changes only them).
 */
export function configChanges(older: string, newer: string): string[] {
  const production = (text: string): Record<string, unknown> => {
    const doc = JSON.parse(stripJsonc(text))
    if (!doc?.env?.production) throw new Error("no env.production")
    return { migrations: doc.migrations, ...doc.env.production }
  }
  const [a, b] = [production(older), production(newer)]
  const keys = [...new Set([...Object.keys(a), ...Object.keys(b)])].filter((key) => key !== "vars").sort()
  return keys.filter((key) => !Bun.deepEquals(a[key], b[key]))
}

export type Facts = {
  before: Journeys | null
  after: Journeys | null
  /** The commit production served when the deploy replaced it, and the Worker version it was. */
  replacedCommit: string
  previousVersion: string
  deployedCommit: string
  servingCommit: string
  /** Migration files that differ between the replaced commit and the branch's tip; null when that could not be read. */
  migrations: string[] | null
  /** Parts of the Worker's configuration that differ (configChanges), read over the same range; null when unread. */
  config: string[] | null
}
export type Decision = { action: "rollback" | "report"; reason: string }

const short = (sha: string) => sha.slice(0, 10) || "unknown"

/** Rolls back only when every fact is known and says so; anything unread is a report. */
export function decide(f: Facts): Decision {
  const report = (reason: string): Decision => ({ action: "report", reason })
  if (!f.before || !Object.keys(f.before.teams).length) {
    return report("no rollback: the journey before the deploy did not run, so nothing shows what was green before it")
  }
  if (!f.after || !Object.keys(f.after.teams).length) return report("no rollback: the journey after the deploy left no steps to compare")
  const { broken, ignored } = brokenByDeploy(f.before, f.after)
  if (!broken.length) {
    const also = ignored.length ? `; never a reason for a rollback, nor is any step after it: ${ignored.join(", ")}` : ""
    return report(`no rollback: no step was green before the deploy and red in both runs after it${also}`)
  }
  const what = `green before the deploy, red twice after it: ${broken.join(", ")}`
  if (!SHA.test(f.before.commit) || !SHA.test(f.replacedCommit) || f.before.commit !== f.replacedCommit) {
    return report(`no rollback: the journey before ran on ${short(f.before.commit)}, but the deploy replaced ${short(f.replacedCommit)}. ${what}`)
  }
  if (f.migrations === null) return report(`no rollback: whether a database migration came with it could not be read. ${what}`)
  if (f.migrations.length) {
    return report(`no rollback: a database migration lies between (${f.migrations.join(", ")}); the older version may not fit the database. Fix forward. ${what}`)
  }
  if (f.config === null) return report(`no rollback: whether the Worker's configuration changed with it could not be read. ${what}`)
  if (f.config.length) {
    return report(`no rollback: the Worker's configuration differs (${f.config.join(", ")}); a Durable Object migration cannot be undone and an older binding may point nowhere. Fix forward. ${what}`)
  }
  if (!SHA.test(f.deployedCommit) || f.servingCommit !== f.deployedCommit) {
    return report(`no rollback: production serves ${short(f.servingCommit)}, no longer this deploy (${short(f.deployedCommit)}). ${what}`)
  }
  if (!VERSION.test(f.previousVersion)) return report(`no rollback: the version before this deploy is not recorded. ${what}`)
  return { action: "rollback", reason: `rolling back to ${short(f.replacedCommit)} (${f.previousVersion}). ${what}` }
}

const parse = (text: string | undefined): Journeys | null => {
  try {
    const j = JSON.parse(text || "null")
    return j && typeof j.commit === "string" && j.teams && typeof j.teams === "object" ? j : null
  } catch {
    return null
  }
}

export function main(argv: string[], env: Record<string, string | undefined> = process.env, now = Date.now()): number {
  const value = (flag: string) => (argv.includes(flag) ? argv[argv.indexOf(flag) + 1] ?? "" : "")
  if (argv[0] === "record") {
    const dir = value("--dir")
    console.log(JSON.stringify(record(dir, value("--commit"))))
    if (!existsSync(dir) || !readdirSync(dir).length) console.error(`journey-rollback: no journey under ${dir}`)
    return 0
  }
  if (argv[0] === "before") {
    let recorded: unknown = null
    try { recorded = JSON.parse(readFileSync(0, "utf8")) } catch {} // unread is no journey
    const found = before(recorded, value("--commit"))
    if (found) console.log(JSON.stringify(found))
    return 0
  }
  if (argv[0] === "decide") {
    const lines = (text: string | undefined) => (text === undefined || text === "unread" ? null : text.split("\n").filter(Boolean))
    const baseline = parse(env.BASELINE)
    const decision = decide({
      before: baseline, after: parse(env.AFTER), replacedCommit: env.REPLACED_COMMIT ?? "", previousVersion: env.PREVIOUS_VERSION ?? "",
      deployedCommit: env.DEPLOYED_COMMIT ?? "", servingCommit: env.SERVING_COMMIT ?? "",
      migrations: lines(env.MIGRATIONS), config: lines(env.CONFIG),
    })
    const measure = argv.includes("--measure")
    const said = measure ? `measured only, nothing is rolled back: ${decision.action === "rollback" ? `would be ${decision.reason}` : decision.reason}` : decision.reason
    const level = decision.action === "rollback" || decision.reason.includes("red twice") ? (measure ? "warning" : "error") : "notice"
    console.log(`::${level} title=Production journey rollback::${(said + age(baseline?.at, now)).replace(/%/g, "%25").replace(/\r?\n/g, " ")}`)
    if (env.GITHUB_OUTPUT) appendFileSync(env.GITHUB_OUTPUT, `action=${measure ? "report" : decision.action}\n`)
    return 0
  }
  if (argv[0] === "config" && argv.length > 2) {
    const [older, ...newer] = argv.slice(1).map((file) => readFileSync(file, "utf8"))
    for (const key of new Set(newer.flatMap((text) => configChanges(older!, text)))) console.log(key)
    return 0
  }
  console.error("journey-rollback.ts record --dir DIR [--commit SHA] | before --commit SHA | decide | config OLD NEW...")
  return 2
}

if (import.meta.main) process.exit(main(process.argv.slice(2)))
