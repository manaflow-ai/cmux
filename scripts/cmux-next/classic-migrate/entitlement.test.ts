import { describe, expect, test } from "bun:test"
import { join } from "node:path"
import {
  auditBilling,
  billingBlockers,
  cloudPlanId,
  expectedNextPlan,
  planMirrorOf,
  renderBillingText,
  subscriptionPlan,
} from "./entitlement.ts"
import { main } from "./main.ts"
import { fixtureSource, readFixture, type FixtureFile, type SubjectRows } from "./source.ts"
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"

const FIXTURE_PATH = join(import.meta.dirname, "fixtures/staging-test.json")
const ALICE = "11111111-1111-4111-8111-111111111111"
const BOB = "22222222-2222-4222-8222-222222222222"
const ACME = "bbbbbbbb-0000-4000-8000-000000000ac3"

const rowsOf = async (mutate: (f: FixtureFile) => void = () => {}, subject = { kind: "user" as const, id: ALICE }) => {
  const f = readFixture(FIXTURE_PATH)
  mutate(f)
  return (await fixtureSource(f, "fixture").read(subject)) as SubjectRows
}
const codes = (rows: SubjectRows) => auditBilling(rows).findings.map((f) => `${f.level}:${f.code}`)
const mirror = (cmuxPlan: string | null, cmuxVmPlan: string | null = null, cmuxNextPlan: string | null = null) => ({
  cmuxPlan,
  cmuxVmPlan,
  cmuxNextPlan,
})

describe("the plan NEXT answers for a classic sign-in record", () => {
  // The platform's own vectors (cmux-platform Plan.ts cloudPlanId, subscriptionPlan): one row per rule.
  test.each([
    [mirror("pro"), "pro"],
    [mirror("go"), "go"],
    [mirror("founders"), "founders"],
    [mirror("team"), "team"],
    [mirror("max"), "max"],
    [mirror(" Max "), "max"],
    [mirror(null), null],
    [mirror("free"), null],
    [mirror("enterprise"), null],
    [mirror(null, "pro"), "pro"],
    [mirror("pro", "max"), "max"],
    [mirror("max", "pro"), "max"],
    [mirror("pro", "free"), null],
    [mirror("pro", ""), null],
    [mirror("pro", null, "next_max"), "next_max"],
    [mirror("max", null, "next_pro"), "max"],
    [mirror("pro", null, "next_pro"), "next_pro"],
    [mirror("pro", "next_plus"), "pro"],
    [mirror("go", "next_plus"), "next_plus"],
    [mirror("pro", null, "bogus"), "pro"],
    [mirror("next_max", "pro"), "next_max"],
    [mirror("next_max", "max"), "max"],
  ])("%j -> %s where billing plans count", (m, want) => {
    expect(expectedNextPlan(m, true)).toBe(want)
  })

  test("where only operator grants count, a subscription alone gives no plan and a grant gives its plan", () => {
    expect(expectedNextPlan(mirror("pro"), false)).toBeNull()
    expect(expectedNextPlan(mirror("pro", "max"), false)).toBe("max")
    expect(expectedNextPlan(mirror(null, "free"), false)).toBeNull()
  })

  test("the two rules by themselves", () => {
    expect(subscriptionPlan(null, "next_plus")).toBe("next_plus")
    expect(subscriptionPlan("pro", "next_plus")).toBe("pro")
    expect(cloudPlanId(null, null)).toBeNull()
    expect(cloudPlanId("pro", "  ")).toBe("free")
  })

  test("a metadata value is a string or {plan}; anything else is not set", () => {
    expect(planMirrorOf({ cmuxPlan: { plan: "pro", since: 1 }, cmuxVmPlan: 7, cmuxNextPlan: null })).toEqual(
      mirror("pro"),
    )
    expect(planMirrorOf(null)).toEqual(mirror(null))
  })
})

describe("the billing audit of one subject", () => {
  test("a Pro subscriber: Pro carries over, one live subscription, nothing to resolve", async () => {
    const a = auditBilling(await rowsOf())
    expect(a.expected_next_plan).toBe("pro")
    expect(a.expected_next_plan_grant_only).toBeNull()
    expect(a.paid_source).toBe("subscription")
    expect(a.live_subscriptions).toBe(1)
    expect(billingBlockers(a)).toEqual([])
    expect(a.findings.map((f) => f.code)).toEqual(["needs_billing_plans_on"])
    expect(renderBillingText(a)).toContain("writes no billing state")
  })

  test("a team subscription is audited on the team subject, read from the team's record", async () => {
    const team = await rowsOf((f) => {
      f.tables.hexclave_teams!.find((t) => t.id === ACME)!.client_read_only_metadata = { cmuxPlan: "team" }
    }, { kind: "team", id: ACME } as never)
    const a = auditBilling(team)
    expect(a.expected_next_plan).toBe("team")
    expect(a.paid_source).toBe("subscription")
    expect(billingBlockers(a)).toEqual([])
    // Bob pays through the team: his own rows hold no subscription and no finding.
    const bob = auditBilling(await rowsOf(() => {}, { kind: "user", id: BOB }))
    expect(bob.paid_source).toBe("none")
    expect(bob.expected_next_plan).toBeNull()
    expect(bob.findings).toEqual([])
  })

  test("blocker: a live subscription the sign-in record does not show (NEXT would show no plan)", async () => {
    const rows = await rowsOf((f) => {
      f.tables.hexclave_users!.find((u) => u.id === ALICE)!.client_read_only_metadata = {}
    })
    expect(codes(rows)).toContain("blocker:paid_subscription_not_mirrored")
    expect(auditBilling(rows).expected_next_plan).toBeNull()
  })

  test("blocker: two live subscriptions of one plan family (charged twice today)", async () => {
    const rows = await rowsOf((f) => {
      const s = f.tables.stripe_subscriptions!.find((r) => r.stack_user_id === ALICE)!
      f.tables.stripe_subscriptions!.push({ ...s, id: `${s.id}_second`, plan: "max", status: "past_due" })
    })
    expect(codes(rows)).toContain("blocker:double_charge_same_family")
    expect(codes(rows)).toContain("warn:payment_past_due")
  })

  test("blocker: a subscription and an App Store subscription of one family", async () => {
    const rows = await rowsOf((f) => {
      f.tables.apple_subscriptions = [
        { original_transaction_id: "200000000000001", user_id: ALICE, product_id: "p", plan_id: "pro", status: "active", expires_at: null },
      ]
    })
    expect(codes(rows)).toContain("blocker:double_charge_same_family")
    expect(codes(rows)).toContain("info:app_store_subscription")
  })

  test("warn: a classic and a NEXT subscription together; a cancelled one counts for nothing", async () => {
    const rows = await rowsOf((f) => {
      const s = f.tables.stripe_subscriptions!.find((r) => r.stack_user_id === ALICE)!
      f.tables.stripe_subscriptions!.push({ ...s, id: "sub_next", plan: "next_pro" }, { ...s, id: "sub_old", status: "canceled" })
      f.tables.hexclave_users!.find((u) => u.id === ALICE)!.client_read_only_metadata = { cmuxPlan: "pro", cmuxNextPlan: "next_pro" }
    })
    const a = auditBilling(rows)
    expect(a.live_subscriptions).toBe(2)
    expect(a.expected_next_plan).toBe("next_pro")
    expect(codes(rows)).toContain("warn:holds_classic_and_next_subscription")
    expect(billingBlockers(a)).toEqual([])
  })

  test("blocker: a live plan id NEXT has no limits for; warn: an unknown status", async () => {
    const rows = await rowsOf((f) => {
      const s = f.tables.stripe_subscriptions!.find((r) => r.stack_user_id === ALICE)!
      s.plan = "enterprise_2019"
      f.tables.stripe_subscriptions!.push({ ...s, id: "sub_odd", plan: "pro", status: "frozen" })
    })
    expect(codes(rows)).toContain("blocker:unknown_plan_id")
    expect(codes(rows)).toContain("warn:unknown_subscription_status")
  })

  test("an account classic's database has no copy of: the plan is unknown, never a blocker; the sign-in service settles it", async () => {
    const rows = await rowsOf((f) => {
      f.tables.hexclave_users = f.tables.hexclave_users!.filter((u) => u.id !== ALICE)
    })
    const a = auditBilling(rows)
    expect(a.mirror_source).toBe("unknown")
    expect(a.expected_next_plan).toBeNull()
    // A paying account with an unknown plan is not applied blind.
    expect(codes(rows)).toEqual(["blocker:sign_in_record_not_in_mirror"])
    const idle = await rowsOf((f) => {
      f.tables.hexclave_users = f.tables.hexclave_users!.filter((u) => u.id !== ALICE)
      f.tables.stripe_subscriptions = []
    })
    expect(codes(idle)).toEqual(["info:sign_in_record_not_in_mirror"])
    expect(renderBillingText(a)).toContain("NEXT plan expected: unknown")
    const live = auditBilling(rows, { cmuxPlan: "pro", cmuxVmPlan: null, cmuxNextPlan: null })
    expect(live.mirror_source).toBe("sign-in-service")
    expect(live.expected_next_plan).toBe("pro")
    expect(live.findings.map((f) => f.code)).toEqual(["needs_billing_plans_on"])
    // The sign-in service showing no plan for a paying account is the real blocker.
    const lost = auditBilling(rows, { cmuxPlan: null, cmuxVmPlan: null, cmuxNextPlan: null })
    expect(billingBlockers(lost).map((f) => f.code)).toEqual(["paid_subscription_not_mirrored"])
  })

  test("a team-scope subscription in a user's rows is the team's: no double charge, no missing mirror", async () => {
    const rows = await rowsOf((f) => {
      const s = f.tables.stripe_subscriptions!.find((r) => r.stack_user_id === ALICE)!
      f.tables.stripe_subscriptions!.push({ ...s, id: "sub_team_seat", plan: "team", scope: "team" })
    })
    const a = auditBilling(rows)
    expect(a.live_subscriptions).toBe(1)
    expect(billingBlockers(a)).toEqual([])
    expect(codes(rows)).toContain("info:team_scope_subscription")
  })

  test("a subscriber with an operator grant is not a missing mirror; an unknown App Store plan is a blocker", async () => {
    const granted = await rowsOf((f) => {
      f.tables.hexclave_users!.find((u) => u.id === ALICE)!.client_read_only_metadata = { cmuxVmPlan: "max" }
    })
    expect(billingBlockers(auditBilling(granted))).toEqual([])
    expect(auditBilling(granted).expected_next_plan).toBe("max")
    const store = await rowsOf((f) => {
      f.tables.stripe_subscriptions = []
      f.tables.apple_subscriptions = [
        { original_transaction_id: "200000000000002", user_id: ALICE, product_id: "p", plan_id: "legacy_tier", status: "active", expires_at: null },
      ]
    })
    expect(codes(store)).toContain("blocker:unknown_plan_id")
  })

  test("a comp grant: the plan shows everywhere, with no subscription and no charge", async () => {
    const rows = await rowsOf((f) => {
      f.tables.stripe_subscriptions = []
      f.tables.hexclave_users!.find((u) => u.id === ALICE)!.client_read_only_metadata = { cmuxVmPlan: "pro" }
    })
    const a = auditBilling(rows)
    expect(a.paid_source).toBe("grant")
    expect(a.expected_next_plan).toBe("pro")
    expect(a.expected_next_plan_grant_only).toBe("pro")
    expect(a.live_subscriptions).toBe(0)
    expect(a.findings).toEqual([])
  })

  test("warn: a paid mirror with nothing behind it; an operator restriction that hides a paid plan", async () => {
    const stale = await rowsOf((f) => {
      f.tables.stripe_subscriptions = []
    })
    expect(codes(stale)).toContain("warn:paid_mirror_without_subscription")
    const restricted = await rowsOf((f) => {
      f.tables.hexclave_users!.find((u) => u.id === ALICE)!.client_read_only_metadata = { cmuxPlan: "pro", cmuxVmPlan: "free" }
    })
    expect(codes(restricted)).toContain("warn:operator_restriction")
    expect(auditBilling(restricted).expected_next_plan).toBeNull()
  })
})

describe("the CLI carries the audit", () => {
  const out = mkdtempSync(join(tmpdir(), "classic-billing-"))
  const quiet = async (argv: string[]) => {
    const w = process.stdout.write
    process.stdout.write = (() => true) as never
    try {
      return await main(argv, {})
    } finally {
      process.stdout.write = w
    }
  }

  test("plan writes the audit into plan.json and plan.md", async () => {
    expect(await quiet(["plan", "--user", ALICE, "--source", "fixture", FIXTURE_PATH, "--out", out])).toBe(0)
    const plan = JSON.parse(readFileSync(join(out, "plan.json"), "utf8"))
    expect(plan.billing.expected_next_plan).toBe("pro")
    expect(plan.entries.length).toBeGreaterThan(0)
    expect(readFileSync(join(out, "plan.md"), "utf8")).toContain("NEXT plan expected: pro")
  })

  test("apply refuses a plan with a billing blocker before any request; a dry run still prints it", async () => {
    const plan = JSON.parse(readFileSync(join(out, "plan.json"), "utf8"))
    plan.billing.findings = [{ code: "paid_subscription_not_mirrored", level: "blocker", detail: "x" }]
    const blocked = join(out, "blocked.json")
    writeFileSync(blocked, JSON.stringify(plan))
    // No platform origin and no token are set: reaching a client would fail with "missing", not with this.
    await expect(quiet(["apply", "--plan", blocked, "--ledger", join(out, "l.jsonl")])).rejects.toThrow(/billing blocker/)
    expect(await quiet(["apply", "--plan", blocked, "--dry-run"])).toBe(0)
    rmSync(out, { recursive: true, force: true })
  })
})
