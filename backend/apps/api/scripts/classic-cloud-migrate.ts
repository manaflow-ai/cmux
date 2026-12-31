#!/usr/bin/env bun
/** Safe snapshot-driven operator CLI. It is a dry run unless --apply --allow-write are both set. */
import { readFile, writeFile } from "node:fs/promises"
import { createHash } from "node:crypto"
import { applyAccount, planAccount, receiptKey, type ClassicSnapshot, type MigrationReceipt, type MigrationTarget, type NextEntitlement, type NextMachineReference, type NextMembership, type NextTeam, type NextUser } from "../src/migration/classic-cloud.ts"

type State = { users: NextUser[]; teams: NextTeam[]; memberships: NextMembership[]; entitlements: NextEntitlement[]; machines: NextMachineReference[]; accountSettings: Record<string, unknown>; workspaceManifests: Record<string, unknown>; receipts: MigrationReceipt[] }
const emptyState = (): State => ({ users: [], teams: [], memberships: [], entitlements: [], machines: [], accountSettings: {}, workspaceManifests: {}, receipts: [] })
const arg = (args: string[], name: string) => { const i = args.indexOf(name); return i >= 0 ? args[i + 1] : undefined }
const usage = () => { console.error("Usage: bun backend/apps/api/scripts/classic-cloud-migrate.ts --source-snapshot file.json [--account id] [--shape-report] [--apply --allow-write --target-state file.json]"); process.exit(2) }
const args = process.argv.slice(2)
const sourcePath = arg(args, "--source-snapshot")
if (!sourcePath) usage()
const source = JSON.parse(await readFile(sourcePath!, "utf8")) as ClassicSnapshot | { accounts: ClassicSnapshot[] }
const snapshots = "accounts" in source ? source.accounts : [source]
const selected = arg(args, "--account")
const rows = snapshots.filter((s) => !selected || s.account.id === selected)
if (!rows.length) { console.error("No matching account in snapshot"); process.exit(1) }
if (args.includes("--shape-report")) {
  const report = { accounts: rows.length, machines: rows.reduce((n, s) => n + s.machines.length, 0), workspaces: rows.reduce((n, s) => n + (s.account.workspaces?.length ?? 0), 0), plans: Object.fromEntries(rows.reduce((m, s) => m.set(s.account.plan.id, (m.get(s.account.plan.id) ?? 0) + 1), new Map<string, number>())) }
  console.log(JSON.stringify(report, null, 2)); process.exit(0)
}
const nextProviderPrefix = process.env.NEXT_PROVIDER_PREFIX ?? "cmuxnp-stg-cld-"
const actions = rows.map((snapshot) => ({ account: snapshot.account.id, actions: planAccount(snapshot, { nextProviderPrefix }) }))
console.log(JSON.stringify({ mode: args.includes("--apply") ? "apply" : "dry-run", writesEnabled: args.includes("--apply") && args.includes("--allow-write"), nextProviderPrefix, accounts: actions }, null, 2))
if (!args.includes("--apply")) process.exit(0)
if (!args.includes("--allow-write")) { console.error("Refusing to write. Add --allow-write explicitly after reviewing the dry run."); process.exit(2) }
const targetPath = arg(args, "--target-state")
if (!targetPath) { console.error("--target-state is required for the file adapter"); process.exit(2) }
const state = JSON.parse(await readFile(targetPath, "utf8").catch(() => "{}")) as Partial<State>
const targetState: State = { ...emptyState(), ...state, users: state.users ?? [], teams: state.teams ?? [], memberships: state.memberships ?? [], entitlements: state.entitlements ?? [], machines: state.machines ?? [], accountSettings: state.accountSettings ?? {}, workspaceManifests: state.workspaceManifests ?? {}, receipts: state.receipts ?? [] }
const target: MigrationTarget = {
  claimReceipt: async (key) => targetState.receipts.find((r) => r.key === key) ?? null,
  putUser: async (v) => { targetState.users = [...targetState.users.filter((x) => x.id !== v.id), v] },
  putTeam: async (v) => { targetState.teams = [...targetState.teams.filter((x) => x.id !== v.id), v] },
  putMembership: async (v) => { targetState.memberships = [...targetState.memberships.filter((x) => `${x.teamId}:${x.userId}` !== `${v.teamId}:${v.userId}`), v] },
  putEntitlement: async (v) => { targetState.entitlements = [...targetState.entitlements.filter((x) => x.teamId !== v.teamId), v] },
  putMachine: async (v) => { targetState.machines = [...targetState.machines.filter((x) => x.id !== v.id), v] },
  putAccountSettings: async (accountId, settings) => { targetState.accountSettings[accountId] = settings },
  putWorkspaceManifest: async (accountId, manifest) => { targetState.workspaceManifests[accountId] = manifest },
  ensureAuthoritativeState: async () => undefined,
  putReceipt: async (v) => { targetState.receipts = [...targetState.receipts.filter((x) => x.key !== v.key), v] },
  rollback: async (receipt) => { targetState.users = targetState.users.filter((x) => x.personalTeam !== receipt.accountId); targetState.machines = targetState.machines.filter((x) => !receipt.machineIds?.includes(x.id)); delete targetState.accountSettings[receipt.accountId]; delete targetState.workspaceManifests[receipt.accountId]; targetState.receipts = targetState.receipts.filter((x) => x.key !== receipt.key) }
}
const identity = (stackUserId: string) => { const userId = `user_${createHash("sha256").update(`stack:${process.env.NEXT_STACK_PROJECT_ID ?? "staging"}:${stackUserId}`).digest("hex").slice(0, 20)}`; return { userId, personalTeamId: `team_${createHash("sha256").update(`personal:${userId}`).digest("hex").slice(0, 20)}` } }
for (const snapshot of rows) await applyAccount(snapshot, target, { nextProviderPrefix, identity, verifyProvider: async () => true })
await writeFile(targetPath, JSON.stringify(targetState, null, 2) + "\n", { mode: 0o600 })
console.error(`Applied ${rows.length} account migration(s) to ${targetPath}; no provider API was called.`)
