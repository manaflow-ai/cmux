import { createHash } from "node:crypto"
import { isMachineInstallKind } from "../machine-installs.ts"
import type { Domain, OutboxItem, Principal, ReduceResult } from "@cmux/ownership"
import { InstallRegister, InstallRename, InstallRevoke, type CloudOpDef, type Grant, type Install, type UserProfile as UserProfileSchema } from "@cmux/protocol"
import { admit, decodeParams, InstallRegisterServerParams, reject } from "./common.ts"
import { ROLES } from "./team-roles.ts"
import { reducePushTarget, type PushTargetsState } from "./user-push.ts"
import { user as homeUser } from "@cmux/home-core"
import { confirmEnv, PREVIOUS_EMAIL_WINDOW_MS, reduceConfirm, revokePresenceKey, USER_CONFIRM_OPS } from "./user-confirm.ts"
import { chiefActive, CHIEF_OPS, reduceChief, type ChiefsState } from "./user-chief.ts"
import { withInstallAuthority, type InstallAuthorityState } from "./user-authority.ts"
import { DEFAULT_CHIEF_OPS, defaultChiefAllowed, reduceDefaultChief, signupChiefOutbox } from "./user-chief-default.ts"

type UserProfile = typeof UserProfileSchema.Type
type Mutable<T> = { -readonly [K in keyof T]: T[K] }

/** Most teams one user's index holds (the user head is one SQLite row). */
export const MAX_TEAM_INDEX = 1_000
const TEAM_ROLES: ReadonlySet<string> = new Set(ROLES)
const TEAM_KINDS: ReadonlySet<string> = new Set(["personal", "stack"])

export interface UserState extends PushTargetsState, ChiefsState {
  readonly user: UserProfile | null
  /** Reducer-owned install authority generation and incarnations. */
  readonly install_authority?: InstallAuthorityState
  /** Text confirmation level and presence keys (home-core user/), absent until first used. */
  readonly confirm?: homeUser.UserConfirmState
  /** Home settings (home-messaging.md section 4.2), absent until the first home.settings.set. */
  readonly home_settings?: homeUser.HomeSettings
  readonly installs: Readonly<Record<string, typeof Install.Type>>
  readonly grants: Readonly<Record<string, typeof Grant.Type>>
  /**
   * One-time migrations already done on this user (CLOUD-LINK-FOLLOWUPS decision 2). default_chief_machine: the
   * default Chief's provisioning outbox was queued, at the first user.ensure or by the backfill (user-chief-default.ts).
   */
  readonly migrations?: { readonly ios_cloud_link?: true; readonly mac_execute_narrow?: true; readonly default_chief_machine?: true }
  /**
   * Revoked installs whose team SSH certificates still need a KRL entry in each team's TeamDO
   * (plans/cmux-next/team-vm-plan.md S4). UserDO's alarm delivers them and clears each one.
   */
  readonly ssh_revoke_pending?: Readonly<Record<string, KrlNotice>>
  /**
   * Verified addresses this account had before an email change, with the change time (cx-44j.45):
   * security notices also go to each one for PREVIOUS_EMAIL_WINDOW_MS (14 days), so a takeover
   * that starts by changing the email still reaches the owner. Entries past the window are dropped
   * at the next change.
   */
  readonly previous_emails?: ReadonlyArray<{ readonly email: string; readonly changed_at: number }>
  /** The address the last email change replaced, and when (the stale-token guard reads it). */
  readonly last_email_change?: { readonly email: string; readonly at: number }
  /** Every team this user belongs to, written only by that team's TeamDO (user.team_index; DM reach reads it). */
  readonly team_index?: Readonly<Record<string, { readonly role: string; readonly kind: string }>>
  /**
   * Teams this user was removed from (team -> removal time; cx-44j.51): the server never stamps their
   * SSO on a later install (a VM bound after the removal) until the person signs in through it again.
   */
  readonly sso_left?: Readonly<Record<string, number>>
}

/** At most this many previous addresses are kept (the earliest win: the owner's address is never evicted). */
export const MAX_PREVIOUS_EMAILS = 5
/** A claim of the address just replaced is ignored this long after a change (older access tokens). */
export const EMAIL_REVERT_GUARD_MS = 15 * 60_000
/** Addresses compare without case or surrounding spaces; mail goes to the address as stored. */
export const sameEmail = (a: string | null | undefined, b: string | null | undefined) => !!a && !!b && a.trim().toLowerCase() === b.trim().toLowerCase()

const hex20 = (s: string) => createHash("sha256").update(s).digest("hex").slice(0, 20)

/** Stable public ids derived from the Stack identity, so routing needs no lookup. */
export const userIdFor = (stackProjectId: string, stackUserId: string) => `user_${hex20(`stack:${stackProjectId}:${stackUserId}`)}`
export const personalTeamIdFor = (userId: string) => `team_${hex20(`personal:${userId}`)}`
/** A Stack (shared) team's cmux id (cx-3bi.43): the Stack webhook and x-cmux-team use it. */
export const stackTeamIdFor = (stackProjectId: string, stackTeamId: string) => `team_${hex20(`stack-team:${stackProjectId}:${stackTeamId}`)}`

/** RFC 7638 thumbprint of an EC P-256 JWK. */
export const jwkThumbprint = (jwk: { crv: string; kty: string; x: string; y: string }) =>
  createHash("sha256").update(`{"crv":"${jwk.crv}","kty":"${jwk.kty}","x":"${jwk.x}","y":"${jwk.y}"}`).digest("base64url")

const ALL_CLASSES = ["read", "mutate-own", "mutate-shared", "execute", "send-external", "money", "destructive"] as const
/** An install's default grant: its own user's interactive rights, minus account management (destructive). */
const INSTALL_CLASSES = ["read", "mutate-own", "mutate-shared", "execute"] as const
/** Install kinds only the server creates (CLOUD-LINK-FOLLOWUPS 4). */
const SERVER_INSTALL_KINDS: ReadonlySet<string> = new Set(["vm", "team-vm", "daemon"])

/** One pending KRL notice: the user, every team that may have signed for the install, when it was revoked. */
export interface KrlNotice {
  readonly user: string
  readonly teams: ReadonlyArray<string>
  readonly at: number
  /** A server install (vm, team-vm, daemon): its notice also signs the host out of its team, so past the TTL it still reaches that team (krlNoticeTeams). */
  readonly server?: true
  /** A server install's host team (its bound_team when revoked), so the notice still knows it after MAX_REVOKED_INSTALLS prunes the install's record. */
  readonly host?: string
}

/**
 * How long a client install's KRL notice is retried. Past it the notice can revoke nothing: a team SSH
 * certificate lives at most MAX_CERT_MS (1 h), an access token ACCESS_TOKEN_TTL_SECONDS (10 min), the
 * revoked install refreshes neither, and TeamDO itself forgets a revoked install after 24 h (team-ssh-ca.ts
 * RETAIN_MS). Without it a notice some team never confirms stayed in the head for good: the production probe
 * account held 6309 of them (1.4 MB) and every install.register answered owner.state_full.
 */
export const KRL_NOTICE_TTL_MS = 24 * 60 * 60_000

/**
 * How long a server notice whose host team is unknown (written before KrlNotice.host, its install record since
 * pruned by MAX_REVOKED_INSTALLS) keeps every team. Past it, it reaches none: well past every certificate's life
 * and TeamDO's own 24 h memory of a revoked install. Without it such notices waited on every team for good, and
 * the probe account's head, mostly pruned VM installs' notices, stayed full after cmux#68502.
 */
export const KRL_NOTICE_HOSTLESS_MS = 7 * 24 * 60 * 60_000

/**
 * The teams a notice still has to reach. Within KRL_NOTICE_TTL_MS, every team it names. Past it, a client
 * install's notice reaches none (above). A server install's reaches only the team its host was enrolled in
 * (the install's bound_team): that team alone holds the host the notice signs out, and every other team's
 * certificates for it expired long ago. Before this, a server notice waited on every team of the user for
 * good, so one team that never confirmed kept it, and a probe account that revokes VM installs every run
 * filled its head (owner.state_full after cmux#67828, probe run 46285071916).
 */
export const krlNoticeTeams = (state: UserState, install: string, n: KrlNotice, now: number): ReadonlyArray<string> => {
  if (n.at >= now - KRL_NOTICE_TTL_MS) return n.teams
  if (n.server !== true) return []
  // A host team not known (no host on the notice, no record, no bound team) keeps every team until KRL_NOTICE_HOSTLESS_MS.
  const host = n.host ?? state.installs[install]?.bound_team
  if (!host) return n.at < now - KRL_NOTICE_HOSTLESS_MS ? [] : n.teams
  return n.teams.includes(host) ? (n.teams.length === 1 ? n.teams : [host]) : []
}

/** Whether a notice has no team left to reach (a client install's past its TTL; a server one's past it whose host team is not among its teams). */
export const krlNoticeStale = (state: UserState, install: string, n: KrlNotice, now: number): boolean => krlNoticeTeams(state, install, n, now).length === 0

/** Narrows the KRL notices past KRL_NOTICE_TTL_MS to the teams they still have to reach, dropping those left with none; the same state when none changes. */
export const dropStaleKrlNotices = (state: UserState, now: number): UserState => {
  const pending = state.ssh_revoke_pending
  if (!pending) return state
  let changed = false
  const kept: Record<string, KrlNotice> = {}
  for (const [install, n] of Object.entries(pending)) {
    const teams = krlNoticeTeams(state, install, n, now)
    if (teams === n.teams) kept[install] = n
    else {
      changed = true
      // A narrowed server notice keeps its host on it, so the install's record may be pruned after.
      const host = n.server === true ? (n.host ?? state.installs[install]?.bound_team) : undefined
      if (teams.length > 0) kept[install] = { ...n, teams, ...(host ? { host } : {}) }
    }
  }
  return changed ? { ...state, ssh_revoke_pending: kept } : state
}

export const grantFor = (state: UserState, p: Principal) => (p.grant ? state.grants[p.grant] : undefined)

/** The old iPhone default (before cloud-link): a grant within it is an unchanged iPhone default. */
const OLD_IOS_CLASSES: ReadonlyArray<string> = ["read", "mutate-own"]
/**
 * When the cloud-link iPhone default landed on feat-cmux-next (2cef2ebaf0a). Only installs made
 * before it are migrated; a later install's grant is what its client asked for (review P2).
 */
export const IOS_CLOUD_LINK_CUTOFF = Date.parse("2026-10-05T00:00:54Z")
/**
 * CLOUD-LINK-FOLLOWUPS (decision 2, 2026-10-05): grants of active ios installs, within the old iPhone
 * default, that lack the narrow cloud-link class. install.ios_cloud_link_migrate adds it to these.
 */
export const iosGrantsToMigrate = (state: UserState): Array<string> =>
  state.migrations?.ios_cloud_link
    ? []
    : Object.values(state.installs)
    .filter((i) => i.kind === "ios" && i.revoked_at === null && i.created_at < IOS_CLOUD_LINK_CUTOFF)
    .map((i) => state.grants[i.grant])
    .filter((g): g is NonNullable<typeof g> => !!g && g.revoked_at === null && !g.op_classes.includes("cloud-link") && g.op_classes.every((c) => OLD_IOS_CLASSES.includes(c)))
    .map((g) => g.id)

/**
 * cx-wb5.64: grants of active mac installs that still carry execute. Before the mac grant cap
 * (e9d25623248e) a mac install got the old default (read, mutate-own, mutate-shared, execute); since
 * then install.register refuses execute for kind mac and no op widens a grant, so any such grant is
 * from before the cap. No created_at cutoff: production gets the cap at its own deploy. Runs once per
 * user (the done flag). A later feature that grants execute to a mac install on purpose must set
 * migrations.mac_execute_narrow first, or a user without the flag loses it at the next bind.
 */
export const macGrantsToNarrow = (state: UserState): Array<string> =>
  state.migrations?.mac_execute_narrow
    ? []
    : Object.values(state.installs)
    .filter((i) => i.kind === "mac" && i.revoked_at === null)
    .map((i) => state.grants[i.grant])
    .filter((g): g is NonNullable<typeof g> => !!g && g.revoked_at === null && g.op_classes.includes("execute"))
    .map((g) => g.id)

/** The one-time grant migrations this user still needs, as [internal op, idempotency key prefix] (run on UserDO bind). */
export const grantMigrationsDue = (state: UserState): Array<readonly [string, string]> => [
  ...(iosGrantsToMigrate(state).length ? [["install.ios_cloud_link_migrate", "ios-cloud-link"] as const] : []),
  ...(macGrantsToNarrow(state).length ? [["install.mac_execute_narrow", "mac-execute-narrow"] as const] : [])
]

/**
 * Inbox calls come from this user only, through an active install whose grant covers the op
 * (the catalog check other owners apply).
 */
export const inboxRefusalFor = (state: UserState, entity: string, principal: Principal, op: string): { code: string; message: string } | undefined => {
  if (principal.user !== entity) return { code: "auth.forbidden", message: "not this user's inbox" }
  if (!userPathAllowed(state, principal)) return { code: "auth.forbidden", message: "install revoked or unknown" }
  return admit("cloud:UserDO", op, principal, (p) => grantFor(state, p), Date.now())
}

/** Active install grant with expiry and op classes; callers must bind the exact grant. */
export const liveInstallGrant = (state: UserState, p: Principal, now: number) => {
  if (p.kind !== "install" || !p.install || !p.grant) return undefined
  const inst = state.installs[p.install], grant = state.grants[p.grant]
  if (!inst || !grant || inst.revoked_at !== null || inst.grant !== p.grant || grant.grantee !== p.install || grant.revoked_at !== null
    || (grant.expires_at !== null && (!Number.isFinite(grant.expires_at) || grant.expires_at <= now))) return undefined
  return grant
}

/** True when the principal's install exists and is not revoked. */
export const installActive = (state: UserState, p: Principal) => {
  if (p.kind === "session") return true
  const inst = p.install ? state.installs[p.install] : undefined
  if (!inst || inst.revoked_at !== null || inst.grant !== p.grant) return false
  // A chief token (principal.agent): the chief must be this user's and not archived (instant chief revocation).
  return p.agent === undefined || chiefActive(state, p.agent)
}

/** installActive, and not a VM install: a VM install (kind vm) never reads or changes its creator's account (review P1). */
export const userPathAllowed = (state: UserState, p: Principal) => installActive(state, p) && (p.install === undefined || !isMachineInstallKind(state.installs[p.install]?.kind))

/** True for an unarchived chief of this user. */
export { chiefActive }

/** A new SSO sign-in through `team` ends its sso_left entry (cx-44j.51). */
const withoutSsoLeft = (state: UserState, team: string): UserState => {
  if (state.sso_left?.[team] === undefined) return state
  const { [team]: _gone, ...rest } = state.sso_left
  return { ...state, sso_left: rest }
}

/** sso_left plus `team`, at most MAX_TEAM_INDEX entries (the oldest removal goes first). */
const withSsoLeft = (state: UserState, team: string, at: number): UserState => {
  const kept = Object.entries({ ...(state.sso_left ?? {}), [team]: at }).sort(([, a], [, b]) => b - a).slice(0, MAX_TEAM_INDEX)
  return { ...state, sso_left: Object.fromEntries(kept) }
}

/**
 * Most revoked installs one user's head keeps. The head is one SQLite row (STATE_MAX_BYTES in
 * ownership state-guard.ts): without a bound every sign-in and every bound machine leaves a revoked
 * install and grant behind for good, until the guard refuses every commit for that user.
 */
export const MAX_REVOKED_INSTALLS = 100

/**
 * Drops the oldest revoked installs (by revoked_at, then id) past MAX_REVOKED_INSTALLS, each with its
 * grant and its (revoked) presence key. An install still named by a live presence key or a push target
 * stays. A pending SSH revoke does not hold it: the KRL notice carries only the install id, the user and
 * the teams (as evictStaleInstalls relies on). A revoked presence key used to hold its install for good,
 * and every revoke leaves one, so a probe account's head filled with 1406 revoked installs and every
 * install.register answered owner.state_full. Every lookup treats a missing install or presence key as
 * unknown, so a dropped install's token and key stay refused. withInstallAuthority drops its
 * incarnation in the same commit.
 */
export const pruneRevokedInstalls = (input: UserState, keep: number = MAX_REVOKED_INSTALLS): UserState => {
  const state = dropOrphanPresenceKeys(input)
  const revoked = Object.values(state.installs).filter((i) => i.revoked_at !== null)
  if (revoked.length <= keep) return state
  const held = new Set([
    ...Object.entries(state.confirm?.presence_keys ?? {}).filter(([, k]) => k.revoked_at === null).map(([install]) => install),
    ...Object.values(state.push_targets ?? {}).map((t) => t.install)
  ])
  const drop = revoked
    .filter((i) => !held.has(i.id))
    .sort((a, b) => a.revoked_at! - b.revoked_at! || (a.id < b.id ? -1 : a.id > b.id ? 1 : 0))
    .slice(0, revoked.length - keep)
  if (drop.length === 0) return state
  const installs = { ...state.installs }
  const grants = { ...state.grants }
  const keys = state.confirm ? { ...state.confirm.presence_keys } : undefined
  for (const i of drop) {
    delete installs[i.id]
    if (grants[i.grant]?.grantee === i.id) delete grants[i.grant]
    if (keys) delete keys[i.id]
  }
  return { ...state, installs, grants, ...(state.confirm && keys ? { confirm: { ...state.confirm, presence_keys: keys } } : {}) }
}

/**
 * Drops revoked presence keys whose install is gone from the head. evictStaleInstalls used to revoke
 * a victim's key and then delete the install, leaving the revoked key (a JWK and its audit fields)
 * behind for good: the probe account's head refilled with them after cmux-platform#1843's eviction
 * landed and sign-in answered owner.state_full again (11-25). Every lookup treats a missing install
 * as unknown, so such a key could never be used again. A live key is never dropped here.
 */
export const dropOrphanPresenceKeys = (state: UserState): UserState => {
  const keys = state.confirm?.presence_keys
  if (!state.confirm || !keys) return state
  const orphans = Object.entries(keys).filter(([install, k]) => k.revoked_at !== null && !state.installs[install]).map(([install]) => install)
  if (orphans.length === 0) return state
  const next = { ...keys }
  for (const install of orphans) delete next[install]
  return { ...state, confirm: { ...state.confirm, presence_keys: next } }
}

/**
 * Most active client installs (mac, ios, cli, web) one user keeps (cmux-platform#1843). A copy of
 * the app that is deleted without signing out leaves its install active for good: a probe account
 * that ran a fresh app copy every run filled its head with them until every commit was refused
 * (owner.state_full), and a person who reinstalls often would reach the same wall. Server kinds
 * (vm, team-vm, daemon) speak for a running machine or paired server and are never evicted here.
 */
export const MAX_ACTIVE_INSTALLS = 200

/**
 * Makes room for `incoming` new client installs under MAX_ACTIVE_INSTALLS by signing out the
 * stalest ones: installs no push target or live presence key names go first, then the oldest
 * created_at, then id. Each is revoked as install.revoke would (push targets, presence key, KRL
 * notice in ssh_revoke_pending, an install.upsert in the outbox), then dropped from the head with
 * its grant at once: the KRL notice carries only the install id, the user and the teams, and every
 * lookup treats a missing install as unknown, so its token stays refused.
 */
export const evictStaleInstalls = (state: UserState, now: number, incoming = 1, cap: number = MAX_ACTIVE_INSTALLS): { state: UserState; outbox: Array<OutboxItem>; evicted: Array<string> } => {
  const active = Object.values(state.installs).filter((i) => i.revoked_at === null && !SERVER_INSTALL_KINDS.has(i.kind))
  const over = active.length + incoming - cap
  if (over <= 0) return { state, outbox: [], evicted: [] }
  const named = new Set([
    ...Object.values(state.push_targets ?? {}).map((t) => t.install),
    ...Object.entries(state.confirm?.presence_keys ?? {}).filter(([, k]) => k.revoked_at === null).map(([install]) => install)
  ])
  const victims = active
    .sort((a, b) => Number(named.has(a.id)) - Number(named.has(b.id)) || a.created_at - b.created_at || (a.id < b.id ? -1 : a.id > b.id ? 1 : 0))
    .slice(0, over)
  // Each victim is revoked as revokeOne does, but every map is copied once for the whole batch: a
  // revokeOne per victim copied installs, grants, presence keys and ssh_revoke_pending each time, so
  // healing a head of 3000 installs took seconds of CPU in one commit (CI shard timeouts,
  // https://github.com/manaflow-ai/cmux/issues/56145). Keep it in step with revokeOne.
  const gone = new Set(victims.map((i) => i.id))
  const keyed = new Set<string>()
  const installs = { ...state.installs }
  const grants = { ...state.grants }
  const pending = { ...state.ssh_revoke_pending }
  let pendingChanged = false
  const confirm = state.confirm
  const keys = confirm ? { ...confirm.presence_keys } : undefined
  const audit: Array<NonNullable<UserState["confirm"]>["audit"][number]> = []
  const level = confirm ? homeUser.userLevelOf(confirm) : undefined
  const outbox: Array<OutboxItem> = []
  for (const cur of victims) {
    const next = { ...cur, revoked_at: now }
    const teams = state.user ? [...new Set([state.user.personal_team, ...(cur.bound_team ? [cur.bound_team] : []), ...(cur.sso_team ? [cur.sso_team] : []), ...Object.keys(state.team_index ?? {})])] : []
    if (teams.length > 0 && state.user) {
      pending[cur.id] = { user: state.user.id, teams, at: now }
      pendingChanged = true
    }
    const key = keys?.[cur.id]
    if (keys && key && key.revoked_at === null) {
      keys[cur.id] = { ...key, revoked_at: now }
      keyed.add(cur.id)
      audit.push({ at: now, kind: "key_revoked" as const, by: "system:install.revoke", from: level!, to: level!, install: cur.id })
    }
    const g = grants[cur.grant]
    if (g?.grantee === cur.id) delete grants[cur.grant]
    else if (g) grants[g.id] = { ...g, revoked_at: now }
    delete installs[cur.id]
    outbox.push({ kind: "install.upsert", entity: cur.id, payload: { ...next, public_jwk: undefined, user: state.user?.id } })
  }
  const next: UserState = {
    ...state,
    installs,
    grants,
    ...(pendingChanged ? { ssh_revoke_pending: pending } : {}),
    push_targets: Object.fromEntries(Object.entries(state.push_targets ?? {}).filter(([, t]) => !gone.has(t.install))),
    ...(confirm && keys && keyed.size > 0 ? { confirm: { ...confirm, presence_keys: keys, challenges: confirm.challenges.filter((c) => !keyed.has(c.install)), audit: [...confirm.audit, ...audit].slice(-homeUser.MAX_AUDIT) } } : {})
  }
  // Each victim's presence key goes with its install: a revoked key with no install is dead weight.
  return { state: dropStaleKrlNotices(dropOrphanPresenceKeys(next), now), outbox, evicted: victims.map((i) => i.id) }
}

/**
 * Revokes an install in one commit: the install, its grant and its push targets (so no push
 * reaches a revoked device). Shared by install.revoke, install.sign_out and install.revoke_by_team.
 * The same commit drops the oldest revoked installs past MAX_REVOKED_INSTALLS.
 */
const revokeInstall = (state: UserState, cur: typeof Install.Type, now: number): ReduceResult<UserState> => {
  const r = revokeOne(state, cur, now)
  return r.ok && r.changed !== false ? { ...r, state: pruneRevokedInstalls(r.state) } : r
}

// evictStaleInstalls applies these same effects in one batch: change both together.
const revokeOne = (state: UserState, cur: typeof Install.Type, now: number): ReduceResult<UserState> => {
  if (cur.revoked_at !== null) return { ok: true, state, value: cur, changed: false }
  const next = { ...cur, revoked_at: now }
  const g = state.grants[cur.grant]
  // Every team whose CA may have signed for it (cx-44j.50): the personal team, the bound team, the team whose SSO
  // authorized it, and every team the user belongs to (any member may get a team certificate from any install).
  const teams = state.user ? [...new Set([state.user.personal_team, ...(cur.bound_team ? [cur.bound_team] : []), ...(cur.sso_team ? [cur.sso_team] : []), ...Object.keys(state.team_index ?? {})])] : []
  const notice: KrlNotice | undefined = teams.length > 0 && state.user ? { user: state.user.id, teams, at: now, ...(SERVER_INSTALL_KINDS.has(cur.kind) ? { server: true as const, ...(cur.bound_team ? { host: cur.bound_team } : {}) } : {}) } : undefined
  const kept = dropStaleKrlNotices(state, now).ssh_revoke_pending
  const pending = notice ? { ...kept, [cur.id]: notice } : kept
  return {
    ok: true,
    state: {
      ...revokePresenceKey(state, cur.id, now),
      ...(pending ? { ssh_revoke_pending: pending } : {}),
      push_targets: Object.fromEntries(Object.entries(state.push_targets ?? {}).filter(([, t]) => t.install !== cur.id)),
      installs: { ...state.installs, [cur.id]: next },
      grants: g ? { ...state.grants, [g.id]: { ...g, revoked_at: now } } : state.grants
    },
    value: next,
    outbox: [{ kind: "install.upsert", entity: cur.id, payload: { ...next, public_jwk: undefined, user: state.user?.id } }]
  }
}

/**
 * home-core's caller rules read `install_kind` (owner device = mac or ios install). UserDO owns
 * the installs, so it stamps the kind from its own record, never from the token.
 */
const withInstallKind = (state: UserState, p: Principal): Principal => {
  if (p.kind !== "install" || !p.install) return p
  const kind = state.installs[p.install]?.kind
  return kind ? { ...p, install_kind: kind } : p
}

/**
 * Default grant per install kind, and the most a register may ask for (it may narrow, never widen):
 * - ios: read, mutate-own (L14-1) and the narrow cloud-link class (link_token, and a force-command
 *   restricted team_vm.ssh_cert agent certificate: cx-wb5.66; CLOUD-LINK-FOLLOWUPS 5);
 * - mac (the cmux Mac app, cx-wb5.64): the phone grant plus mutate-shared (start, pause, rename team
 *   machines through the credential relay); never execute. An install with neither execute nor
 *   cloud-link gets no SSH certificate (team-ssh-ca.ts). The kind is self-declared by the session holder
 *   (a cli or web register keeps execute), so this caps a stolen install token, not the session;
 *   installs registered before this cap (the feat-cmux-next-ios Mac link host, 8fa5131c7964) lose
 *   execute once through install.mac_execute_narrow;
 * - vm: vm-self only; every other kind (cli, ...): all install classes.
 * money and destructive are never install classes (G8 approvals, cx-wb5.65).
 */
export const defaultInstallClasses = (kind: string): ReadonlyArray<(typeof INSTALL_CLASSES)[number] | "cloud-link" | "vm-self"> =>
  kind === "ios"
    ? ["read", "mutate-own", "cloud-link"]
    : kind === "mac"
      ? ["read", "mutate-own", "mutate-shared", "cloud-link"]
      : kind === "vm"
        ? ["vm-self"]
        : kind === "team-vm"
          ? ["read", "mutate-own"]
        : INSTALL_CLASSES
const defaultClasses = defaultInstallClasses

export const makeUserDomain = (appIdHash: string): Domain<UserState> => withInstallAuthority({
  initial: () => ({ user: null, installs: {}, grants: {} }),

  authorize: (state, op, _params, principal) => {
    if (DEFAULT_CHIEF_OPS.has(op)) return defaultChiefAllowed(state, principal) ? undefined : { code: "auth.forbidden", message: "only this user's signup outbox provisions its default Chief" }
    // A system principal is built only by server code (a DO, or the Worker for pairing's install.register_server, sent by DO RPC that only Worker code reaches); internal ops only. Also push.target.drop.
    const confirm = USER_CONFIRM_OPS.has(op)
    const confirmRefused = () =>
      confirm && !homeUser.authorizeUserConfirm(op, withInstallKind(state, principal), confirmEnv(state, appIdHash, Date.now())) ? { code: "auth.forbidden", message: `${op} is not allowed for this caller` } : undefined
    if (principal.kind === "system") return admit("cloud:UserDO", op, principal, () => undefined, Date.now()) ?? confirmRefused()
    if (state.user && principal.user !== state.user.id) return { code: "auth.forbidden", message: "not this user" }
    // A Chief's create or rename from its Cloud brain (UserDO.chiefManage, server code only); user-chief.ts narrows the params.
    if (principal.kind === "agent" && principal.identity === `agent:${principal.agent} via chief`) return (op === "chief.create" || op === "chief.update" || op === "channel.create") && principal.agent !== undefined && chiefActive(state, principal.agent) ? undefined : { code: "auth.forbidden", message: "a Chief creates chiefs and renames other chiefs only" }
    if (!userPathAllowed(state, principal)) return { code: "auth.forbidden", message: "install revoked or unknown" }
    return admit("cloud:UserDO", op, principal, (p) => grantFor(state, p), Date.now()) ?? confirmRefused()
  },

  reduce: (state, op, params, ctx) => {
    const p = ctx.principal
    if (DEFAULT_CHIEF_OPS.has(op)) return reduceDefaultChief(state, op, params, ctx)
    if (CHIEF_OPS.has(op)) return reduceChief(state, op, (params ?? {}) as Record<string, unknown>, ctx)
    if (USER_CONFIRM_OPS.has(op)) return reduceConfirm(state, op, params, { ...ctx, principal: withInstallKind(state, p) }, appIdHash)
    switch (op) {
      case "user.ensure": {
        if (!p.user || !p.stack_user_id || !p.team) return reject("auth.forbidden", "user.ensure needs a Stack session")
        const claimed: UserProfile = {
          id: p.user,
          stack_user_id: p.stack_user_id,
          email: p.email ?? null,
          email_verified: p.email_verified === true,
          display_name: p.display_name ?? p.email?.split("@")[0] ?? "cmux user",
          // Derived from the user, never the request's team (x-cmux-team names a shared team; cx-3bi.43 review P1-1).
          personal_team: personalTeamIdFor(p.user)
        }
        // A token minted before an email change still carries the old email until it expires
        // (minutes). Within EMAIL_REVERT_GUARD_MS of a change, a claim of the address just
        // replaced keeps the current email, so devices with older tokens cannot flap it.
        const last = state.last_email_change
        const stale = state.user !== null && last !== undefined && ctx.now < last.at + EMAIL_REVERT_GUARD_MS && sameEmail(claimed.email, last.email)
        const profile: UserProfile = stale && state.user
          ? { ...claimed, email: state.user.email, email_verified: state.user.email_verified, display_name: p.display_name ?? state.user.display_name }
          : claimed
        const same = JSON.stringify(state.user) === JSON.stringify(profile)
        // A verified address that is replaced (or stops being verified) keeps getting security
        // notices for 14 days (cx-44j.45); a replaced one is also told of the change (never the new
        // address). Earliest entries are kept, so later changes cannot evict the owner's address.
        const oldVerified = state.user?.email_verified && state.user.email ? state.user.email : null
        const newVerified = profile.email_verified && profile.email ? profile.email : null
        // The first ensure queues the default Chief and its machine; the flag keeps the backfill from queueing them again.
        let next: UserState = state.user === null ? { ...state, user: profile, migrations: { ...state.migrations, default_chief_machine: true } } : { ...state, user: profile }
        let notices: ReadonlyArray<OutboxItem> = []
        if (oldVerified && !sameEmail(oldVerified, newVerified)) {
          // The replaced address always stays (its window starts now); the others keep their
          // times, and when the list is full the newest of them go, never the earliest.
          const others = (state.previous_emails ?? [])
            .filter((e) => ctx.now < e.changed_at + PREVIOUS_EMAIL_WINDOW_MS && !sameEmail(e.email, newVerified) && !sameEmail(e.email, oldVerified))
            .sort((a, b) => a.changed_at - b.changed_at)
            .slice(0, MAX_PREVIOUS_EMAILS - 1)
          next = { ...next, previous_emails: [...others, { email: oldVerified, changed_at: ctx.now }], last_email_change: { email: oldVerified, at: ctx.now } }
          // The same mailbox in other letter case is no change of address: no notice.
          if (!sameEmail(oldVerified, profile.email)) {
            notices = homeUser.emailChangedNotice({ user: profile.id, locale: "en", emails: [oldVerified, ...others.map((e) => e.email)] }, ctx.now)
          }
        }
        return {
          ok: true,
          state: next,
          value: profile,
          changed: !same,
          outbox: same ? [] : [{ kind: "user.upsert", entity: profile.id, payload: profile }, ...notices, ...(state.user === null ? signupChiefOutbox(profile.id) : [])]
        }
      }
      case "install.register":
      case "install.register_server": {
        // Prune first, in this commit: a head already past the size limit heals on its next register.
        const base = pruneRevokedInstalls(dropStaleKrlNotices(state, ctx.now))
        if (!base.user) return reject("validation.invalid", "call user.ensure first")
        const d = op === "install.register_server" ? decodeParams<typeof InstallRegisterServerParams.Type>({ params: InstallRegisterServerParams } as unknown as CloudOpDef, params) : decodeParams<typeof InstallRegister.params.Type>(InstallRegister, params)
        if (!d.ok) return d
        const v = d.value as typeof InstallRegisterServerParams.Type
        // Server kinds are created only by the server (pairing, Cloud bind), never declared by a client.
        const reserved = SERVER_INSTALL_KINDS.has(v.kind)
        if (op === "install.register" && reserved) return reject("install.kind_reserved", `install kind ${v.kind} is created by the server, not registered by a client`)
        if (op === "install.register_server" && (!reserved || p.kind !== "system")) return reject("validation.invalid", "install.register_server takes only a server kind from the server")
        // A VM install speaks for exactly one machine; no other install names one.
        if ((v.kind === "vm") !== (v.bound_machine !== undefined) || (v.kind === "vm" && v.bound_team === undefined)) return reject("validation.invalid", "a vm install names its bound team and machine; no other install does")
        if (v.kind === "team-vm" && v.bound_team === undefined) return reject("validation.invalid", "a team-vm install names its bound team")
        const thumbprint = jwkThumbprint(v.public_jwk)
        if (Object.values(base.installs).some((i) => i.thumbprint === thumbprint && i.revoked_at === null)) {
          return reject("validation.invalid", "this public key is already registered")
        }
        // A new client install past MAX_ACTIVE_INSTALLS signs out the stalest ones in this commit, instead of a head
        // that grows until owner.state_full locks the account out (cmux-platform#1843).
        const evict = reserved ? { state: base, outbox: [], evicted: [] } : evictStaleInstalls(base, ctx.now)
        const install = ctx.newId("inst")
        const grant = ctx.newId("grant")
        const left = p.sso_team ? base.sso_left?.[p.sso_team] : undefined
        const stampSso = Boolean(p.sso_team) && (p.kind === "session" || (op === "install.register_server" && p.kind === "system" && (left === undefined || (v.sso_seen_at ?? -1) > left)))
        const device = v.device ?? ctx.newId("dev")
        // A caller may narrow the default grant (a paired server asks for read and mutate-own), never widen it.
        const allowed = defaultClasses(v.kind)
        const requested = v.op_classes ?? allowed
        if (requested.some((c) => !(allowed as ReadonlyArray<string>).includes(c))) return reject("validation.invalid", "op_classes may only narrow the default install grant")
        const g: typeof Grant.Type = {
          id: grant,
          grantee: install,
          op_classes: [...new Set(requested)],
          approval: "none",
          expires_at: null,
          revoked_at: null,
          created_from: "install"
        }
        const i: typeof Install.Type = {
          id: install,
          device,
          kind: v.kind,
          name: v.name,
          device_name: v.device_name,
          platform: v.platform,
          // A session's SSO is fresh (the Worker resolves it without cache for install.register); a server-made install
          // carries a stored one, stamped only if it was seen after the user left that team (sso_seen_at; cx-44j.51).
          ...(stampSso ? { sso_team: p.sso_team } : {}),
          public_jwk: v.public_jwk,
          thumbprint,
          grant,
          created_at: ctx.now,
          revoked_at: null,
          ...(v.bound_team ? { bound_team: v.bound_team } : {}),
          ...(v.bound_machine ? { bound_machine: v.bound_machine } : {}),
          ...(v.capabilities?.length ? { capabilities: [...v.capabilities] } : {})
        }
        return {
          ok: true,
          state: { ...(stampSso && p.sso_team ? withoutSsoLeft(evict.state, p.sso_team) : evict.state), installs: { ...evict.state.installs, [install]: i }, grants: { ...evict.state.grants, [grant]: g } },
          value: i,
          outbox: [...evict.outbox, { kind: "install.upsert", entity: install, payload: { ...i, public_jwk: undefined, user: base.user.id } }]
        }
      }
      case "install.ios_cloud_link_migrate": {
        if (p.kind !== "system") return reject("auth.forbidden", "internal op")
        const ids = iosGrantsToMigrate(state)
        if (state.migrations?.ios_cloud_link) return { ok: true, state, value: { migrated: 0 }, changed: false }
        const grants = { ...state.grants }
        for (const id of ids) grants[id] = { ...grants[id]!, op_classes: [...grants[id]!.op_classes, "cloud-link"] }
        // Done once per user: later iPhone installs keep the grant their client asked for.
        return { ok: true, state: { ...state, grants, migrations: { ...state.migrations, ios_cloud_link: true } }, value: { migrated: ids.length } }
      }
      case "install.mac_execute_narrow": {
        if (p.kind !== "system") return reject("auth.forbidden", "internal op")
        if (state.migrations?.mac_execute_narrow) return { ok: true, state, value: { narrowed: 0 }, changed: false }
        const ids = macGrantsToNarrow(state)
        const grants = { ...state.grants }
        // Narrowing only: execute goes, every other class stays, nothing is added.
        for (const id of ids) grants[id] = { ...grants[id]!, op_classes: grants[id]!.op_classes.filter((c) => c !== "execute") }
        return { ok: true, state: { ...state, grants, migrations: { ...state.migrations, mac_execute_narrow: true } }, value: { narrowed: ids.length } }
      }
      case "install.rename": {
        const d = decodeParams<typeof InstallRename.params.Type>(InstallRename, params)
        if (!d.ok) return d
        const cur = state.installs[d.value.install]
        if (!cur) return reject("selector.not_found", "install not found")
        // Single writer: an install renames only itself; the human session may rename any.
        if (p.kind !== "session" && p.install !== cur.id) return reject("auth.forbidden", "an install may rename only itself", { owner: cur.id })
        if (cur.revoked_at !== null) return reject("validation.invalid", "install is revoked")
        const next: Mutable<typeof Install.Type> = { ...cur, name: d.value.name }
        if (cur.name === next.name) return { ok: true, state, value: cur, changed: false }
        return {
          ok: true,
          state: { ...state, installs: { ...state.installs, [cur.id]: next } },
          value: next,
          outbox: [{ kind: "install.upsert", entity: cur.id, payload: { ...next, public_jwk: undefined, user: state.user?.id } }]
        }
      }
      case "install.revoke_by_team": {
        // Only the bound team's TeamDO (system:team:<team>), when that team revoked the server.
        const v = params as { install: string; team: string; by: string }
        if (p.kind !== "system" || p.identity !== `system:team:${v.team}`) return reject("auth.forbidden", "internal op of the bound team")
        const cur = state.installs[v.install]
        if (!cur) return reject("selector.not_found", "install not found")
        if (cur.bound_team !== v.team) return reject("auth.forbidden", "install is not bound to this team")
        return revokeInstall(state, cur, ctx.now)
      }
      case "user.team_left": {
        // Only the team's own TeamDO (system:team:<id>) after it removed this user (cx-44j.47).
        const { team, at } = (params ?? {}) as { team?: unknown; at?: unknown }
        if (typeof team !== "string" || p.kind !== "system" || p.identity !== `system:team:${team}`) return reject("auth.forbidden", "internal op of the team's TeamDO")
        // Only installs that existed at the removal: a late delivery after a re-join keeps the new ones.
        const before = typeof at === "number" ? at : ctx.now
        let next = state
        const outbox: Array<OutboxItem> = []
        const revoked: Array<string> = []
        const ssoDropped: Array<string> = []
        // No authority derived from the team survives the removal: an install bound to the team is revoked; any
        // other install the team's SSO authorized keeps working for the person but loses that SSO (never a sign-out).
        for (const cur of Object.values(state.installs)) {
          if (cur.revoked_at !== null || cur.created_at > before) continue
          if (cur.bound_team === team) {
            const r = revokeInstall(next, next.installs[cur.id]!, ctx.now)
            if (!r.ok) return r
            next = r.state
            outbox.push(...(r.outbox ?? []))
            revoked.push(cur.id)
          } else if (cur.sso_team === team) {
            const { sso_team: _dropped, ...kept } = next.installs[cur.id]!
            next = { ...next, installs: { ...next.installs, [cur.id]: kept } }
            outbox.push({ kind: "install.upsert", entity: cur.id, payload: { ...kept, public_jwk: undefined, user: state.user?.id } })
            ssoDropped.push(cur.id)
          }
        }
        const recorded = (state.sso_left?.[team] ?? -1) >= before
        if (revoked.length === 0 && ssoDropped.length === 0 && recorded) return { ok: true, state, value: { revoked, sso_dropped: ssoDropped }, changed: false }
        return { ok: true, state: recorded ? next : withSsoLeft(next, team, before), value: { revoked, sso_dropped: ssoDropped }, outbox }
      }
      case "user.team_index": {
        // Only the team's own TeamDO (its outbox delivers as system:team:<id>) indexes that team.
        const v = params as { team?: unknown; role?: unknown; kind?: unknown }
        if (typeof v.team !== "string" || p.kind !== "system" || p.identity !== `system:team:${v.team}`) return reject("auth.forbidden", "internal op of the team's TeamDO")
        const cur = state.team_index?.[v.team]
        if (v.role === null) {
          if (!cur) return { ok: true, state, value: null, changed: false }
          const { [v.team]: _gone, ...rest } = state.team_index ?? {}
          return { ok: true, state: { ...state, team_index: rest }, value: null }
        }
        if (!TEAM_ROLES.has(v.role as string) || !TEAM_KINDS.has(v.kind as string)) return reject("validation.invalid", "role must be a team role (owner, admin, member, billing, guest); kind personal or stack")
        const role = v.role as string
        const kind = v.kind as string
        if (cur && cur.role === role && cur.kind === kind) return { ok: true, state, value: cur, changed: false }
        // The user head is one row: a user in more than MAX_TEAM_INDEX teams is refused (logged by the sender).
        if (!cur && Object.keys(state.team_index ?? {}).length >= MAX_TEAM_INDEX) return reject("user.team_index_full", `a user belongs to at most ${MAX_TEAM_INDEX} teams`)
        return { ok: true, state: { ...state, team_index: { ...(state.team_index ?? {}), [v.team]: { role, kind } } }, value: { role, kind } }
      }
      case "install.ssh_revoke_done": {
        // UserDO's own alarm, after the listed teams of the notice confirmed the KRL entries.
        if (p.kind !== "system" || p.identity !== "system:user") return reject("auth.forbidden", "internal op of this UserDO")
        const { install, teams } = params as { install: string; teams?: ReadonlyArray<string> }
        // Notices past their TTL leave in the same commit (KRL_NOTICE_TTL_MS).
        const fresh = dropStaleKrlNotices(state, ctx.now)
        const cur = fresh.ssh_revoke_pending?.[install]
        if (!cur) return fresh === state ? { ok: true, state, value: { install }, changed: false } : { ok: true, state: fresh, value: { install } }
        // The teams that confirmed leave the notice (cx-44j.51); without a list (older callers) every team did.
        const left = teams ? cur.teams.filter((t) => !teams.includes(t)) : []
        if (left.length === cur.teams.length) return fresh === state ? { ok: true, state, value: { install, left }, changed: false } : { ok: true, state: fresh, value: { install, left } }
        const { [install]: _done, ...rest } = fresh.ssh_revoke_pending!
        return { ok: true, state: { ...fresh, ssh_revoke_pending: left.length === 0 ? rest : { ...rest, [install]: { ...cur, teams: left } } }, value: { install, left } }
      }
      case "install.revoke": {
        const d = decodeParams<typeof InstallRevoke.params.Type>(InstallRevoke, params)
        if (!d.ok) return d
        const cur = state.installs[d.value.install]
        if (!cur) return reject("selector.not_found", "install not found")
        return revokeInstall(state, cur, ctx.now)
      }
      case "install.sign_out": {
        // The calling install only (L14-2): sign-out leaves nothing usable on the device.
        const cur = p.install ? state.installs[p.install] : undefined
        if (!cur || p.kind !== "install") return reject("auth.forbidden", "only an install signs itself out")
        return revokeInstall(state, cur, ctx.now)
      }
      case "home.settings.set": {
        if (p.kind !== "session") return reject("auth.forbidden", "home.settings.set needs a user session")
        const r = homeUser.reduceHomeSettings(state.home_settings, params)
        if (!r.ok) return reject("validation.invalid", r.code)
        if (JSON.stringify(state.home_settings) === JSON.stringify(r.settings)) return { ok: true, state, value: r.settings, changed: false }
        return { ok: true, state: { ...state, home_settings: r.settings }, value: r.settings }
      }
      case "push.target.register":
      case "push.target.remove":
      case "push.target.drop":
        return reducePushTarget(state, op, params, ctx)
      default:
        return reject("validation.invalid", `unknown op ${op}`)
    }
  }
})

/** The domain without an App Attest app id (tests, and deployments where IOS_APP_ID is unset). */
export const userDomain = makeUserDomain("")

export { ALL_CLASSES }
