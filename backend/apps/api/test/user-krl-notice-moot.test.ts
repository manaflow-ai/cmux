import { idFactory, STATE_MAX_BYTES, utf8Length, type Principal } from "@cmux/ownership"
import { describe, expect, it } from "vitest"
import { dropMootKrlNotices, KRL_NOTICE_MOOT_MS, userDomain, type UserState } from "../src/domains/user.ts"
import { deliverKrlNotices, KRL_NOTICES_PER_WAKE } from "../src/user-krl.ts"

/**
 * The production journey account held 6285 undelivered KRL notices (ssh_revoke_pending, 1.39 MB of its
 * 1.5 MB head) and every install.register answered owner.state_full (11-29, run 46250619529). A notice
 * past KRL_NOTICE_MOOT_MS revokes nothing (every certificate it names expired), so it is dropped; a
 * server install's notice stays, since its delivery also signs the server host out of the team.
 */

const USER = "user_aaaaaaaaaaaaaaaaaaaa"
const TEAM = "team_aaaaaaaaaaaaaaaaaaaa"
const NOW = 100 * 3_600_000
const session: Principal = { identity: `session:${USER}`, kind: "session", user: USER }
const id = (k: number) => `inst_${String(k).padStart(20, "0")}`

const head = (n: number, at: (k: number) => number, extra: Record<string, unknown> = {}): UserState => {
  const ssh_revoke_pending: Record<string, unknown> = {}
  for (let k = 0; k < n; k++) ssh_revoke_pending[id(k)] = { user: USER, teams: [TEAM, `team_${String(k).padStart(20, "b")}`], at: at(k) }
  return {
    user: { id: USER, stack_user_id: "s", email: "probe@example.com", email_verified: true, display_name: "probe", personal_team: TEAM },
    installs: {},
    grants: {},
    ssh_revoke_pending,
    ...extra
  } as unknown as UserState
}

describe("KRL notices are bounded", () => {
  it("a head full of stale KRL notices heals on its next install.register", () => {
    const full = head(9_000, (k) => k)
    expect(utf8Length(JSON.stringify(full))).toBeGreaterThan(STATE_MAX_BYTES)
    const r = userDomain.reduce(full, "install.register", { public_jwk: { kty: "EC", crv: "P-256", x: "n".repeat(43), y: "z".repeat(43) }, kind: "cli", name: "cmux probe", device_name: "probe runner", platform: "linux" }, { principal: session, now: NOW, tx: "tx1", newId: idFactory("tx1") })
    expect(r.ok, JSON.stringify(r).slice(0, 300)).toBe(true)
    if (r.ok) expect(Object.keys(r.state.ssh_revoke_pending ?? {})).toHaveLength(0)
  })

  it("keeps fresh notices and server installs' notices", () => {
    const s = head(4, (k) => (k < 2 ? NOW - KRL_NOTICE_MOOT_MS - 1 : NOW - KRL_NOTICE_MOOT_MS))
    const withServer = {
      ...s,
      installs: { [id(1)]: { id: id(1), kind: "daemon", revoked_at: 1 } },
      ssh_revoke_pending: { ...s.ssh_revoke_pending, [id(9)]: { user: USER, teams: [TEAM], at: 0, server: true } }
    } as unknown as UserState
    const after = dropMootKrlNotices(withServer, NOW)
    expect(Object.keys(after.ssh_revoke_pending ?? {}).sort()).toEqual([id(1), id(2), id(3), id(9)])
    // Nothing moot: the same object back.
    expect(dropMootKrlNotices(after, NOW)).toBe(after)
  })

  it("install.revoke of a server install marks its notice", () => {
    const s = { ...head(0, () => 0), installs: { [id(5)]: { id: id(5), device: "d", kind: "daemon", name: "s", device_name: "s", platform: "linux", thumbprint: "t", grant: "g", created_at: 1, revoked_at: null } }, grants: {} } as unknown as UserState
    const r = userDomain.reduce(s, "install.revoke", { install: id(5) }, { principal: session, now: NOW, tx: "tx2", newId: idFactory("tx2") })
    if (!r.ok) throw new Error(r.message)
    expect(r.state.ssh_revoke_pending?.[id(5)]).toMatchObject({ server: true, at: NOW })
  })

  it("one wake delivers at most KRL_NOTICES_PER_WAKE notices, oldest first", async () => {
    const s = head(KRL_NOTICES_PER_WAKE * 3, (k) => NOW - k)
    const asked = new Set<string>()
    const env = { TEAM_DO: { idFromName: (t: string) => t, get: () => ({ revokeInstallCerts: async (_t: string, _u: string, install: string) => (asked.add(install), { ok: true }) }) } } as never
    const done: Array<string> = []
    await deliverKrlNotices(env, s, { at: null, attempts: 0 }, NOW, (install) => done.push(install))
    expect(done).toHaveLength(KRL_NOTICES_PER_WAKE)
    expect(done[0]).toBe(id(KRL_NOTICES_PER_WAKE * 3 - 1))
    expect(asked.size).toBe(KRL_NOTICES_PER_WAKE)
  })
})
