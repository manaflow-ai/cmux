import { describe, expect, test } from "bun:test"
import { paidPlanOf, redact, refusedOrigin, renderChecks, sameBilling, verdict, type Check } from "./account-proof.ts"

const c = (id: string, result: Check["result"]): Check => ({ id, what: id, result, detail: "d" })

describe("account proof verdict", () => {
  test("verified only when every check ran and passed", () => {
    expect(verdict([c("a", "pass"), c("b", "pass")])).toEqual({ ok: true, line: "verified end to end: 2 of 2 checks passed" })
    expect(verdict([]).ok).toBe(false)
  })
  test("a check that did not run is never a pass, and is named", () => {
    const v = verdict([c("a", "pass"), c("migrate", "not-run"), c("rollback", "not-run")])
    expect(v.ok).toBe(false)
    expect(v.line).toBe("NOT verified end to end: 1 of 3 checks passed; 2 not run (migrate, rollback)")
  })
  test("a failure is named before what did not run", () => {
    const v = verdict([c("a", "fail"), c("b", "not-run"), c("c", "pass")])
    expect(v.line).toContain("1 failed (a); 1 not run (b)")
    expect(renderChecks([c("a", "fail"), c("b", "not-run")], { tag: "t" })).toContain("| b | NOT RUN |")
  })
})

describe("account proof helpers", () => {
  test("billing snapshots: equal is no difference, any changed field is named", () => {
    const s = { mirror: '{"cmuxPlan":"pro"}', classic: '["pro"]', next_payment_method: false, next_plan: "pro" }
    expect(sameBilling(s, { ...s })).toEqual([])
    expect(sameBilling(s, { ...s, next_payment_method: true })).toEqual(["next_payment_method: false before, true after"])
  })
  test("a NEXT plan answer is paid only for a plan id with limits", () => {
    expect(paidPlanOf("pro")).toBe("pro")
    expect(paidPlanOf("next_max")).toBe("next_max")
    expect(paidPlanOf("stub_default")).toBeNull()
    expect(paidPlanOf("free")).toBeNull()
    expect(paidPlanOf(undefined)).toBeNull()
  })
  test("production origins are refused; staging and the tailnet dev stack pass", () => {
    expect(refusedOrigin(["https://cmux-staging.vercel.app", "https://cloud-api-staging.cmux.dev", null])).toBeNull()
    expect(refusedOrigin(["https://cmux.com"])).toContain("production")
    expect(refusedOrigin(["https://www.cmux.com"])).toContain("production")
    expect(refusedOrigin(["https://cmux-platform-production.example.workers.dev"])).toContain("production")
    expect(refusedOrigin(["nope"])).toContain("not a URL")
  })
  test("redact removes each secret and leaves short strings alone", () => {
    expect(redact("a secret-value-1 b", ["secret-value-1", "", "ab"])).toBe("a [hidden] b")
  })
})
