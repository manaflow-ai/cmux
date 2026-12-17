import { describe, expect, it } from "vitest"
import { applyAccount, planAccount, type ClassicSnapshot, type MigrationReceipt, type MigrationTarget } from "./classic-cloud.ts"

const snapshot = (providerName = "cmuxnp-stg-cld-vm-aaaaaaaaaaaaaaaaaaaa"): ClassicSnapshot => ({ account: { id: "acct_test", stackUserId: "user_test", email: "test@example.invalid", displayName: "Test", personalTeamId: "team_test", plan: { id: "pro", active: true, source: "stripe", customerId: "cus_test", subscriptionId: "sub_test" }, workspaces: [{ id: "ws_test", name: "fixture", files: [{ path: "a", sha256: "a".repeat(64), bytes: 1 }] }] }, machines: [{ id: "vm_test", accountId: "acct_test", provider: "freestyle", providerVmId: "freestyle_test", providerName, status: "running", displayName: "fixture", imageId: "image_test" }] })

const target = () => {
  const receipts = new Map<string, MigrationReceipt>(), calls: string[] = []
  const t: MigrationTarget = { claimReceipt: async (k) => receipts.get(k) ?? null, putUser: async () => { calls.push("user") }, putTeam: async () => { calls.push("team") }, putMembership: async () => { calls.push("membership") }, putEntitlement: async () => { calls.push("entitlement") }, putMachine: async () => { calls.push("machine") }, putAccountSettings: async () => { calls.push("settings") }, putWorkspaceManifest: async () => { calls.push("workspace") }, putReceipt: async (r) => { calls.push("receipt"); receipts.set(r.key, r) }, rollback: async () => { calls.push("rollback") } }
  return { t, receipts, calls }
}

describe("Classic Cloud migration", () => {
  it("plans without writes and refuses an unverified legacy provider name", () => {
    expect(() => planAccount(snapshot("classic-vm-name"), { nextProviderPrefix: "cmuxnp-stg-cld-" })).toThrow(/legacy provider name/)
    expect(planAccount(snapshot(), { nextProviderPrefix: "cmuxnp-stg-cld-" }).map((a) => a.kind)).toContain("entitlement")
  })
  it("is idempotent and never calls a provider adapter", async () => {
    const { t, calls } = target()
    const first = await applyAccount(snapshot(), t, { nextProviderPrefix: "cmuxnp-stg-cld-", now: () => new Date(0), identity: (id) => ({ userId: `next_${id}`, personalTeamId: `team_next_${id}` }), verifyProvider: async () => true })
    const count = calls.length
    const second = await applyAccount(snapshot(), t, { nextProviderPrefix: "cmuxnp-stg-cld-", now: () => new Date(1), identity: (id) => ({ userId: `next_${id}`, personalTeamId: `team_next_${id}` }), verifyProvider: async () => { throw new Error("not called") } })
    expect(first.alreadyApplied).toBe(false)
    expect(second.alreadyApplied).toBe(true)
    expect(calls.length).toBe(count)
    expect(calls).not.toContain("provider")
  })
})
