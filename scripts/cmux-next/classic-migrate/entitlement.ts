import type { ClassicAppleSubscription, ClassicStripeSubscription, SubjectRows } from "./source.ts"

// Billing and entitlement of one classic subject, as NEXT will read it. Pure: classic rows in, one audit out.
//
// The migration writes no billing state. A classic subscription stays the one billing record (the payment
// provider keeps charging it exactly as before), classic keeps mirroring its plan into the sign-in record
// (cmuxPlan, cmuxVmPlan, cmuxNextPlan), and NEXT reads that record. So "the plan carried over" and "nobody is
// charged twice" are both checks, not writes: this module says what NEXT must answer for a subject, and
// lists every state in which a customer would lose a paid plan or pay twice.

type Meta = SubjectRows["users"][number]["client_read_only_metadata"]

/** Plan ids NEXT has limits for (cmux-platform src/server/cloud/domain/Plan.ts PAID_PLAN_LIMITS). */
export const CLASSIC_PLAN_IDS = ["go", "pro", "founders", "team", "max"] as const
export const NEXT_PLAN_IDS = ["next_plus", "next_pro", "next_max"] as const
export const NEXT_INTRO_PLAN_IDS = ["next_taste", "next_intro"] as const
const PAID = new Set<string>([...CLASSIC_PLAN_IDS, ...NEXT_PLAN_IDS, ...NEXT_INTRO_PLAN_IDS])

const isNextSubscription = (p: string | null): boolean =>
  p !== null && ([...NEXT_PLAN_IDS, ...NEXT_INTRO_PLAN_IDS] as string[]).includes(p)
const isNextIntro = (p: string | null): boolean => p !== null && (NEXT_INTRO_PLAN_IDS as readonly string[]).includes(p)

// Copies of the platform's rules (Plan.ts KEEPS_MAX, MAX_RANK, SUBSCRIPTION_RANK, subscriptionPlan, cloudPlanId).
// entitlement.test.ts holds the vectors; the live proof compares the result with what NEXT answers.
const KEEPS_MAX: ReadonlySet<string | null> = new Set([
  null,
  "pro",
  "team",
  "founders",
  "max",
  "next_pro",
  "next_plus",
  ...NEXT_INTRO_PLAN_IDS,
])
const MAX_RANK: ReadonlySet<string | null> = new Set(["max", "next_max"])
const RANK: Readonly<Record<string, number>> = {
  next_taste: 1,
  next_intro: 2,
  go: 3,
  next_plus: 3,
  pro: 4,
  founders: 4,
  team: 4,
  next_pro: 4,
  max: 5,
  next_max: 5,
}
const rank = (plan: string | null) => (plan === null ? 0 : (RANK[plan.trim().toLowerCase()] ?? 0))

export const subscriptionPlan = (plan: string | null, nextPlan: string | null): string | null => {
  const next = nextPlan === null ? null : nextPlan.trim().toLowerCase()
  if (!isNextSubscription(next)) return plan
  return plan === null || rank(next) >= rank(plan) ? next : plan
}

export const cloudPlanId = (plan: string | null, vmPlan: string | null): string | null => {
  if (plan === "max" && KEEPS_MAX.has(vmPlan)) return "max"
  if (plan === "next_max" && KEEPS_MAX.has(vmPlan) && !MAX_RANK.has(vmPlan)) return "next_max"
  if ((vmPlan === "next_plus" || isNextIntro(vmPlan)) && plan !== null && rank(plan) > rank(vmPlan))
    return plan.trim().toLowerCase()
  const value = vmPlan ?? plan
  if (value === null) return null
  return value.trim().toLowerCase() || "free"
}

export interface PlanMirror {
  cmuxPlan: string | null
  cmuxVmPlan: string | null
  cmuxNextPlan: string | null
}

/** A metadata value as a plan string: a string, or `{plan: string}`; anything else is null (not set). */
const metaPlan = (meta: Meta, key: string): string | null => {
  const v = meta?.[key]
  if (typeof v === "string") return v
  if (v !== null && typeof v === "object" && !Array.isArray(v) && typeof v["plan"] === "string") return v["plan"]
  return null
}

export const planMirrorOf = (meta: Meta): PlanMirror => ({
  cmuxPlan: metaPlan(meta, "cmuxPlan"),
  cmuxVmPlan: metaPlan(meta, "cmuxVmPlan"),
  cmuxNextPlan: metaPlan(meta, "cmuxNextPlan"),
})

/**
 * The paid plan id NEXT answers for a sign-in record, or null (no paid plan). `billingPlansCount` is the
 * platform's CLOUD_PLAN_ENTITLEMENTS: off, only the operator grant (cmuxVmPlan) counts.
 */
export const expectedNextPlan = (m: PlanMirror, billingPlansCount: boolean): string | null => {
  const id = billingPlansCount
    ? cloudPlanId(subscriptionPlan(m.cmuxPlan, m.cmuxNextPlan), m.cmuxVmPlan)
    : cloudPlanId(null, m.cmuxVmPlan)
  return id !== null && PAID.has(id) ? id : null
}

/** Statuses classic counts as a live paid subscription (web services/billing/pro.ts ACTIVE_STRIPE_PRO_STATUSES). */
export const LIVE_SUBSCRIPTION_STATUSES = ["active", "trialing", "past_due"] as const
/** App Store statuses that are paid or that the store can still renew (web services/billing/doubleBilling.ts). */
export const LIVE_APPLE_STATUSES = ["active", "grace_period", "billing_retry"] as const
const KNOWN_SUBSCRIPTION_STATUSES = new Set([
  ...LIVE_SUBSCRIPTION_STATUSES,
  "canceled",
  "incomplete",
  "incomplete_expired",
  "unpaid",
  "paused",
])

const liveSub = (s: ClassicStripeSubscription) => (LIVE_SUBSCRIPTION_STATUSES as readonly string[]).includes(s.status)
const liveApple = (a: ClassicAppleSubscription) => (LIVE_APPLE_STATUSES as readonly string[]).includes(a.status)
const family = (plan: string): "classic" | "next" | null =>
  (CLASSIC_PLAN_IDS as readonly string[]).includes(plan) ? "classic" : isNextSubscription(plan) ? "next" : null

export type FindingLevel = "blocker" | "warn" | "info"

/**
 * One billing state worth a line in the plan. `blocker`: migrating this subject as is would lose a paid plan
 * or leave two live charges; resolve it first. `warn`: correct today, but someone must look. `info`: a fact.
 */
export interface BillingFinding {
  code: string
  level: FindingLevel
  detail: string
}

export type PaidSource = "subscription" | "app-store" | "grant" | "mirror-only" | "none"

export interface BillingAudit {
  mirror: PlanMirror
  /**
   * Where `mirror` came from: classic's database copy of the sign-in record, the sign-in service itself (a
   * caller passed it), or nowhere. Classic's copy holds only the accounts it has seen since the copy began, so
   * a paying account can be absent from it; then the expected plan is unknown, never "none".
   */
  mirror_source: "classic-mirror" | "sign-in-service" | "unknown"
  /** What NEXT answers where billing plans count (staging today; production after the flag is on). */
  expected_next_plan: string | null
  /** What NEXT answers where only operator grants count (production today). */
  expected_next_plan_grant_only: string | null
  paid_source: PaidSource
  live_subscriptions: number
  live_app_store_subscriptions: number
  findings: BillingFinding[]
}

/**
 * The billing audit of one subject. A user subject reads the user's record; a team subject reads the team's.
 * Rows must be the subject's own (source.ts reads them so).
 */
export const auditBilling = (rows: SubjectRows, fromSignInService?: PlanMirror): BillingAudit => {
  const { subject } = rows
  const own =
    subject.kind === "user" ? rows.users.find((u) => u.id === subject.id) : rows.teams.find((t) => t.id === subject.id)
  const mirror = fromSignInService ?? planMirrorOf(own?.client_read_only_metadata ?? null)
  const mirror_source = fromSignInService ? "sign-in-service" : own ? "classic-mirror" : "unknown"
  const known = mirror_source !== "unknown"
  const findings: BillingFinding[] = []
  const add = (level: FindingLevel, code: string, detail: string) => findings.push({ code, level, detail })

  const subs = rows.stripe_subscriptions
  // A user's own plan comes from user-scope subscriptions only: a team-scope one belongs to the team subject.
  const own_scope = (s: ClassicStripeSubscription) => subject.kind === "team" || s.scope === "user"
  const live = subs.filter((s) => liveSub(s) && own_scope(s))
  const apple = rows.apple_subscriptions.filter(liveApple)
  const grants = rows.admin_plan_grants.filter((g) => g.revoked_at === null && g.applied_at !== null)
  const openGrants = rows.admin_plan_grants.filter((g) => g.revoked_at === null && g.applied_at === null)

  const expected = known ? expectedNextPlan(mirror, true) : null
  const grantOnly = known ? expectedNextPlan(mirror, false) : null
  const mirrored = subscriptionPlan(mirror.cmuxPlan, mirror.cmuxNextPlan)
  const mirrorPaid = mirrored !== null && PAID.has(mirrored.trim().toLowerCase())

  // Two live charges of one plan family for one subject: the customer pays twice today, before any migration.
  const byFamily = new Map<string, number>()
  for (const s of live) {
    const f = family(s.plan) ?? `unknown:${s.plan}`
    byFamily.set(f, (byFamily.get(f) ?? 0) + 1)
  }
  for (const a of apple) {
    const f = family(a.plan_id) ?? `unknown:${a.plan_id}`
    byFamily.set(f, (byFamily.get(f) ?? 0) + 1)
  }
  for (const [f, n] of byFamily)
    if (n > 1)
      add("blocker", "double_charge_same_family", `${n} live subscriptions of the ${f} plan family; one account is charged twice`)
  if ((byFamily.get("classic") ?? 0) > 0 && (byFamily.get("next") ?? 0) > 0)
    add(
      "warn",
      "holds_classic_and_next_subscription",
      "a live classic subscription and a live NEXT subscription; classic allows one of each, but the classic plan already gives NEXT its limits",
    )

  // The mirror is what NEXT reads. A live subscription the mirror does not show is a paid plan NEXT would not see.
  const livePlans = [...live.map((s) => s.plan), ...apple.map((a) => a.plan_id)]
  if (!known)
    add(
      // A paying subject with an unknown plan must not be applied blind: --read-sign-in-record settles it.
      livePlans.length > 0 ? "blocker" : "info",
      "sign_in_record_not_in_mirror",
      `classic's database has no copy of this ${subject.kind}'s sign-in record, so the plan NEXT will answer is unknown here${livePlans.length > 0 ? ` (live subscription: ${[...new Set(livePlans)].sort().join(", ")})` : ""}; read it from the sign-in service (plan --read-sign-in-record)`,
    )
  else if (livePlans.length > 0 && !mirrorPaid && expected === null)
    add(
      "blocker",
      "paid_subscription_not_mirrored",
      `live subscription (${[...new Set(livePlans)].sort().join(", ")}) but the sign-in record shows no paid plan; NEXT would show no plan`,
    )
  else if (livePlans.length > 0 && mirrored !== null && !livePlans.includes(mirrored.trim().toLowerCase()))
    add(
      "warn",
      "mirror_differs_from_subscription",
      `the sign-in record shows ${mirrored} but the live subscription is ${[...new Set(livePlans)].sort().join(", ")}`,
    )
  if (known && livePlans.length === 0 && mirrorPaid && grants.length === 0)
    add(
      "warn",
      "paid_mirror_without_subscription",
      `the sign-in record shows ${mirrored} with no live subscription and no applied grant in this subject's rows (a team seat, or a stale mirror)`,
    )

  for (const s of subs) {
    if (!KNOWN_SUBSCRIPTION_STATUSES.has(s.status))
      add("warn", "unknown_subscription_status", `subscription status ${s.status} is not one this tool knows`)
    if (liveSub(s) && own_scope(s) && family(s.plan) === null)
      add("blocker", "unknown_plan_id", `live subscription plan ${s.plan} has no NEXT limits; NEXT would show no plan`)
    if (s.status === "past_due")
      add("warn", "payment_past_due", "a live subscription is past due; classic still counts it, and so does NEXT, until it is cancelled")
    if (liveSub(s) && s.scope !== "user" && subject.kind === "user")
      add("info", "team_scope_subscription", `a ${s.scope}-scope subscription in a user's rows; its plan belongs to the team`)
  }
  for (const v of [mirror.cmuxPlan, mirror.cmuxVmPlan, mirror.cmuxNextPlan])
    if (v !== null && !PAID.has(v.trim().toLowerCase()) && !["free", ""].includes(v.trim().toLowerCase()))
      add("warn", "unknown_mirror_value", `the sign-in record holds the plan value ${v}, which has no NEXT limits`)
  if (mirror.cmuxVmPlan !== null && expected === null && mirrorPaid)
    add("warn", "operator_restriction", `the operator value cmuxVmPlan=${mirror.cmuxVmPlan || "(blank)"} hides the paid plan ${mirrored}, on classic and on NEXT alike`)
  for (const a of apple)
    if (family(a.plan_id) === null)
      add("blocker", "unknown_plan_id", `live App Store plan ${a.plan_id} has no NEXT limits; NEXT would show no plan`)
  if (apple.length > 0)
    add("info", "app_store_subscription", "billed by the App Store; it stays there and renews there")
  if (openGrants.length > 0)
    add("info", "grant_not_applied", `${openGrants.length} grant(s) not applied yet; classic applies each at the person's next sign-in`)
  if (expected !== null && grantOnly === null)
    add(
      "info",
      "needs_billing_plans_on",
      `NEXT shows ${expected} only where billing plans count; where only operator grants count it shows no plan`,
    )

  const paid_source: PaidSource =
    live.length > 0 ? "subscription" : apple.length > 0 ? "app-store" : grants.length > 0 || mirror.cmuxVmPlan !== null && grantOnly !== null ? "grant" : mirrorPaid ? "mirror-only" : "none"
  const order = { blocker: 0, warn: 1, info: 2 } as const
  findings.sort((a, b) => order[a.level] - order[b.level] || (a.code < b.code ? -1 : a.code > b.code ? 1 : 0))
  return {
    mirror,
    mirror_source,
    expected_next_plan: expected,
    expected_next_plan_grant_only: grantOnly,
    paid_source,
    live_subscriptions: live.length,
    live_app_store_subscriptions: apple.length,
    findings,
  }
}

export const renderBillingText = (a: BillingAudit): string => {
  const out = [
    `billing: source ${a.paid_source}; sign-in record (${a.mirror_source}) cmuxPlan=${a.mirror.cmuxPlan ?? "none"} cmuxVmPlan=${a.mirror.cmuxVmPlan ?? "none"} cmuxNextPlan=${a.mirror.cmuxNextPlan ?? "none"}`,
    `  NEXT plan expected: ${a.mirror_source === "unknown" ? "unknown" : (a.expected_next_plan ?? "none")} (operator grants only: ${a.mirror_source === "unknown" ? "unknown" : (a.expected_next_plan_grant_only ?? "none")}); live subscriptions ${a.live_subscriptions}, App Store ${a.live_app_store_subscriptions}`,
    "  the migration writes no billing state: no customer, subscription or charge is created on either side",
  ]
  for (const f of a.findings) out.push(`  ${f.level.padEnd(7)} ${f.code}: ${f.detail}`)
  return `${out.join("\n")}\n`
}

export const billingBlockers = (a: BillingAudit) => a.findings.filter((f) => f.level === "blocker")
