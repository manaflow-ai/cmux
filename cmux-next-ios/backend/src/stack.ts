import { primaryProject, projectById, type Caller, type StackProject } from "./auth.ts"
import type { Env } from "./env.ts"

const API = "https://api.stack-auth.com/api/v1"

/** The caller's own project (verifyStackToken only admits configured projects). */
const projectOf = (env: Env, caller: Caller): StackProject => {
  const p = projectById(env, caller.projectId)
  if (!p) throw new Error("caller project is not configured")
  return p
}

/** The server key applies to the primary project only; other projects' users go through the client API. */
const usesServerKey = (env: Env, caller: Caller) => !!env.STACK_SECRET_SERVER_KEY && caller.projectId === primaryProject(env).id

/**
 * Stack headers for the caller's project: the server key when the Worker has one for it, otherwise the
 * caller's own access token on the client API. Both can list a user's teams and send invitations.
 */
const headers = (env: Env, caller: Caller): Record<string, string> => {
  const project = projectOf(env, caller)
  return usesServerKey(env, caller)
    ? { "content-type": "application/json", "x-stack-access-type": "server", "x-stack-project-id": project.id, "x-stack-secret-server-key": env.STACK_SECRET_SERVER_KEY! }
    : {
        "content-type": "application/json",
        "x-stack-access-type": "client",
        "x-stack-project-id": project.id,
        // Production needs no publishable key (as in CmuxAuthRuntime AuthConfig); send it only when set.
        ...(project.publishableClientKey ? { "x-stack-publishable-client-key": project.publishableClientKey } : {}),
        "x-stack-access-token": caller.token
      }
}

/**
 * Why Stack could not say which teams a user is in (the log line and the membership rule read `kind`; never
 * Stack's body). `refused` is Stack answering 4xx (other than 429): it did answer, so nothing is retried and no
 * earlier answer is served in its place.
 */
export type StackFailureKind = "timeout" | "network" | "http_5xx" | "http_429" | "refused" | "bad_body"
export class StackUnavailable extends Error {
  constructor(
    readonly kind: StackFailureKind,
    readonly status: number | null,
    readonly attempts: number,
    readonly ms: number
  ) {
    super(`stack GET teams failed: ${kind}${status === null ? "" : ` ${status}`} after ${attempts} attempt${attempts === 1 ? "" : "s"} in ${ms} ms`)
  }
  /** Stack was down or slow, as opposed to answering "no" to this token. */
  get transient(): boolean {
    return this.kind !== "refused"
  }
}

/**
 * How `userTeams` asks Stack: up to `attempts` tries, each given `attemptTimeoutMs`, all within `budgetMs`, waiting
 * `backoffMs[i]` (plus up to half of it again, so callers do not retry in step) before try i+2. Before 2026-12-10
 * it was one try with a 10 s timeout: one slow or failed Stack answer was a 502 for the phone.
 */
export type TeamsFetchPlan = { attempts: number; attemptTimeoutMs: number; budgetMs: number; backoffMs: ReadonlyArray<number> }
export const TEAMS_FETCH_PLAN: TeamsFetchPlan = { attempts: 3, attemptTimeoutMs: 3_500, budgetMs: 9_000, backoffMs: [150, 450] }

export type TeamsFetchDeps = { fetcher?: typeof fetch; plan?: TeamsFetchPlan; sleep?: (ms: number) => Promise<void>; now?: () => number; jitter?: () => number }

const pause = (ms: number) => new Promise<void>((resolve) => setTimeout(resolve, ms))

/** One try: the team ids, or why not (`retry`: another try may do better). */
const teamsOnce = async (url: string, init: RequestInit, timeoutMs: number, fetcher: typeof fetch): Promise<{ ok: true; teams: Array<string> } | { ok: false; kind: StackFailureKind; status: number | null; retry: boolean }> => {
  let res: Response
  try {
    res = await fetcher(url, { ...init, signal: AbortSignal.timeout(timeoutMs) })
  } catch (e) {
    const name = (e as { name?: string } | null)?.name
    return { ok: false, kind: name === "TimeoutError" || name === "AbortError" ? "timeout" : "network", status: null, retry: true }
  }
  if (!res.ok) {
    // Never echo Stack's body: it can carry user data.
    await res.body?.cancel().catch(() => {})
    if (res.status === 429) return { ok: false, kind: "http_429", status: 429, retry: true }
    if (res.status >= 500) return { ok: false, kind: "http_5xx", status: res.status, retry: true }
    return { ok: false, kind: "refused", status: res.status, retry: false }
  }
  try {
    const body = (await res.json()) as { items?: Array<{ id?: unknown }> }
    if (!Array.isArray(body.items)) return { ok: false, kind: "bad_body", status: res.status, retry: true }
    return { ok: true, teams: body.items.flatMap((t) => (typeof t.id === "string" ? [t.id] : [])) }
  } catch {
    return { ok: false, kind: "bad_body", status: res.status, retry: true }
  }
}

/**
 * The team ids the caller belongs to now, in the caller's own project. Throws `StackUnavailable` when Stack cannot
 * answer after its retries (never treated as "not a member" silently).
 *
 * Test only (ENVIRONMENT=test): the fixture `STACK_TEST_TEAMS`, or with `STACK_TEST_API` set the same request as
 * production sent to that base URL instead of Stack's (scripts/fault-proof: a stand-in that is slow or fails on cue).
 */
export const userTeams = async (env: Env, caller: Caller, deps: TeamsFetchDeps = {}): Promise<ReadonlyArray<string>> => {
  const test = env.ENVIRONMENT === "test"
  if (test && !env.STACK_TEST_API) {
    const teams = JSON.parse(env.STACK_TEST_TEAMS ?? "{}") as Record<string, Array<string>>
    const key = caller.projectId === primaryProject(env).id ? caller.userId : `${caller.projectId}:${caller.userId}`
    return teams[key] ?? []
  }
  const { fetcher = fetch, plan = TEAMS_FETCH_PLAN, sleep = pause, now = Date.now, jitter = Math.random } = deps
  const who = usesServerKey(env, caller) ? encodeURIComponent(caller.userId) : "me"
  const url = `${test ? env.STACK_TEST_API : API}/teams?user_id=${who}`
  const init = { headers: headers(env, caller) }
  const started = now()
  let last: { kind: StackFailureKind; status: number | null } = { kind: "network", status: null }
  let tries = 0
  for (let i = 0; i < plan.attempts; i++) {
    const left = plan.budgetMs - (now() - started)
    if (left <= 0) break
    tries++
    const r = await teamsOnce(url, init, Math.min(plan.attemptTimeoutMs, left), fetcher)
    if (r.ok) {
      if (i > 0) console.log(JSON.stringify({ msg: "stack teams answered on a retry", attempts: tries, ms: now() - started, after: last.kind }))
      return r.teams
    }
    last = { kind: r.kind, status: r.status }
    if (!r.retry || i + 1 >= plan.attempts) break
    const wait = plan.backoffMs[Math.min(i, plan.backoffMs.length - 1)] ?? 0
    const waited = Math.round(wait * (1 + jitter() / 2))
    if (plan.budgetMs - (now() - started) <= waited) break
    await sleep(waited)
  }
  throw new StackUnavailable(last.kind, last.status, tries, now() - started)
}

export type InviteResult = { ok: true; url: string } | { ok: false; status: number; code: string }

/** Sends a Stack team invitation email from the caller's project; the email links to that project's invite callback with the code. */
export const sendTeamInvite = async (env: Env, caller: Caller, teamId: string, email: string): Promise<InviteResult> => {
  const callback = projectOf(env, caller).inviteCallbackUrl
  if (env.ENVIRONMENT === "test") return { ok: true, url: callback }
  const res = await fetch(`${API}/team-invitations/send-code`, {
    method: "POST",
    headers: headers(env, caller),
    body: JSON.stringify({ team_id: teamId, email, callback_url: callback }),
    signal: AbortSignal.timeout(10_000)
  })
  if (res.ok) return { ok: true, url: callback }
  return { ok: false, status: res.status, code: res.headers.get("x-stack-known-error") ?? "stack_error" }
}

export type CreateTeamResult = { ok: true; id: string; name: string } | { ok: false; status: number; code: string }

/** The Stack team permission that makes a member a cmux team admin (web/services/teams/permissions.ts). */
export const TEAM_ADMIN_PERMISSION = "team_admin"

/**
 * Creates a Stack team with the caller as its creator (and so its first member), then grants the caller
 * `team_admin`, as web's `createTeamForUser` does: Stack's creator default does not make the creator a
 * cmux admin, and a team with no admin cannot be renamed, deleted or billed from the web. When the grant
 * fails the team is deleted again rather than left unmanageable. Stack refuses team creation from the
 * client API in both projects (`client_team_creation_enabled` is false), so this needs the project's
 * server key; without one it says so instead of pretending. `fetcher` is injectable for tests.
 */
export const createTeam = async (env: Env, caller: Caller, name: string, fetcher: typeof fetch = fetch): Promise<CreateTeamResult> => {
  if (!usesServerKey(env, caller)) return { ok: false, status: 503, code: "team_creation_unavailable" }
  const res = await fetcher(`${API}/teams`, {
    method: "POST",
    headers: headers(env, caller),
    body: JSON.stringify({ display_name: name, creator_user_id: caller.userId }),
    signal: AbortSignal.timeout(10_000)
  })
  // Never echo Stack's body: it can carry user data.
  if (!res.ok) return { ok: false, status: res.status, code: res.headers.get("x-stack-known-error") ?? "stack_error" }
  const body = (await res.json()) as { id?: unknown; display_name?: unknown }
  if (typeof body.id !== "string") return { ok: false, status: 502, code: "stack_error" }
  const teamId = body.id
  const granted = await grantTeamAdmin(env, caller, teamId, fetcher)
  if (!granted.ok) {
    const removed = await deleteTeam(env, caller, teamId, fetcher)
    if (!removed) console.error(JSON.stringify({ msg: "team create rollback failed", teamId }))
    return granted
  }
  return { ok: true, id: teamId, name: typeof body.display_name === "string" ? body.display_name : name }
}

const grantTeamAdmin = async (env: Env, caller: Caller, teamId: string, fetcher: typeof fetch): Promise<{ ok: true } | { ok: false; status: number; code: string }> => {
  try {
    const res = await fetcher(
      `${API}/team-permissions/${encodeURIComponent(teamId)}/${encodeURIComponent(caller.userId)}/${TEAM_ADMIN_PERMISSION}`,
      { method: "POST", headers: headers(env, caller), body: "{}", signal: AbortSignal.timeout(10_000) }
    )
    await res.body?.cancel()
    if (res.ok) return { ok: true }
    return { ok: false, status: 502, code: res.headers.get("x-stack-known-error") ?? "team_admin_grant_failed" }
  } catch {
    return { ok: false, status: 502, code: "team_admin_grant_failed" }
  }
}

/** Best-effort rollback of a team whose admin grant failed; false when Stack did not confirm the delete. */
const deleteTeam = async (env: Env, caller: Caller, teamId: string, fetcher: typeof fetch): Promise<boolean> => {
  const { "content-type": _contentType, ...rest } = headers(env, caller)
  try {
    const res = await fetcher(`${API}/teams/${encodeURIComponent(teamId)}`, { method: "DELETE", headers: rest, signal: AbortSignal.timeout(10_000) })
    await res.body?.cancel()
    return res.ok
  } catch {
    return false
  }
}

/** The caller's primary email and whether Stack verified it, in the caller's own project. */
export interface UserEmail {
  readonly email: string | null
  readonly verified: boolean
}

/**
 * The caller's primary email from Stack (never from the client), for the connectivity alerts' team check.
 * Throws when Stack cannot answer, so a Stack outage is a retry for the phone, not a silent refusal.
 */
export const userEmail = async (env: Env, caller: Caller, fetcher: typeof fetch = fetch): Promise<UserEmail> => {
  if (env.ENVIRONMENT === "test") {
    const emails = JSON.parse(env.STACK_TEST_EMAILS ?? "{}") as Record<string, { email: string | null; verified: boolean }>
    const key = caller.projectId === primaryProject(env).id ? caller.userId : `${caller.projectId}:${caller.userId}`
    return emails[key] ?? { email: null, verified: false }
  }
  const who = usesServerKey(env, caller) ? encodeURIComponent(caller.userId) : "me"
  const res = await fetcher(`${API}/users/${who}`, { headers: headers(env, caller), signal: AbortSignal.timeout(10_000) })
  // Never echo Stack's body: it can carry user data.
  if (!res.ok) throw new Error(`stack GET user returned ${res.status}`)
  const body = (await res.json()) as { primary_email?: unknown; primary_email_verified?: unknown }
  return { email: typeof body.primary_email === "string" ? body.primary_email : null, verified: body.primary_email_verified === true }
}

/**
 * The caller's Stack display name (never from the client), for a support notification; null when it has none.
 * Throws when Stack cannot answer (the notification then goes out without it).
 */
export const userDisplayName = async (env: Env, caller: Caller, fetcher: typeof fetch = fetch): Promise<string | null> => {
  if (env.ENVIRONMENT === "test") {
    const names = JSON.parse(env.STACK_TEST_NAMES ?? "{}") as Record<string, string>
    return names[caller.projectId === primaryProject(env).id ? caller.userId : `${caller.projectId}:${caller.userId}`] ?? null
  }
  const who = usesServerKey(env, caller) ? encodeURIComponent(caller.userId) : "me"
  const res = await fetcher(`${API}/users/${who}`, { headers: headers(env, caller), signal: AbortSignal.timeout(10_000) })
  if (!res.ok) throw new Error(`stack GET user returned ${res.status}`)
  const body = (await res.json()) as { display_name?: unknown }
  return typeof body.display_name === "string" && body.display_name.trim() ? body.display_name.trim() : null
}
