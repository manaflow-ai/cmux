import type { Caller } from "./auth.ts"
import type { Env } from "./env.ts"
import { StackUnavailable, userTeams } from "./stack.ts"

/**
 * Team membership answers kept between requests (the Worker isolate's for `/v1/me/macs`, the user hub's for
 * `requireMember`), and the one rule for using an old answer when Stack cannot give a new one.
 *
 * What is kept is always an answer Stack gave, never the promise of one. Before 2026-12-10 the isolate kept the
 * in-flight `fetch` promise so concurrent requests shared it; a promise belongs to the request that made it, and
 * when that request ended first (the phone cancels a discovery look whenever presence changes) the promise could
 * never settle: every later `/v1/me/macs` of that user in that isolate failed at once with
 * "This promise was created by a request that has since ended", a 502 `membership_unavailable`, until the entry's
 * 60 s ran out. Its `.catch` that was meant to drop a failed entry never ran either, for the same reason.
 *
 * The rule when Stack is unavailable (`StackUnavailable.transient`: timeout, network error, 5xx, 429 or an
 * unreadable body, after the retries in `userTeams`):
 *   - an answer of "member" that Stack gave for this same user, project and team at most
 *     `MEMBER_TTL_MS + MEMBERSHIP_STALE_OK_MS` ago stands in for the missing one;
 *   - nothing else does: no answer on record, an answer of "not a member", an older answer, and Stack answering
 *     4xx to this token are all still `membership_unavailable` (or `not_member`).
 * The request's own token is verified first either way (signature, issuer, expiry). `MEMBERSHIP_STALE_OK_MS` is
 * unset (0) by default: an old answer is then never used past the 60 s it was already trusted for, exactly as
 * before. Raising it lets a member removed from a team keep the routes this guards for up to that much longer,
 * only while Stack is down; that is a trust decision, so the default stays 0 until it is made.
 */
export const MEMBER_TTL_MS = 60_000
export const NON_MEMBER_TTL_MS = 15_000
/** The most `MEMBERSHIP_STALE_OK_MS` may ask for, whatever the variable says. */
export const MAX_STALE_OK_MS = 30 * 60_000

export const staleOkMs = (env: Pick<Env, "MEMBERSHIP_STALE_OK_MS">): number => {
  const n = Number(env.MEMBERSHIP_STALE_OK_MS ?? "0")
  return Number.isFinite(n) && n > 0 ? Math.min(Math.floor(n), MAX_STALE_OK_MS) : 0
}

/** Whether an answer from `at` may stand in at `now` for one Stack could not give (`error`). */
export const mayServeStale = (env: Pick<Env, "MEMBERSHIP_STALE_OK_MS">, error: unknown, at: number, now: number): boolean =>
  error instanceof StackUnavailable && error.transient && now - at < MEMBER_TTL_MS + staleOkMs(env)

/** The log line of a failed membership check: what failed and how, never a token, a user or Stack's body. */
export const failureLog = (error: unknown, served: "stale" | "none", ageMs?: number) =>
  JSON.stringify({
    msg: "membership check failed",
    ...(error instanceof StackUnavailable ? { upstream: "stack", kind: error.kind, status: error.status, attempts: error.attempts, ms: error.ms } : { upstream: "worker", error: String(error).slice(0, 200) }),
    served,
    ...(ageMs !== undefined ? { ageMs } : {})
  })

type Entry = { at: number; teams: ReadonlyArray<string> }
const teamsCache = new Map<string, Entry>()
const MAX_ENTRIES = 5_000

/** Tests: forget this isolate's answers, as a fresh isolate starts. */
export const forgetIsolateTeams = () => teamsCache.clear()

const keyOf = (caller: Pick<Caller, "projectId" | "userId">) => `${caller.projectId}\u0000${caller.userId}`

/** The caller's memberships changed here (a team they just created): the next look asks Stack again. */
export const forgetUserTeams = (caller: Pick<Caller, "projectId" | "userId">) => void teamsCache.delete(keyOf(caller))

/**
 * The caller's Stack teams for `/v1/me/macs`: Stack's answer of the last minute when this isolate has one, else a
 * new one (each request that misses asks for itself: nothing in flight is shared between requests). When Stack
 * is unavailable, the last answer under the rule above; otherwise the failure.
 */
export const cachedUserTeams = async (env: Env, caller: Caller, load: (env: Env, caller: Caller) => Promise<ReadonlyArray<string>> = userTeams, now: () => number = Date.now): Promise<ReadonlyArray<string>> => {
  const key = keyOf(caller)
  const hit = teamsCache.get(key)
  if (hit && now() - hit.at < MEMBER_TTL_MS) return hit.teams
  try {
    const teams = await load(env, caller)
    // Re-inserted, so the map stays in order of last answer; when full, the oldest tenth goes.
    teamsCache.delete(key)
    if (teamsCache.size >= MAX_ENTRIES) for (const k of [...teamsCache.keys()].slice(0, MAX_ENTRIES / 10)) teamsCache.delete(k)
    teamsCache.set(key, { at: now(), teams })
    return teams
  } catch (e) {
    if (hit && mayServeStale(env, e, hit.at, now())) {
      console.log(failureLog(e, "stale", now() - hit.at))
      return hit.teams
    }
    console.log(failureLog(e, "none"))
    throw e
  }
}
