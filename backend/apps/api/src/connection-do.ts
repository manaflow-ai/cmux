import { envForObject } from "./build-space.ts"
import { createHash } from "node:crypto"
import { canonicalJson, LEDGER_RETENTION_MS, type OwnerFrame, type Principal, type RejectFrame } from "@cmux/ownership"
import { cloudOpByName, PENDING_CONNECTION_TTL_MS, type Connection, type IntegrationProvider } from "@cmux/protocol"
import { chiefJobsEvent } from "./chief-brain-cc/jobs-upstash.ts"
import { connectionsDomain, expiredForgets, githubInstallationOf, githubRepoAllowed, lockNoticePending, lockOf, mayUse, pendingExpiries, policyOf, providerAllowed, type ConnectionsState } from "./domains/connections.ts"
import { decodeParams } from "./domains/common.ts"
import { MAX_LINKED_REPOS } from "./integrations/provider-core.ts"
import { personalTeamIdFor } from "./domains/user.ts"
import type { Env, RawEnv } from "./env.ts"
import { createFallbackTable, loadCredential, nextResealAt, resealFallbacks, storeCredential } from "./integrations/credentials.ts"
import type { ExternalReply, ProviderEvent } from "./integrations/external.ts"
import { runLedgered } from "./integrations/external-ledger.ts"
import { answerAdmitted } from "./integrations/approval-route.ts"
import { APPROVAL_ITEM_OPS, approvalLedger, deliverAnswers, expireApprovals, gateRiskyOp, type GateHost, needsApproval, postIntegrationApproval, runApproved, withApprovalClass } from "./integrations/approval-gate.ts"
import { approvalView, createApprovalTable, nextApprovalAt, pruneApprovals, APPROVAL_RETENTION_MS } from "./integrations/approvals.ts"
import { createWatchTable, nextWatchAt, recordStopFailure, watchOf } from "./integrations/gmail-push.ts"
import { onDisconnect, onGmailPush, runWatchWork, startWatchSafely, stopWatchWith, watchSoon, type GooglePush, type WatchHost } from "./integrations/google-watches.ts"
import { createRevocationTable, drainRevocations, nextRevocationAt, takeCredentialForRevocation } from "./integrations/revocations.ts"
import * as ghTokens from "./integrations/github-tokens.ts"
import * as ghUser from "./integrations/github-user-tokens.ts"
import { appRequestedPermissions, createConfigurePageTable, githubConnectTarget, installationPage, type GithubConnectTarget } from "./integrations/github-connect.ts"
import { addListener, createListenerTable, githubChangeOf, GithubPushCoalescer, listeners, removeListener, type IntegrationChangedFrame } from "./integrations/github-push.ts"
import {
  github,
  githubScopesOf,
  ProviderError,
  providerForOp,
  providers,
  scopesToRequest,
  type Credential,
  type Http,
  githubAppSlug,
  githubLinkInstallation,
  githubUserInstallations,
} from "./integrations/providers.ts";
import { OwnerDO, type ReadResult } from "./owner-do.ts"
import type { DeliverResult, TargetItem } from "./do-outbox.ts"
import { claimGitHubDelivery, createGitHubDeliveryTable, finishGitHubDelivery } from "./ingress/github-deliveries.ts"
import { isAgentGatewayPrincipal, resolveConnectionPrincipal } from "./agent-gateway-principal.ts"

export type { ExternalReply, ProviderEvent } from "./integrations/external.ts"

/** Synchronous, so the ledger check and insert happen in one turn with no await between. */
const sha256 = (s: string) => createHash("sha256").update(s).digest("base64url")

/**
 * ConnectionDO: one per owner team (spec integrations.md; the spec's
 * per-connection object is per team here, see the decision note in the PR).
 * Owns connection records through the op protocol and, outside entity state,
 * the sealed provider credentials. Ops with external effects (finishing an
 * OAuth flow, provider calls) run here with their own idempotency ledger:
 * a retry with the same key replays the stored reply, and a key whose call
 * was cut off answers `mutation.indeterminate` instead of calling twice.
 */
/** An SSO or MDM lock, which TeamPolicy never replaces. */
const managedBy = (source: string): "sso" | "mdm" | null => (source === "sso" || source === "mdm" ? source : null)

/** How many gone installations one status read reconciles before it answers (each costs a GitHub read). */
const MAX_STATUS_RECONCILES = 3
/**
 * How often one person's GitHub installations (or one installation's repositories they see) are read again from GitHub
 * for a miss (cmux#66109): an App installed on a new account, or a repository added, serves within this long.
 */
export const GITHUB_DISCOVERY_TTL_MS = 2 * 60_000
const ID_ALPHABET = "abcdefghijklmnopqrstuvwxyz0123456789"
/** A connection id (`conn_` and 20 of [a-z0-9]), for a connection this object links itself. */
const newConnectionId = () => `conn_${Array.from(crypto.getRandomValues(new Uint8Array(20)), (b) => ID_ALPHABET[b % 36]).join("")}`

export class ConnectionDO extends OwnerDO<ConnectionsState> {
  /** Provider HTTP. Tests replace it on the live instance. */
  http: Http = (r) => fetch(r)
  /** One token refresh at a time per connection (rotating refresh tokens are single use). */
  private readonly refreshing = new Map<string, Promise<Credential>>()

  constructor(ctx: DurableObjectState, raw: RawEnv) {
    const env = envForObject(ctx, raw)
    super(ctx, env, connectionsDomain, "connections", (p) => ({
      identity: p.kind === "system" ? p.identity : (p.install ?? `user:${p.user}`),
      ...(p.kind ? { kind: p.kind } : {}),
      ...(p.user ? { user: p.user } : {}),
      ...(p.team ? { team: p.team } : {}),
      ...(p.install ? { install: p.install } : {}),
      ...(p.display_name ? { display_name: p.display_name } : {})
    }))
    const sql = ctx.storage.sql
    // Credentials: sealed, never in state, events, snapshots, the ledger, logs or the projection.
    sql.exec(`CREATE TABLE IF NOT EXISTS credentials (connection TEXT PRIMARY KEY, generation INTEGER NOT NULL, sealed TEXT NOT NULL, updated_at INTEGER NOT NULL)`)
    sql.exec(`CREATE TABLE IF NOT EXISTS external_calls (
      identity TEXT NOT NULL, idempotency_key TEXT NOT NULL, op TEXT NOT NULL, params_hash TEXT NOT NULL,
      status TEXT NOT NULL, reply TEXT, created_at INTEGER NOT NULL, PRIMARY KEY (identity, idempotency_key))`)
    sql.exec(`CREATE INDEX IF NOT EXISTS external_calls_created ON external_calls (created_at)`)
    sql.exec(`CREATE TABLE IF NOT EXISTS refused_system_ops (key TEXT PRIMARY KEY, code TEXT NOT NULL, at INTEGER NOT NULL)`)
    createRevocationTable(sql)
    createWatchTable(sql)
    createFallbackTable(sql)
    createApprovalTable(sql)
    ghTokens.createGithubTokenTable(sql)
    ghUser.createGithubUserTokenTable(sql)
    createListenerTable(sql)
    createConfigurePageTable(sql)
    createGitHubDeliveryTable(sql)
  }

  protected read(state: ConnectionsState, op: string, _params: unknown, principal: Principal): ReadResult {
    if (!principal.team || (state.owner !== null && state.owner !== principal.team)) return { ok: false, code: "auth.forbidden", message: "not this team's connections" }
    if (op === "integration.policy.get") return { ok: true, value: policyOf(state), revision: "" }
    if (op === "integration.approval.get") return approvalView(this.ctx.storage.sql, principal, _params, Date.now())
    if (op !== "integration.list") return { ok: false, code: "validation.invalid", message: `unknown read ${op}` }
    const connections = Object.values(state.connections)
      .filter((c) => mayUse(c, principal))
      .sort((a, b) => a.created_at - b.created_at)
    const configured = (Object.keys(providers) as Array<IntegrationProvider>).map((provider) => ({ provider, configured: Boolean(this.env.INTEGRATIONS_KEK) && providers[provider].configured(this.env) }))
    return { ok: true, value: { connections, providers: configured }, revision: "" }
  }

  protected maySubscribe(state: ConnectionsState, principal: Principal): boolean {
    return Boolean(principal.team && (state.owner === null || state.owner === principal.team))
  }

  /** The external-effect ledger keeps the same 7-day replay window as the op ledger. */
  protected override onPrune(before: number): void {
    this.ctx.storage.sql.exec(`DELETE FROM external_calls WHERE created_at < ?`, before)
    pruneApprovals(this.ctx.storage.sql, Date.now() - APPROVAL_RETENTION_MS)
    // A refused op's target connection is gone or no longer pending by then.
    const ids = new Set(Object.keys(this.boundEngine?.currentState.connections ?? {}))
    for (const r of this.ctx.storage.sql.exec<{ key: string }>(`SELECT key FROM refused_system_ops WHERE at < ?`, before).toArray()) {
      if (!ids.has(r.key.slice(r.key.indexOf(":") + 1))) this.ctx.storage.sql.exec(`DELETE FROM refused_system_ops WHERE key = ?`, r.key)
    }
  }

  /** The earliest of: a pending connection's expiry, an expired one leaving state, the external-call ledger's prune. */
  protected override nextWakeAt(state: ConnectionsState, _now: number): number | null {
    const oldest = this.ctx.storage.sql.exec<{ at: number | null }>(`SELECT MIN(created_at) AS at FROM external_calls`).toArray()[0]?.at
    const times: Array<number> = []
    if (oldest !== null && oldest !== undefined) times.push(Number(oldest) + LEDGER_RETENTION_MS)
    const skip = this.skipped()
    const expiry = pendingExpiries(state).find((p) => !skip.has(`expire:${p.connection}`))
    if (expiry) times.push(expiry.at)
    const forget = expiredForgets(state).find((p) => !skip.has(`forget:${p.connection}`))
    if (forget) times.push(forget.at)
    if (lockNoticePending(state)) times.push(Math.max(_now, this.noticeRetryAt ?? _now))
    for (const t of [nextRevocationAt(this.ctx.storage.sql), nextWatchAt(this.ctx.storage.sql), nextResealAt(this.ctx.storage.sql), nextApprovalAt(this.ctx.storage.sql), ghTokens.nextLedgerAt(this.ctx.storage.sql)]) if (t !== null) times.push(t)
    return times.length === 0 ? null : Math.min(...times)
  }

  /** System ops that were refused: never retried, so a refusal cannot spin the alarm. Logged loudly. */
  private skipped(): Set<string> {
    return new Set(this.ctx.storage.sql.exec<{ key: string }>(`SELECT key FROM refused_system_ops`).toArray().map((r) => r.key))
  }

  private runSystem(op: string, params: unknown, key: string): RejectFrame | undefined {
    const res = this.submitSystem(op, params, key)
    const rej = res.frames.find((f): f is RejectFrame => f.t === "reject")
    if (rej) {
      this.ctx.storage.sql.exec(`INSERT OR IGNORE INTO refused_system_ops (key, code, at) VALUES (?, ?, ?)`, key, rej.code, Date.now())
      console.error(JSON.stringify({ msg: "connection system op refused", key, code: rej.code }))
    }
    return rej
  }

  /** Backoff for lock notices to TeamDO (in memory: a restart retries at once). */
  private noticeRetryAt: number | null = null
  private noticeAttempts = 0

  /**
   * Tells TeamDO about the latest SSO/MDM lock change until it acknowledges
   * (durable: the pending change is state, the alarm retries with backoff).
   */
  private async deliverLockNotice(team: string, now: number) {
    const state = this.boundEngine?.currentState
    if (!state || !lockNoticePending(state)) return
    if (this.noticeRetryAt !== null && now < this.noticeRetryAt) return
    const version = state.lock_version ?? 0
    // A refused ack is never retried (refused_system_ops), so it cannot spin the alarm.
    if (this.skipped().has(`lock-acked:${version}`)) return
    try {
      const stub = this.env.TEAM_DO.get(this.env.TEAM_DO.idFromName(team))
      const r = (await stub.integrationLockChanged(team, lockOf(policyOf(state)), version, state.lock_epoch ?? "")) as { ok: boolean; message?: string }
      // Notices carry this object's epoch, so a key conflict here is a real fault: retry with backoff.
      if (!r.ok) throw new Error(r.message ?? "refused")
      if (this.runSystem("integration.policy.lock_acked", { version }, `lock-acked:${version}`)) throw new Error("lock_acked refused")
      this.noticeAttempts = 0
      this.noticeRetryAt = null
    } catch (e) {
      this.noticeAttempts += 1
      this.noticeRetryAt = now + Math.min(5 * 60_000, 1000 * 2 ** this.noticeAttempts)
      console.error(JSON.stringify({ msg: "lock notice to TeamDO failed", team, version, error: String(e) }))
    }
  }

  /**
   * RPC from TeamDO after an admin's audited team.integration.release_lock:
   * drops the SSO/MDM lock (values stay); the lock notice then flows back.
   */
  async releaseManagedLock(team: string, requestedBy: string, idempotencyKey: string): Promise<{ ok: boolean; message?: string }> {
    this.bind(team)
    const res = this.submitSystem("integration.policy.release_managed", { requested_by: requestedBy }, idempotencyKey)
    const rej = res.frames.find((f): f is RejectFrame => f.t === "reject")
    if (rej) return { ok: false, message: rej.message }
    return { ok: true }
  }

  /** Expires pending connections whose lifetime ended and drops long-expired ones; keys make repeated alarms replays. */
  protected override async onWake(now: number): Promise<void> {
    const engine = this.boundEngine
    if (!engine) return
    const entity = (this.boundEntity() ?? undefined)
    if (entity) await this.deliverLockNotice(entity, now)
    await this.revokeAtProviders(now)
    await ghTokens.drainTokenRevocations(this.ledger(), now).catch((e) => console.error(JSON.stringify({ msg: "github token revocation drain failed", error: e instanceof Error ? e.name : "unknown" })))
    await runWatchWork(this.watchHost(), engine.currentState.connections, now)
    await resealFallbacks(this.ctx.storage.sql, this.env, this.http, engine.currentState.connections, now)
    expireApprovals(this.ctx.storage.sql, now)
    pruneApprovals(this.ctx.storage.sql, now - APPROVAL_RETENTION_MS)
    const skip = this.skipped()
    for (const p of pendingExpiries(engine.currentState)) {
      if (p.at > now) break
      if (!skip.has(`expire:${p.connection}`)) this.runSystem("connection.expire", { connection: p.connection, at: now }, `expire:${p.connection}`)
    }
    for (const p of expiredForgets(engine.currentState)) {
      if (p.at > now) break
      if (!skip.has(`forget:${p.connection}`)) this.runSystem("connection.forget", { connection: p.connection, at: now }, `forget:${p.connection}`)
    }
  }

  /** Revocation deletes the credential at once and unlinks the account from webhook routing. */
  protected override afterOp(_principal: Principal, op: string, frames: ReadonlyArray<OwnerFrame>) {
    if (op !== "integration.revoke") return
    const result = frames.find((f) => f.t === "result")
    const c = result && result.t === "result" ? (result.value as Connection) : undefined
    if (!c || c.status !== "revoked") return
    if (c.provider === "github") {
      // The linking person's sealed refresh token goes with the connection.
      ghUser.forgetUserTokens(this.ctx.storage.sql, c.id)
      // Mark the revoked connection's issued tokens before returning; the alarm
      // completes provider DELETE even if this isolate stops during the first try.
      const marked = ghTokens.markConnectionTokensRevoked(this.ledger(), c.id, Date.now())
      if (marked > 0) {
        this.scheduleAlarm()
        void ghTokens.drainTokenRevocations(this.ledger(), Date.now()).catch((e) =>
          console.error(JSON.stringify({ msg: "github disconnect token revoke failed", error: e instanceof Error ? e.name : "unknown" })),
        )
      }
    }
    // Gmail: users.stop runs with the credential before the revoke (google-watches.ts onDisconnect).
    const stopAlias = watchOf(this.ctx.storage.sql, c.id)?.alias ?? null
    const taken = takeCredentialForRevocation(this.ctx.storage.sql, c, providers[c.provider], Date.now(), stopAlias)
    // Arm the alarm now (afterCommit ran before this row existed), then try at once.
    if (taken) this.scheduleAlarm()
    if (taken) void this.revokeAtProviders(Date.now())
    void onDisconnect(this.watchHost(), c.id, stopAlias, taken)
    if (c.account) void this.index(c.account.key).remove(c.owner, c.id).catch((e) => console.error(JSON.stringify({ msg: "account index remove failed", connection: c.id, error: String(e) })))
  }

  /** POST /v1/integrations/github/token: the Worker authenticated the principal and checked its team (and a vm install's machine). */
  async githubToken(entity: string, principal: Principal, ask: ghTokens.TokenAsk): Promise<ghTokens.TokenReply> {
    if (principal.team !== entity) return { ok: false, status: 403, code: "auth.forbidden", message: "not this team's connections" }
    const engine = this.bind(entity)
    return this.githubTokenFound(entity, principal, ask, () => ghTokens.githubToken({ ...this.ledgerHost(entity), state: () => engine.currentState }, principal, ask, Date.now()))
  }

  /**
   * Whether `user` belongs to this team (`entity`) now: their personal team, or a shared team TeamDO confirms. The
   * own-connection reads below (cmux#55104) answer only a member, whichever team they ask from.
   */
  private async memberHere(entity: string, user: string): Promise<boolean> {
    if (entity === personalTeamIdFor(user)) return true
    return this.env.TEAM_DO.get(this.env.TEAM_DO.idFromName(entity)).membership(entity, user).then((m) => m !== null, () => false)
  }

  /** This team's integration policy: what a mint from a member's own connections elsewhere may do here (cmux#55104). */
  async githubPolicy(entity: string) {
    return policyOf(this.boundTo(entity) ? this.bind(entity).currentState : connectionsDomain.initial())
  }

  /**
   * POST /v1/integrations/github/token from the person's own connections in one of their teams (this object), for a
   * principal acting in another team that has none on the repository's owner; this object is any team the person belongs to (cmux#55104, ghTokens.ownConnectionsUnder).
   * `policy` is the asking team's (``githubPolicy``). The ledger, the install's revoke registration and the audit are
   * this object's, where the connection is.
   */
  async githubTokenOwn(entity: string, principal: Principal, ask: ghTokens.TokenAsk, policy: ReturnType<typeof policyOf>): Promise<ghTokens.TokenReply> {
    if (!principal.user || principal.team === entity || !(await this.memberHere(entity, principal.user))) return { ok: false, status: 403, code: "auth.forbidden", message: "not this person's own connections" }
    if (!this.boundTo(entity)) return { ok: false, status: 404, code: "integration.not_found", message: "this team has no GitHub connection" }
    const engine = this.bind(entity)
    const user = principal.user
    return this.githubTokenFound(entity, principal, ask, () => ghTokens.githubToken({ ...this.ledgerHost(entity), state: () => ghTokens.ownConnectionsUnder(engine.currentState, user, policy) }, principal, ask, Date.now()))
  }

  /**
   * A mint, asked again once after GitHub itself says the person reaches the repository (cmux#66109): the cmux GitHub
   * App installed on the repository's owner that no connection of theirs here links (`owner_not_connected`: an
   * installation made on GitHub's own page, by another owner of the organization, or while another team was
   * selected), or a repository their connection's recorded list predates (`repo_not_granted`: added to the
   * installation, or the installation switched to all repositories, by anyone but the person who linked it). Their own
   * GitHub authorization (github-user-tokens.ts) is the proof, as the Connect callback's is; without one, the refusal
   * stands. A selected connection stays the only authority.
   */
  private async githubTokenFound(entity: string, principal: Principal, ask: ghTokens.TokenAsk, mint: () => Promise<ghTokens.TokenReply>): Promise<ghTokens.TokenReply> {
    try {
      const first = await mint()
      if (first.ok || ask.connection !== undefined || !principal.user || first.code !== "policy.denied") return first
      const found = first.reason === "owner_not_connected"
        ? await this.discoverGithub(entity, principal, ask.repo.split("/")[0]!)
        : first.reason === "repo_not_granted" ? await this.refreshGithubRepos(entity, principal, ask.repo) : false
      return found ? await mint() : first
    } finally {
      this.scheduleAlarm()
    }
  }

  /** Per person and owner (`*`: every one), when this object last asked GitHub which installations they reach, and the walk in flight. */
  private readonly ghDiscovery = new Map<string, { at: number; job?: Promise<boolean> }>()
  /** Per person and installation, when their recorded repositories were last read again from GitHub. */
  private readonly ghRepoRefresh = new Map<string, number>()

  /**
   * The person's GitHub user-to-server token, from a connection of their own here that stored their authorization
   * (newest first), with the connection it came from; undefined when none did.
   */
  private async githubUserToken(entity: string, user: string): Promise<{ token: string; connection: string } | undefined> {
    if (!this.boundTo(entity)) return undefined
    const own = Object.values(this.bind(entity).currentState.connections)
      .filter((c) => c.provider === "github" && c.created_by === user && c.status === "active")
      .sort((a, b) => b.updated_at - a.updated_at)
    for (const c of own) {
      const token = await ghUser.userAccessToken(this.ctx.storage.sql, this.env, this.http, c.id, user, Date.now()).catch(() => undefined)
      if (token) return { token, connection: c.id }
    }
    return undefined
  }

  /**
   * Links, for the person, each installation of the cmux GitHub App their GitHub account reaches (GET
   * /user/installations with their own authorization) that no connection they may use here covers yet: the one on
   * `owner` (a mint's miss), or every one (the repository picker's first page). Each is linked as the Connect callback
   * links one: active, private to them, under this team's policy (githubLinkInstallation: the org-admin rule, the
   * repositories they can see). Never:
   * - an installation the person disconnected here (a revoked connection of theirs on it stays their answer);
   * - under the `installation` scope, where a link covers every repository of the installation: that stays a person's
   *   deliberate Connect;
   * - for an install that may not change the person's things (a cli, daemon or mac install without mutate-own); a
   *   session and the person's own Cloud machine (vm) may.
   * At most once per DISCOVERY_TTL_MS per person and owner; true when it linked one.
   */
  private discoverGithub(entity: string, principal: Principal, owner?: string): Promise<boolean> {
    const user = principal.user
    if (!user || !github.configured(this.env) || !this.env.INTEGRATIONS_KEK || !this.boundTo(entity)) return Promise.resolve(false)
    if (principal.kind === "install" && principal.install_kind !== "vm" && !principal.grant_classes?.includes("mutate-own")) return Promise.resolve(false)
    if (principal.kind !== "session" && principal.kind !== "install") return Promise.resolve(false)
    const key = `${user}\u0000${owner?.toLowerCase() ?? "*"}`
    const now = Date.now()
    const last = this.ghDiscovery.get(key)
    if (last?.job) return last.job
    if (last && now - last.at < GITHUB_DISCOVERY_TTL_MS) return Promise.resolve(false)
    const job = this.discoverGithubNow(entity, principal, user, owner).catch((e) => {
      console.log(JSON.stringify({ msg: "github.discovery_failed", error: e instanceof ProviderError ? e.code : e instanceof Error ? e.name : "unknown" }))
      return false
    }).finally(() => this.ghDiscovery.set(key, { at: Date.now() }))
    this.ghDiscovery.set(key, { at: now, job })
    return job
  }

  private async discoverGithubNow(entity: string, principal: Principal, user: string, owner: string | undefined): Promise<boolean> {
    if (policyOf(this.bind(entity).currentState).github.scope !== "linking_user_repos") return false
    const auth = await this.githubUserToken(entity, user)
    if (!auth) return false
    let installations
    try {
      installations = await githubUserInstallations(this.http, auth.token)
    } catch (e) {
      if (e instanceof ProviderError && e.code === "needs_reauth") ghUser.dropAccessToken(auth.connection, user, auth.token)
      throw e
    }
    let linked = false
    for (const inst of installations) {
      const login = inst.account?.login ?? ""
      if (!login || inst.suspended_at || (owner !== undefined && login.toLowerCase() !== owner.toLowerCase())) continue
      const key = `github:installation:${inst.id}`
      const state = this.bind(entity).currentState
      const policy = policyOf(state)
      if (!providerAllowed(policy, "github") || policy.github.scope !== "linking_user_repos") return linked
      // Already covered for this person (a connection they may use on this installation, live or waiting on a relink),
      // or disconnected by them: their disconnect stands until they Connect again.
      if (Object.values(state.connections).some((c) => c.provider === "github" && c.account?.key === key &&
        ((mayUse(c, principal) && (c.status === "active" || c.status === "needs_reauth" || c.status === "error")) || (c.created_by === user && c.status === "revoked")))) continue
      const approved = await githubLinkInstallation(this.http, auth.token, inst, { githubScope: policy.github.scope, requireOrgAdmin: policy.github.require_org_admin }).catch((e) => {
        console.log(JSON.stringify({ msg: "github.discovery_skipped", installation: inst.id, error: e instanceof ProviderError ? e.code : "unknown" }))
        return null
      })
      if (!approved) continue
      const id = newConnectionId()
      const sealedAs = { id, owner: entity, provider: "github" as const }
      // As complete: route webhooks first, seal, then commit; a refused commit undoes both.
      await this.index(approved.account.key).add(entity, id)
      const undo = async () => {
        this.ctx.storage.sql.exec(`DELETE FROM credentials WHERE connection = ?`, id)
        await this.index(approved.account.key).remove(entity, id).catch(() => undefined)
      }
      const sealed = await storeCredential(this.ctx.storage.sql, this.env, this.http, sealedAs, approved.credential).then(() => true, () => false)
      if (!sealed) {
        await undo()
        continue
      }
      const res = this.submitSystem("connection.github.discovered", {
        connection: id,
        created_by: user,
        account: approved.account,
        scopes_granted: [...approved.scopes_granted],
        ...(approved.resources
          ? { resources: { repos: approved.resources.repos === null ? null : [...approved.resources.repos], ...(approved.resources.linked_by_github_id !== undefined ? { linked_by_github_id: approved.resources.linked_by_github_id } : {}) } }
          : {})
      }, `github-discovered:${user}:${inst.id}:${id}`)
      const made = this.bind(entity).currentState.connections[id]
      const refused = res.frames.find((f): f is RejectFrame => f.t === "reject")
      if (refused || !made) {
        await undo()
        // A full team takes no more: stop asking GitHub for the rest.
        if (refused?.code === "integration.limit") return linked
        continue
      }
      console.log(JSON.stringify({ msg: "github.discovered", connection: id, installation: inst.id }))
      // As complete: a reinstall's older installation on the same account stops answering for it.
      await this.supersedeReinstalled(made).catch(() => undefined)
      linked = true
    }
    return linked
  }

  /**
   * The person's own connection on `repo`'s owner records a list of repositories that lacks `repo`: read what they can
   * see in that installation now (their own authorization) and add what is new, at most once per DISCOVERY_TTL_MS per
   * installation. true when `repo` joined the list.
   */
  private async refreshGithubRepos(entity: string, principal: Principal, repo: string): Promise<boolean> {
    const user = principal.user
    if (!user || !github.configured(this.env) || !this.boundTo(entity)) return false
    const owner = repo.split("/")[0]!.toLowerCase()
    const c = Object.values(this.bind(entity).currentState.connections).find((x) =>
      x.provider === "github" && x.created_by === user && x.status === "active" && x.account?.name.toLowerCase() === owner && Array.isArray(x.resources?.repos) && githubInstallationOf(x) !== undefined)
    const installation = c ? githubInstallationOf(c) : undefined
    if (!c || installation === undefined) return false
    const key = `${user}\u0000${installation}`
    const now = Date.now()
    if (now - (this.ghRepoRefresh.get(key) ?? 0) < GITHUB_DISCOVERY_TTL_MS) return false
    const auth = await this.githubUserToken(entity, user)
    if (!auth) return false
    // Counted once GitHub is asked: a missing authorization is not a GitHub read.
    this.ghRepoRefresh.set(key, now)
    const seen: Array<string> = []
    for (let page = 1; page <= MAX_LINKED_REPOS / 100; page++) {
      const r = await this.http(new Request(`https://api.github.com/user/installations/${installation}/repositories?per_page=100&page=${page}`, { headers: { authorization: `Bearer ${auth.token}`, accept: "application/vnd.github+json", "x-github-api-version": "2022-11-28", "user-agent": "cmux-cloud" } })).catch(() => null)
      if (!r?.ok) {
        if (r?.status === 401) ghUser.dropAccessToken(auth.connection, user, auth.token)
        return false
      }
      const batch = (((await r.json().catch(() => ({}))) as { repositories?: Array<{ full_name?: unknown }> }).repositories ?? [])
      for (const x of batch) if (typeof x.full_name === "string") seen.push(x.full_name)
      if (batch.length < 100) break
    }
    const recorded = new Set((c.resources?.repos ?? []).map((r) => r.toLowerCase()))
    const added = seen.filter((r) => !recorded.has(r.toLowerCase()))
    if (!added.some((r) => r.toLowerCase() === repo.toLowerCase())) return false
    // The asked repository first, so a list near its cap still takes it.
    const ordered = [...added.filter((r) => r.toLowerCase() === repo.toLowerCase()), ...added.filter((r) => r.toLowerCase() !== repo.toLowerCase())]
    this.submitSystem("connection.github.sync", { connection: c.id, repos_added: ordered.slice(0, MAX_LINKED_REPOS) }, `github-sync:${c.id}:refresh:${now}`)
    return true
  }

  /** POST /v1/integrations/github/token/revoke (the Worker checked who may revoke whose tokens): how many live tokens were revoked. */
  async githubRevoke(entity: string, who: { principal: string } | { install: string }): Promise<number> {
    return this.boundTo(entity) ? ghTokens.revokeTokens(this.ledger(), who, Date.now()).finally(() => this.scheduleAlarm()) : 0
  }

  async githubStatus(entity: string, principal: Principal) {
    if (principal.team !== entity) return { configured: false, app_slug: null, connection: null }
    return this.githubStatusOf(() => (this.boundTo(entity) ? this.bind(entity).currentState : connectionsDomain.initial()), principal)
  }

  /** GET /status from the person's own connections here (one of their teams), under the asking team's `policy` (cmux#55104). */
  async githubStatusOwn(entity: string, principal: Principal, policy: ReturnType<typeof policyOf>) {
    if (!principal.user || principal.team === entity || !(await this.memberHere(entity, principal.user))) return { configured: false, app_slug: null, connection: null }
    const user = principal.user
    return this.githubStatusOf(() => ghTokens.ownConnectionsUnder(this.boundTo(entity) ? this.bind(entity).currentState : connectionsDomain.initial(), user, policy), principal)
  }

  /**
   * The status read verifies the installation it describes (cached per installation for CONFIGURE_PAGE_TTL_MS, so
   * the picker's status read stays cheap). GitHub's 404 means the installation is gone, whether or not its
   * `installation.deleted` webhook ever arrived: the connection is marked gone and the read starts over, so a
   * reinstall's connection (or none) is described instead, and a deleted installation never names its settings
   * page, GitHub's 404 (cmux#55104). `stateOf` is read again after each reconcile.
   */
  private async githubStatusOf(stateOf: () => ConnectionsState, principal: Principal) {
    // The slug GitHub names the App now (providers.ts githubAppSlug, cached), read once per status read.
    const appSlug = await githubAppSlug(this.env)
    for (let reconciled = 0; ; reconciled++) {
      const state = stateOf()
      const c = ghTokens.githubStatusConnection(state, principal)
      const installation = c ? githubInstallationOf(c) : undefined
      if (!c?.account || installation === undefined || !github.configured(this.env) || ghTokens.githubInstallationGone(c)) return ghTokens.githubStatus(this.env, state, principal, null, appSlug)
      const page = await installationPage(this.ctx.storage.sql, this.env, this.http, installation, c.account.name, Date.now())
      if (!page.gone || reconciled >= MAX_STATUS_RECONCILES) return ghTokens.githubStatus(this.env, state, principal, page.url, appSlug, page.permissionsPending)
      this.markNeedsReauth(c, ghTokens.GITHUB_GONE_DETAIL)
    }
  }

  /**
   * A reinstall: `fresh` links an installation on an account other connections here name with an older installation.
   * GitHub keeps one installation of an App per account, so each older one is checked (uncached) and, when GitHub
   * answers 404, marked gone at once, before it could be described or used instead of `fresh` (cmux#55104).
   */
  private async supersedeReinstalled(fresh: Connection) {
    const id = githubInstallationOf(fresh)
    const login = fresh.account?.name.toLowerCase()
    if (id === undefined || !login || !github.configured(this.env)) return
    const older = Object.values(this.boundEngine!.currentState.connections).filter((c) =>
      c.provider === "github" && c.id !== fresh.id && c.account?.name.toLowerCase() === login && (c.status === "active" || c.status === "needs_reauth" || c.status === "error") &&
      githubInstallationOf(c) !== undefined && githubInstallationOf(c) !== id && !ghTokens.githubInstallationGone(c))
    for (const c of older) {
      const page = await installationPage(this.ctx.storage.sql, this.env, this.http, githubInstallationOf(c)!, c.account!.name, Date.now(), true).catch(() => null)
      if (page?.gone) this.markNeedsReauth(c, ghTokens.GITHUB_GONE_DETAIL)
    }
  }

  /** integration.connect with a repo: which GitHub page to open (github-connect.ts), asked with this object's injectable HTTP. */
  async githubConnectTarget(entity: string, principal: Principal, repo: string): Promise<GithubConnectTarget> {
    if (principal.team !== entity) return { kind: "install" }
    return githubConnectTarget(this.env, this.http, repo, () => appRequestedPermissions(this.ctx.storage.sql, this.env, this.http, Date.now()))
  }

  /**
   * integration.connect: the page that accepts a pending App permission update on the installation of this team's
   * active GitHub connection this principal would use (the one on `repo`'s owner, else the one GET /status describes),
   * or null when nothing is pending or it is not known. Connect opens it instead of the install or authorize page.
   */
  async githubConnectAccept(entity: string, principal: Principal, repo?: string): Promise<string | null> {
    if (principal.team !== entity || !this.boundTo(entity) || !github.configured(this.env)) return null
    const state = this.bind(entity).currentState
    const owner = repo?.split("/")[0]?.toLowerCase()
    const c = owner === undefined
      ? ghTokens.githubStatusConnection(state, principal)
      : Object.values(state.connections).find((x) => x.provider === "github" && x.status === "active" && mayUse(x, principal) && x.account?.name.toLowerCase() === owner && githubInstallationOf(x) !== undefined)
    const installation = c ? githubInstallationOf(c) : undefined
    if (!c?.account || c.status !== "active" || installation === undefined) return null
    const page = await installationPage(this.ctx.storage.sql, this.env, this.http, installation, c.account.name, Date.now()).catch(() => null)
    return page?.permissionsPending && page.url ? page.url : null
  }

  async githubRepos(entity: string, principal: Principal, query: { readonly query?: string; readonly cursor?: string }) {
    if (principal.team !== entity) return { ok: false as const, status: 403, code: "auth.forbidden", message: "not this team's connections" }
    if (!this.boundTo(entity)) return { ok: false as const, status: 404, code: "integration.not_found", message: "this team has no GitHub connection" }
    // The first page lists every installation the person reaches on GitHub (cmux#66109), not only those linked here.
    if (query.cursor === undefined) await this.discoverGithub(entity, principal)
    return ghTokens.githubRepos({ env: this.env, http: this.http, state: () => this.bind(entity).currentState, needsReauth: this.markNeedsReauth, installActive: this.installActive }, principal, query)
  }

  /** GET /repos from the person's own connections here (one of their teams), under the asking team's `policy` (cmux#55104). */
  async githubReposOwn(entity: string, principal: Principal, query: { readonly query?: string; readonly cursor?: string }, policy: ReturnType<typeof policyOf>) {
    if (!principal.user || principal.team === entity || !(await this.memberHere(entity, principal.user))) return { ok: false as const, status: 403, code: "auth.forbidden", message: "not this person's own connections" }
    if (!this.boundTo(entity)) return { ok: false as const, status: 404, code: "integration.not_found", message: "this team has no GitHub connection" }
    const user = principal.user
    if (query.cursor === undefined) await this.discoverGithub(entity, principal)
    return ghTokens.githubRepos({ env: this.env, http: this.http, state: () => ghTokens.ownConnectionsUnder(this.bind(entity).currentState, user, policy), needsReauth: this.markNeedsReauth, installActive: this.installActive }, principal, query)
  }

  /** UserDO revoked an install (install.revoke, a machine delete's VM install): its sockets close and its GitHub tokens are revoked. */
  override async closeInstall(entity: string, install: string, agent?: string): Promise<boolean> {
    const done = await super.closeInstall(entity, install, agent)
    if (!agent) await this.githubRevoke(entity, { install })
    return done
  }

  private readonly ghBuckets = new Map<string, { tokens: number; at: number }>()
  private readonly ghInflight = new Map<string, Promise<ghTokens.TokenReply>>()
  private readonly ghRevokes = new Map<string, number>()
  private ledger = () => ({ sql: this.ctx.storage.sql, env: this.env, http: this.http, revokes: this.ghRevokes })
  private ledgerHost(team: string): Omit<ghTokens.LedgerHost, "state"> {
    type Users = { registerSocket(e: string, install: string, grant: string | undefined, cls: string, name: string, expiresAt: number): Promise<boolean> }
    return {
      sql: this.ctx.storage.sql, env: this.env, http: this.http, team, buckets: this.ghBuckets, inflight: this.ghInflight, revokes: this.ghRevokes,
      // UserDO's socket registry calls closeInstall here on a revoke (socket-registry.ts); false when the install is no longer active.
      register: (p, at) => this.env.USER_DO.get(this.env.USER_DO.idFromName(p.user!)).registerSocket(p.user!, p.install!, p.grant, "ConnectionDO", team, at),
      audit: (record) => void this.runSystem("integration.github.token_minted", record, `ghtok:${String(record.token_id)}`),
      needsReauth: this.markNeedsReauth,
      installActive: this.installActive
    }
  }

  private installActive = async (p: Principal) => {
    type Users = { installGrant(e: string, install: string, grant: string): Promise<{ ok: boolean }> }
    if (!p.user || !p.install || !p.grant) return false
    return (await this.env.USER_DO.get(this.env.USER_DO.idFromName(p.user)).installGrant(p.user, p.install, p.grant)).ok
  }

  private markNeedsReauth = (c: Connection, detail: string) => {
    this.submitSystem("connection.status", { connection: c.id, status: "needs_reauth", detail }, `status:${c.id}:needs_reauth:${Date.now()}`)
    if (detail === ghTokens.GITHUB_GONE_DETAIL) this.forgetConfigurePage(c)
  }

  /** Drops the cached settings page of `c`'s installation (github-connect.ts installationConfigureUrl). */
  private forgetConfigurePage(c: Connection) {
    const installation = githubInstallationOf(c)
    if (installation !== undefined) this.ctx.storage.sql.exec(`DELETE FROM github_configure_pages WHERE installation = ?`, installation)
  }

  /** Provider-side revocations after disconnects (G5); the alarm retries what is left. */
  private async revokeAtProviders(now: number) {
    try {
      await drainRevocations(this.ctx.storage.sql, this.env, this.http, providers, (key) => this.index(key).list(), now, (provider, cred, alias, connection) => stopWatchWith(this.env, this.http, provider, cred, alias, connection), (connection, alias, reason) => recordStopFailure(this.ctx.storage.sql, connection, alias, reason, Date.now()))
      // A failed attempt outside an alarm still needs one: never move an earlier alarm later.
      const next = nextRevocationAt(this.ctx.storage.sql)
      if (next === null) return
      const current = await this.ctx.storage.getAlarm()
      if (current === null || current > next) await this.ctx.storage.setAlarm(next)
    } catch (e) {
      console.error(JSON.stringify({ msg: "revocation drain failed", error: e instanceof Error ? e.name : "unknown" }))
    }
  }

  private index(account: string) {
    return this.env.ACCOUNT_INDEX_DO.get(this.env.ACCOUNT_INDEX_DO.idFromName(account))
  }

  private sealCredential = (c: Connection, credential: Credential) => storeCredential(this.ctx.storage.sql, this.env, this.http, c, credential)
  private openCredential = (c: Connection): Promise<Credential> => loadCredential(this.ctx.storage.sql, this.env, this.http, c)

  /**
   * RPC from TeamDO, once per team: returns the integration fields this
   * projection enforces and, in the same commit, locks them as source
   * team_policy, so from then on only TeamDO's pushes change them (review P1-1).
   * Idempotent: a repeated call replays the lock and returns the locked values.
   */
  async adoptIntegrationPolicy(team: string): Promise<{ ok: true; policy: { allowed_providers: ReadonlyArray<string> | null; github: { scope: string; require_org_admin: boolean; repo_allowlist: ReadonlyArray<string> | null; allow_workflows?: boolean } }; managed_by: "sso" | "mdm" | null } | { ok: false; message: string }> {
    const engine = this.bind(team)
    const fields = (p: ReturnType<typeof policyOf>) => ({
      allowed_providers: p.allowed_providers,
      github: { scope: p.github.scope, require_org_admin: p.github.require_org_admin, repo_allowlist: p.github.repo_allowlist, ...(p.github.allow_workflows ? { allow_workflows: true } : {}) }
    })
    const current = fields(policyOf(engine.currentState))
    const res = this.submitSystem("integration.policy.apply_managed", { source: "team_policy", policy: current, applied_by: "team_policy:adopt" }, `integration-adopt:${team}`)
    const rej = res.frames.find((f): f is RejectFrame => f.t === "reject")
    if (rej) return { ok: false, message: rej.message }
    const held = policyOf(engine.currentState)
    return { ok: true, policy: fields(held), managed_by: managedBy(held.source) }
  }

  /**
   * RPC from TeamDO: the team's TeamPolicy (single writer) replaces and locks
   * this projection (spec/enterprise.md 4.6). Idempotent by key; a newer
   * version always carries the full slice.
   */
  async applyTeamPolicy(team: string, params: { policy: unknown; applied_by: string }, idempotencyKey: string): Promise<{ ok: boolean; message?: string; managed_by: "sso" | "mdm" | null }> {
    const engine = this.bind(team)
    const res = this.submitSystem("integration.policy.apply_managed", { source: "team_policy", ...params }, idempotencyKey)
    const rej = res.frames.find((f): f is RejectFrame => f.t === "reject")
    return rej ? { ok: false, message: rej.message, managed_by: null } : { ok: true, managed_by: managedBy(policyOf(engine.currentState).source) }
  }

  /**
   * An op with an external effect: `integration.complete` or a provider op.
   * The Worker authenticated the principal and, for complete, verified the
   * signed state and that it names this principal.
   */
  async external(entity: string, principal: Principal, frame: { op: string; params: unknown; idempotency_key: string; redirect_uri?: string; state?: { conn: string; provider: string } }): Promise<ExternalReply> {
    const engine = this.bind(entity)
    const identity = principal.identity
    const key = frame.idempotency_key
    const base = { op: frame.op, transaction: engine.txTag(identity, key), idempotency_key: key, stream: engine.stream, sequence: 0 }
    const fail = (code: string, message: string, details?: unknown, retryable = false): ExternalReply => ({ ...base, ok: false, error: { code, message, retryable, ...(details === undefined ? {} : { details }) }, replayed: false })
    const def = cloudOpByName.get(frame.op)
    if (!def) return fail("validation.invalid", `unknown op ${frame.op}`)
    // G8: a risky op from anyone but the person's session waits for the person's approval; the
    // approval stands in for the risk class the caller's grant lacks, nothing else.
    const gated = needsApproval(def, principal)
    const denied = connectionsDomain.authorize!(engine.currentState, frame.op, frame.params, gated ? withApprovalClass(principal, def.risk) : principal)
    if (denied) return fail(denied.code, denied.message)
    const decoded = decodeParams<Record<string, unknown>>(def, frame.params)
    if (!decoded.ok) return fail(decoded.code, decoded.message)
    const params = decoded.value
    if (gated) {
      const g = await gateRiskyOp(this.gateHost(), def, principal, params, identity, key, Date.now())
      if (g.kind === "replay") return { ...(g.reply as ExternalReply), replayed: true }
      return fail(g.code, g.message, g.details, g.retryable)
    }
    return this.runLedgered(principal, frame, params, identity, key)
  }

  private gateHost = (): GateHost => ({
    sql: this.ctx.storage.sql,
    checkUsable: (p, op, params) => this.usableFor(p, op, params),
    postApproval: (user, key, prompt, ms) => postIntegrationApproval(this.env, user, this.boundEntity()!, prompt, ms, key),
    armAlarm: () => this.scheduleAlarm()
  })

  /** Answers from the user's FeedDO (G8) run here (they call the provider); other items go to the engine. */
  override async systemDeliver(entity: string, source: string, items: ReadonlyArray<TargetItem>): Promise<DeliverResult> {
    const answers = items.filter((i) => APPROVAL_ITEM_OPS.has(i.op))
    const rest = items.filter((i) => !APPROVAL_ITEM_OPS.has(i.op))
    const done: Array<number> = rest.length ? [...(await super.systemDeliver(entity, source, rest)).done] : (this.bind(entity), [])
    const allowed = (p: Principal, op: string, params: unknown) => !connectionsDomain.authorize!(this.boundEngine!.currentState, op, params, p)
    done.push(...(await deliverAnswers(this.ctx.storage.sql, source, answers, runApproved(this.env, allowed, (p, row) => this.runLedgered(p, { op: row.op }, row.params, approvalLedger(row).identity, approvalLedger(row).key)), (row, p) => answerAdmitted(this.env, entity, row.user, p), entity)))
    return { done }
  }

  /** The external-effect ledger (integrations/external-ledger.ts) around one provider call or OAuth completion. */
  private runLedgered(principal: Principal, frame: { op: string; redirect_uri?: string; state?: { conn: string; provider: string } }, params: Record<string, unknown>, identity: string, key: string): Promise<ExternalReply> {
    return runLedgered(this.ctx.storage.sql, this.boundEngine!, frame.op, params, identity, key, () => (frame.op === "integration.complete" ? this.complete(principal, params, frame) : this.callProvider(principal, frame.op, params)))
  }

  private async complete(principal: Principal, params: Record<string, unknown>, frame: { redirect_uri?: string; state?: { conn: string; provider: string } }): Promise<Connection> {
    const st = frame.state
    if (!st || !frame.redirect_uri) throw new ProviderError("integration.state_invalid", "missing verified state")
    const c = this.boundEngine!.currentState.connections[st.conn]
    if (!c || c.provider !== st.provider || c.created_by !== principal.user) throw new ProviderError("integration.state_invalid", "this connection attempt is not yours")
    if (c.status === "revoked") throw new ProviderError("integration.state_invalid", "this connection was revoked")
    // Expired, or past its lifetime with the expiry alarm not yet run: refuse before calling the provider.
    if (c.status === "expired" || (c.status === "pending" && Date.now() >= c.created_at + PENDING_CONNECTION_TTL_MS)) {
      throw new ProviderError("integration.state_invalid", "the connection link expired; start again from Connect")
    }
    const impl = providers[c.provider]
    if (!impl.configured(this.env) || !this.env.INTEGRATIONS_KEK) throw new ProviderError("integration.unavailable", `${c.provider} is not configured`)
    const policy = policyOf(this.boundEngine!.currentState)
    if (!providerAllowed(policy, c.provider)) throw new ProviderError("policy.denied", `the team policy does not allow ${c.provider}`)
    const approved = await impl.complete(this.env, this.http, {
      policy: { githubScope: policy.github.scope, requireOrgAdmin: policy.github.require_org_admin },
      ...(typeof params.code === "string" ? { code: params.code } : {}),
      ...(typeof params.installation_id === "string" ? { installation_id: params.installation_id } : {}),
      ...(typeof params.setup_action === "string" ? { setup_action: params.setup_action } : {}),
      ...(typeof params.actions_oidc === "string" ? { actions_oidc: params.actions_oidc } : {}),
      redirectUri: frame.redirect_uri,
      connection: c.id,
      state: String(params.state),
      scopes_requested: scopesToRequest(this.env, impl, c.scopes_requested)
    })
    if (c.account && c.account.key !== approved.account.key) throw new ProviderError("integration.state_invalid", "re-authorization must use the same provider account")
    // A disconnect may have committed while we waited on the provider.
    const now = this.boundEngine!.currentState.connections[c.id]?.status
    if (now === "revoked" || now === "expired") throw new ProviderError("integration.state_invalid", `this connection was ${now}`)
    // Route webhooks first (idempotent), then seal, then commit. If the commit is refused (a
    // disconnect landed in between), undo both so no credential or route outlives it.
    await this.index(approved.account.key).add(c.owner, c.id)
    await this.sealCredential(c, approved.credential).catch(async (e) => {
      await this.index(approved.account.key).remove(c.owner, c.id).catch(() => undefined)
      throw e instanceof ProviderError ? new ProviderError(e.code, `${e.message}; start again from Connect`, e.retryable) : e
    })
    const res = this.submitSystem("connection.activate", {
        connection: c.id,
        account: approved.account,
        scopes_granted: [...approved.scopes_granted],
        ...(approved.resources
          ? {
              resources: {
                repos: approved.resources.repos === null ? null : [...approved.resources.repos],
                ...(approved.resources.linked_by_github_id !== undefined ? { linked_by_github_id: approved.resources.linked_by_github_id } : {})
              }
            }
          : {})
      }, `activate:${c.id}:${sha256(canonicalJson([approved.account.key, approved.scopes_granted, approved.resources ?? null])).slice(0, 43)}`)
    const rej = res.frames.find((f): f is RejectFrame => f.t === "reject")
    // An exchange that began inside the lifetime and finished after it still activates when the
    // expiry alarm has not run yet: the provider code is already spent, so refusing would only strand it.
    if (rej) {
      // The provider granted access we will not use: revoke it there too (skipped while the grant serves another connection).
      if (takeCredentialForRevocation(this.ctx.storage.sql, { ...c, account: approved.account }, impl, Date.now())) {
        this.scheduleAlarm()
        void this.revokeAtProviders(Date.now())
      }
      await this.index(approved.account.key).remove(c.owner, c.id).catch(() => undefined)
      throw new ProviderError("integration.state_invalid", rej.message)
    }
    const active = this.boundEngine!.currentState.connections[c.id]!
    // A reinstall replaces the account's old installation: its connections stop answering for the account at once.
    if (active.provider === "github") await this.supersedeReinstalled(active).catch(() => undefined)
    // The person's own GitHub token, so what they start posts as them; a failure keeps the App identity.
    if (approved.user_grant) {
      await ghUser.storeUserGrant(this.ctx.storage.sql, this.env, this.http, c.id, principal.user, approved.user_grant, Date.now()).catch((e) =>
        console.error(JSON.stringify({ msg: "github user token store failed", connection: c.id, error: e instanceof Error ? e.name : "unknown" })))
    }
    // Gmail push for new-mail triggers (G3); a failure here retries from the alarm, never fails the link.
    await startWatchSafely(this.watchHost(), active, Date.now())
    this.scheduleAlarm()
    return active
  }

  /** What the Gmail watch lifecycle needs from this object (integrations/google-watches.ts). */
  private watchHost(): WatchHost {
    return {
      sql: this.ctx.storage.sql,
      env: this.env,
      http: this.http,
      credential: (c) => this.usableCredential(c),
      alias: async (op, alias, owner, connection) => void (await this.index(alias)[op](owner, connection)),
      deliver: async (c, m) => {
        const scheduler = this.env.SCHEDULER_DO.get(this.env.SCHEDULER_DO.idFromName(c.owner))
        const ev = { connection: c.id, sharing: c.sharing, created_by: c.created_by, provider: "gmail", event: "mail.message.received", delivery_id: m.message_id, payload: { connection: c.id, ...m } }
        await scheduler.deliverEvent(c.owner, ev)
        await chiefJobsEvent(this.env, c.owner, ev)
      },
      background: (work) => {
        this.scheduleAlarm()
        this.ctx.waitUntil(work)
      },
      status: (c, status, detail) => void this.submitSystem("connection.status", { connection: c.id, status, ...(detail ? { detail } : {}) }, `status:${c.id}:watch:${status}:${Date.now()}`)
    }
  }

  /** RPC: renew this watch now (another connection's stop ended it) or catch up once after a dead-lettered push. */
  async watchSoon(entity: string, connection: string, what: "renew" | "catch_up"): Promise<void> {
    if (this.boundTo(entity)) await watchSoon(this.ctx.storage, connection, what, Date.now())
  }

  /** Whether this object already owns `entity` (RPCs from routes never create or rebind an object). */
  private boundTo = (entity: string) => (this.boundEntity() ?? undefined) === entity

  /** RPC from the Google push routes (ingress/google-hooks.ts), after they verified the request. */
  async googlePush(entity: string, push: GooglePush): Promise<{ status: string; delivered: number }> {
    if (!this.boundTo(entity)) return { status: "ignored", delivered: 0 }
    const c = this.bind(entity).currentState.connections[push.connection]
    // Calendar channels arrive with slice G2; until then a calendar push is ignored.
    return push.kind === "gmail" ? onGmailPush(this.watchHost(), c, push.historyId) : { status: "ignored", delivered: 0 }
  }

  /** The connection's credential, refreshed (and sealed) first when the provider says it expired. */
  private async usableCredential(c: Connection): Promise<Credential> {
    const impl = providers[c.provider]
    if (!impl.refresh) return this.openCredential(c)
    const running = this.refreshing.get(c.id)
    if (running) return running
    const work = (async () => {
      // Read again inside the single flight: an earlier refresh may have sealed a new one.
      const current = await this.openCredential(c)
      const fresh = await impl.refresh!(this.env, this.http, current)
      if (!fresh) return current
      // Seal before any use: losing a rotated refresh token would force a re-login.
      await this.sealCredential(c, fresh)
      return fresh
    })()
    this.refreshing.set(c.id, work)
    try {
      return await work
    } finally {
      this.refreshing.delete(c.id)
    }
  }

  /** A provider read (no effect, no ledger): same authorization, policy and token path as provider ops. */
  async providerRead(entity: string, principal: Principal, op: string, params: unknown): Promise<{ ok: true; value: unknown } | { ok: false; code: string; message: string }> {
    const engine = this.bind(entity)
    const denied = connectionsDomain.authorize!(engine.currentState, op, params, principal)
    if (denied) return { ok: false, code: denied.code, message: denied.message }
    const def = cloudOpByName.get(op)
    if (!def) return { ok: false, code: "validation.invalid", message: `unknown op ${op}` }
    const decoded = decodeParams<Record<string, unknown>>(def, params)
    if (!decoded.ok) return { ok: false, code: decoded.code, message: decoded.message }
    try {
      return { ok: true, value: JSON.parse(JSON.stringify((await this.callProvider(principal, op, decoded.value)) ?? null)) as unknown }
    } catch (e) {
      if (e instanceof ProviderError) return { ok: false, code: e.code === "needs_reauth" ? "integration.unavailable" : e.code, message: e.message }
      return { ok: false, code: "operation.failed", message: "the operation failed" }
    }
  }

  /** Throws unless this principal may run this provider op on this connection now (G8 checks this before asking). */
  private usableFor(principal: Principal, op: string, params: Record<string, unknown>) {
    const provider = providerForOp(op)
    const c = this.boundEngine!.currentState.connections[String(params.connection)]
    if (!provider || !c || !mayUse(c, principal) || c.provider !== provider) throw new ProviderError("provider.error", "connection not found for this provider")
    if (c.status !== "active") throw new ProviderError("integration.unavailable", `connection is ${c.status}`)
    if (!providerAllowed(policyOf(this.boundEngine!.currentState), c.provider)) throw new ProviderError("policy.denied", `the team policy does not allow ${c.provider}`)
    if (provider === "github" && typeof params.repo === "string" && !githubRepoAllowed(c, policyOf(this.boundEngine!.currentState), params.repo)) {
      throw new ProviderError("policy.denied", `this connection may not act on ${params.repo} (team policy or the linking user's access)`)
    }
    return { provider, c }
  }

  private async callProvider(principal: Principal, op: string, params: Record<string, unknown>): Promise<unknown> {
    if (isAgentGatewayPrincipal(principal)) {
      const current = await resolveConnectionPrincipal(this.env, principal)
      if (!current || "refused" in current) throw new ProviderError("policy.denied", "the caller no longer has access")
      principal = current
    }
    const { provider, c } = this.usableFor(principal, op, params)
    const impl = providers[provider]
    if (!impl.configured(this.env)) throw new ProviderError("integration.unavailable", `${provider} is not configured`)
    const checkScopes = (connection: Connection) => {
      // With granular consent a user may have granted fewer scopes than were asked for.
      // A scope the deployment may no longer use does not count.
      const usable = connection.scopes_granted.filter((s) => !impl.refuseScopes?.(this.env, [s]))
      const needs = impl.scopesFor?.(op)
      if (needs && !needs.some((s) => usable.includes(s))) {
        throw new ProviderError("integration.unavailable", `${op} needs the ${needs.join(" or ")} permission, which this connection was not granted; reconnect and allow it`)
      }
    }
    checkScopes(c)
    const beforeEffect = isAgentGatewayPrincipal(principal) ? async () => {
      const current = await resolveConnectionPrincipal(this.env, principal)
      if (!current || "refused" in current) throw new ProviderError("policy.denied", "the caller no longer has access")
      checkScopes(this.usableFor(current, op, params).c)
    } : undefined
    try {
      const user = principal.user
      const asUser = provider === "github" && user ? {
        token: () => ghUser.userAccessToken(this.ctx.storage.sql, this.env, this.http, c.id, user, Date.now()),
        refused: (token: string) => ghUser.dropAccessToken(c.id, user, token)
      } : undefined
      const r = await impl.call(this.env, this.http, await this.usableCredential(c), op, params, beforeEffect, asUser)
      return r.value
    } catch (e) {
      if (e instanceof ProviderError && e.code === "needs_reauth") {
        this.submitSystem("connection.status", { connection: c.id, status: "needs_reauth", detail: e.message.slice(0, 300) }, `status:${c.id}:needs_reauth:${Date.now()}`)
      }
      throw e
    }
  }

  /**
   * A verified provider webhook for one of this team's connections. Inactive
   * connections drop it. A GitHub delivery runs once per connection by its
   * `X-GitHub-Delivery` GUID, with the body digest as the replay check
   * (github-deliveries.ts); a failed attempt stays open, so GitHub's redelivery
   * runs again. Dedupe of what already ran happens in the SchedulerDO per trigger
   * (`deliver:<automation>:<trigger>:<connection>:<delivery>`).
   */
  async ingest(entity: string, connection: string, event: ProviderEvent, digest?: string): Promise<{ status: "forwarded" | "dropped" | "duplicate"; runs: number }> {
    const bound = this.boundRow()
    if (!bound || bound.entity !== entity) return { status: "dropped", runs: 0 }
    const engine = this.bind(entity)
    const arrived = engine.currentState.connections[connection]
    if (!arrived || arrived.account?.key !== event.account) return { status: "dropped", runs: 0 }
    if (event.provider !== "github" || !digest) return this.ingestArrived(entity, connection, arrived, event)
    const sql = this.ctx.storage.sql
    const claim = claimGitHubDelivery(sql, connection, event.delivery_id, digest, Date.now())
    if (claim === "duplicate" || claim === "replayed") return { status: "duplicate", runs: 0 }
    const r = await this.ingestArrived(entity, connection, arrived, event)
    finishGitHubDelivery(sql, connection, event.delivery_id)
    return r
  }

  private async ingestArrived(entity: string, connection: string, arrived: Connection, event: ProviderEvent): Promise<{ status: "forwarded" | "dropped"; runs: number }> {
    const engine = this.bind(entity)
    // The App installation's own lifecycle reaches a connection in any live status, so an unsuspend
    // restores the connection its suspension marked; every other event needs an active connection.
    if (event.provider === "github") this.githubInstallationEvent(arrived, event)
    const c = engine.currentState.connections[connection] ?? arrived
    if (arrived.status !== "active" && c.status !== "active") return { status: "dropped", runs: 0 }
    if (!providerAllowed(policyOf(engine.currentState), c.provider)) return { status: "dropped", runs: 0 }
    // GitHub events from repositories outside the connection's scope never start automations.
    const repo = (event.payload as { repository?: { full_name?: unknown } } | null)?.repository?.full_name
    if (event.provider === "github" && typeof repo === "string" && !githubRepoAllowed(c, policyOf(engine.currentState), repo)) return { status: "dropped", runs: 0 }
    this.pushGithubChange(c, event)
    const scheduler = this.env.SCHEDULER_DO.get(this.env.SCHEDULER_DO.idFromName(entity))
    const ev = { connection: c.id, sharing: c.sharing, created_by: c.created_by, ...event }
    const r = (await scheduler.deliverEvent(entity, ev)) as { runs: number }
    // Chief jobs take the same events; a store failure propagates so the provider can retry the delivery.
    const chief = await chiefJobsEvent(this.env, entity, ev)
    return { status: "forwarded", runs: r.runs + chief }
  }

  /**
   * What a GitHub App installation webhook changes on the connection linked to it (keys carry the
   * delivery, so GitHub's redelivery is a replay):
   * - `installation.deleted`: needs_reauth (uninstalled).
   * - `installation.suspend`: an active connection is needs_reauth (suspended) at once, before a mint fails.
   * - `installation.unsuspend`, or `installation.new_permissions_accepted` while the installation is not
   *   suspended: a connection a suspension marked is active again; the granted permissions are synced.
   * - `installation_repositories.removed`: the removed repositories leave the recorded list.
   * - `installation_repositories.added`: under `linking_user_repos` the list is what the linking user
   *   could reach. When the delivery's `sender` is that user (`resources.linked_by_github_id`, recorded
   *   at link time), the added repositories join it: adding a repository to an installation takes
   *   administering it, so the sender reaching it is proven. Any other sender, or a connection with no
   *   recorded id (linked before it was recorded), joins nothing; only the linking user's own sign-in
   *   can tell what they reach (they relink, or Connect opens it). Under `installation` scope the list
   *   is not consulted.
   */
  private githubInstallationEvent(c: Connection, event: ProviderEvent): void {
    if (c.status !== "active" && c.status !== "needs_reauth" && c.status !== "error") return
    const p = (event.payload ?? {}) as {
      installation?: { permissions?: unknown; suspended_at?: unknown }
      repositories_removed?: unknown
      repositories_added?: unknown
      sender?: { id?: unknown }
    }
    const names = (list: unknown) =>
      Array.isArray(list) ? list.map((r) => (r as { full_name?: unknown } | null)?.full_name).filter((n): n is string => typeof n === "string") : []
    const key = (what: string) => `${what}:${c.id}:${event.delivery_id}`
    switch (event.event) {
      case "installation.deleted":
        this.submitSystem("connection.status", { connection: c.id, status: "needs_reauth", detail: ghTokens.GITHUB_UNINSTALLED_DETAIL }, `status:${c.id}:uninstalled:${event.delivery_id}`)
        this.forgetConfigurePage(c) // its settings page is a 404 now; a new installation gets a new id and its own row
        return
      case "installation.suspend":
        // A connection that already needs a relink for another reason keeps that reason.
        if (c.status === "active") this.submitSystem("connection.status", { connection: c.id, status: "needs_reauth", detail: ghTokens.GITHUB_SUSPENDED_DETAIL }, key("status:suspended"))
        return
      case "installation.unsuspend":
      case "installation.new_permissions_accepted": {
        const perms = p.installation?.permissions
        if (perms && typeof perms === "object") this.submitSystem("connection.github.sync", { connection: c.id, scopes_granted: githubScopesOf(perms as Record<string, unknown>) }, key("github-sync"))
        // The cached grant said an update was pending: the next status read asks GitHub again.
        if (event.event === "installation.new_permissions_accepted") this.forgetConfigurePage(c)
        const lifted = event.event === "installation.unsuspend" || p.installation?.suspended_at === null
        if (lifted && c.status !== "active" && c.status_detail === ghTokens.GITHUB_SUSPENDED_DETAIL) this.submitSystem("connection.status", { connection: c.id, status: "active" }, key("status:unsuspended"))
        return
      }
      case "installation_repositories.removed": {
        const removed = names(p.repositories_removed)
        if (removed.length > 0) this.submitSystem("connection.github.sync", { connection: c.id, repos_removed: removed }, key("github-sync"))
        return
      }
      case "installation_repositories.added": {
        const linkedBy = c.resources?.linked_by_github_id
        if (linkedBy === undefined || !Array.isArray(c.resources?.repos) || p.sender?.id !== linkedBy) return
        const added = names(p.repositories_added)
        if (added.length > 0) this.submitSystem("connection.github.sync", { connection: c.id, repos_added: added }, key("github-sync"))
        return
      }
    }
  }

  /** GitHub changes for watching feed sockets (integrations/github-push.ts): coalesced per listener. */
  private readonly githubPush = new GithubPushCoalescer({ send: (user, frame) => void this.sendGithubChange(user, frame) })

  /** A pull request, review, check or status delivery tells each listener who may use `c` that its repo changed. */
  private pushGithubChange(c: Connection, event: ProviderEvent): void {
    const change = githubChangeOf(event)
    if (!change) return
    for (const user of listeners(this.ctx.storage.sql, Date.now())) if (mayUse(c, { identity: `user:${user}`, user })) this.githubPush.add(user, change)
  }

  private async sendGithubChange(user: string, frame: IntegrationChangedFrame): Promise<void> {
    try {
      const r = await this.env.FEED_DO.get(this.env.FEED_DO.idFromName(user)).integrationChanged(user, frame)
      // No watching socket is left: forget the listener (its next connect registers it again).
      if (r.delivered === 0) removeListener(this.ctx.storage.sql, user)
    } catch (e) {
      console.error(JSON.stringify({ msg: "github push failed", error: String(e).slice(0, 200) }))
    }
  }

  /**
   * RPC from FeedDO: `user`'s feed socket asked for GitHub changes (`integration.watch`). `live` says
   * whether an active GitHub connection here that this user may use can push any: without one the
   * client keeps its slow re-read.
   */
  async watchChanges(entity: string, user: string): Promise<{ live: boolean }> {
    if (!this.isBound(entity)) return { live: false }
    const state = this.bind(entity).currentState
    addListener(this.ctx.storage.sql, user, Date.now())
    const live = providerAllowed(policyOf(state), "github") && Object.values(state.connections).some((c) => c.provider === "github" && c.status === "active" && mayUse(c, { identity: `user:${user}`, user }))
    return { live }
  }

  /** RPC from FeedDO: `user`'s last watching socket closed. */
  async unwatchChanges(entity: string, user: string): Promise<void> {
    if (this.isBound(entity)) removeListener(this.ctx.storage.sql, user)
  }
}
