// batch: migrate many classic subjects, one ledger each, with NEXT's admission checked before anything is sent.
//
// Safety, in order:
// 1. Dry run by default. Nothing is sent unless `execute` is true (the CLI's --execute).
// 2. Test accounts only by default. Every user of a subject must match `testEmail` (a RegExp the operator passes;
//    the CLI requires --test-tag when --execute is set, and refuses any subject with one non-matching user). A
//    real-customer run needs `allowRealCustomers`, which the CLI takes only with --allow-real-customers and an
//    approval reference; this file never defaults it on.
// 3. Admission preflight: a copy NEXT would refuse (admission.ts: plan required, size locked) is not sent. It is
//    reported `refused` with the reason, and the subject's other copies still go.
// 4. Each subject keeps its own append-only ledger (ledger.ts) under `ledgerDir`, so a killed batch resumes where it
//    stopped: `apply` skips done VMs and re-sends only an unfinished one (apply.ts).
// 5. `maxFailures`: the batch stops starting new subjects after this many failed subjects.

import { mkdirSync } from "node:fs"
import { join } from "node:path"
import { admit, emailDomain, nextPlanFor, type Admission } from "./admission.ts"
import { apply, type Deps } from "./apply.ts"
import { Ledger } from "./ledger.ts"
import { buildPlan, copiesOf, type Plan } from "./plan.ts"
import type { ClassicSource, Subject, SubjectRows } from "./source.ts"

/**
 * The sign-in service record's plan metadata, read live (a GET, never a write). NEXT admits a copy under the live
 * record, while classic's hexclave mirror can lag it (it follows the sign-in service by webhook): the e2e run found a
 * Pro owner whose mirror row still had no plan. When given, its answer wins, even null; absent, the mirror is used.
 */
export type LiveMeta = (kind: "user" | "team", id: string) => Promise<Record<string, unknown> | null>

export interface BatchOptions {
  liveMeta?: LiveMeta
  stackProjectId: string
  ledgerDir: string
  execute: boolean
  testEmail: RegExp | null
  allowRealCustomers: boolean
  maxFailures: number
}

export interface SubjectReport {
  subject: Subject
  migration_id: string
  next_team_id: string
  copies: number
  admitted: string[]
  refused: { classic_vm_id: string; code: string; why: string }[]
  needs_decision: number
  guard: "test-account" | "real-customer-allowed" | "refused-not-test-account"
  outcome: "dry-run" | "applied" | "partial" | "failed" | "guard-refused" | "nothing-to-copy" | "not-started"
  sent: number
  failed: { classic_vm_id: string; error: string }[]
  /** Copies apply skipped (rolled back in this attempt, or an unfinished ledger from the earlier CLI): not copied. */
  skipped: { classic_vm_id: string; why: string }[]
}

export interface BatchReport {
  execute: boolean
  subjects: SubjectReport[]
  totals: Record<string, number>
  stopped_early: boolean
}

/** The only email shape --execute accepts without an approval: the e2e harness's own accounts for one tag. */
export const TEST_TAG = /^migration-test-[a-z0-9-]{1,40}$/
export const testEmailFor = (tag: string): RegExp => {
  if (!TEST_TAG.test(tag)) throw new Error(`test tag ${JSON.stringify(tag)}: want migration-test-[a-z0-9-]{1,40}`)
  return new RegExp(`^cmux-staging-smoke\\+${tag}-[a-z0-9-]+@manaflow\\.dev$`)
}

/** Every user email of the subject matches the test pattern (and there is at least one). */
export const isTestSubject = (rows: SubjectRows, testEmail: RegExp | null): boolean =>
  testEmail !== null && rows.users.length > 0 && rows.users.every((u) => u.primary_email !== null && testEmail.test(u.primary_email))

/**
 * Admission of each copy in `plan`, from the subject's own rows: a personal copy under its creator's record, a
 * shared copy under the Stack team's record (cmux-platform Entitlements: a shared team names no person's plan).
 */
export const admissionsOf = async (plan: Plan, rows: SubjectRows, liveMeta?: LiveMeta): Promise<Map<string, Admission>> => {
  const out = new Map<string, Admission>()
  const live = new Map<string, Awaited<ReturnType<LiveMeta>>>()
  const read = async (kind: "user" | "team", id: string, mirror: unknown) => {
    if (!liveMeta) return mirror as never
    const k = `${kind}:${id}`
    if (!live.has(k)) live.set(k, await liveMeta(kind, id))
    // The live answer wins even when it is null (no record, or no metadata): a stale mirror never admits a copy.
    return live.get(k) as never
  }
  for (const c of copiesOf(plan)) {
    const vm = rows.cloud_vms.find((v) => v.id === c.classic_vm_id)
    const creator = rows.users.find((u) => u.id === vm?.user_id) ?? null
    const domain = emailDomain(creator?.primary_email ?? null)
    const meta =
      plan.subject.kind === "team"
        ? await read("team", plan.subject.id, rows.teams.find((t) => t.id === plan.subject.id)?.client_read_only_metadata ?? null)
        : await read("user", vm?.user_id ?? plan.subject.id, creator?.client_read_only_metadata ?? null)
    out.set(c.classic_vm_id, admit(nextPlanFor(meta, domain), c.size))
  }
  return out
}

/** The plan with only the admitted copies left as `copy` (refused ones become not-migrated with the reason). */
export const admittedPlan = (plan: Plan, admissions: Map<string, Admission>): Plan => {
  const entries = plan.entries.map((e) => {
    const a = e.copy ? admissions.get(e.copy.classic_vm_id) : undefined
    if (!e.copy || !a || a.ok) return e
    const { copy: _copy, ...rest } = e
    return { ...rest, action: "not-migrated" as const, reason: `NEXT would refuse: ${a.code} (${a.why})` }
  })
  const counts = { ...plan.counts }
  const refused = entries.filter((e, i) => plan.entries[i]!.action === "copy" && e.action !== "copy").length
  counts.copy -= refused
  counts["not-migrated"] += refused
  return { ...plan, entries, counts }
}

export const runBatch = async (
  subjects: Subject[],
  source: ClassicSource,
  clients: Deps,
  opts: BatchOptions,
): Promise<BatchReport> => {
  const reports: SubjectReport[] = []
  let failures = 0
  let stopped = false
  if (opts.execute) mkdirSync(opts.ledgerDir, { recursive: true })
  for (const subject of subjects) {
    if (failures >= opts.maxFailures) {
      stopped = true
      reports.push(blank(subject, "not-started"))
      continue
    }
    let report: SubjectReport
    try {
      report = await oneSubject(subject, source, clients, opts)
    } catch (e) {
      report = { ...blank(subject, "failed"), failed: [{ classic_vm_id: "(subject)", error: e instanceof Error ? e.message : String(e) }] }
    }
    if (report.outcome === "failed" || report.outcome === "partial") failures++
    reports.push(report)
  }
  const totals: Record<string, number> = {}
  for (const r of reports) {
    totals[`subjects:${r.outcome}`] = (totals[`subjects:${r.outcome}`] ?? 0) + 1
    totals["copies"] = (totals["copies"] ?? 0) + r.copies
    totals["admitted"] = (totals["admitted"] ?? 0) + r.admitted.length
    totals["refused"] = (totals["refused"] ?? 0) + r.refused.length
    totals["sent"] = (totals["sent"] ?? 0) + r.sent
  }
  return { execute: opts.execute, subjects: reports, totals, stopped_early: stopped }
}

const blank = (subject: Subject, outcome: SubjectReport["outcome"]): SubjectReport => ({
  subject,
  migration_id: "",
  next_team_id: "",
  copies: 0,
  admitted: [],
  refused: [],
  needs_decision: 0,
  guard: "refused-not-test-account",
  outcome,
  sent: 0,
  failed: [],
  skipped: [],
})

const oneSubject = async (subject: Subject, source: ClassicSource, clients: Deps, opts: BatchOptions): Promise<SubjectReport> => {
  const rows = await source.read(subject)
  const plan = buildPlan(rows, opts.stackProjectId, source.label)
  const admissions = await admissionsOf(plan, rows, opts.liveMeta)
  const admitted = [...admissions].filter(([, a]) => a.ok).map(([id]) => id)
  const refused = [...admissions].flatMap(([id, a]) => (a.ok ? [] : [{ classic_vm_id: id, code: a.code, why: a.why }]))
  const test = isTestSubject(rows, opts.testEmail)
  const guard: SubjectReport["guard"] = test ? "test-account" : opts.allowRealCustomers ? "real-customer-allowed" : "refused-not-test-account"
  const base: SubjectReport = {
    subject,
    migration_id: plan.migration_id,
    next_team_id: plan.subject.next_team_id,
    copies: copiesOf(plan).length,
    admitted,
    refused,
    needs_decision: plan.counts["needs-decision"],
    guard,
    outcome: "dry-run",
    sent: 0,
    failed: [],
    skipped: [],
  }
  if (!opts.execute) return base
  if (guard === "refused-not-test-account") return { ...base, outcome: "guard-refused" }
  if (admitted.length === 0) return { ...base, outcome: "nothing-to-copy" }
  const ledger = new Ledger(join(opts.ledgerDir, `${plan.migration_id}.jsonl`))
  const r = await apply(admittedPlan(plan, admissions), ledger, clients, { dryRun: false, fresh: false })
  // A skipped copy was not copied (rolled back in this attempt, or an earlier CLI's unfinished ledger): never "applied".
  const outcome = r.failed.length > 0 ? "failed" : r.skipped.length > 0 ? "partial" : "applied"
  return { ...base, outcome, sent: r.sent, failed: r.failed, skipped: r.skipped }
}
