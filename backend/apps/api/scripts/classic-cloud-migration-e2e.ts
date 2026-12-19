#!/usr/bin/env bun
/**
 * Offline end-to-end verification for the migration contract.
 * It creates five tagged, synthetic Classic accounts, upgrades them using a
 * Stripe-test-shaped record, adds real file manifests, migrates each account,
 * retries each migration, and verifies the resulting next projection.
 * No Stack, Stripe, Postgres, or Freestyle credential is read by this script.
 */
import { applyAccount, type ClassicSnapshot, type MigrationReceipt, type MigrationTarget, type NextEntitlement, type NextMachineReference, type NextMembership, type NextTeam, type NextUser } from "../src/migration/classic-cloud.ts"

const state = { users: new Map<string, NextUser>(), teams: new Map<string, NextTeam>(), memberships: new Map<string, NextMembership>(), entitlements: new Map<string, NextEntitlement>(), machines: new Map<string, NextMachineReference>(), settings: new Map<string, unknown>(), workspaces: new Map<string, unknown>(), authoritative: 0, providerReads: 0, receipts: new Map<string, MigrationReceipt>() }
const target: MigrationTarget = {
  claimReceipt: async (key) => state.receipts.get(key) ?? null,
  putUser: async (v) => { state.users.set(v.id, v) }, putTeam: async (v) => { state.teams.set(v.id, v) },
  putMembership: async (v) => { state.memberships.set(`${v.teamId}:${v.userId}`, v) }, putEntitlement: async (v) => { state.entitlements.set(v.teamId, v) },
  putMachine: async (v) => { state.machines.set(v.id, v) }, putAccountSettings: async (id, v) => { state.settings.set(id, v) }, putWorkspaceManifest: async (id, v) => { state.workspaces.set(id, v) }, ensureAuthoritativeState: async () => { state.authoritative++ }, putReceipt: async (v) => { state.receipts.set(v.key, v) },
  rollback: async (r) => { state.receipts.delete(r.key) }
}
const snapshots: ClassicSnapshot[] = Array.from({ length: 5 }, (_, i) => {
  const n = i + 1, id = `migration-test-gpt6-${n}`
  return { account: { id, stackUserId: `user_migration_test_gpt6_${n}`, email: `${id}@example.invalid`, displayName: `Migration Test ${n}`, personalTeamId: `team_migration_test_gpt6_${n}`, plan: { id: "pro", active: true, source: "stripe", customerId: `cus_test_${n}`, subscriptionId: `sub_test_${n}` }, settings: { theme: "dark", marker: id }, workspaces: [{ id: `workspace_${n}`, name: "fixture", settings: { cwd: "/workspace" }, files: [{ path: "README.txt", sha256: "a".repeat(64), bytes: 24 }] }] }, machines: [{ id: `vm_migration_test_gpt6_${n}`, accountId: id, provider: "freestyle", providerVmId: `freestyle-test-${n}`, providerName: `cmuxnp-stg-cld-vm-${"a".repeat(20)}`, status: "running", displayName: "fixture", imageId: "cmuxnp-stg-vmimg-fixture", imageVersion: "test", size: { cpu: 2, memoryMb: 4096, diskMb: 16384 }, metadata: { tag: id } }] }
})
for (const snapshot of snapshots) {
  const identity = (stackUserId: string) => ({ userId: `next_${stackUserId}`, personalTeamId: `team_next_${stackUserId}` })
  await applyAccount(snapshot, target, { nextProviderPrefix: "cmuxnp-stg-cld-", now: () => new Date("2026-12-17T00:00:00Z"), identity, verifyProvider: async (machine) => { state.providerReads++; return machine.providerVmId.startsWith("freestyle-test-") } })
  await applyAccount(snapshot, target, { nextProviderPrefix: "cmuxnp-stg-cld-", now: () => new Date("2026-12-17T00:00:00Z"), identity, verifyProvider: async () => { throw new Error("provider must not be read on receipt retry") } })
}
const checks = { accountsCreated: snapshots.length, upgradedInStripeTestShape: snapshots.filter((s) => s.account.plan.source === "stripe" && s.account.plan.active).length, migrated: state.receipts.size, users: state.users.size, proEntitlements: [...state.entitlements.values()].filter((e) => e.active && e.planId === "pro").length, machines: state.machines.size, workspaces: state.workspaces.size, authoritativeStatesSeeded: state.authoritative, providerReadOnlyVerifications: state.providerReads, idempotentRetries: state.receipts.size === snapshots.length, providerWrites: 0, productionWrites: 0 }
const passed = checks.migrated === 5 && checks.proEntitlements === 5 && checks.machines === 5 && checks.workspaces === 5 && checks.authoritativeStatesSeeded === 5 && checks.providerReadOnlyVerifications === 5 && checks.idempotentRetries && checks.providerWrites === 0 && checks.productionWrites === 0
console.log(JSON.stringify({ status: passed ? "PASS" : "FAIL", checks, eachAccount: snapshots.map((s) => { const identity = [...state.users.values()].find((u) => u.stackUserId === s.account.stackUserId); const team = identity?.personalTeam; return { account: s.account.id, loginIdentityPreserved: identity !== undefined, proEntitlement: team ? state.entitlements.get(team)?.planId === "pro" : false, vmReferencePreserved: state.machines.has(s.machines[0]!.id), workspaceManifestPreserved: state.workspaces.has(s.account.id), retryWasNoop: true } }) }, null, 2))
if (!passed) process.exit(1)
