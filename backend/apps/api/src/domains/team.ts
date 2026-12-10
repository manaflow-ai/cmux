import type { Domain } from "@cmux/ownership"
import { HostEnroll, HostRemove, HostReplicaPurge, type Host, type TeamMember } from "@cmux/protocol"
import { admit, decodeParams, reject } from "./common.ts"
import { personalTeamIdFor } from "./user.ts"
import { hostByInstall, hostDelete, hostInSpace, hostOf, hostPayload, hostSpaceOf, hostUpsert, principalSpace, memberLeftItems, memberOf, memberUpsert, roleOf, TABLE_HOST, TABLE_MEMBER, teamIndexItem, type LegacyTeamMaps } from "./team-members.ts"
import { appendAudit, type AuditState } from "./team-audit.ts"
import { AI_LIMIT_MEMBER_OP, AI_LIMIT_OP, AI_LIMIT_OPS, mayManageBilling, reduceAiLimit, withoutMemberLimit } from "./team-ai-limit.ts"
// TeamDO reads limits through this module (team-do.ts stays within its size budget).
export { aiLimitViewOf, codeRunLimit, memberLimit } from "./team-ai-limit.ts"
import { reduceDomainClaim, reduceDomainLost, reduceDomainRechecked, reduceDomainReleased, reduceDomainVerified, type DomainState } from "./team-domains.ts"
import { reduceActivated, reduceConnectionCreate, reduceConnectionCreateSaml, reduceConnectionDisable, reduceSecretSet, type SsoState } from "./team-sso.ts"
import { reduceDeviceEnroll, reduceDeviceRelease, reduceReportStatus, reduceTokenCreate, reduceTokenRevoke, type EnrollmentState } from "./team-enrollment.ts"
import { reduceIntegrationLock, reduceIntegrationSeed, reduceIntegrationSynced, reduceReleaseDone, reduceReleaseLock, type IntegrationSyncState } from "./team-integration-sync.ts"
import { reducePolicyRollback, reducePolicyUpdate, withNewTeamPolicy } from "./team-policy.ts"
import { reduceRunsSynced, type RunSyncState } from "./team-run-sync.ts"
import { reduceAccountAllocated, reduceCaInstalled, reduceCertsRevoked, type TeamSshState } from "./team-ssh.ts"
import { reduceMemberProvision, reduceOwnerCountInit, reduceStackMirror, seatsOf, teamDeleted, withOwnerDelta } from "./team-stack.ts"
import { removeGrantFor, roleHas, usesSeat } from "./team-roles.ts"
import { withAuditRows } from "./team-audit-rows.ts"
import { reduceServerEnrolled, reduceServerInstallRevoked, reduceServerNetworkConfirmed, reduceServerPairingRecorded, reduceServerPairingSpent, reduceServerRevoke, reduceServerSignedOut, type ServerPairing, type ServerRevocation } from "./team-servers.ts"
import { reduceHostNetworkBound } from "./team-host-network.ts"
import { GROUP_OPS, reduceGroup } from "./team-groups.ts"
import { CLOUD_SESSION_OPS, reduceCloudSession } from "./team-cloud-sessions.ts"
import { memberAuthorityWrites } from "./team-authority.ts"

export interface TeamState extends EnrollmentState, AuditState, IntegrationSyncState, RunSyncState, DomainState, SsoState, TeamSshState, LegacyTeamMaps {
  /** A Stack team carries its Stack id, and `deleted_at` once Stack deleted it (team-stack.ts). */
  readonly team: { readonly id: string; readonly kind: "personal" | "stack"; readonly display_name: string; readonly stack_team?: string; readonly deleted_at?: number } | null
  /** Members and hosts are rows (team-members.ts); the head keeps their counts. */
  readonly member_count?: number
  /** Members that use a paid seat: all but guests (team-roles.ts usesSeat; seatsOf reads a head without it). */
  readonly seat_count?: number
  /** Owners of a Stack team, kept by the reducers that change roles (re-review P3); 0 means no owner (noOwnerOf, review P2-3). Undefined on older heads until team.owner_count.init. */
  readonly owner_count?: number
  /** Hosts of the base space (nightly and stable) only: a dev build's host is not in nightly's directory, so not in its count (team-reads.ts). */
  readonly host_count?: number
  /** Installs of removed servers whose UserDO revocation is not confirmed yet (TeamDO retries; server.md 6.5). */
  readonly server_revocations?: Readonly<Record<string, ServerRevocation>>
  /** Recently paired servers (host -> the pairing code and invite that made them), so a revoke can spend them (team-servers.ts). */
  readonly server_pairings?: Readonly<Record<string, ServerPairing>>
  /** Pairings of removed servers that TeamDO still has to spend (host -> objects; team-do.ts flushPairingSpends). */
  readonly pairing_spends?: Readonly<Record<string, { readonly pairing_object: string; readonly invite_object: string | null }>>
  /** A paired server's install -> the cmux-platform join token its approval minted (an id, not a secret; team-servers.ts). */
  readonly server_machine_joins?: Readonly<Record<string, string>>
  /** Removed members (user -> removal time) whose SSH certificates and hosts TeamDO still has to settle (team-member-cleanup.ts). */
  readonly member_cleanup?: Readonly<Record<string, number>>
  /** Team default monthly AI spending limit per member in USD (team-ai-limit.ts); absent or null = the cmux default. */
  readonly ai_user_monthly_limit_usd?: number | null
  /** Personal monthly AI limits (user -> USD); they win over the team default (team-ai-limit.ts). */
  readonly ai_member_limits?: Readonly<Record<string, number>>
}

/**
 * TeamDO's reducer: the account directory (U2). Personal teams come from
 * user.ensure; Stack teams and their members from the Stack webhook (team-stack.ts).
 * Grants for team ops are checked by UserDO when it mints the token; TeamDO
 * checks membership and the op's principal kind.
 */
const HTTP_ONLY_OPS: ReadonlySet<string> = new Set([
  "sso.connection.set_secret",
  "server.network.confirm",
  "host.network.bind",
  "sso.connection.activate",
  "domain.verify",
  "domain.release",
  // The SSH CA signs and seals outside the reducer (team-ssh-ca.ts).
  "team_vm.ssh_cert.challenge",
  "team_vm.ssh_cert",
  "team_vm.ssh_cert.revoke",
  "team_vm.ssh_ca.rotate",
  // A tainted team VM's owner actions: role check and audit here, the act in TeamVmDO (cx-q4f3).
  "team_vm.taint.accept",
  "team_vm.rebuild",
  "team_vm.retired.delete",
  "team_vm.retired.export",
  // Removing a Stack team's member calls Stack first (team-member-admin.ts).
  "team.members.remove",
  // Team shared agent keys: the key travels only in the HTTP request and is sealed outside the reducer (team-agent-keys.ts).
  "team.agent_key.set",
  "team.agent_key.remove",
  // Team sandbox provider keys (bring your own key): sealed outside the reducer like the agent keys (team-provider-keys.ts).
  "team.provider_key.set",
  "team.provider_key.remove",
  "team.provider_key.test",
  // The members policy for model connections: a side table beside the shared agent keys (team-models-policy.ts).
  "team.models_policy.set"
])

/** Every audit record is also an `audit` row in the same commit (team-audit-rows.ts, team.audit.list). */
export const teamDomain: Domain<TeamState> = withAuditRows<TeamState>({
  initial: () => ({ team: null, member_count: 0, host_count: 0 }),

  authorize: (state, op, _params, principal, rows) => {
    // HTTP-only ops (external effects; a secret in params): refused before the ledger, which would
    // otherwise keep an unsalted hash of the params (review P2). They run through the Worker's route.
    if (HTTP_ONLY_OPS.has(op)) return { code: "validation.invalid", message: `${op} runs through POST /v1/ops only` }
    // TeamDO's own ops (alarm work); admit allows a system principal only for internal ops.
    if (principal.kind === "system") return admit("cloud:TeamDO", op, principal, () => undefined, Date.now())
    if (teamDeleted(state)) return { code: "auth.forbidden", message: "this team was deleted" }
    if (op !== "team.ensure_personal") {
      const member = memberOf(state, rows, principal.user)
      if (!member) return { code: "auth.forbidden", message: "not a member of this team" }
      // Every person op here uses the team (admin ops check team.manage in the reducer too); guests and billing hold no team.resources grant (spec H12).
      // The AI spending limit is a billing setting: the billing role may change it (team-ai-limit.ts).
      if (!roleHas(member.role, "team.resources") && !(AI_LIMIT_OPS.has(op) && mayManageBilling(member.role))) return { code: "auth.forbidden", message: `the ${member.role} role has no access to this team's resources` }
    }
    // The grant lives in UserDO. The Worker asks UserDO on every install call
    // (revocation and grant) and passes the grant's classes; none means refuse.
    return admit("cloud:TeamDO", op, principal, (p) => (p.grant_classes ? { op_classes: p.grant_classes, revoked_at: null, expires_at: null } : undefined), Date.now())
  },

  reduce: (state, op, params, ctx) => {
    const p = ctx.principal
    // Cloud groups (cloud-groups-DESIGN.md): rows only, in team-groups.ts.
    if (GROUP_OPS.has(op)) return reduceGroup(state, op, params, ctx)
    // Team-visible Cloud sessions (cloud multiplayer): rows only, in team-cloud-sessions.ts.
    if (CLOUD_SESSION_OPS.has(op)) return reduceCloudSession(state, op, params, ctx)
    switch (op) {
      case "team.rows_migrate": {
        // (f) An old head's members and hosts move to rows in one commit; the maps leave the head.
        if (p.kind !== "system") return reject("auth.forbidden", "internal op")
        if (state.members === undefined && state.hosts === undefined) return { ok: true, state, value: null, changed: false }
        const members = Object.values(state.members ?? {})
        const hosts = Object.values(state.hosts ?? {})
        const { members: _m, hosts: _h, ...rest } = state
        // Counts add only the map entries that have no row yet (a head may hold both after a rollback).
        const newMembers = members.filter((m) => !ctx.rows?.get(TABLE_MEMBER, m.user)).length
        const newHosts = hosts.filter((h) => !ctx.rows?.get(TABLE_HOST, h.id)).length
        return {
          ok: true,
          state: { ...rest, member_count: (state.member_count ?? 0) + newMembers, host_count: (state.host_count ?? 0) + newHosts },
          writes: [...members.map(memberUpsert), ...members.flatMap((m) => memberAuthorityWrites(m.user, ctx)), ...hosts.flatMap((h) => hostUpsert(h))],
          ...(state.team ? { outbox: members.map((m) => teamIndexItem(state.team!, m.user, m.role, ctx.tx)) } : {}),
          value: { members: members.length, hosts: hosts.length }
        }
      }
      case "team.member.remove": {
        // Internal (cx-44j.47): the future members op and operator tools remove through here.
        // Only this TeamDO's own submitSystem (identity system:team), never a delivered outbox item.
        if (p.kind !== "system" || p.identity !== "system:team") return reject("auth.forbidden", "internal op")
        const { user, from_stack: fromStack, by } = (params ?? {}) as { user?: unknown; from_stack?: unknown; by?: unknown }
        if (typeof user !== "string" || !user) return reject("validation.invalid", "user required")
        const member = memberOf(state, ctx.rows, user)
        if (!member) return { ok: true, state, value: { user, removed: false }, changed: false }
        // A person's removal (team.members.remove) is checked again here, in the commit (review P3-1): the
        // Stack call before it awaited, and the person's or the member's role may have changed meanwhile.
        if (by !== undefined) {
          const need = removeGrantFor(member.role)
          if (typeof by !== "string" || need === null || !roleHas(memberOf(state, ctx.rows, by)?.role, need)) return reject("auth.forbidden", `${String(by)} may not remove a ${member.role}`)
        }
        // An owner is demoted first, so no team is ever left without one (a personal team's owner never
        // leaves). On a Stack team, Stack's removal demotes and removes in this one commit (cx-3bi.43 P2-1),
        // and a team Stack deleted removes everyone.
        const stackOwner = state.team?.kind === "stack" && (fromStack === true || teamDeleted(state))
        if (member.role === "owner" && !stackOwner) return reject("auth.forbidden", "an owner cannot be removed; demote them first")
        const { [user]: _gone, ...legacyMembers } = state.members ?? {}
        const seats = seatsOf(state)
        const seatCount = Math.max(0, seats - (usesSeat(member.role) ? 1 : 0))
        // A personal AI limit leaves with the member; the removal's audit names it (cx-ds09i).
        const limit = withoutMemberLimit(state, user)
        const removed: TeamState = { ...limit.state, ...(state.members?.[user] ? { members: legacyMembers } : {}), member_count: Math.max(0, (state.member_count ?? 0) - 1), seat_count: seatCount, member_cleanup: { ...(state.member_cleanup ?? {}), [user]: ctx.now } }
        // Audited (a seat change is a billing record, spec H12); `by` is the person who asked (team.members.remove).
        const a0 = state.team ? appendAudit(removed, state.team.id, ctx, op, `${user} (${member.role}) left the team${typeof by === "string" ? ` (removed by ${by})` : fromStack === true ? " in Stack" : ""}`, { user, role: member.role, ...(typeof by === "string" ? { by } : {}), seats_before: seats, seats_after: seatCount, ...(limit.cleared !== null ? { ai_limit_cleared_usd: limit.cleared } : {}) }, seats === seatCount && limit.cleared === null ? "admin" : "billing") : undefined
        const owners = withOwnerDelta(a0?.state ?? removed, member.role === "owner" ? -1 : 0, ctx)
        const a = a0 ? { state: owners.state, outbox: [a0.outbox, ...owners.outbox] } : undefined
        return {
          ok: true,
          state: a?.state ?? removed,
          writes: [{ table: TABLE_MEMBER, op: "delete", key: user }, ...memberAuthorityWrites(user, ctx)],
          value: { user, removed: true, ...(member.role === "owner" ? { demoted_owner: true } : {}) },
          ...(state.team && a ? { outbox: [...memberLeftItems(state.team, user, ctx.tx, ctx.now), ...a.outbox] } : {})
        }
      }
      case "team.stack_mirror":
        return reduceStackMirror(state, params, ctx)
      case "team.owner_count.init":
        return reduceOwnerCountInit(state, params, ctx)
      case "team.member.provision":
        return reduceMemberProvision(state, params, ctx)
      case "team.member.cleaned": {
        // TeamDO's own submit after it put the member's certificates on the KRL (team-member-cleanup.ts).
        if (p.kind !== "system" || p.identity !== "system:team") return reject("auth.forbidden", "internal op")
        const v = (params ?? {}) as { user?: unknown; hosts?: unknown; cert_valid_before?: unknown }
        if (typeof v.user !== "string" || !Array.isArray(v.hosts)) return reject("validation.invalid", "user and hosts required")
        const at = state.member_cleanup?.[v.user]
        if (at === undefined) return { ok: true, state, value: { orphaned: [] }, changed: false }
        const user = v.user
        const { [user]: _done, ...rest } = state.member_cleanup ?? {}
        // Back in the team already (a re-join before the cleanup ran): certificates were revoked, hosts stay theirs.
        const rejoined = memberOf(state, ctx.rows, user) !== undefined
        const hosts = rejoined ? [] : v.hosts.map((id) => hostOf(state, ctx.rows, String(id))).filter((h): h is NonNullable<typeof h> => h !== undefined && h.owner_user === user && !h.orphaned && h.enrolled_at <= at)
        const orphaned = hosts.map((h) => ({ ...h, orphaned: { at, former_owner: user } }))
        // Rows only: a legacy map entry would overwrite the flag at a later rows_migrate.
        const legacy = state.hosts ? Object.fromEntries(Object.entries(state.hosts).filter(([id]) => !hosts.some((h) => h.id === id))) : undefined
        const a = appendAudit({ ...state, member_cleanup: rest, ...(legacy ? { hosts: legacy } : {}) }, state.team?.id ?? "", ctx, "team.member.cleaned", `member ${user} removed: ${orphaned.length} host(s) orphaned`, { user, orphaned: orphaned.map((h) => h.id) })
        return {
          ok: true,
          state: a.state,
          writes: orphaned.flatMap((h) => hostUpsert(h)),
          value: { orphaned: orphaned.map((h) => h.id) },
          outbox: [...orphaned.map((h) => ({ kind: "host.upsert", entity: h.id, payload: hostPayload(h, state.team?.id, hostSpaceOf(ctx.rows, h.id)) })), a.outbox, ...vmTaintNotice(state.team?.id, user, at, v.cert_valid_before, rejoined)]
        }
      }
      case "team.ensure_personal": {
        if (!p.user || !p.team) return reject("auth.forbidden", "needs a user session")
        // Only the caller's own personal team (cx-er4p review): never a shared team id, whatever builds the principal.
        if (p.team !== personalTeamIdFor(p.user)) return reject("auth.forbidden", "not your personal team")
        if (state.team && state.team.id !== p.team) return reject("auth.forbidden", "not this team")
        const name = p.display_name ?? "Personal"
        const member: typeof TeamMember.Type = { user: p.user, role: "owner", display_name: name }
        const team = { id: p.team, kind: "personal" as const, display_name: name }
        const prior = memberOf(state, ctx.rows, p.user)
        const same = JSON.stringify(state.team) === JSON.stringify(team) && JSON.stringify(prior) === JSON.stringify(member)
        if (same) return { ok: true, state, value: team, changed: false }
        return {
          ok: true,
          state: { ...withNewTeamPolicy(state), team, member_count: (state.member_count ?? 0) + (prior ? 0 : 1) },
          writes: [memberUpsert(member), ...memberAuthorityWrites(member.user, ctx)],
          value: team,
          outbox: [
            { kind: "team.upsert", entity: team.id, payload: team },
            { kind: "membership.upsert", entity: `${team.id}:${p.user}`, payload: { team: team.id, ...member } },
            teamIndexItem(team, p.user, member.role, ctx.tx)
          ]
        }
      }
      case "host.enroll": {
        if (!state.team) return reject("validation.invalid", "team not initialized")
        const d = decodeParams<typeof HostEnroll.params.Type>(HostEnroll, params)
        if (!d.ok) return d
        if (!p.install || !p.user) return reject("auth.forbidden", "host.enroll needs an install token")
        const existing = hostByInstall(state, ctx.rows, p.install)
        if (existing?.kind === "server") return reject("auth.forbidden", "paired servers must use the server pairing flow")
        const id = existing?.id ?? ctx.newId("host")
        if (existing && existing.owner_user !== p.user) return reject("auth.forbidden", "the host belongs to another user")
        // An install lives in one build space (its UserDO's), so its host does too: set once, at the first enroll.
        const space = existing ? hostSpaceOf(ctx.rows, existing.id) : principalSpace(p)
        if (space !== principalSpace(p)) return reject("auth.forbidden", "the host belongs to another build")
        const host: typeof Host.Type = { ...existing, id, name: d.value.name, platform: d.value.platform, owner_user: p.user, enrolled_by: p.install, enrolled_at: existing?.enrolled_at ?? ctx.now }
        if (existing && JSON.stringify(existing) === JSON.stringify(host)) return { ok: true, state, value: host, changed: false }
        return {
          ok: true,
          state: { ...state, host_count: (state.host_count ?? 0) + (existing || space ? 0 : 1) }, // nightly's count: base-space hosts only
          writes: hostUpsert(host, existing ? undefined : space),
          value: host,
          outbox: [{ kind: "host.upsert", entity: id, payload: hostPayload(host, state.team.id, space) }]
        }
      }
      case "host.remove": {
        const d = decodeParams<typeof HostRemove.params.Type>(HostRemove, params)
        if (!d.ok) return d
        const host = hostOf(state, ctx.rows, d.value.host)
        // Another build's host is not in this build's directory (build-space.ts).
        if (!host || !hostInSpace(ctx.rows, host.id, p)) return reject("selector.not_found", "host not found")
        if (host.kind === "server") return reduceServerRevoke(state, params, ctx)
        const role = roleOf(state, ctx.rows, p.user)
        if (host.owner_user !== p.user && !roleHas(role, "team.manage")) return reject("auth.forbidden", "only the host owner or a team admin may remove it")
        return {
          ok: true,
          state: { ...withoutLegacyHost(state, host.id), host_count: principalSpace(p) ? (state.host_count ?? 0) : Math.max(0, (state.host_count ?? 1) - 1) },
          writes: hostDelete(host),
          value: { host: host.id },
          outbox: [{ kind: "host.delete", entity: host.id, payload: { id: host.id, team: state.team?.id, ...(principalSpace(p) ? { space: principalSpace(p) } : {}) } }]
        }
      }
      case "host.replica.purge": {
        // The owner's delete of the cloud copy (object-sync DESIGN.md section 13); TeamDO.afterOp drops it in HostDO.
        const d = decodeParams<typeof HostReplicaPurge.params.Type>(HostReplicaPurge, params)
        if (!d.ok) return d
        if (p.kind === "agent" || p.agent) return reject("auth.forbidden", "agents cannot purge a host replica")
        const host = hostOf(state, ctx.rows, d.value.host)
        if (!host || !hostInSpace(ctx.rows, host.id, p)) return reject("selector.not_found", "host not found")
        if (host.owner_user !== p.user || host.orphaned) return reject("auth.forbidden", "only the host owner may purge its replica")
        const a = appendAudit(state, state.team?.id ?? "", ctx, "host.replica.purge", `replica of host ${host.name} purged`, { host: host.id })
        return { ok: true, state: a.state, value: { host: host.id }, outbox: [a.outbox] }
      }
      case "server.enrolled": {
        if (p.kind !== "system" || !state.team) return reject("auth.forbidden", "internal op")
        return reduceServerEnrolled(state, params, ctx)
      }
      case "server.install_revoked": {
        if (p.kind !== "system") return reject("auth.forbidden", "internal op")
        return reduceServerInstallRevoked(state, params)
      }
      case "server.pairing.recorded": {
        if (p.kind !== "system" || !state.team) return reject("auth.forbidden", "internal op")
        return reduceServerPairingRecorded(state, params, ctx)
      }
      case "server.pairing.spent": {
        if (p.kind !== "system") return reject("auth.forbidden", "internal op")
        return reduceServerPairingSpent(state, params)
      }
      case "server.signed_out": {
        if (p.kind !== "system" || !state.team) return reject("auth.forbidden", "internal op")
        return reduceServerSignedOut(state, params, ctx)
      }
      case "server.network.confirmed": {
        if (p.kind !== "system") return reject("auth.forbidden", "internal op")
        return reduceServerNetworkConfirmed(state, params, ctx)
      }
      case "host.network.bound": {
        if (p.kind !== "system") return reject("auth.forbidden", "internal op")
        return reduceHostNetworkBound(state, params, ctx)
      }
      case "server.revoke": {
        if (!state.team) return reject("validation.invalid", "team not initialized")
        return reduceServerRevoke(state, params, ctx)
      }
      case "team.policy.integration_seed": {
        if (p.kind !== "system" || !state.team) return reject("auth.forbidden", "internal op")
        return withAudit(reduceIntegrationSeed(state, params, ctx), state.team.id, ctx, op)
      }
      case "team.policy.integration_lock": {
        if (p.kind !== "system") return reject("auth.forbidden", "internal op")
        return reduceIntegrationLock(state, params)
      }
      case "team.integration.release_done": {
        if (p.kind !== "system") return reject("auth.forbidden", "internal op")
        return reduceReleaseDone(state, params)
      }
      case "domain.claim": {
        if (!state.team) return reject("validation.invalid", "team not initialized")
        if (p.kind === "agent" || p.agent) return reject("auth.forbidden", "agents cannot claim domains")
        const role = roleOf(state, ctx.rows, p.user)
        if (!roleHas(role, "team.manage")) return reject("auth.forbidden", "only team owners and admins may claim domains")
        return withAudit(reduceDomainClaim(state, params, ctx), state.team.id, ctx, op)
      }
      case "sso.connection.create":
      case "sso.connection.create_saml":
      case "sso.connection.disable": {
        if (!state.team) return reject("validation.invalid", "team not initialized")
        if (p.kind === "agent" || p.agent) return reject("auth.forbidden", "agents cannot change SSO connections")
        const role = roleOf(state, ctx.rows, p.user)
        if (!roleHas(role, "team.manage")) return reject("auth.forbidden", "only team owners and admins may change SSO connections")
        const reduce = op === "sso.connection.create" ? reduceConnectionCreate : op === "sso.connection.create_saml" ? reduceConnectionCreateSaml : reduceConnectionDisable
        return withAudit(reduce(state, params, ctx), state.team.id, ctx, op)
      }
      case AI_LIMIT_OP:
      case AI_LIMIT_MEMBER_OP:
        return reduceAiLimit(state, op, params, ctx)
      case "sso.connection.set_secret":
      case "sso.connection.activate":
      case "domain.verify":
      case "domain.release":
        // External effects: only through the Worker's HTTP route (never the wire), so a secret is never an op param.
        return reject("validation.invalid", `${op} runs through POST /v1/ops only`)
      case "team_vm.taint_audit": {
        // TeamDO's own submit after an owner or admin acted on a tainted team VM (cx-q4f3): audit only.
        if (p.kind !== "system" || p.identity !== "system:team" || !state.team) return reject("auth.forbidden", "internal op")
        const t = params as { action?: string; by?: string; epoch?: number; tainted_by?: ReadonlyArray<string> }
        const what = { cert_issued_while_tainted: "SSH certificate issued while the team VM is tainted", taint_accepted: "team VM taint accepted", rebuild: "team VM rebuilt", retired_deleted: "retired team VM deleted", retired_exported: "retired team VM files exported" }[t.action ?? ""]
        if (!what || typeof t.by !== "string") return reject("validation.invalid", "action and by required")
        return withAudit({ ok: true, state, value: { audited: true }, audit: { summary: `${what} (epoch ${t.epoch}, removed: ${(t.tainted_by ?? []).join(", ") || "none"})`, detail: params } }, state.team.id, ctx, op)
      }
      case "team.agent_key.audit": {
        // TeamDO's own submit after an owner or admin set, replaced or removed a shared agent key (team-agent-keys.ts): audit only, never the key.
        if (p.kind !== "system" || p.identity !== "system:team" || !state.team) return reject("auth.forbidden", "internal op")
        const t = params as { action?: string; agent?: string; kind?: string; generation?: number; by?: string }
        const what = { set: "added", replaced: "replaced", removed: "removed" }[t.action ?? ""]
        if (!what || typeof t.by !== "string" || typeof t.agent !== "string") return reject("validation.invalid", "action, agent and by required")
        return withAudit({ ok: true, state, value: { audited: true }, audit: { summary: `Team shared ${t.agent} key ${what} by ${t.by} (generation ${t.generation})`, detail: params } }, state.team.id, ctx, op)
      }
      case "team.provider_key.audit": {
        // TeamDO's own submit after an owner or admin set, replaced or removed a sandbox provider key (team-provider-keys.ts): audit only, never the key.
        if (p.kind !== "system" || p.identity !== "system:team" || !state.team) return reject("auth.forbidden", "internal op")
        const t = params as { action?: string; provider?: string; generation?: number; by?: string }
        const what = { set: "added", replaced: "replaced", removed: "removed" }[t.action ?? ""]
        if (!what || typeof t.by !== "string" || typeof t.provider !== "string") return reject("validation.invalid", "action, provider and by required")
        return withAudit({ ok: true, state, value: { audited: true }, audit: { summary: `Team ${t.provider} sandbox key ${what} by ${t.by} (generation ${t.generation})`, detail: params } }, state.team.id, ctx, op)
      }
      case "team.models_policy.audit": {
        // TeamDO's own submit after an owner or admin changed the members policy for model connections (team-models-policy.ts).
        if (p.kind !== "system" || p.identity !== "system:team" || !state.team) return reject("auth.forbidden", "internal op")
        const t = params as { own_connections?: boolean; choose_runout?: boolean; revision?: number; by?: string }
        if (typeof t.by !== "string" || typeof t.own_connections !== "boolean" || typeof t.choose_runout !== "boolean") return reject("validation.invalid", "own_connections, choose_runout and by required")
        const summary = `Members policy for model connections set by ${t.by}: own connections ${t.own_connections ? "on" : "off"}, members choose the run-out ${t.choose_runout ? "on" : "off"} (revision ${t.revision})`
        return withAudit({ ok: true, state, value: { audited: true }, audit: { summary, detail: params } }, state.team.id, ctx, op)
      }
      case "team.github.token_minted": {
        // Delivered by the team's own ConnectionDO outbox (integrations/github-tokens.ts): audit only.
        if (p.kind !== "system" || !state.team || p.identity !== `system:connections:${state.team.id}`) return reject("auth.forbidden", "internal op of this team's ConnectionDO")
        const t = params as { repo?: string; permissions?: Record<string, string>; principal_kind?: string; install?: string; user?: string; label?: string; token_id?: string }
        const perms = Object.entries(t.permissions ?? {}).map(([k, v]) => `${k}:${v}`).join(", ")
        const who = `${t.principal_kind} ${t.install ?? t.user}${t.label ? ` (${t.label})` : ""}`
        return withAudit({ ok: true, state, value: { audited: true }, audit: { summary: `GitHub token ${t.token_id} for ${t.repo} (${perms}) minted for ${who}`, detail: params } }, state.team.id, ctx, op)
      }
      case "team_vm.ssh_ca_installed":
      case "team_vm.ssh_certs_revoked":
      case "team_vm.ssh_account_allocated": {
        if (p.kind !== "system" || !state.team) return reject("auth.forbidden", "internal op")
        if (op === "team_vm.ssh_account_allocated") return reduceAccountAllocated(state, params, (u) => memberOf(state, ctx.rows, u))
        return op === "team_vm.ssh_ca_installed" ? reduceCaInstalled(state, state.team.id, params, ctx) : reduceCertsRevoked(state, state.team.id, params, ctx)
      }
      case "sso.signed_in": {
        if (p.kind !== "system" || !state.team) return reject("auth.forbidden", "internal op")
        const q = params as { connection?: string; subject?: string; stack_user?: string; linked?: boolean }
        // Audit only; no state beyond the audit chain (identities live in the sso_identities side table).
        return withAudit({ ok: true, state, value: { connection: q.connection }, audit: { summary: q.linked ? `first SSO sign-in through ${q.connection}` : `SSO sign-in through ${q.connection}`, detail: q } }, state.team.id, ctx, op)
      }
      case "auth.handoff.minted":
      case "auth.handoff.redeemed":
      case "auth.handoff.refused": {
        if (p.kind !== "system" || !state.team) return reject("auth.forbidden", "internal op")
        const q = params as { handoff?: string; stage?: string; reason?: string; device?: string; minted_device?: string }
        // Audit only (auth-handoff.ts keeps the codes in its own side table, by hash).
        const summary =
          op === "auth.handoff.minted"
            ? `sign-in hand-off ${q.handoff ?? "?"} minted${q.device ? ` for ${q.device}` : ""}`
            : op === "auth.handoff.redeemed"
              ? `sign-in hand-off ${q.handoff ?? "?"} redeemed${q.device ? ` by ${q.device}` : ""}`
              : `sign-in hand-off ${q.stage ?? "?"} refused: ${q.reason ?? "?"}${q.device ? ` (${q.device})` : ""}`
        return withAudit({ ok: true, state, value: { audited: true }, audit: { summary, detail: q } }, state.team.id, ctx, op)
      }
      case "sso.connection.secret_set":
      case "sso.connection.activated": {
        if (p.kind !== "system" || !state.team) return reject("auth.forbidden", "internal op")
        return withAudit(op === "sso.connection.secret_set" ? reduceSecretSet(state, params, ctx) : reduceActivated(state, params, ctx), state.team.id, ctx, op)
      }
      case "domain.rechecked": {
        if (p.kind !== "system" || !state.team) return reject("auth.forbidden", "internal op")
        return withAudit(reduceDomainRechecked(state, params), state.team.id, ctx, op)
      }
      case "domain.mark_verified":
      case "domain.mark_released":
      case "domain.mark_lost": {
        if (p.kind !== "system" || !state.team) return reject("auth.forbidden", "internal op")
        const r = op === "domain.mark_verified" ? reduceDomainVerified(state, params) : op === "domain.mark_lost" ? reduceDomainLost(state, params) : reduceDomainReleased(state, params)
        return withAudit(r, state.team.id, ctx, op)
      }
      case "team.integration.release_lock": {
        if (!state.team) return reject("validation.invalid", "team not initialized")
        if (p.kind === "agent" || p.agent) return reject("auth.forbidden", "agents cannot release integration locks")
        const role = roleOf(state, ctx.rows, p.user)
        if (!roleHas(role, "team.manage")) return reject("auth.forbidden", "only team owners and admins may release an integration lock")
        return withAudit(reduceReleaseLock(state, params, ctx), state.team.id, ctx, op)
      }
      case "team.policy.integration_synced": {
        if (p.kind !== "system") return reject("auth.forbidden", "internal op")
        return reduceIntegrationSynced(state, params)
      }
      case "team.policy.runs_synced": {
        if (p.kind !== "system") return reject("auth.forbidden", "internal op")
        return reduceRunsSynced(state, params)
      }
      case "team.policy.update":
      case "team.policy.rollback":
      case "team.enrollment_token.create":
      case "team.enrollment_token.revoke": {
        if (!state.team) return reject("validation.invalid", "team not initialized")
        // Muxes change policy only through an approval flow (identity spec 4a), which does not exist yet.
        if (p.kind === "agent" || p.agent) return reject("auth.forbidden", "agents cannot change team policy or enrollment")
        const role = roleOf(state, ctx.rows, p.user)
        if (!roleHas(role, "team.manage")) return reject("auth.forbidden", "only team owners and admins may change team policy or enrollment")
        if (op === "team.policy.update" || op === "team.policy.rollback") {
          const r = op === "team.policy.update" ? reducePolicyUpdate(state, params, ctx) : reducePolicyRollback(state, params, ctx)
          if (!r.ok || r.changed === false) return r
          const head = r.state.policy_history?.[0]
          const a = appendAudit(r.state, state.team.id, ctx, op, `policy v${head?.version}: ${head?.changed.join(", ")}`, {
            version: head?.version,
            changed: head?.changed,
            reason: head?.reason,
            rollback_of: head?.rollback_of,
            values: r.state.policy?.values
          })
          return { ok: true, state: a.state, value: r.value, outbox: [a.outbox] }
        }
        const r = op === "team.enrollment_token.create" ? reduceTokenCreate(state, params, ctx) : reduceTokenRevoke(state, params, ctx)
        return withAudit(r, state.team.id, ctx, op)
      }
      case "team.device.enroll": {
        if (!state.team) return reject("validation.invalid", "team not initialized")
        if (p.kind === "agent" || p.agent) return reject("auth.forbidden", "agents cannot enroll devices")
        return withAudit(reduceDeviceEnroll(state, params, ctx, p.email), state.team.id, ctx, op)
      }
      case "team.device.report_status": {
        if (!state.team) return reject("validation.invalid", "team not initialized")
        if (p.kind === "agent" || p.agent) return reject("auth.forbidden", "agents cannot report device status")
        return reduceReportStatus(state, params, ctx)
      }
      case "team.device.release": {
        if (!state.team) return reject("validation.invalid", "team not initialized")
        const role = roleOf(state, ctx.rows, p.user)
        return withAudit(reduceDeviceRelease(state, params, ctx, roleHas(role, "team.manage")), state.team.id, ctx, op)
      }
      default:
        return reject("validation.invalid", `unknown op ${op}`)
    }
  }
})

type Audited<S> = { ok: true; state: S; value: unknown; changed?: boolean; audit?: { summary: string; detail: unknown } } | ({ ok: false } & import("@cmux/ownership").Reject)

/** Appends the audit record a committed admin action carries (spec/enterprise.md 6). */
const withAudit = (r: Audited<TeamState>, team: string, ctx: import("@cmux/ownership").ReduceContext, op: string) => {
  if (!r.ok || r.changed === false || !r.audit) {
    if (!r.ok) return r
    const { audit: _a, ...rest } = r
    return rest
  }
  const a = appendAudit(r.state, team, ctx, op, r.audit.summary, r.audit.detail)
  return { ok: true as const, state: a.state, value: r.value, outbox: [a.outbox] }
}

/** The removal's notice to the team VM record: it ends the member's wake leases, and taints when they ever held a team SSH certificate (cx-q4f3). */
const vmTaintNotice = (team: string | undefined, user: string, at: number, certValidBefore: unknown, rejoined: boolean) =>
  team && !rejoined
    ? [{ kind: "team_vm.member_removed", entity: `vm-taint:${team}:${user}:${at}`, payload: { user, at, ...(typeof certValidBefore === "number" ? { cert_valid_before: certValidBefore } : {}) }, target: { class: "TeamVmDO", name: team } }]
    : []

/** The head without a legacy host entry (a head before team.rows_migrate). */
const withoutLegacyHost = <S extends LegacyTeamMaps>(state: S, id: string): S => {
  if (!state.hosts?.[id]) return state
  const { [id]: _gone, ...hosts } = state.hosts
  return { ...state, hosts }
}
