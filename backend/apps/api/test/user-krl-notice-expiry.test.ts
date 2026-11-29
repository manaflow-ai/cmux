import { idFactory, STATE_MAX_BYTES, stateFull, utf8Length, type Principal } from "@cmux/ownership"
import { describe, expect, it } from "vitest"
import { dropExpiredKrlNotices, KRL_NOTICE_TTL_MS, userDomain, type UserState } from "../src/domains/user.ts"
import { deliverKrlNotices, type KrlRetry } from "../src/user-krl.ts"

/**
 * A KRL notice a team never confirms used to stay in the user head for good. The production probe
 * account held 6304 of them (1.4 MB of the 1.5 MB head), and install.register answered owner.state_full
 * (cmux run 46253012731, 2026-11-29). A notice past KRL_NOTICE_TTL_MS names only expired certificates,
 * so it now leaves the head: on the next register, revoke or done, and the alarm never sends it.
 */

const USER = "user_bbbbbbbbbbbbbbbbbbbb"
const TEAM = "team_bbbbbbbbbbbbbbbbbbbb"
const GONE = "team_cccccccccccccccccccc"
const NOW = 10_000_000_000
const session: Principal = { identity: `session:${USER}`, kind: "session", user: USER }
const system: Principal = { identity: "system:user", kind: "system" }
const id = (prefix: string, k: number) => `${prefix}_${String(k).padStart(20, "0")}`

const notices = (n: number, at: number, from = 0) =>
  Object.fromEntries(Array.from({ length: n }, (_, k) => [id("inst", from + k), { user: USER, teams: [TEAM, GONE], at }]))

const head = (pending: UserState["ssh_revoke_pending"]): UserState =>
  ({
    user: { id: USER, stack_user_id: "s", email: "probe@example.com", email_verified: true, display_name: "probe", personal_team: TEAM },
    installs: {},
    grants: {},
    ssh_revoke_pending: pending
  }) as unknown as UserState

const ctx = (p: Principal, k: number, now = NOW) => ({ principal: p, now, tx: `tx${k}`, newId: idFactory(`tx${k}`) })

describe("KRL notices expire with the certificates they name", () => {
  it("keeps a notice inside the TTL and drops one past it", () => {
    const s = head({ ...notices(2, NOW - KRL_NOTICE_TTL_MS + 1), ...notices(3, NOW - KRL_NOTICE_TTL_MS - 1, 10) })
    expect(Object.keys(dropExpiredKrlNotices(s, NOW).ssh_revoke_pending ?? {}).sort()).toEqual([id("inst", 0), id("inst", 1)])
    // Nothing to drop: the same object, so a reducer reports no change.
    const fresh = head(notices(2, NOW))
    expect(dropExpiredKrlNotices(fresh, NOW)).toBe(fresh)
  })

  it("a head past the size limit with expired notices heals on its next install.register", () => {
    const full = head(notices(11_000, NOW - 2 * KRL_NOTICE_TTL_MS))
    expect(utf8Length(JSON.stringify(full))).toBeGreaterThan(STATE_MAX_BYTES)
    const r = userDomain.reduce(full, "install.register", { public_jwk: { kty: "EC", crv: "P-256", x: "n".repeat(43), y: "z".repeat(43) }, kind: "mac", name: "cmux", device_name: "probe runner", platform: "macos" }, ctx(session, 1))
    expect(r.ok, JSON.stringify(r).slice(0, 300)).toBe(true)
    if (!r.ok) return
    expect(stateFull(JSON.stringify(r.state), "user:test", "install.register")).toBeUndefined()
    expect(Object.keys(r.state.ssh_revoke_pending ?? {})).toHaveLength(0)
  })

  it("install.ssh_revoke_done drops every expired notice in one commit, and keeps the live ones", () => {
    const s = head({ ...notices(500, NOW - 2 * KRL_NOTICE_TTL_MS), ...notices(2, NOW, 1_000) })
    const r = userDomain.reduce(s, "install.ssh_revoke_done", { install: id("inst", 0), teams: [TEAM, GONE] }, ctx(system, 2))
    expect(r.ok).toBe(true)
    if (!r.ok) return
    expect(r.changed).not.toBe(false)
    expect(Object.keys(r.state.ssh_revoke_pending ?? {}).sort()).toEqual([id("inst", 1_000), id("inst", 1_001)])
  })

  it("the alarm never asks a team about an expired notice, and drains them with one done", async () => {
    const asked: Array<string> = []
    const env = { TEAM_DO: { idFromName: (t: string) => t, get: (t: string) => ({ revokeInstallCerts: async (_team: string, _user: string, install: string) => (asked.push(`${t}:${install}`), { ok: t === TEAM }) }) } }
    const s = head({ ...notices(300, NOW - 2 * KRL_NOTICE_TTL_MS), ...notices(1, NOW - 1_000, 1_000) })
    const done: Array<[string, ReadonlyArray<string>]> = []
    const retry: KrlRetry = { at: null, attempts: 0 }
    await deliverKrlNotices(env as never, s, retry, NOW, (install, _at, teams) => done.push([install, teams]))
    // Only the live notice was sent, to both its teams; the team that refused is asked again after the backoff.
    expect(asked.sort()).toEqual([`${TEAM}:${id("inst", 1_000)}`, `${GONE}:${id("inst", 1_000)}`].sort())
    expect(done).toEqual([
      [id("inst", 0), [TEAM, GONE]],
      [id("inst", 1_000), [TEAM]]
    ])
    expect(retry.attempts).toBe(1)
    // During the backoff an expired notice still drains (one done), and no team is asked.
    asked.length = 0
    done.length = 0
    await deliverKrlNotices(env as never, s, retry, NOW + 1, (install, _at, teams) => done.push([install, teams]))
    expect(asked).toEqual([])
    expect(done).toEqual([[id("inst", 0), [TEAM, GONE]]])
  })
})
