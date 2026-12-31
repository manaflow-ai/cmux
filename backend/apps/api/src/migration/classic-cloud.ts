/**
 * Classic Cloud -> cmux-next migration core.
 *
 * This module deliberately has no provider, Stack, Stripe, or database client.
 * The caller supplies read and write adapters. That keeps the safety boundary
 * reviewable and makes a dry run possible without credentials. In particular,
 * applying a migration never calls Freestyle. Existing provider resources are
 * only referenced after their identity has been verified by the caller.
 */

export const MIGRATION_VERSION = "classic-cloud-to-next/v1"

export type ClassicAccount = {
  readonly id: string
  readonly stackUserId: string
  readonly email: string | null
  readonly displayName: string
  readonly personalTeamId: string
  readonly plan: { readonly id: string; readonly active: boolean; readonly source: "stripe" | "stack" | "internal" | "none"; readonly customerId?: string | null; readonly subscriptionId?: string | null }
  readonly settings?: Record<string, unknown>
  readonly workspaces?: ReadonlyArray<{ readonly id: string; readonly name: string; readonly settings?: Record<string, unknown>; readonly files?: ReadonlyArray<{ readonly path: string; readonly sha256: string; readonly bytes: number }> }>
}

export type ClassicMachine = {
  readonly id: string
  readonly accountId: string
  readonly provider: "freestyle"
  readonly providerVmId: string
  readonly providerName: string
  readonly status: "provisioning" | "running" | "paused" | "failed" | "destroyed"
  readonly displayName: string | null
  readonly imageId: string
  readonly imageVersion?: string | null
  readonly size?: { readonly cpu: number; readonly memoryMb: number; readonly diskMb: number }
  readonly metadata?: Record<string, unknown>
}

export type ClassicSnapshot = { readonly account: ClassicAccount; readonly machines: ReadonlyArray<ClassicMachine> }

export type NextUser = { readonly id: string; readonly stackUserId: string; readonly email: string | null; readonly displayName: string; readonly personalTeam: string }
export type NextTeam = { readonly id: string; readonly kind: "personal"; readonly stackTeamId: string; readonly displayName: string }
export type NextMembership = { readonly teamId: string; readonly userId: string; readonly role: "owner" }
export type NextEntitlement = { readonly teamId: string; readonly planId: string; readonly active: boolean; readonly source: ClassicAccount["plan"]["source"]; readonly sourceCustomerId: string | null; readonly sourceSubscriptionId: string | null; readonly migratedFrom: string }
export type NextMachineReference = { readonly id: string; readonly teamId: string; readonly creator: string; readonly provider: "freestyle"; readonly providerVmId: string; readonly providerName: string; readonly status: ClassicMachine["status"]; readonly name: string | null; readonly image: { readonly id: string; readonly daemonVersion: string | null }; readonly classic: true; readonly migrationVersion: string }

export type MigrationReceipt = { readonly key: string; readonly version: string; readonly accountId: string; readonly appliedAt: string; readonly machineCount: number; readonly workspaceCount: number; readonly machineIds?: ReadonlyArray<string> }

export interface MigrationTarget {
  /** Must be backed by an atomic unique claim in a real database adapter. */
  claimReceipt(key: string, accountId: string): Promise<MigrationReceipt | null>
  putUser(user: NextUser): Promise<void>
  putTeam(team: NextTeam): Promise<void>
  putMembership(membership: NextMembership): Promise<void>
  putEntitlement(entitlement: NextEntitlement): Promise<void>
  putMachine(machine: NextMachineReference): Promise<void>
  putAccountSettings(accountId: string, settings: Record<string, unknown>): Promise<void>
  putWorkspaceManifest(accountId: string, manifest: NonNullable<ClassicAccount["workspaces"]>): Promise<void>
  /** Seeds authoritative UserDO and TeamDO state, including profile, default grants, and team index. */
  ensureAuthoritativeState(user: NextUser, team: NextTeam, membership: NextMembership): Promise<void>
  putReceipt(receipt: MigrationReceipt): Promise<void>
  /** Compensates only rows written by this receipt. It must never call a provider. */
  rollback(receipt: MigrationReceipt): Promise<void>
}

export type MigrationAction = { readonly kind: "user" | "team" | "membership" | "entitlement" | "machine" | "settings" | "workspace_manifest" | "receipt"; readonly key: string }

const id = (value: string, label: string) => {
  if (!/^[a-zA-Z0-9_:-]{1,200}$/.test(value)) throw new Error(`${label} has an invalid identifier`)
  return value
}

export const receiptKey = (accountId: string) => `${MIGRATION_VERSION}:${id(accountId, "account")}`

export const validateAccount = (account: ClassicAccount): void => {
  id(account.id, "account")
  id(account.stackUserId, "stack user")
  id(account.personalTeamId, "personal team")
  if (!account.plan.id || account.plan.id.length > 100) throw new Error("plan id is required")
  if (account.plan.active && account.plan.id === "free") throw new Error("active free plan cannot be migrated as a paid entitlement")
  for (const workspace of account.workspaces ?? []) {
    id(workspace.id, "workspace")
    for (const file of workspace.files ?? []) if (!/^[a-f0-9]{64}$/.test(file.sha256) || file.bytes < 0) throw new Error(`invalid file manifest for ${workspace.id}`)
  }
}

export const validateMachine = (machine: ClassicMachine): void => {
  id(machine.id, "machine")
  id(machine.accountId, "machine account")
  if (machine.provider !== "freestyle" || !machine.providerVmId || !machine.providerName) throw new Error(`machine ${machine.id} is missing its Freestyle identity`)
  if (machine.status !== "destroyed" && machine.providerVmId.length > 200) throw new Error(`machine ${machine.id} has an invalid provider id`)
}

export const planAccount = (snapshot: ClassicSnapshot, options: { readonly nextProviderPrefix: string }): ReadonlyArray<MigrationAction> => {
  validateAccount(snapshot.account)
  for (const machine of snapshot.machines) {
    validateMachine(machine)
    if (machine.accountId !== snapshot.account.id) throw new Error(`machine ${machine.id} does not belong to account ${snapshot.account.id}`)
    // A legacy provider name cannot be driven by cmux-next's guarded driver.
    // Refusing it is safer than renaming, copying, stopping, or deleting a VM.
    if (machine.status !== "destroyed" && !machine.providerName.startsWith(options.nextProviderPrefix)) throw new Error(`machine ${machine.id} has a legacy provider name; verify a next-safe provider tag before applying`)
  }
  const actions: MigrationAction[] = [
    { kind: "user", key: snapshot.account.stackUserId },
    { kind: "team", key: snapshot.account.personalTeamId },
    { kind: "membership", key: `${snapshot.account.personalTeamId}:${snapshot.account.stackUserId}` },
    { kind: "entitlement", key: snapshot.account.personalTeamId },
    ...snapshot.machines.map((machine) => ({ kind: "machine" as const, key: machine.id })),
  ]
  if ((snapshot.account.workspaces?.length ?? 0) > 0) actions.push({ kind: "workspace_manifest", key: snapshot.account.id })
  if (snapshot.account.settings) actions.push({ kind: "settings", key: snapshot.account.id })
  actions.push({ kind: "receipt", key: receiptKey(snapshot.account.id) })
  return actions
}

export const applyAccount = async (snapshot: ClassicSnapshot, target: MigrationTarget, options: { readonly nextProviderPrefix: string; readonly now?: () => Date; readonly identity: (stackUserId: string) => { readonly userId: string; readonly personalTeamId: string }; readonly verifyProvider: (machine: ClassicMachine) => Promise<boolean> }): Promise<{ readonly dryRun: false; readonly receipt: MigrationReceipt; readonly actions: ReadonlyArray<MigrationAction>; readonly alreadyApplied: boolean }> => {
  const actions = planAccount(snapshot, options)
  const key = receiptKey(snapshot.account.id)
  const existing = await target.claimReceipt(key, snapshot.account.id)
  if (existing) return { dryRun: false, receipt: existing, actions, alreadyApplied: true }
  for (const machine of snapshot.machines) if (machine.status !== "destroyed" && !(await options.verifyProvider(machine))) throw new Error(`read-only provider identity verification failed for ${machine.id}`)
  const account = snapshot.account
  const identity = options.identity(account.stackUserId)
  const user: NextUser = { id: identity.userId, stackUserId: account.stackUserId, email: account.email, displayName: account.displayName, personalTeam: identity.personalTeamId }
  const team: NextTeam = { id: identity.personalTeamId, kind: "personal", stackTeamId: account.personalTeamId, displayName: account.displayName }
  const membership: NextMembership = { teamId: team.id, userId: user.id, role: "owner" }
  const entitlement: NextEntitlement = { teamId: team.id, planId: account.plan.id, active: account.plan.active, source: account.plan.source, sourceCustomerId: account.plan.customerId ?? null, sourceSubscriptionId: account.plan.subscriptionId ?? null, migratedFrom: account.id }
  try {
    await target.putUser(user)
    await target.putTeam(team)
    await target.putMembership(membership)
    await target.ensureAuthoritativeState(user, team, membership)
    await target.putEntitlement(entitlement)
    if (account.settings) await target.putAccountSettings(account.id, account.settings)
    for (const machine of snapshot.machines) await target.putMachine({ id: machine.id, teamId: team.id, creator: user.id, provider: "freestyle", providerVmId: machine.providerVmId, providerName: machine.providerName, status: machine.status, name: machine.displayName, image: { id: machine.imageId, daemonVersion: machine.imageVersion ?? null }, classic: true, migrationVersion: MIGRATION_VERSION })
    if (account.workspaces?.length) await target.putWorkspaceManifest(account.id, account.workspaces)
    const receipt: MigrationReceipt = { key, version: MIGRATION_VERSION, accountId: account.id, appliedAt: (options.now ?? (() => new Date()))().toISOString(), machineCount: snapshot.machines.length, workspaceCount: account.workspaces?.length ?? 0, machineIds: snapshot.machines.map((machine) => machine.id) }
    await target.putReceipt(receipt)
    return { dryRun: false, receipt, actions, alreadyApplied: false }
  } catch (error) {
    const partial: MigrationReceipt = { key, version: MIGRATION_VERSION, accountId: account.id, appliedAt: new Date().toISOString(), machineCount: snapshot.machines.length, workspaceCount: account.workspaces?.length ?? 0, machineIds: snapshot.machines.map((machine) => machine.id) }
    await target.rollback(partial).catch(() => undefined)
    throw error
  }
}
