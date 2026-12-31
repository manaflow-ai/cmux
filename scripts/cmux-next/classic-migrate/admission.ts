// NEXT admission preflight: would cmux-platform's CloudDO accept this classic VM's copy?
//
// The migration route waives the machine counts (domain/ClassicMigration.ts "Admission") but keeps two checks:
// the plan must allow Cloud machines (`cloud.plan.required`) and must offer the asked size (`cloud.size.locked`).
// A copy that fails either is refused by the platform after the plan said `copy`, so the operator learns about it
// one VM at a time in production. This module answers the same question before anything is sent: census counts
// every refusal class over all of classic, and batch refuses to send a copy the platform would refuse.
//
// Pinned copy of cmux-platform `src/server/cloud/domain/Plan.ts` (origin/main 399c50288, 2026-12-17):
// cloudPlanId, PAID_PLAN_LIMITS sizes, COMPANY_EMAIL_DOMAINS, DEFAULT_SIZE / DEFAULT_MEMORY_MB, and the size check.
// The platform is a private repository, so the values are copied, not imported; admission-census-batch.test.ts pins each row
// and fails when someone edits one here without the platform.

import type { MachineSize } from "./clients.ts"

type Json = string | number | boolean | null | Json[] | { [k: string]: Json }
type Meta = { [k: string]: Json } | null | undefined

const GiB = 1024

export interface SizeLimits {
  readonly memory_options_mb: ReadonlyArray<number>
  readonly locked_memory_options_mb: ReadonlyArray<number>
  readonly max_cpu: number
  readonly max_disk_mb: number
}

const PRO: SizeLimits = { memory_options_mb: [4 * GiB, 8 * GiB, 16 * GiB], locked_memory_options_mb: [], max_cpu: 8, max_disk_mb: 128 * GiB }
const MAX: SizeLimits = {
  memory_options_mb: [4 * GiB, 8 * GiB, 16 * GiB, 32 * GiB, 64 * GiB],
  locked_memory_options_mb: [],
  max_cpu: 32,
  max_disk_mb: 256 * GiB,
}

/** Plan.ts PAID_PLAN_LIMITS (sizes only) and COMPANY_PLAN_LIMITS. */
export const NEXT_SIZE_LIMITS: Readonly<Record<string, SizeLimits>> = {
  go: PRO,
  pro: PRO,
  founders: PRO,
  team: PRO,
  max: MAX,
  next_plus: { memory_options_mb: [4 * GiB, 8 * GiB, 16 * GiB], locked_memory_options_mb: [32 * GiB, 64 * GiB], max_cpu: 4, max_disk_mb: 64 * GiB },
  next_pro: { memory_options_mb: [4 * GiB, 8 * GiB, 16 * GiB, 32 * GiB], locked_memory_options_mb: [64 * GiB], max_cpu: 8, max_disk_mb: 128 * GiB },
  next_max: MAX,
  company: PRO,
  company_max: MAX,
}

/** Plan.ts DEFAULT_SIZE and DEFAULT_MEMORY_MB: what the platform picks for an axis the request leaves out. */
export const DEFAULT_MACHINE = { cpu: 2, memory_mb: 4096, disk_mb: 16384 } as const

export const COMPANY_EMAIL_DOMAINS: ReadonlySet<string> = new Set(["cmux.com", "manaflow.ai", "manaflow.com"])

const KEEPS_MAX: ReadonlySet<string | null> = new Set([null, "pro", "team", "founders", "max"])

/** Plan.ts cloudPlanId: the operator's cmuxVmPlan wins over the paid cmuxPlan, except that it never hides a paid Max. */
export const cloudPlanId = (plan: string | null, vmPlan: string | null): string | null => {
  if (plan === "max" && KEEPS_MAX.has(vmPlan)) return "max"
  const value = vmPlan ?? plan
  if (value === null) return null
  const id = value.trim().toLowerCase()
  return id || "free"
}

/** A metadata value as classic writes it: a string, or {plan: string}. Anything else is null (no plan). */
const metaPlan = (meta: Meta, key: string): string | null => {
  const v = meta?.[key]
  if (typeof v === "string") return v
  if (v !== null && typeof v === "object" && !Array.isArray(v) && typeof v["plan"] === "string") return v["plan"]
  return null
}

const RANK: Readonly<Record<string, number>> = {
  go: 1,
  next_plus: 1,
  pro: 2,
  founders: 2,
  team: 2,
  company: 2,
  next_pro: 3,
  max: 4,
  company_max: 4,
  next_max: 4,
}

export type NextPlanAnswer =
  | { readonly kind: "plan"; readonly key: string; readonly source: string }
  | { readonly kind: "none"; readonly why: string }

/**
 * The entitlement key NEXT production would use for a copy made for this record (sign-in service metadata of the
 * owner: the creator for a personal VM, the Stack team for a shared one), with the creator's company grant.
 * Staging and development add a stub plan for every team, so this is the production answer on purpose.
 */
export const nextPlanFor = (meta: Meta, creatorEmailDomain: string | null): NextPlanAnswer => {
  const classic = cloudPlanId(metaPlan(meta, "cmuxPlan"), metaPlan(meta, "cmuxVmPlan"))
  const next = metaPlan(meta, "cmuxNextPlan")
  const nextKey = next !== null && Object.hasOwn(NEXT_SIZE_LIMITS, next) ? next : null
  const company = creatorEmailDomain !== null && COMPANY_EMAIL_DOMAINS.has(creatorEmailDomain.toLowerCase())
  const candidates: { key: string; source: string }[] = []
  if (classic !== null && Object.hasOwn(NEXT_SIZE_LIMITS, classic)) candidates.push({ key: classic, source: "classic cmuxPlan/cmuxVmPlan" })
  if (nextKey) candidates.push({ key: nextKey, source: "cmuxNextPlan" })
  if (company) candidates.push({ key: classic === "max" ? "company_max" : "company", source: "company email domain" })
  // An explicit restriction (cmuxVmPlan "free", blank, unknown) with no other grant gives no machines.
  if (candidates.length === 0)
    return { kind: "none", why: classic === null ? "no paid plan (cloud.plan.required)" : `plan "${classic}" grants no Cloud machines (cloud.plan.required)` }
  const best = candidates.reduce((a, b) => ((RANK[b.key] ?? 0) > (RANK[a.key] ?? 0) ? b : a))
  return { kind: "plan", ...best }
}

/** The size the platform will be asked to create (the request's axes, else its defaults). */
export const effectiveSize = (size: MachineSize) => ({
  cpu: size.cpu ?? DEFAULT_MACHINE.cpu,
  memory_mb: size.memory_mb ?? DEFAULT_MACHINE.memory_mb,
  disk_mb: size.disk_mb ?? DEFAULT_MACHINE.disk_mb,
})

export type Admission =
  | { readonly ok: true; readonly plan: string }
  | { readonly ok: false; readonly code: "cloud.plan.required" | "cloud.size.locked"; readonly why: string }

/** Whether NEXT would admit a copy of this size under this plan answer. */
export const admit = (plan: NextPlanAnswer, size: MachineSize): Admission => {
  if (plan.kind === "none") return { ok: false, code: "cloud.plan.required", why: plan.why }
  const limits = NEXT_SIZE_LIMITS[plan.key]!
  const s = effectiveSize(size)
  const problems: string[] = []
  if (!limits.memory_options_mb.includes(s.memory_mb) || limits.locked_memory_options_mb.includes(s.memory_mb))
    problems.push(`memory ${s.memory_mb} MiB not offered on ${plan.key} (offers ${limits.memory_options_mb.join("/")})`)
  if (s.cpu > limits.max_cpu) problems.push(`cpu ${s.cpu} over ${plan.key}'s ${limits.max_cpu}`)
  if (s.disk_mb > limits.max_disk_mb) problems.push(`disk ${s.disk_mb} MiB over ${plan.key}'s ${limits.max_disk_mb}`)
  return problems.length === 0 ? { ok: true, plan: plan.key } : { ok: false, code: "cloud.size.locked", why: problems.join("; ") }
}

/** The email's domain, lower case, or null. Callers keep only this, never the address. */
export const emailDomain = (email: string | null | undefined): string | null => {
  if (typeof email !== "string") return null
  const at = email.lastIndexOf("@")
  return at > 0 && at < email.length - 1 ? email.slice(at + 1).trim().toLowerCase() : null
}
