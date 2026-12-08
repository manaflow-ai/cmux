import type { Principal, RejectFrame } from "@cmux/ownership"
import type { Connection } from "@cmux/protocol"
import { githubInstallationOf, mayUse, policyOf, providerAllowed, type ConnectionsState } from "./domains/connections.ts"
import type { Env } from "./env.ts"
import { storeCredential } from "./integrations/credentials.ts"
import * as ghUser from "./integrations/github-user-tokens.ts"
import { MAX_LINKED_REPOS } from "./integrations/provider-core.ts"
import { github, githubLinkInstallation, githubUserInstallations, ProviderError, type Http } from "./integrations/providers.ts"

/**
 * The GitHub discovery walks of ConnectionDO, moved out of connection-do.ts unchanged (the 1000 line / 64 KB cap):
 * each takes the object's pieces it used through `host` instead of `this`.
 */
export interface GithubDiscoveryHost {
  readonly env: Env
  readonly http: Http
  readonly sql: Parameters<typeof storeCredential>[0]
  readonly ghRepoRefresh: Map<string, number>
  boundTo(entity: string): boolean
  bind(entity: string): { readonly currentState: ConnectionsState }
  index(account: string): { add(entity: string, id: string): Promise<unknown>; remove(entity: string, id: string): Promise<unknown> }
  submitSystem(op: string, params: unknown, idempotencyKey: string): { readonly frames: ReadonlyArray<{ readonly t: string }> }
  supersedeReinstalled(fresh: Connection): Promise<unknown>
  userToken(entity: string, user: string): Promise<{ token: string; connection: string } | undefined>
}

/**
 * How often one person's GitHub installations (or one installation's repositories they see) are read again from GitHub
 * for a miss (cmux#66109): an App installed on a new account, or a repository added, serves within this long.
 */
export const GITHUB_DISCOVERY_TTL_MS = 2 * 60_000
const ID_ALPHABET = "abcdefghijklmnopqrstuvwxyz0123456789"
/** A connection id (`conn_` and 20 of [a-z0-9]), for a connection this object links itself. */
const newConnectionId = () => `conn_${Array.from(crypto.getRandomValues(new Uint8Array(20)), (b) => ID_ALPHABET[b % 36]).join("")}`

export async function discoverGithubNow(host: GithubDiscoveryHost, entity: string, principal: Principal, user: string, owner: string | undefined): Promise<boolean> {
  if (policyOf(host.bind(entity).currentState).github.scope !== "linking_user_repos") return false
  const auth = await host.userToken(entity, user)
  if (!auth) return false
  let installations
  try {
    installations = await githubUserInstallations(host.http, auth.token)
  } catch (e) {
    if (e instanceof ProviderError && e.code === "needs_reauth") ghUser.dropAccessToken(auth.connection, user, auth.token)
    throw e
  }
  let linked = false
  for (const inst of installations) {
    const login = inst.account?.login ?? ""
    if (!login || inst.suspended_at || (owner !== undefined && login.toLowerCase() !== owner.toLowerCase())) continue
    const key = `github:installation:${inst.id}`
    const state = host.bind(entity).currentState
    const policy = policyOf(state)
    if (!providerAllowed(policy, "github") || policy.github.scope !== "linking_user_repos") return linked
    // Already covered for this person (a connection they may use on this installation, live or waiting on a relink),
    // or disconnected by them: their disconnect stands until they Connect again.
    if (Object.values(state.connections).some((c) => c.provider === "github" && c.account?.key === key &&
      ((mayUse(c, principal) && (c.status === "active" || c.status === "needs_reauth" || c.status === "error")) || (c.created_by === user && c.status === "revoked")))) continue
    const approved = await githubLinkInstallation(host.http, auth.token, inst, { githubScope: policy.github.scope, requireOrgAdmin: policy.github.require_org_admin }).catch((e) => {
      console.log(JSON.stringify({ msg: "github.discovery_skipped", installation: inst.id, error: e instanceof ProviderError ? e.code : "unknown" }))
      return null
    })
    if (!approved) continue
    const id = newConnectionId()
    const sealedAs = { id, owner: entity, provider: "github" as const }
    // As complete: route webhooks first, seal, then commit; a refused commit undoes both.
    await host.index(approved.account.key).add(entity, id)
    const undo = async () => {
      host.sql.exec(`DELETE FROM credentials WHERE connection = ?`, id)
      await host.index(approved.account.key).remove(entity, id).catch(() => undefined)
    }
    const sealed = await storeCredential(host.sql, host.env, host.http, sealedAs, approved.credential).then(() => true, () => false)
    if (!sealed) {
      await undo()
      continue
    }
    const res = host.submitSystem("connection.github.discovered", {
      connection: id,
      created_by: user,
      account: approved.account,
      scopes_granted: [...approved.scopes_granted],
      ...(approved.resources
        ? { resources: { repos: approved.resources.repos === null ? null : [...approved.resources.repos], ...(approved.resources.linked_by_github_id !== undefined ? { linked_by_github_id: approved.resources.linked_by_github_id } : {}) } }
        : {})
    }, `github-discovered:${user}:${inst.id}:${id}`)
    const made = host.bind(entity).currentState.connections[id]
    const refused = res.frames.find((f): f is RejectFrame => f.t === "reject")
    if (refused || !made) {
      await undo()
      // A full team takes no more: stop asking GitHub for the rest.
      if (refused?.code === "integration.limit") return linked
      continue
    }
    console.log(JSON.stringify({ msg: "github.discovered", connection: id, installation: inst.id }))
    // As complete: a reinstall's older installation on the same account stops answering for it.
    await host.supersedeReinstalled(made).catch(() => undefined)
    linked = true
  }
  return linked
}

/**
 * The person's own connection on `repo`'s owner records a list of repositories that lacks `repo`: read what they can
 * see in that installation now (their own authorization) and add what is new, at most once per DISCOVERY_TTL_MS per
 * installation. true when `repo` joined the list.
 */
export async function refreshGithubRepos(host: GithubDiscoveryHost, entity: string, principal: Principal, repo: string): Promise<boolean> {
  const user = principal.user
  if (!user || !github.configured(host.env) || !host.boundTo(entity)) return false
  const owner = repo.split("/")[0]!.toLowerCase()
  const c = Object.values(host.bind(entity).currentState.connections).find((x) =>
    x.provider === "github" && x.created_by === user && x.status === "active" && x.account?.name.toLowerCase() === owner && Array.isArray(x.resources?.repos) && githubInstallationOf(x) !== undefined)
  const installation = c ? githubInstallationOf(c) : undefined
  if (!c || installation === undefined) return false
  const key = `${user}\u0000${installation}`
  const now = Date.now()
  if (now - (host.ghRepoRefresh.get(key) ?? 0) < GITHUB_DISCOVERY_TTL_MS) return false
  const auth = await host.userToken(entity, user)
  if (!auth) return false
  // Counted once GitHub is asked: a missing authorization is not a GitHub read.
  host.ghRepoRefresh.set(key, now)
  const seen: Array<string> = []
  for (let page = 1; page <= MAX_LINKED_REPOS / 100; page++) {
    const r = await host.http(new Request(`https://api.github.com/user/installations/${installation}/repositories?per_page=100&page=${page}`, { headers: { authorization: `Bearer ${auth.token}`, accept: "application/vnd.github+json", "x-github-api-version": "2022-11-28", "user-agent": "cmux-cloud" } })).catch(() => null)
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
  host.submitSystem("connection.github.sync", { connection: c.id, repos_added: ordered.slice(0, MAX_LINKED_REPOS) }, `github-sync:${c.id}:refresh:${now}`)
  return true
}
