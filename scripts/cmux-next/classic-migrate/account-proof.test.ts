import { describe, expect, test } from "bun:test"
import { isTaggedEmail, paidPlanOf, redact, refusedOrigin, renderChecks, sameBilling, verdict, type Check } from "./account-proof.ts"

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
  test("only staging-labelled and tailnet hosts pass; production and unknown hosts are refused", () => {
    expect(refusedOrigin(["https://cmux-staging.vercel.app", "https://cloud-api-staging.cmux.dev", null])).toBeNull()
    expect(refusedOrigin(["https://cmux-platform-staging.example.workers.dev", "https://box.tailnet.ts.net:4258"])).toBeNull()
    for (const o of [
      "https://cmux.com",
      "https://www.cmux.com",
      "https://cloud-api.cmux.dev",
      "https://cmux-platform.example.workers.dev",
      "https://cmux-platform-production.example.workers.dev",
      "https://staging-production.example.dev",
      "https://notstaging.example.dev",
      "http://cmux-staging.vercel.app",
    ])
      expect(refusedOrigin([o])).toContain("not a staging host")
    expect(refusedOrigin(["nope"])).toContain("not a URL")
  })
  test("only an email with this run's tag is one of ours", () => {
    expect(isTaggedEmail("cmux-staging-smoke+migration-test-fable-paid-ab12-cd34@manaflow.dev", "fable")).toBe(true)
    expect(isTaggedEmail("cmux-staging-smoke+migration-test-other-paid-ab12@manaflow.dev", "fable")).toBe(false)
    expect(isTaggedEmail("person@example.com", "fable")).toBe(false)
  })
  test("redact removes each secret and leaves short strings alone", () => {
    expect(redact("a secret-value-1 b", ["secret-value-1", "", "ab"])).toBe("a [hidden] b")
  })
})
