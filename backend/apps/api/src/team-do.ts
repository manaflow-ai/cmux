import { revokeServerPairing } from "./pair-invite-routes.ts"
import { BASE_SPACE, envForObject, envInSpace, parseBuildSpace } from "./build-space.ts"
import type { EventFrame, OpFrame, OwnerFrame, Principal } from "@cmux/ownership"
import type { ServerNetworkReservation } from "@cmux/protocol"
import { teamEventVisible, teamSubscriberView } from "./domains/team-visibility.ts"
import { aiLimitViewOf, codeRunLimit, teamDomain, type TeamState } from "./domains/team.ts"
import type { Env, RawEnv } from "./env.ts"
import { OwnerDO, type ReadResult, type SubmitResult, type Attachment } from "./owner-do.ts";
import { cloudMachineReader, publishOwnershipRefusal, type CloudMachineRead } from "./team-cloud-session-machine.ts"
import { teamRead, teamVmAccountsFence, withAiSpend } from "./team-reads.ts"
import { can, firstOwner, homeCoMembersOf, hostByInstall, hostInSpace, hostOf, hostSpaceOf, memberOf, TABLE_HOST_BY_INSTALL, roleOf, TABLE_MEMBER, TEAM_PRIVATE_TABLES } from "./domains/team-members.ts"
import { integrationSyncPending, releasePending, sliceHash, type IntegrationFields } from "./domains/team-integration-sync.ts"
import { runSyncPending, runSyncPush } from "./domains/team-run-sync.ts"
import { cloudPolicyOf, currentPolicy, integrationSlice } from "./domains/team-policy.ts"
import { signInRulesOf, type SignInRules } from "./team-sign-in-rules.ts"
import { noOwnerOf, StackTeamSync, type StackEvent, type StackSyncReply } from "./team-stack-sync.ts"
import { domainExternal, recheckDomains as recheckDue, type DomainReply, type Http } from "./team-domain-external.ts"
import { nextRecheckAt } from "./domains/team-domains.ts"
import { ssoExternal } from "./team-sso-external.ts"
import { platformSsoJoin, type SsoJoin } from "./team-sso-join.ts"
import { ssoCallback, ssoMaxAgeMs, ssoSamlAcs, ssoSamlMetadata, ssoSessionConnection, ssoRedeem, ssoStart, type LoginDeps } from "./team-sso-login.ts"
import { mintHandoff, redeemHandoff, type HandoffDeps, type Minter, type RedeemAsk } from "./auth-handoff.ts"
import { stackLowReadPace, stackReadPace, stackServer, type StackServer } from "./stack-server.ts"
import { connectionForDomain } from "./domains/team-sso.ts"
import { mayEnrollServer, serverPlacementActive, type ServerEnrollRefused } from "./domains/team-servers.ts"
import { revokePairMachineJoin } from "./pair-machine-join.ts"
import { revokeInstallCerts, sshExternal, type SshCaDeps } from "./team-ssh-ca.ts"
import { vmAdminExternal } from "./team-vm-taint-admin.ts"
import { memberAdminExternal } from "./team-member-admin.ts"
import { agentKeyExternal, agentKeyOpen, agentKeyStatus, type AgentKeyDeps, type TeamAgent, type TeamSharedKey } from "./team-agent-keys.ts"
import { modelsPolicyExternal, modelsPolicyGet, type ModelsPolicyDeps } from "./team-models-policy.ts"
import { vmApiTenantOf, type VmApiTenant, type VmApiTenantPurpose } from "./team-vm-api-tenant.ts"
import { ensurePersonalTenant, personalTenantTarget, type EnsurePersonalTenantReply } from "./team-vm-api-personal.ts"
import { PersonalTenantStore } from "./team-vm-api-personal-store.ts"
import { personalTenantStack, type PersonalTenantStack } from "./team-vm-api-personal-stack.ts"
import { personalTeamIdFor, stackTeamIdFor, userIdFor } from "./domains/user.ts"
import { listMembers } from "./domains/team-members.ts"
import type { SshPresence } from "./team-ssh-presence.ts"
import { serverNetworkExternal } from "./server-network-confirm.ts"
import { hostNetworkExternal } from "./host-network-bind.ts"
import { hostNetworkTarget, hostNetworkTargetOwner } from "./host-network-target.ts"
import { vmApiConnection, vmApiOrigin } from "./cloud-vm-api-config.ts"
import { authorizeNativeDial, recheckNativeDial, type NativeDialDeps, type NativeDialPermit, type NativeDialTarget } from "./cloud-native-dial.ts"
import { vmReceiverPeers, type VmReceiverPeerTarget } from "./cloud-vm-receiver-peers.ts"
import { cleanupRemovedMembers, revokeMemberCertsNow } from "./team-member-cleanup.ts"
import { HostReplicaDrops, hostsLeavingOwner } from "./team-host-replica-drop.ts"

/** TeamDO: membership cache and the account directory of hosts (U2). */
export type { SignInRules } from "./team-sign-in-rules.ts"
/** The principal of the plain member view in event effects (no user: no own devices). */
const MEMBER_VIEW: Principal = { identity: "view:member", kind: "session" }

/** How long one confirmed solo-membership read of a personal VM tenant is reused. */
const PERSONAL_SOLO_CACHE_MS = 30_000
/**
 * A personal tenant read's inner step slower than this is logged by name. cmux-platform gives the whole read 10 s
 * (OwnerRpc.ts TEAM_TENANT_READ_TIMEOUT_MS) and answers "TeamDO's tenant read did not answer" past it, which never
 * said which of the three remote reads (UserDO, the Stack mirror, Stack's member list) failed or ran long (staging
 * cmuxterm-hq#40294, 2026-11-29 06:32Z).
 */
const PERSONAL_TENANT_STEP_SLOW_MS = 2_000

export class TeamDO extends OwnerDO<TeamState> {
  constructor(ctx: DurableObjectState, raw: RawEnv) {
    const env = envForObject(ctx, raw)
    // Members see each other's public ids and display name in events, never email,
    // Stack id, grant or token data.
    super(ctx, env, teamDomain, "team", (p) => ({
      identity: p.kind === "system" ? p.identity : (p.install ?? `user:${p.user}`),
      ...(p.kind ? { kind: p.kind } : {}),
      ...(p.user ? { user: p.user } : {}),
      ...(p.team ? { team: p.team } : {}),
      ...(p.install ? { install: p.install } : {}),
      ...(p.display_name ? { display_name: p.display_name } : {})
    }), {
      rowMode: { snapshotTable: TABLE_MEMBER, snapshotTail: 0 },
      // Row-mode events and snapshots carry only the plain member view (review P1). Admin data
      // (policy history, tokens, devices, SSO, domains) is read with team.policy.history and the admin reads.
      redact: { privateTables: TEAM_PRIVATE_TABLES, state: (state) => ({ ...teamSubscriberView(state as TeamState, MEMBER_VIEW), managed_devices: {}, device_status: {} }) }
    })
  }

  /** Members and hosts are rows ((f)); an old head moves its maps there on the first bind. */
  protected override bind(entity: string) {
    const engine = super.bind(entity)
    // The key carries the head seq: a later head that again holds maps (a rollback) migrates again.
    if (engine.currentState.members !== undefined || engine.currentState.hosts !== undefined) this.submitSystem("team.rows_migrate", {}, `rows-migrate:${engine.currentSeq}`)
    return engine
  }

  private get rows() {
    return this.boundEngine?.rows
  }

  protected read(state: TeamState, op: string, params: unknown, principal: Principal): ReadResult { return teamRead(state, op, params, principal, this.rows) }
  async aiUserLimit(entity: string, user: string): Promise<number> { return codeRunLimit(this.isBound(entity) ? this.bind(entity).currentState : undefined, this.rows, user) } // RPC from code runs: this member's AI limit only, 0 for a non-member (team-ai-limit.ts)
  async aiLimitView(entity: string, user: string, cursor?: string) { return aiLimitViewOf(this.isBound(entity) ? this.bind(entity).currentState : undefined, this.rows, entity, user, cursor) } // RPC from the team.ai_limit.get route
  override async readOp(entity: string, principal: Principal, op: string, params: unknown): Promise<ReadResult> { if (op === "team.agent_key.status") return this.isBound(entity) ? agentKeyStatus(this.agentKeyDeps(entity), principal) : { ok: false, code: "auth.forbidden", message: "not a member of this team" }; if (op === "team.models_policy.get") return this.isBound(entity) ? modelsPolicyGet(this.modelsPolicyDeps(entity), principal) : { ok: false, code: "auth.forbidden", message: "not a member of this team" }; const r = await super.readOp(entity, principal, op, params); const fenced = (r.ok && (await teamVmAccountsFence(() => this.teamVm(entity).currentInstall(entity), principal, op))) || r; return op === "team.ai_limit.get" ? withAiSpend(this.env, entity, fenced, (await import("./inference/plan.ts")).storedPlan(this.ctx.storage.sql)) : fenced }

  /** Backoff after a failed push to ConnectionDO (in memory: a restart retries at once). */
  private syncRetryAt: number | null = null
  private syncAttempts = 0

  /** Backoff after a failed run-policy push to SchedulerDO (in memory). */
  private runSyncRetryAt: number | null = null
  private runSyncAttempts = 0

  /** Wake while ConnectionDO lacks the current policy version (spec/enterprise.md 4.6) or SchedulerDO lacks the run class. */
  protected override nextWakeAt(state: TeamState, now: number): number | null {
    const base = this.nextTeamWakeAt(state, now)
    const dropAt = this.replicaDrops.nextAt(now)
    return base === null ? dropAt : dropAt === null ? base : Math.min(base, dropAt)
  }

  /** A host that left its owner loses its read replica (team-host-replica-drop.ts); the queue is SQL, the alarm retries. */
  private _replicaDrops: HostReplicaDrops | undefined
  private get replicaDrops(): HostReplicaDrops {
    return (this._replicaDrops ??= new HostReplicaDrops(this.ctx.storage.sql, (host) => {
      // The replica lives in the HostDO of the host's build space (build-space.ts).
      const env = envInSpace(this.env, parseBuildSpace(hostSpaceOf(this.rows, host)) ?? BASE_SPACE)
      return env.HOST_DO.get(env.HOST_DO.idFromName(host))
    }))
  }

  private nextTeamWakeAt(state: TeamState, now: number): number | null {
    const stackAt = this.stackSync.nextWakeAt(state, now)
    if (!state.team) return stackAt
    if (Object.keys(state.member_cleanup ?? {}).length > 0) return Math.max(now, this.cleanupRetryAt ?? now)
    if (Object.keys(state.server_revocations ?? {}).length > 0) return Math.max(now, this.revokeRetryAt ?? now)
    if (Object.keys(state.pairing_spends ?? {}).length > 0) return Math.max(now, this.spendRetryAt ?? now)
    const times = [
      this.personalTenantWakeAt(),
      nextRecheckAt(state),
      stackAt,
      integrationSyncPending(state) || releasePending(state) ? Math.max(now, this.syncRetryAt ?? now) : null,
      runSyncPending(state) ? Math.max(now, this.runSyncRetryAt ?? now) : null
    ].filter((t): t is number => t !== null)
    return times.length === 0 ? null : Math.min(...times)
  }

  /**
   * Pushes the run class of agents.allowedClasses to SchedulerDO (team-run-sync.ts), then records
   * the acknowledgement. Idempotent on both sides (keys carry the version and the bit). A failure
   * backs off and never blocks the integration push.
   */
  private async syncRunPolicy(now: number): Promise<void> {
    const state = this.boundEngine?.currentState
    if (!state?.team || !runSyncPending(state)) return
    if (this.runSyncRetryAt !== null && now < this.runSyncRetryAt) return
    const team = state.team.id
    const push = runSyncPush(state)
    try {
      const stub = this.env.SCHEDULER_DO.get(this.env.SCHEDULER_DO.idFromName(team))
      const r = await stub.applyRunPolicy(team, push)
      if (!r.ok) throw new Error(r.message ?? "refused")
      this.requireCommitted(this.submitSystem("team.policy.runs_synced", push, `runs-synced:${push.version}:${push.runs_allowed ? 1 : 0}`))
      this.runSyncAttempts = 0
      this.runSyncRetryAt = null
    } catch (e) {
      this.runSyncAttempts += 1
      this.runSyncRetryAt = now + Math.min(5 * 60_000, 1000 * 2 ** this.runSyncAttempts)
      console.error(JSON.stringify({ msg: "run policy push to SchedulerDO failed", team, error: String(e) }))
    }
  }

  /**
   * Seeds TeamPolicy from ConnectionDO's current integration policy once,
   * then pushes the integration slice only when it changed, and records the
   * acknowledged slice. Every step is idempotent (seed once, push keyed by
   * version, synced by version and hash), so a crash between steps replays.
   */
  protected override async onWake(now: number): Promise<void> {
    const personalAt = this.personalTenantWakeAt()
    if (personalAt !== null && personalAt <= now) {
      const reply = await this.ensurePersonalVmApiTenant(this.boundEntity() ?? "", false, now)
      // An answer that left the due wake time untouched would re-arm the alarm at once: park it for the next explicit create.
      if (reply.status === "unavailable" && this.personalTenantWakeAt() === personalAt) try { this.personalTenantStore.park() } catch { /* read again on the next create */ }
    }
    await this.replicaDrops.flush(now)
    // Stack re-checks, and a deleted Stack team's members leaving through team.member.remove (team-stack-sync.ts).
    if (this.boundEngine) await this.stackSync.wake(now)
    if (this.cleanupRetryAt === null || now >= this.cleanupRetryAt) this.cleanupMembers()
    if (this.revokeRetryAt === null || now >= this.revokeRetryAt) await this.flushServerRevocations(this.boundEngine?.currentState.team?.id ?? "")
    if (this.spendRetryAt === null || now >= this.spendRetryAt) await this.flushPairingSpends()
    await this.recheckDomains(now)
    try {
      await this.syncIntegration(now)
    } finally {
      // After the integration push, so a slow SchedulerDO never delays it (review P3).
      await this.syncRunPolicy(now)
    }
  }

  /** Internal Cloud service routing only: never binds an unknown team or grants VM authority. */
  async vmApiTenantState(entity: string): Promise<"unknown" | "active" | "deleted" | "invalid"> {
    if (this.boundEntity() !== null && this.boundEntity() !== entity) return "invalid"
    const state = this.boundEntity() === entity ? this.boundEngine?.currentState : undefined
    if (!state?.team) return "unknown"
    if (!vmApiTenantOf(state, entity, this.env.STACK_PROJECT_ID, "cleanup")) return "invalid"
    return state.team.deleted_at === undefined ? "active" : "deleted"
  }

  async vmApiTenant(entity: string, purpose: VmApiTenantPurpose): Promise<VmApiTenant | null> {
    const state = this.boundEntity() === entity ? this.boundEngine?.currentState : undefined
    const shared = vmApiTenantOf(state, entity, this.env.STACK_PROJECT_ID, purpose)
    if (shared || state?.team?.kind !== "personal" || state.team.id !== entity || (purpose !== "operate" && purpose !== "cleanup")) return shared
    // A remote read that failed (UserDO, the Stack mirror, Stack's member list) throws: every caller takes a throw
    // as no answer and retries (cmux-platform OwnerRpc.ts readTenant "unknown"), while null is a definite "this team
    // has no tenant", which CloudDO turns into a final create refusal ("no Cloud provider is configured on this
    // deployment") or a changed mesh route ("the creation or owner route is no longer active"). Staging's idle-pause
    // probe failed both ways on 2026-11-28 (17:49Z, 20:48Z) on its personal team. Only a definite mismatch is null.
    let intent
    try { intent = this.personalTenantStore.read() } catch { return null } // a local row that does not parse: definite
    const target = personalTenantTarget(intent, entity, this.env.STACK_PROJECT_ID)
    if (!target || !intent) return null
    if (purpose === "cleanup") return target
    if (this.personalTenantOwner(entity) !== intent.marker.user) return null
    const source = await this.personalTenantStep(entity, "stackUser", () => this.personalStackUser(intent.marker.user))
    if (source !== intent.marker.stack_user || userIdFor(this.env.STACK_PROJECT_ID, source) !== intent.marker.user) return null
    // The ordinary Stack mirror receives deletion webhooks even though this logical owner is personal.
    const canonical = stackTeamIdFor(this.env.STACK_PROJECT_ID, target.tenant)
    if (canonical === entity) return null
    const mirror = this.env.TEAM_DO.get(this.env.TEAM_DO.idFromName(canonical))
    const status = await this.personalTenantStep(entity, "mirrorState", () => mirror.vmApiTenantState(canonical))
    if (status !== "unknown" && status !== "active") return null
    // Solo membership is re-read (briefly cached), not trusted from provisioning: anyone added to the
    // tenant's Stack team could otherwise reach the owner's personal VMs through the VM API.
    return (await this.personalTenantStep(entity, "stackMembers", () => this.personalTenantSolo(target.tenant, intent.marker.stack_user))) ? target : null
  }

  /** One inner step of a personal tenant read: a throw or a slow answer is logged with its step and time, then kept. */
  private async personalTenantStep<T>(team: string, step: "stackUser" | "mirrorState" | "stackMembers", read: () => Promise<T>): Promise<T> {
    const startedAt = Date.now()
    try {
      const answer = await read()
      const ms = Date.now() - startedAt
      if (ms >= PERSONAL_TENANT_STEP_SLOW_MS) console.warn(JSON.stringify({ msg: "personal tenant read step slow", team, step, ms }))
      return answer
    } catch (e) {
      console.error(JSON.stringify({ msg: "personal tenant read step failed", team, step, ms: Date.now() - startedAt, error: e instanceof Error ? e.name : "unknown" }))
      throw e
    }
  }

  private personalSoloChecked: { readonly key: string; readonly at: number } | undefined
  /** The member-list read in flight, by key: a burst of creates shares one Stack call, and never a past answer. */
  private personalSoloReading: { readonly key: string; readonly answer: Promise<boolean> } | undefined
  private async personalTenantSolo(tenant: string, stackUser: string): Promise<boolean> {
    const key = `${tenant}\n${stackUser}`, now = Date.now()
    if (this.personalSoloChecked?.key === key && now - this.personalSoloChecked.at < PERSONAL_SOLO_CACHE_MS) return true
    this.personalSoloChecked = undefined
    if (this.personalSoloReading?.key === key) return this.personalSoloReading.answer
    const answer = this.readPersonalTenantSolo(key, tenant, stackUser, now)
    this.personalSoloReading = { key, answer }
    try { return await answer } finally { if (this.personalSoloReading?.answer === answer) this.personalSoloReading = undefined }
  }

  private async readPersonalTenantSolo(key: string, tenant: string, stackUser: string, now: number): Promise<boolean> {
    const stack = this.personalStack ?? personalTenantStack(this.env)
    if (!stack) return false
    const members = await stack.members(tenant)
    if (members.length !== 1 || members[0] !== stackUser) return false
    this.personalSoloChecked = { key, at: now }
    return true
  }

  private readonly personalTenantStore = new PersonalTenantStore(this.sqlStore)
  private personalTenantWakeAt(): number | null { try { return this.personalTenantStore.read()?.nextAt ?? null } catch { return null } }
  /** Test dependency; ordinary deployments use the existing server-key identity store. */
  personalStack: PersonalTenantStack | undefined
  private personalTenantFlight: Promise<EnsurePersonalTenantReply> | undefined
  private personalTenantOwner(entity: string): string | null {
    if (this.boundEntity() !== entity) return null
    const state = this.boundEngine?.currentState
    if (state?.team?.id !== entity || state.team.kind !== "personal" || state.team.deleted_at !== undefined) return null
    const page = listMembers(state, this.rows, undefined, 2)
    const owner = page.items.length === 1 && page.next === null && page.items[0]?.role === "owner" ? page.items[0].user : null
    return owner && personalTeamIdFor(owner) === entity ? owner : null
  }
  private async personalStackUser(user: string): Promise<string | null> {
    const stub = this.env.USER_DO.get(this.env.USER_DO.idFromName(user))
    return stub.stackUserOf(user)
  }
  /** Provisioning is a separate owner command; reads and cleanup never call it. */
  async ensureVmApiTenant(entity: string): Promise<EnsurePersonalTenantReply> {
    const shared = vmApiTenantOf(this.boundEntity() === entity ? this.boundEngine?.currentState : undefined, entity, this.env.STACK_PROJECT_ID, "operate")
    if (shared) return { status: "ready", target: shared }
    return this.ensurePersonalVmApiTenant(entity, true, Date.now())
  }
  private ensurePersonalVmApiTenant(entity: string, allowCreate: boolean, now: number): Promise<EnsurePersonalTenantReply> {
    if (!this.personalTenantOwner(entity)) return Promise.resolve({ status: "unavailable" })
    if (this.personalTenantFlight) return this.personalTenantFlight
    this.personalTenantFlight = ensurePersonalTenant({ store: this.personalTenantStore, team: entity, project: this.env.STACK_PROJECT_ID, owner: () => this.personalTenantOwner(entity), stackUserOf: (user) => this.personalStackUser(user), stack: this.personalStack ?? personalTenantStack(this.env), now, allowCreate })
      .then(async (reply) => {
        if (reply.status !== "ready") return reply
        const target = await this.vmApiTenant(entity, "operate")
        return target ? { status: "ready" as const, target } : { status: "unavailable" as const }
      })
      .finally(() => { this.personalTenantFlight = undefined; this.scheduleAlarm() })
    return this.personalTenantFlight
  }

  async cloudPolicy(entity: string) { return cloudPolicyOf(this.isBound(entity) ? this.bind(entity).currentState : undefined) } // RPC from CloudDO (CLOUD-CONNECT-ACCESS, cloud.idlePause)

  /*
   * Native network RPCs for the platform CloudDO (cmux-platform). Each answer is pinned to the
   * caller's live install grant (UserDO networkIdentity) and to this team's current hosts, members
   * and policy; there is no await between the final state checks and the answer.
   */
  /**
   * The UserDO that holds `install`: TeamDO is one object for every build, but an install lives in the UserDO of the
   * build space its host was enrolled from (TABLE_HOST_SPACE, build-space.ts). An install with no host is nightly
   * and stable's.
   */
  private installUser(user: string, install: string) {
    const host = this.rows?.get<{ host: string }>(TABLE_HOST_BY_INSTALL, install)?.row.host
    const env = envInSpace(this.env, parseBuildSpace(host === undefined ? "" : hostSpaceOf(this.rows, host)) ?? BASE_SPACE)
    return env.USER_DO.get(env.USER_DO.idFromName(user))
  }
  /** networkIdentities across build spaces: one call per space, answers in the order asked. */
  private async installIdentities(user: string, entries: ReadonlyArray<{ install: string; grant: string }>, entity: string) {
    const out = new Array<Awaited<ReturnType<ReturnType<TeamDO["installUser"]>["networkIdentities"]>>[number]>(entries.length)
    const bySpace = new Map<string, Array<number>>()
    entries.forEach((e, i) => {
      const host = this.rows?.get<{ host: string }>(TABLE_HOST_BY_INSTALL, e.install)?.row.host
      const space = host === undefined ? "" : hostSpaceOf(this.rows, host)
      bySpace.set(space, [...(bySpace.get(space) ?? []), i])
    })
    for (const indexes of bySpace.values()) {
      const answers = await this.installUser(user, entries[indexes[0]!]!.install).networkIdentities(user, indexes.map((i) => entries[i]!), entity)
      indexes.forEach((i, j) => (out[i] = answers[j]!))
    }
    return out
  }
  private networkIdentity(entity: string) {
    return (user: string, install: string, grant: string) => this.installUser(user, install).networkIdentity(user, install, grant, entity)
  }
  private nativeDialDeps(entity: string): NativeDialDeps | null {
    if (!this.isBound(entity)) return null
    const engine = this.bind(entity)
    return { team: entity, project: this.env.STACK_PROJECT_ID, origin: this.env.CLOUD_VM_API_ORIGIN,
      state: () => engine.currentState, rows: engine.rows, tenant: () => this.vmApiTenant(entity, "operate"), http: this.http, now: Date.now,
      identity: this.networkIdentity(entity), allowed: () => cloudPolicyOf(engine.currentState).connect_services }
  }
  /** A fresh one-use device proof joined to this install's own Native VM permissions (cloud.machine.link_token on a Native VM). */
  async authorizeCloudDial(entity: string, p: Principal, target: NativeDialTarget, proof: unknown, services: ReadonlyArray<string>) {
    const deps = this.nativeDialDeps(entity)
    return deps ? authorizeNativeDial(deps, p, target, proof, services) : { ok: false as const, code: "auth.forbidden", message: "no active team network owner" }
  }
  /** Recheck a permit after signing; false unless the same grant, host, key, tenant and services still hold. */
  async recheckCloudDial(entity: string, p: Principal, permit: NativeDialPermit): Promise<boolean> {
    const deps = this.nativeDialDeps(entity)
    return deps ? recheckNativeDial(deps, p, permit) : false
  }
  /** The Native receiver policy's peers joined to live hosts, owners, grants and team policy (cloud.vm.network_policy). */
  async vmReceiverPeers(entity: string, target: VmReceiverPeerTarget) {
    if (!this.isBound(entity)) return null
    const engine = this.bind(entity)
    return vmReceiverPeers({ team: entity, project: this.env.STACK_PROJECT_ID, origin: () => this.env.CLOUD_VM_API_ORIGIN,
      state: () => engine.currentState, rows: engine.rows, tenant: () => this.vmApiTenant(entity, "operate"), now: Date.now,
      allowed: () => cloudPolicyOf(engine.currentState).connect_services, identity: this.networkIdentity(entity),
      identities: (user, entries) => this.installIdentities(user, entries, entity)
    }, target)
  }
  /** host.network.target for the platform route (cmux-platform NativeNetwork Target.ts); the caller passes the grant classes it verified. */
  async hostNetworkTarget(entity: string, p: Principal, params: unknown): Promise<ReadResult> {
    if (!this.isBound(entity)) return { ok: false, code: "auth.forbidden", message: "no active team network owner" }
    const engine = this.bind(entity)
    return hostNetworkTarget({
      team: entity, project: this.env.STACK_PROJECT_ID, connection: () => vmApiConnection(this.env), revision: () => String(engine.currentSeq),
      state: () => engine.currentState, rows: engine.rows, tenant: () => this.vmApiTenant(entity, "operate"), http: this.http, now: Date.now,
      identity: (user, install, grant) => this.installUser(user, install).readIdentity(user, install, grant)
    }, p, params)
  }
  /** Verify the Native network owner without reading the mesh. cmux-platform performs that read with its creator key. */
  async hostNetworkTargetOwner(entity: string, p: Principal, params: unknown) {
    if (!this.isBound(entity)) return { ok: false as const, code: "auth.forbidden", message: "no active team network owner" }
    const engine = this.bind(entity)
    return hostNetworkTargetOwner({
      team: entity, project: this.env.STACK_PROJECT_ID, origin: () => vmApiOrigin(this.env), revision: () => String(engine.currentSeq),
      state: () => engine.currentState, rows: engine.rows, tenant: () => this.vmApiTenant(entity, "operate"), now: Date.now,
      identity: (user, install, grant) => this.installUser(user, install).readIdentity(user, install, grant)
    }, p, params)
  }
  /** RPC from SchedulerDO (fail closed): the run class as TeamDO would push it now. */
  async runPolicy(entity: string): Promise<{ version: number; runs_allowed: boolean }> {
    return runSyncPush(this.bind(entity).currentState)
  }

  private async syncIntegration(now: number): Promise<void> {
    const engine = this.boundEngine
    let state = engine?.currentState
    if (!state?.team || (!integrationSyncPending(state) && !releasePending(state))) return
    if (this.syncRetryAt !== null && now < this.syncRetryAt) return
    const team = state.team.id
    const stub = this.env.CONNECTION_DO.get(this.env.CONNECTION_DO.idFromName(team))
    try {
      if (releasePending(state)) {
        // An admin released the SSO/MDM lock (audited in team.integration.release_lock). ConnectionDO's
        // lock notice then comes back through integrationLockChanged and TeamDO pushes its policy.
        const request = state.integration_release_requested ?? 0
        const r = (await stub.releaseManagedLock(team, state.integration_release_by ?? `team_policy:release:${request}`, `release-lock:${team}:${request}`)) as { ok: boolean; message?: string }
        if (!r.ok) throw new Error(`release refused: ${r.message}`)
        this.requireCommitted(this.submitSystem("team.integration.release_done", { request }, `release-done:${request}`))
        state = this.boundEngine!.currentState
        if (!integrationSyncPending(state)) return this.resetSyncBackoff()
      }
      if (!state.integration_seeded) {
        const adopted = (await stub.adoptIntegrationPolicy(team)) as { ok: true; policy: IntegrationFields; managed_by: "sso" | "mdm" | null } | { ok: false; message: string }
        if (!adopted.ok) throw new Error(`adopt refused: ${adopted.message}`)
        this.requireCommitted(this.submitSystem("team.policy.integration_seed", { policy: adopted.policy, managed_by: adopted.managed_by }, `integration-seed:v2:${team}`))
        state = this.boundEngine!.currentState
        if (!state.integration_seeded) throw new Error("seed did not commit")
        if (!integrationSyncPending(state)) return this.resetSyncBackoff()
      }
      const policy = currentPolicy(state)
      const slice = integrationSlice(policy.values)
      // The same version is pushed again after a lock change, so keys carry ConnectionDO's lock version.
      const lockVersion = state.integration_lock_version ?? 0
      const lockEpoch = state.integration_lock_epoch ?? ""
      const r = (await stub.applyTeamPolicy(team, { policy: slice, applied_by: `team_policy:v${policy.version}` }, `team-policy:v4:${team}:v${policy.version}:${lockEpoch}:l${lockVersion}`)) as { ok: boolean; message?: string; managed_by: "sso" | "mdm" | null }
      if (!r.ok) throw new Error(r.message ?? "refused")
      // Under an SSO or MDM lock nothing changed in ConnectionDO; the version is still settled (no retry loop) and reported.
      this.requireCommitted(this.submitSystem("team.policy.integration_synced", { version: policy.version, slice_hash: sliceHash(slice), managed_by: r.managed_by, lock_version: lockVersion, lock_epoch: lockEpoch }, `integration-synced:v5:${policy.version}:${lockEpoch}:l${lockVersion}`))
      this.resetSyncBackoff()
    } catch (e) {
      this.syncAttempts += 1
      this.syncRetryAt = now + Math.min(5 * 60_000, 1000 * 2 ** this.syncAttempts)
      throw e
    }
  }

  /** Weekly DNS re-check of verified domains (spec 3.4; team-domain-external.ts recheckDomains). */
  private async recheckDomains(now: number) {
    const state = this.boundEngine?.currentState
    if (state?.team) await recheckDue({ state, team: state.team.id, http: this.http, domainStub: (d) => this.env.DOMAIN_DO.get(this.env.DOMAIN_DO.idFromName(d)), current: () => this.boundEngine!.currentState, commit: (op, params, key) => this.requireCommitted(this.submitSystem(op, params, key)) }, now)
  }

  /** A member removal settles their SSH certificates and hosts in the same turn (the alarm retries; team-member-cleanup.ts). */
  protected override afterOp(_principal: Principal, op: string, frames: ReadonlyArray<OwnerFrame>) {
    const leaving = hostsLeavingOwner(op, frames)
    if (leaving.length > 0) {
      this.replicaDrops.queue(leaving, Date.now())
      // The alarm is armed before the call, so an eviction during it still retries.
      this.scheduleAlarm()
      this.ctx.waitUntil(this.replicaDrops.flush(Date.now()).finally(() => this.scheduleAlarm()))
    }
    if (op === "team.member.remove") this.cleanupMembers()
    // A removed server's pairing is spent after whichever path committed the removal (HTTP or a socket); the alarm retries.
    if (op !== "server.pairing.spent" && Object.keys(this.boundEngine?.currentState.pairing_spends ?? {}).length > 0) {
      this.scheduleAlarm()
      this.ctx.waitUntil(this.flushPairingSpends().finally(() => this.scheduleAlarm()))
    }
    // A member who left (or a team Stack deleted) loses its sockets here now; CloudDO closes its own from the outbox (review P1-2).
    const v = (frames.find((f) => f.t === "result") as { value?: { user?: string; removed?: boolean; deleted?: boolean } } | undefined)?.value
    if (op === "team.member.remove" && v?.removed && v.user) this.closeSockets((p) => p.user === v.user, "left the team")
    if (op === "team.stack_mirror" && v?.deleted) this.closeSockets((p) => p.kind !== "system", "team deleted")
  }

  private cleanupMembers() {
    const engine = this.boundEngine
    if (!engine) return
    try {
      cleanupRemovedMembers({ state: () => this.boundEngine!.currentState, rows: engine.rows, sql: this.ctx.storage.sql, now: () => Date.now(), submitSystem: (op, params, key) => this.submitSystem(op, params, key), stackProjectId: this.env.STACK_PROJECT_ID })
      this.cleanupAttempts = 0
      this.cleanupRetryAt = null
    } catch (e) {
      // The removal is committed either way; the alarm retries with backoff until the cleanup commits.
      this.cleanupAttempts += 1
      this.cleanupRetryAt = Date.now() + Math.min(5 * 60_000, 1000 * 2 ** this.cleanupAttempts)
      console.error(JSON.stringify({ msg: "member cleanup failed", error: String(e) }))
    }
  }

  /** Backoff after a failed member cleanup (in memory: a restart retries at once). */
  private cleanupRetryAt: number | null = null
  private cleanupAttempts = 0

  /** A rejected system op must back off, not re-fire the alarm at once (review P2-1). */
  private requireCommitted(res: { frames: ReadonlyArray<OwnerFrame> }) {
    const rej = res.frames.find((f) => f.t === "reject")
    if (rej && rej.t === "reject") throw new Error(`${rej.code}: ${rej.message}`)
  }

  private resetSyncBackoff() {
    this.syncAttempts = 0
    this.syncRetryAt = null
  }

  protected override subscriberView(state: TeamState, principal: Principal): unknown {
    return teamSubscriberView(state, principal, this.rows)
  }

  protected override mayReceive(state: TeamState, event: EventFrame, principal: Principal): boolean {
    return teamEventVisible(state, event, principal, this.rows)
  }

  /**
   * RPC from ConnectionDO: its SSO/MDM lock changed (appeared, changed source,
   * released). Recorded by version, so a late or repeated notice changes nothing.
   */
  async integrationLockChanged(team: string, managedBy: "sso" | "mdm" | null, version: number, epoch: string): Promise<{ ok: boolean; message?: string }> {
    this.bind(team)
    const res = this.submitSystem("team.policy.integration_lock", { managed_by: managedBy, version, epoch }, `integration-lock:${epoch}:${version}`)
    const rej = res.frames.find((f) => f.t === "reject")
    return rej && rej.t === "reject" ? { ok: false, message: rej.message } : { ok: true }
  }

  /** Outbound fetch for DNS over HTTPS; tests replace it. */
  http: Http = (r) => fetch(r)

  /** RPC from the Worker: domain.verify and domain.release (DNS and DomainDO, then a system op). */
  async domainOp(entity: string, principal: Principal, frame: { op: string; params: unknown; idempotency_key: string }): Promise<DomainReply> {
    const engine = this.bind(entity)
    return domainExternal(
      {
        state: engine.currentState,
        rows: engine.rows,
        team: entity,
        stream: engine.stream,
        http: this.http,
        domainStub: (domain) => this.env.DOMAIN_DO.get(this.env.DOMAIN_DO.idFromName(domain)),
        submitSystem: (op, params, key) => this.submitSystem(op, params, key),
        now: Date.now()
      },
      principal,
      frame
    )
  }

  /** RPC from the Worker: sso.connection.set_secret and sso.connection.activate (sealing, OIDC discovery). */
  async ssoOp(entity: string, principal: Principal, frame: { op: string; params: unknown; idempotency_key: string }): Promise<DomainReply> {
    const engine = this.bind(entity)
    return ssoExternal(
      {
        state: engine.currentState,
        rows: engine.rows,
        team: entity,
        stream: engine.stream,
        http: this.http,
        kek: this.env.INTEGRATIONS_KEK,
        sql: this.ctx.storage.sql,
        submitSystem: (op, params, key) => this.submitSystem(op, params, key)
      },
      principal,
      frame
    )
  }

  /** RPC from the Worker: team_vm.ssh_cert.challenge, team_vm.ssh_cert, team_vm.ssh_cert.revoke and team_vm.ssh_ca.rotate (the team SSH CA, team-ssh-ca.ts). */
  async sshOp(entity: string, principal: Principal, frame: { op: string; params: unknown; idempotency_key: string }): Promise<DomainReply> {
    // The presence device is the requester's own, so its UserDO is in the requester's build space (build-space.ts).
    return sshExternal({ ...this.sshDeps(entity), presence: this.presenceOwner(entity, principal.build_space ?? "") }, principal, frame)
  }

  /** The daemon confirms only its existing approved reservation; no policy or role is activated. */
  async serverNetworkConfirm(entity: string, principal: Principal, frame: { op: string; params: unknown; idempotency_key: string }): Promise<DomainReply> {
    const engine = this.bind(entity)
    return serverNetworkExternal({
      team: entity, project: this.env.STACK_PROJECT_ID, origin: this.env.CLOUD_VM_API_ORIGIN, stream: engine.stream,
      state: () => this.boundEngine?.currentState ?? engine.currentState, rows: engine.rows, tenant: () => this.vmApiTenant(entity, "operate"), http: this.http, now: Date.now,
      key: (user, install, grant) => this.installUser(user, install).serverKey(user, install, grant, entity),
      submitSystem: (op, params, key) => this.submitSystem(op, params, key)
    }, principal, frame)
  }

  /** A client can bind only its own device host; daemon approval stays separate. */
  async hostNetworkBind(entity: string, principal: Principal, frame: { op: string; params: unknown; idempotency_key: string; expected_revision?: string }): Promise<DomainReply> {
    const engine = this.bind(entity)
    return hostNetworkExternal({
      team: entity, project: this.env.STACK_PROJECT_ID, origin: this.env.CLOUD_VM_API_ORIGIN, stream: engine.stream,
      state: () => this.boundEngine?.currentState ?? engine.currentState, rows: engine.rows, tenant: () => this.vmApiTenant(entity, "operate"), http: this.http, now: Date.now,
      key: (user, install, grant) => this.installUser(user, install).deviceKey(user, install, grant),
      submitSystem: (op, params, key, revision) => this.submitSystem(op, params, key, undefined, revision)
    }, principal, frame)
  }

  /** The team SSH CA's view of this object (team-ssh-ca.ts). */
  private sshDeps(entity: string): SshCaDeps {
    const engine = this.bind(entity)
    return {
      state: () => this.boundEngine?.currentState ?? engine.currentState,
      rows: engine.rows,
      team: entity,
      stream: engine.stream,
      kek: this.env.INTEGRATIONS_KEK,
      sql: this.ctx.storage.sql,
      now: () => Date.now(),
      submitSystem: (op, params, key) => this.submitSystem(op, params, key),
      running: this.sshRunning,
      vmTaint: () => this.teamVm(entity).taintStatus(entity)
    }
  }

  /** cx-q4f3: team_vm.taint.accept, team_vm.rebuild, team_vm.retired.delete (team-vm-taint-admin.ts). */
  async vmAdminOp(entity: string, principal: Principal, frame: { op: string; params: unknown; idempotency_key: string }): Promise<DomainReply> { return vmAdminExternal({ ...this.sshDeps(entity), teamVm: this.teamVm(entity) }, principal, frame) }
  async memberAdminOp(entity: string, principal: Principal, frame: { op: string; params: unknown; idempotency_key: string }): Promise<DomainReply> { return memberAdminExternal({ ...this.sshDeps(entity), stackProjectId: this.env.STACK_PROJECT_ID, stack: this.stack ?? stackServer(this.env) }, principal, frame) }
  /** RPC from the Worker: team.agent_key.set and team.agent_key.remove (team-agent-keys.ts; the key only in this request). */
  async agentKeyOp(entity: string, principal: Principal, frame: { op: string; params: unknown; idempotency_key: string }): Promise<DomainReply> { return agentKeyExternal(this.agentKeyDeps(entity), principal, frame) }
  /** RPC from the model route only (resolveTeamSharedKey; cmux-platform through its TEAM_DO binding): the team's shared key, or null. Never a client read. */
  async agentKeyResolve(entity: string, agent: TeamAgent, user?: string): Promise<TeamSharedKey | null> { return this.isBound(entity) ? agentKeyOpen(this.agentKeyDeps(entity), agent, user) : null } // an unknown team has no key, and asking creates no storage
  private agentKeyDeps(entity: string): AgentKeyDeps {
    const engine = this.bind(entity)
    return { state: () => this.boundEngine?.currentState ?? engine.currentState, rows: engine.rows, team: entity, stream: engine.stream, env: this.env, http: this.http, sql: this.ctx.storage.sql, now: () => Date.now(), submitSystem: (op, params, key) => this.submitSystem(op, params, key) }
  }
  /** RPC from the Worker: team.models_policy.set (team-models-policy.ts; a side table beside the agent keys). */
  async modelsPolicyOp(entity: string, principal: Principal, frame: { op: string; params: unknown; idempotency_key: string }): Promise<DomainReply> { return modelsPolicyExternal(this.modelsPolicyDeps(entity), principal, frame) }
  private modelsPolicyDeps(entity: string): ModelsPolicyDeps {
    const engine = this.bind(entity)
    return { state: () => this.boundEngine?.currentState ?? engine.currentState, rows: engine.rows, team: entity, stream: engine.stream, sql: this.ctx.storage.sql, now: () => Date.now(), submitSystem: (op, params, key) => this.submitSystem(op, params, key) }
  }
  private teamVm = (team: string) => this.env.TEAM_VM_DO.get(this.env.TEAM_VM_DO.idFromName(team))

  /** SSH CA requests running in this instance (team-ssh-ca.ts); a reset object starts with none, so its stored requests resume. */
  private readonly sshRunning = new Set<string>()

  /** The person's UserDO checks presence proofs (keys, nonces, App Attest counters live there); tests replace it. */
  /** The UserDO that holds a requester's presence device: the one of the requester's build space. */
  presenceUser = (user: string, space: string) => {
    const env = envInSpace(this.env, parseBuildSpace(space) ?? BASE_SPACE)
    return env.USER_DO.get(env.USER_DO.idFromName(user))
  }
  presenceOwner = (team: string, space = ""): SshPresence => {
    // Challenge and assert go to the same UserDO (a challenge made in one space is only provable there).
    const user = (id: string) => this.presenceUser(id, space)
    return {
      challenge: (id, install, purpose) => user(id).presenceChallenge(id, team, install, purpose),
      assert: (id, proof, purpose) => user(id).presenceAssert(id, team, proof, purpose)
    }
  }

  /**
   * RPC from UserDO only (S4): `user` revoked `install`. Every unexpired team SSH certificate of
   * that install (and only that user's) goes into the KRL, and the install gets no new one.
   */
  async revokeInstallCerts(entity: string, user: string, install: string): Promise<{ ok: boolean; revoked: Array<number> }> {
    // A team that never existed here issued nothing; never create its storage for a notice (cx-44j.50).
    if (!this.isBound(entity)) return { ok: true, revoked: [] }
    const certs = await revokeInstallCerts(this.sshDeps(entity), user, install)
    // UserDO revoked this install, by any path (a server's own `install.sign_out` from `cmux server unpair`
    // included), and retries this notice until it is confirmed: a server host it enrolled leaves too.
    const engine = this.bind(entity)
    if (hostByInstall(engine.currentState, engine.rows, install)?.kind === "server") {
      const res = this.submitSystem("server.signed_out", { install }, `server-signed-out:${install}`)
      if (!res.frames.some((f) => f.t === "result")) return { ok: false, revoked: certs.revoked }
    }
    return certs
  }

  /**
   * RPC from sign-in discovery (unauthenticated): whether this team serves
   * `domain` through an active connection. Answers only yes or no, never the
   * team or the connection, so discovery does not enumerate customers.
   */
  async ssoDiscover(entity: string, domain: string): Promise<{ sso: boolean }> {
    const engine = this.boundEngine ?? this.bind(entity)
    return { sso: Boolean(connectionForDomain(engine.currentState, domain)) }
  }

  /** Sign-in rules of this team for one user (enterprise P17-4; team-sign-in-rules.ts); read by the Worker, cached briefly. */
  async signInRules(entity: string, user: string, domain?: string): Promise<SignInRules> {
    return signInRulesOf(this.bind(entity).currentState, this.rows, user, domain)
  }

  /** Whether this team's SSO created the Stack session `refreshTokenId` for `stackUser` (sso.enforce, P17-4). */
  async ssoSession(entity: string, refreshTokenId: string, stackUser: string): Promise<boolean> {
    const state = this.bind(entity).currentState
    const connection = ssoSessionConnection(this.ctx.storage.sql, refreshTokenId, stackUser, Date.now(), ssoMaxAgeMs(state))
    // A disabled or deleted connection ends its sessions' standing.
    return connection !== undefined && state.sso_connections?.[connection]?.state === "active"
  }

  /**
   * RPC from the Worker before a host replica socket (host-replica/wire.ts): the install that
   * enrolled the host publishes; its owner's other sessions and installs read; anyone else nothing.
   * A chief token (principal.agent) gets nothing in this slice: no chief needs the replica yet.
   */
  async hostReplicaRole(entity: string, host: string, principal: Principal): Promise<"publisher" | "reader" | null> {
    if (!this.isBound(entity) || !principal.user || principal.agent) return null
    const record = hostOf(this.bind(entity).currentState, this.rows, host)
    // Another build's host has no replica for this build (build-space.ts): its HostDO is in that build's space.
    if (record && !hostInSpace(this.rows, record.id, principal)) return null
    // An orphaned host (its owner left the team) has no owner to read it until a team owner reassigns it.
    if (!record || record.owner_user !== principal.user || record.orphaned) return null
    // A removed member's hosts are orphaned by the cleanup a moment later; no socket opens in between.
    if (!memberOf(this.bind(entity).currentState, this.rows, principal.user)) return null
    return principal.kind === "install" && principal.install === record.enrolled_by ? "publisher" : "reader"
  }
  async serverPlacementActive(entity: string, host: string, install: string): Promise<boolean> { return this.isBound(entity) && serverPlacementActive(this.bind(entity).currentState, this.rows, host, install) } // RPC from UserDO.installGrant (placed chief): enrolled here, no revocation pending
  /** May this signed-in principal add a server to this team? An early refusal before the approval writes anything. */
  /** RPC from TeamVmDO's bind (vm-image.md 6b): the owner whose UserDO holds the team VM's install. */
  async teamVmInstallOwner(entity: string): Promise<string | null> {
    const state = this.bind(entity).currentState
    return state.team?.id === entity ? (firstOwner(state, this.rows) ?? null) : null
  }

  async canEnrollServer(entity: string, principal: Principal): Promise<boolean> {
    return principal.kind === "session" && !principal.agent && Boolean(principal.user) && mayEnrollServer(this.bind(entity).currentState, principal.user, this.rows)
  }

  /**
   * RPC from the Worker's `server.pair.approve` route (plans/cmux-next/server.md 6.2),
   * after UserDO registered the server's install. `server.enrolled` checks the
   * approver's role in the same commit as the host; when the role is gone it
   * commits a refusal and the install's revocation instead, which this call
   * pushes to UserDO at once (the alarm retries). Keyed by the pairing code, so
   * a retried approval replays the same host or the same refusal.
   */
  async enrollServer(
    entity: string,
    principal: Principal,
    params: { install: string; name: string; platform: string; wg_public_key: string; network?: typeof ServerNetworkReservation.Type; machine_join_token?: string; pairing?: { pairing_object: string; invite_object: string | null } },
    idempotencyKey: string
  ): Promise<{ ok: true; host: string } | { ok: false; code: string; message: string; refused?: true }> {
    this.bind(entity)
    if (principal.kind !== "session" || principal.agent || !principal.user) return { ok: false, code: "auth.forbidden", message: "only a signed-in user may approve a server" }
    const { pairing, ...enrolled } = params
    // The approver's build space: the server's install sits in that space's UserDO (build-space.ts).
    const res = this.submitSystem("server.enrolled", { ...enrolled, owner_user: principal.user, approved_by: principal.user, ...(principal.build_space ? { space: principal.build_space } : {}) }, idempotencyKey)
    const reply = res.frames.find((f) => f.t === "result" || f.t === "reject")
    if (!reply || reply.t !== "result") return { ok: false, code: reply && reply.t === "reject" ? reply.code : "owner.unreachable", message: reply && reply.t === "reject" ? reply.message : "no reply" }
    const value = reply.value as { id: string } | ServerEnrollRefused
    if ("refused" in value) {
      // Push this install's revocation now unless pushes are backing off; the alarm retries the rest.
      if (this.revokeRetryAt === null || Date.now() >= this.revokeRetryAt) await this.flushServerRevocations(entity, value.install)
      return { ok: false, code: "auth.forbidden", message: value.message, refused: true }
    }
    // Keep the pairing that made it, so a revoke can spend its code and invite. Best effort: a lost
    // record only means a later revoke leaves those to expire on their own (minutes).
    if (pairing) {
      try {
        this.submitSystem("server.pairing.recorded", { host: value.id, install: params.install, pairing_object: pairing.pairing_object, invite_object: pairing.invite_object }, `${idempotencyKey}:pairing`)
      } catch (e) {
        console.error(JSON.stringify({ msg: "server pairing record failed", host: value.id, error: String(e) }))
      }
    }
    return { ok: true, host: value.id }
  }

  /** Backoff after a failed pairing spend (in memory: a restart retries at once). */
  private spendRetryAt: number | null = null
  private spendAttempts = 0

  /**
   * Spends every queued pairing of a removed server (its PairingDO record is refused `revoked`, its
   * invite voided `revoked`; both idempotent), then records it. Run after the removal's commit and by
   * the alarm until it succeeds, whichever path (HTTP or a socket) committed the removal.
   */
  async flushPairingSpends(entity?: string): Promise<void> {
    if (entity) this.bind(entity)
    // One pass at a time, each after the one before: a caller always gets a pass that saw its own removal.
    const pass = this.spendChain.then(() => this.spendQueued())
    this.spendChain = pass.catch(() => {})
    return pass
  }

  private spendChain: Promise<void> = Promise.resolve()

  private async spendQueued(): Promise<void> {
    const spends = Object.entries(this.boundEngine?.currentState.pairing_spends ?? {})
    let failed = false
    for (const [host, ref] of spends) {
      try {
        await revokeServerPairing(this.env, ref)
        this.requireCommitted(this.submitSystem("server.pairing.spent", { host }, `server-pairing-spent:${host}`))
      } catch (e) {
        failed = true
        console.error(JSON.stringify({ msg: "server pairing spend failed", host, error: String(e) }))
      }
    }
    if (failed) {
      this.spendAttempts += 1
      this.spendRetryAt = Date.now() + Math.min(5 * 60_000, 1000 * 2 ** this.spendAttempts)
    } else {
      this.spendAttempts = 0
      this.spendRetryAt = null
    }
  }

  /** The owner's UserDO for revocation pushes; tests replace it to fail the RPC. */
  userOwner = (user: string, space = ""): { revokeByTeam(entity: string, team: string, install: string, by: string, idempotencyKey: string): Promise<unknown> } => {
    // A dev build's server install is in its space's UserDO; TeamDO is shared, so it names that space (build-space.ts).
    const env = envInSpace(this.env, parseBuildSpace(space) ?? BASE_SPACE)
    return env.USER_DO.get(env.USER_DO.idFromName(user))
  }

  /** The platform revoke of a paired server's machine (pair-machine-join.ts); tests replace it. */
  machineJoins = (team: string, joinTokenId: string): Promise<"done" | "retry"> => revokePairMachineJoin(this.env, { team, join_token_id: joinTokenId })

  /** Backoff after a failed revocation push (in memory: a restart retries at once). */
  private revokeRetryAt: number | null = null
  private revokeAttempts = 0

  /**
   * Pushes every pending server install revocation to its owner's UserDO
   * (`install.revoke_by_team`, which also closes the install's sockets), then
   * records the confirmation. Called by the Worker right after `server.revoke`
   * and by the alarm until it succeeds (`only`: one install, after a refused
   * enrollment). Returns the installs revoked now.
   */
  async flushServerRevocations(entity: string, only?: string): Promise<{ revoked: Array<string> }> {
    if (!entity) return { revoked: [] }
    const engine = this.bind(entity)
    const pending = Object.values(engine.currentState.server_revocations ?? {}).filter((r) => only === undefined || r.install === only)
    const revoked: Array<string> = []
    for (const r of pending) {
      const user = this.userOwner(r.owner_user, r.space)
      let res: { ok: boolean; code?: string }
      try {
        res = (await user.revokeByTeam(r.owner_user, entity, r.install, r.by, `team-revoke:${entity}:${r.install}`)) as { ok: boolean; code?: string }
      } catch (e) {
        // A thrown RPC keeps the item in the retried set and never stops the rest of onWake.
        res = { ok: false, code: `rpc:${String(e)}` }
      }
      // Done or permanently impossible (not bound, unknown): stop retrying either way; failures are logged.
      if (!res.ok && res.code !== "auth.forbidden" && res.code !== "selector.not_found") {
        this.revokeAttempts += 1
        this.revokeRetryAt = Date.now() + Math.min(5 * 60_000, 1000 * 2 ** this.revokeAttempts)
        console.error(JSON.stringify({ msg: "server install revocation failed", install: r.install, code: res.code }))
        continue
      }
      if (!res.ok) console.error(JSON.stringify({ msg: "server install revocation refused", install: r.install, code: res.code }))
      // The machine its approval minted goes too (as `cmux machine revoke`); an outage keeps the item for the retry.
      if (r.machine_join_token) {
        let machine: "done" | "retry"
        try {
          machine = await this.machineJoins(entity, r.machine_join_token)
        } catch {
          machine = "retry"
        }
        if (machine === "retry") {
          this.revokeAttempts += 1
          this.revokeRetryAt = Date.now() + Math.min(5 * 60_000, 1000 * 2 ** this.revokeAttempts)
          console.error(JSON.stringify({ msg: "server machine revocation failed", install: r.install }))
          if (res.ok) revoked.push(r.install)
          continue
        }
      }
      this.requireCommitted(this.submitSystem("server.install_revoked", { install: r.install }, `server-install-revoked:${r.install}`))
      if (res.ok) revoked.push(r.install)
    }
    if (Object.keys(this.boundEngine?.currentState.server_revocations ?? {}).length === 0) {
      this.revokeAttempts = 0
      this.revokeRetryAt = null
    }
    return { revoked }
  }

  /** Stack server access for SSO sign-in, and the shared pace of its webhook reads; tests replace them. */
  /** Tests only: replaces the carry RPC to the owner's personal TeamDO (team-grant-carry.ts). */
  carryTo: ((personalTeam: string, fromTeam: string, vmPlan: string) => Promise<void>) | undefined = undefined
  stack: StackServer | undefined = undefined; stackPace: (() => Promise<boolean>) | undefined = undefined; stackLowPace: (() => Promise<boolean>) | undefined = undefined

  /** Tests only: replaces the JIT join on cmux-platform after an SSO sign-in (team-sso-join.ts). */
  ssoJoin: ((team: string, accessToken: string) => Promise<SsoJoin>) | undefined = undefined
  private loginDeps(entity: string): LoginDeps {
    const engine = this.bind(entity)
    return {
      state: engine.currentState,
      team: entity,
      sql: this.ctx.storage.sql,
      http: this.http,
      kek: this.env.INTEGRATIONS_KEK,
      stack: this.stack ?? stackServer(this.env),
      now: Date.now(),
      submitSystem: (op, params, key) => this.submitSystem(op, params, key),
      join: (accessToken) => (this.ssoJoin ?? ((t, a) => platformSsoJoin(this.env.PLATFORM, this.env.CLOUD_API_ORIGIN ?? "https://platform", t, a)))(entity, accessToken)
    }
  }

  /** RPCs from the unauthenticated SSO routes (sso-routes.ts). */
  async ssoStart(entity: string, email: string, callbackBase: string, returnTo: string, clientChallenge: string) {
    return ssoStart(this.loginDeps(entity), email, callbackBase, returnTo, clientChallenge)
  }

  async ssoCallback(entity: string, state: string, code: string, pathConnection: string, iss: string | null) {
    return ssoCallback(this.loginDeps(entity), state, code, pathConnection, iss)
  }

  async ssoSamlAcs(entity: string, relayState: string, samlResponse: string, pathConnection: string, origin: string) {
    return ssoSamlAcs(this.loginDeps(entity), relayState, samlResponse, pathConnection, origin)
  }

  async ssoSamlMetadata(entity: string, connection: string, origin: string) {
    return ssoSamlMetadata(this.bind(entity).currentState, entity, connection, origin) ?? null
  }

  async ssoRedeem(entity: string, code: string, clientVerifier: string) {
    this.bind(entity)
    return ssoRedeem(this.ctx.storage.sql, this.env.INTEGRATIONS_KEK, entity, code, clientVerifier, Date.now())
  }

  private handoffDeps(entity: string): HandoffDeps {
    const engine = this.bind(entity)
    return {
      state: engine.currentState,
      team: entity,
      sql: this.ctx.storage.sql,
      stack: this.stack ?? stackServer(this.env),
      now: Date.now(),
      submitSystem: (op, params, key) => this.submitSystem(op, params, key)
    }
  }

  /** RPCs from the sign-in hand-off routes (auth-handoff-routes.ts), on the person's personal team only. */
  async authHandoffMint(entity: string, minter: Minter) {
    if (entity !== personalTeamIdFor(minter.user)) return { ok: false as const, code: "auth_handoff.no_account" as const, message: "not this person's team" }
    return mintHandoff(this.handoffDeps(entity), minter)
  }

  async authHandoffRedeem(entity: string, ask: RedeemAsk) {
    return redeemHandoff(this.handoffDeps(entity), ask)
  }

  /** Home reach (home-reach.ts): which of `targets` (at most HOME_REACH_MAX_TARGETS) share this team with `adder`. Never binds a team it does not serve. */
  async homeCoMembers(entity: string, adder: string, targets: ReadonlyArray<string>): Promise<Array<{ user: string; display_name: string }>> {
    return this.boundEntity() === entity ? homeCoMembersOf(this.bind(entity).currentState, this.rows, adder, targets) : []
  }

  /** RPC from the Worker (team-select.ts): the user's role in this live team with its name and kind, or null. Never creates a team. */
  async membership(entity: string, user: string): Promise<{ role: string; display_name: string; kind: "personal" | "stack" } | null> {
    const state = this.isBound(entity) ? this.bind(entity).currentState : undefined
    const role = state?.team?.id === entity && state.team.deleted_at === undefined ? roleOf(state, this.rows, user) : undefined
    return role && state?.team ? { role, display_name: state.team.display_name, kind: state.team.kind } : null
  }
  async memberRole(entity: string, user: string): Promise<string | null> { return (await this.membership(entity, user))?.role ?? null } // team selection (x-cmux-team)
  async noOwner(entity: string): Promise<boolean> { return this.isBound(entity) && noOwnerOf(this.bind(entity).currentState) } // RPC from TeamVmDO's team_vm.status (review P2-3)
  /**
   * RPC from a deleted shared team's TeamDO (team-grant-carry.ts): records that team's Cloud grant on this
   * personal team, whose cloudVmPlan then compares it. Only a personal team id (or an unbound object) takes it.
   */
  async receiveCarriedVmPlan(entity: string, fromTeam: string, vmPlan: string): Promise<{ ok: true } | { ok: false; code: string }> {
    const team = this.isBound(entity) ? this.bind(entity).currentState.team : null
    if (team && (team.id !== entity || team.kind !== "personal")) return { ok: false, code: "not_personal" }
    if (this.boundEntity() !== null && this.boundEntity() !== entity) return { ok: false, code: "wrong_object" }
    ;(await import("./cloud-vm-plan.ts")).storeCarriedVmPlan(this.ctx.storage.sql, fromTeam, vmPlan, Date.now())
    return { ok: true }
  }
  async cloudVmPlan(entity: string, stackUser?: string) { return (await import("./cloud-vm-plan.ts")).cloudVmPlanOf(this.ctx.storage.sql, this.isBound(entity) ? this.bind(entity).currentState : null, entity, this.stack ?? stackServer(this.env), stackUser, Date.now()) } // RPC from CloudDO: the operator Cloud grant (cloud-entitlements.ts)
  async inferencePlan(entity: string, user: string, stackUser?: string) { return (await import("./inference/plan.ts")).inferencePlanOf(this.ctx.storage.sql, this.isBound(entity) ? this.bind(entity).currentState : null, entity, this.stack ?? stackServer(this.env), stackUser, user, Date.now(), this.env.ENVIRONMENT !== "production") } // RPC from the model router: the paid-plan gate (inference/plan.ts)
  /** RPC from plan-checkout.ts: a paid test-mode plan checkout of this team (never on production). */
  async grantTestPlan(plan: string, session: string, subscription: string): Promise<{ added: boolean; revoked: boolean } | { refused: "production" }> {
    if (this.env.ENVIRONMENT === "production") return { refused: "production" }
    return (await import("./inference/plan.ts")).grantTestPlan(this.ctx.storage.sql, plan, session, subscription, Date.now())
  }
  /**
   * RPC from cmux-platform (Cloud's cloud.billing.checkout, which checked the caller may buy for this team): a signed
   * test-mode checkout link for a cmux NEXT plan on this team (plan-checkout.ts), or null where none can be made
   * (production, not a NEXT plan, another team's object, no test key or webhook).
   */
  async nextPlanLink(entity: string, plan: string): Promise<string | null> {
    if (this.env.ENVIRONMENT === "production" || !this.env.CLOUD_API_ORIGIN) return null
    if (this.boundEntity() !== null && this.boundEntity() !== entity) return null
    const m = await import("./plan-checkout.ts")
    return m.isNextPlan(plan) ? m.planLink(this.env, this.env.CLOUD_API_ORIGIN, entity, plan) : null
  }
  /** RPC from plan-checkout.ts: the test plan's subscription was cancelled. */
  async revokeTestPlan(subscription: string): Promise<boolean> { return (await import("./inference/plan.ts")).revokeTestPlan(this.ctx.storage.sql, subscription, Date.now()) }
  /** RPC from the Stack webhook route (stack-webhook.ts): one delivery reconciled with Stack, one at a time per team. */
  async stackWebhook(entity: string, event: StackEvent): Promise<StackSyncReply> {
    this.bind(entity)
    const reply = await this.stackSync.deliver(event).finally(() => this.scheduleAlarm())
    await this.indexesDelivered()
    return reply
  }

  /** An op (an invite accepted, a member added or removed) answers once the members' team indexes follow it, as a Stack delivery does. */
  override async submit(entity: string, principal: Principal, frame: OpFrame): Promise<SubmitResult> {
    // A first Cloud session publish needs the machine's creator (CloudDO's record; team-cloud-session-machine.ts).
    if (frame.op === "team.cloud.session.publish" && this.isBound(entity)) {
      const refused = await publishOwnershipRefusal({ stream: `team:${entity}`, rows: this.rows, read: this.cloudMachineRead ?? cloudMachineReader(this.env.CLOUD_DO) }, entity, principal, frame)
      if (refused) return { frames: refused }
    }
    const r = await super.submit(entity, principal, frame)
    await this.indexesDelivered()
    return r
  }

  /**
   * Waits for the commit-time delivery of the members' team index items (bounded; the alarm retries the rest),
   * so the reach rule and user.teams.list see a join at once (prod 2026-10-29: not_reachable for 6.5 s), and
   * no delivery outlives the call that started it.
   */
  private indexesDelivered(): Promise<void> {
    return this.promptDrained()
  }

  /** A member's team index item (UserDO) is a prompt channel: a person waits on it to reach a new teammate. */
  protected override promptChannel(channel: string): boolean {
    return super.promptChannel(channel) || channel.startsWith("UserDO:")
  }

  private readonly stackSync = new StackTeamSync(() => ({ team: this.boundEntity() ?? "", stackProjectId: this.env.STACK_PROJECT_ID, stack: this.stack ?? stackServer(this.env), sql: this.ctx.storage.sql, state: () => this.boundEngine!.currentState, rows: () => this.rows, submitSystem: (op, params, key) => this.submitSystem(op, params, key), revokeStuck: (user) => [revokeMemberCertsNow({ sql: this.ctx.storage.sql, now: () => Date.now(), submitSystem: (op, params, key) => this.submitSystem(op, params, key) }, user), this.closeSockets((p) => p.user === user, "left the team")], pace: () => this.stackPace?.() ?? stackReadPace(this.env), lowPace: () => this.stackLowPace?.() ?? stackLowReadPace(this.env), carryTo: this.carryTo ?? (async (personalTeam, fromTeam, vmPlan) => { const r = await this.env.TEAM_DO.get(this.env.TEAM_DO.idFromName(personalTeam)).receiveCarriedVmPlan(personalTeam, fromTeam, vmPlan); if (!r.ok) throw new Error(`carried grant refused: ${r.code}`) }) }))

  protected maySubscribe(state: TeamState, principal: Principal): boolean { return can(state, this.rows, principal.user, "team.resources") }

  /** Tests only: replaces CloudDO's machine read for the first-publish check (team-cloud-session-machine.ts). */
  cloudMachineRead: CloudMachineRead | undefined = undefined

  /** The first-publish machine check awaits CloudDO, which the socket's synchronous op path cannot: that op goes through POST /v1/ops. */
  protected override routeFrame(ws: WebSocket, _a: Attachment, frame: { readonly t?: string; readonly op?: unknown } & Record<string, unknown>): boolean {
    if (frame.t !== "op" || frame.op !== "team.cloud.session.publish") return false
    try {
      ws.send(JSON.stringify({ t: "reject", tx: "", idempotency_key: frame.idempotency_key ?? "", code: "validation.invalid", message: "team.cloud.session.publish goes through POST /v1/ops", retryable: false, replayed: false }))
    } catch {}
    return true
  }
}
