import type { Principal, RejectFrame } from "@cmux/ownership"
import { TeamProviderKeyRemove, TeamProviderKeySet, TeamProviderKeyTest } from "@cmux/protocol"
import { decodeParams } from "./domains/common.ts"
import { can, memberOf } from "./domains/team-members.ts"
import { teamDeleted } from "./domains/team-stack.ts"
import type { TeamState } from "./domains/team.ts"
import type { Env } from "./env.ts"
import { handProviders, withProviderKey } from "./hand-providers.ts"
import { openSecretText, sealSecretText, type CredentialAddress } from "./integrations/credentials.ts"
import type { AgentKeyDeps } from "./team-agent-keys.ts"
import type { DomainReply } from "./team-domain-external.ts"

/**
 * Team sandbox provider keys (bring your own key): an owner or admin stores the team's own E2B,
 * Daytona or Freestyle API key, and the team's hand sandboxes on that provider run on it (the
 * team's credits) instead of the deployment's HAND_*_API_KEY (hand-sandbox.ts).
 *
 * Stored as the shared agent keys are (team-agent-keys.ts): one sealed row per provider in a
 * TeamDO side table, sealed like an integration credential and bound to team, provider and
 * generation; written only by an owner or admin in a person's session, with compare-and-swap on
 * the generation across the seal's await. The key never enters an op param, event, snapshot,
 * ledger row, log or answer: `team.provider_key.status` says set or not (its last four characters
 * to owners and admins), `team.provider_key.test` says whether the provider accepted it.
 */

export type TeamSandboxProvider = "e2b" | "daytona" | "freestyle"
export const TEAM_SANDBOX_PROVIDERS: ReadonlyArray<TeamSandboxProvider> = ["e2b", "daytona", "freestyle"]

export interface TeamProviderKeyState {
  readonly provider: TeamSandboxProvider
  readonly set: boolean
  readonly generation: number
  readonly updated_at: number | null
  readonly updated_by: string | null
  readonly hint: string | null
}

interface Row {
  generation: number
  sealed: string | null
  hint: string | null
  updated_at: number | null
  updated_by: string | null
  last_key: string | null
}

export const ensureProviderKeyTable = (sql: SqlStorage) =>
  sql.exec(`CREATE TABLE IF NOT EXISTS team_provider_keys (provider TEXT PRIMARY KEY, generation INTEGER NOT NULL, sealed TEXT, hint TEXT, updated_at INTEGER, updated_by TEXT, last_key TEXT)`)

const rowOf = (sql: SqlStorage, provider: string): Row | undefined => {
  ensureProviderKeyTable(sql)
  const r = sql.exec<Record<string, SqlStorageValue>>(`SELECT * FROM team_provider_keys WHERE provider = ?`, provider).toArray()[0]
  if (!r) return undefined
  const str = (v: SqlStorageValue | undefined) => (v === null || v === undefined ? null : String(v))
  return { generation: Number(r.generation), sealed: str(r.sealed), hint: str(r.hint), updated_at: r.updated_at === null || r.updated_at === undefined ? null : Number(r.updated_at), updated_by: str(r.updated_by), last_key: str(r.last_key) }
}

/** The seal's address: the team owns it; provider plus generation name the row (KMS context, AES-GCM AAD). */
const addressOf = (team: string, provider: string, generation: number): CredentialAddress => ({ connection: `team-provider-key:${provider}`, owner: team, provider: `sandbox-key:${provider}`, generation })

const stateOf = (provider: TeamSandboxProvider, row: Row | undefined, manager: boolean): TeamProviderKeyState => {
  const set = Boolean(row?.sealed)
  return { provider, set, generation: row?.generation ?? 0, updated_at: row?.updated_at ?? null, updated_by: row?.updated_by ?? null, hint: set && manager ? row!.hint : null }
}

/** A provider API key is printable ASCII with no whitespace; the provider tells a wrong key from a right one. */
export const providerKeyProblem = (secret: string): string | undefined => (/^[\x21-\x7e]+$/.test(secret) ? undefined : "a provider API key is printable characters with no spaces")

/** The last four characters of a key with at least 12, else none. */
const hintOf = (secret: string) => (secret.length >= 12 ? secret.slice(-4) : null)

const teamGone = (state: TeamState) => !state.team || teamDeleted(state)

/** `team.provider_key.set`, `.remove` and `.test` (module docs). */
export const providerKeyExternal = async (deps: AgentKeyDeps, p: Principal, frame: { op: string; params: unknown; idempotency_key: string }): Promise<DomainReply> => {
  const base = { op: frame.op, transaction: "", idempotency_key: frame.idempotency_key, stream: deps.stream, sequence: 0, replayed: false }
  const fail = (code: string, message: string, retryable = false): DomainReply => ({ ...base, ok: false, error: { code, message, retryable } })
  const state = deps.state()
  if (p.kind !== "session" || p.agent) return fail("auth.forbidden", "team provider keys are changed by a person, in their own session")
  if (p.team !== deps.team || !memberOf(state, deps.rows, p.user)) return fail("auth.forbidden", "not a member of this team")
  if (teamGone(state)) return fail("auth.forbidden", "this team was deleted")
  if (!can(state, deps.rows, p.user, "team.manage")) return fail("auth.forbidden", "only team owners and admins may change provider keys")
  const by = p.user!
  const audit = (action: "set" | "replaced" | "removed", provider: TeamSandboxProvider, generation: number) => {
    const rej = deps.submitSystem("team.provider_key.audit", { action, provider, generation, by }, `provider-key:${provider}:${generation}:${action}`).frames.find((f): f is RejectFrame => f.t === "reject")
    if (rej) console.error(JSON.stringify({ msg: "team provider key audit refused", team: deps.team, provider, code: rej.code }))
  }

  if (frame.op === TeamProviderKeyTest.name) {
    const d = decodeParams<{ provider: TeamSandboxProvider }>(TeamProviderKeyTest, frame.params)
    if (!d.ok) return fail(d.code, d.message)
    const secret = await providerKeyOpen(deps, d.value.provider)
    if (!secret) return { ...base, ok: true, value: { provider: d.value.provider, ok: false, status: null, message: "no key is set for this provider" } }
    const provider = (await handProviders(deps.env))[d.value.provider]
    const probe = provider?.probe ? await provider.probe(withProviderKey(deps.env, provider, secret)) : { ok: false, status: null }
    const message = probe.ok ? "the provider accepted the key" : probe.status === null ? "the provider did not answer" : probe.status === 401 || probe.status === 403 ? "the provider refused the key" : `the provider answered ${probe.status}`
    return { ...base, ok: true, value: { provider: d.value.provider, ok: probe.ok, status: probe.status, message } }
  }

  if (frame.op === TeamProviderKeyRemove.name) {
    const d = decodeParams<{ provider: TeamSandboxProvider }>(TeamProviderKeyRemove, frame.params)
    if (!d.ok) return fail(d.code, d.message)
    const row = rowOf(deps.sql, d.value.provider)
    if (!row?.sealed) return { ...base, ok: true, value: { provider: d.value.provider, removed: false } }
    const done = deps.sql.exec(
      `UPDATE team_provider_keys SET sealed = NULL, hint = NULL, generation = generation + 1, updated_at = ?, updated_by = ?, last_key = NULL WHERE provider = ? AND generation = ?`,
      deps.now(), by, d.value.provider, row.generation
    )
    if (done.rowsWritten === 0) return fail("revision.conflict", "another admin changed this key at the same time; try again", true)
    audit("removed", d.value.provider, row.generation)
    return { ...base, ok: true, value: { provider: d.value.provider, removed: true } }
  }

  const d = decodeParams<{ provider: TeamSandboxProvider; secret: string }>(TeamProviderKeySet, frame.params)
  if (!d.ok) return fail(d.code, "invalid params")
  const { provider, secret } = d.value
  const problem = providerKeyProblem(secret)
  if (problem) return fail("validation.invalid", problem)
  const prior = rowOf(deps.sql, provider)
  // A retry of the same request (a lost answer) is answered from the row it wrote, not sealed again.
  if (prior?.sealed && prior.last_key === `${by}|${frame.idempotency_key}`) return { ...base, ok: true, replayed: true, value: stateOf(provider, prior, true) }
  const before = prior?.generation ?? 0
  const generation = before + 1
  let sealed: string
  try {
    sealed = JSON.stringify(await sealSecretText(deps.env, deps.http, addressOf(deps.team, provider, generation), secret))
  } catch (e) {
    console.error(JSON.stringify({ msg: "team provider key seal failed", team: deps.team, provider, error: e instanceof Error ? e.name : "unknown" }))
    if (!deps.env.INTEGRATIONS_KEK && !deps.env.INTEGRATIONS_KMS_KEY_ARN) return fail("team_provider_key.not_configured", "provider keys are not configured on this deployment")
    return fail("owner.unreachable", "the key could not be sealed; try again", true)
  }
  const now = deps.now()
  const mark = `${by}|${frame.idempotency_key}`
  const written =
    before === 0
      ? deps.sql.exec(`INSERT INTO team_provider_keys (provider, generation, sealed, hint, updated_at, updated_by, last_key) VALUES (?, ?, ?, ?, ?, ?, ?) ON CONFLICT (provider) DO NOTHING`, provider, generation, sealed, hintOf(secret), now, by, mark)
      : deps.sql.exec(`UPDATE team_provider_keys SET generation = ?, sealed = ?, hint = ?, updated_at = ?, updated_by = ?, last_key = ? WHERE provider = ? AND generation = ?`, generation, sealed, hintOf(secret), now, by, mark, provider, before)
  if (written.rowsWritten === 0) return fail("revision.conflict", "another admin changed this key at the same time; try again", true)
  audit(prior?.sealed ? "replaced" : "set", provider, generation)
  return { ...base, ok: true, value: stateOf(provider, rowOf(deps.sql, provider), true) }
}

/** `team.provider_key.status`: members see whether each provider has a key; owners and admins also its hint. */
export const providerKeyStatus = (deps: Pick<AgentKeyDeps, "state" | "rows" | "team" | "sql">, p: Principal) => {
  const state = deps.state()
  if (p.team !== deps.team || !memberOf(state, deps.rows, p.user)) return { ok: false as const, code: "auth.forbidden", message: "not a member of this team" }
  const manager = can(state, deps.rows, p.user, "team.manage") && p.kind === "session" && !p.agent
  const rows = TEAM_SANDBOX_PROVIDERS.map((provider) => [provider, rowOf(deps.sql, provider)] as const)
  return {
    ok: true as const,
    value: { team: deps.team, can_manage: manager, providers: rows.map(([provider, row]) => stateOf(provider, row, manager)) },
    revision: String(rows.reduce((sum, [, row]) => sum + (row?.generation ?? 0), 0))
  }
}

/**
 * The key itself, for hand sandboxes only (TeamDO RPC, never a client read). With `user`, only while
 * that person holds the team.resources grant: a removed member stops spending the team's account at once.
 */
export const providerKeyOpen = async (deps: Pick<AgentKeyDeps, "state" | "rows" | "team" | "sql" | "env" | "http">, provider: TeamSandboxProvider, user?: string): Promise<string | null> => {
  if (!TEAM_SANDBOX_PROVIDERS.includes(provider)) return null
  const state = deps.state()
  if (teamGone(state)) return null
  if (user !== undefined && !can(state, deps.rows, user, "team.resources")) return null
  const row = rowOf(deps.sql, provider)
  if (!row?.sealed) return null
  return openSecretText(deps.env, deps.http, addressOf(deps.team, provider, row.generation), row.sealed)
}

/** The team's own key for `provider`, or null (none set, not a provider with team keys, or `user` without team.resources). */
export const resolveTeamProviderKey = async (env: Pick<Env, "TEAM_DO">, teamId: string, provider: string, options: { readonly user?: string } = {}): Promise<string | null> => {
  if (!TEAM_SANDBOX_PROVIDERS.includes(provider as TeamSandboxProvider)) return null
  const stub = env.TEAM_DO.get(env.TEAM_DO.idFromName(teamId)) as unknown as { providerKeyResolve(team: string, provider: TeamSandboxProvider, user?: string): Promise<string | null> }
  return stub.providerKeyResolve(teamId, provider as TeamSandboxProvider, options.user)
}
