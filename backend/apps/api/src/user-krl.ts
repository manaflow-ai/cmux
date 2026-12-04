import type { Env } from "./env.ts"
import { krlNoticeStale, krlNoticeTeams, type UserState } from "./domains/user.ts"

/** Backoff after a failed KRL notice (in memory: a restart retries at once). */
export interface KrlRetry {
  at: number | null
  attempts: number
}

const KRL_FANOUT = 32

/** When the KRL notices are next due: now while any is pending, after the backoff. */
export const krlDueAt = (state: UserState | undefined, retry: KrlRetry, now: number): number | null =>
  Object.entries(state?.ssh_revoke_pending ?? {}).some(([install, n]) => !krlNoticeStale(state!, install, n, now)) ? Math.max(now, retry.at ?? 0) : null

/**
 * Delivers pending KRL notices for revoked installs to each team's TeamDO, in parallel, and records
 * every team that confirmed (S4; cx-44j.51) through `done` (the system op `install.ssh_revoke_done`
 * with those teams): the notice ends when no team is left, and a retry asks only the teams still
 * missing. TeamDO's side is idempotent, so a retry after a crash is safe; one failing team never
 * holds back the others.
 */
export const deliverKrlNotices = async (env: Env, state: UserState | undefined, retry: KrlRetry, now: number, done: (install: string, at: number, teams: ReadonlyArray<string>) => void): Promise<void> => {
  // A notice past its TTL can revoke nothing (KRL_NOTICE_TTL_MS): no team is asked, the next commit drops it.
  // A server notice past its TTL asks only its host's team (krlNoticeTeams).
  const pending = Object.entries(state?.ssh_revoke_pending ?? {}).flatMap(([install, n]) => {
    const teams = krlNoticeTeams(state!, install, n, now)
    return teams.length === 0 ? [] : [[install, teams === n.teams ? n : { ...n, teams }] as const]
  })
  if (pending.length === 0 || (retry.at !== null && now < retry.at)) return
  let failed = false
  for (const [install, n] of pending) {
    const results: Array<PromiseSettledResult<string>> = []
    // At most KRL_FANOUT teams at once (a notice can name every team of the user).
    for (let i = 0; i < n.teams.length; i += KRL_FANOUT)
      results.push(
        ...(await Promise.allSettled(
          n.teams.slice(i, i + KRL_FANOUT).map(async (team) => {
            const r = (await env.TEAM_DO.get(env.TEAM_DO.idFromName(team)).revokeInstallCerts(team, n.user, install)) as { ok: boolean }
            if (!r.ok) throw new Error("refused")
            return team
          })
        ))
      )
    const confirmed = results.flatMap((r) => (r.status === "fulfilled" ? [r.value] : []))
    results.forEach((r, i) => r.status === "rejected" && console.error(JSON.stringify({ msg: "team ssh krl notice failed", install, team: n.teams[i], attempt: retry.attempts + 1, error: String(r.reason) })))
    if (confirmed.length > 0) done(install, n.at, confirmed)
    if (confirmed.length < n.teams.length) failed = true
  }
  if (failed) {
    retry.attempts += 1
    retry.at = now + Math.min(5 * 60_000, 1000 * 2 ** retry.attempts)
  } else {
    retry.attempts = 0
    retry.at = null
  }
}
