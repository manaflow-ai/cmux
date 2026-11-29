import { idFactory, STATE_MAX_BYTES, stateFull, utf8Length, type Principal } from "@cmux/ownership"
import { describe, expect, it } from "vitest"
import { dropStaleKrlNotices, KRL_NOTICE_TTL_MS, userDomain, type KrlNotice, type UserState } from "../src/domains/user.ts"
import { deliverKrlNotices, krlDueAt } from "../src/user-krl.ts"
import type { Env } from "../src/env.ts"

/**
 * A KRL notice some team never confirmed stayed in the user's head for good: the production probe
 * account held 6309 of them (1.4 MB of ssh_revoke_pending), and every install.register answered
 * owner.state_full (secrets probe run cmuxterm-hq 46260998128). A client install's notice now
 * leaves after KRL_NOTICE_TTL_MS, when it can revoke nothing; a server install's stays until its
 * teams confirm.
 */

const USER = "user_aaaaaaaaaaaaaaaaaaaa"
const TEAM = "team_aaaaaaaaaaaaaaaaaaaa"
const NOW = 10 * KRL_NOTICE_TTL_MS
const session: Principal = { identity: `session:${USER}`, kind: "session", user: USER }
const system: Principal = { identity: "system:user", kind: "system" }
const id = (prefix: string, k: number) => `${prefix}_${String(k).padStart(20, "0")}`
const teams = Array.from({ length: 4 }, (_, i) => id("team", i))

const seed = (stale: number, fresh: number, server = 0): UserState => {
  const pending: Record<string, KrlNotice> = {}
  for (let k = 0; k < stale; k++) pending[id("inst", k)] = { user: USER, teams, at: NOW - KRL_NOTICE_TTL_MS - 1 - k }
  for (let k = 0; k < fresh; k++) pending[id("fresh", k)] = { user: USER, teams, at: NOW - k }
  for (let k = 0; k < server; k++) pending[id("srv", k)] = { user: USER, teams, at: 0, server: true }
  return {
    user: { id: USER, stack_user_id: "s", email: "probe@example.com", email_verified: true, display_name: "probe", personal_team: TEAM },
    installs: {},
    grants: {},
    ssh_revoke_pending: pending
  } as unknown as UserState
}

const ctx = (p: Principal, k = 0) => ({ principal: p, now: NOW, tx: `tx${k}`, newId: idFactory(`tx${k}`) })
const register = (s: UserState, k: number) =>
  userDomain.reduce(s, "install.register", { public_jwk: { kty: "EC", crv: "P-256", x: String(k).padStart(43, "n"), y: "z".repeat(43) }, kind: "cli", name: "cmux probe", device_name: "probe runner", platform: "linux" }, ctx(session, k))

describe("KRL notices are bounded by their TTL", () => {
  it("a head past the size limit from stale notices heals on its next install.register", () => {
    const full = seed(8_000, 3)
    expect(utf8Length(JSON.stringify(full))).toBeGreaterThan(STATE_MAX_BYTES)
    expect(stateFull(JSON.stringify(full), "user:test", "install.register")).toMatch(/ssh_revoke_pending \d+\/8003/)
    const r = register(full, 1)
    expect(r.ok, JSON.stringify(r).slice(0, 300)).toBe(true)
    if (!r.ok) return
    expect(stateFull(JSON.stringify(r.state), "user:test", "install.register")).toBeUndefined()
    // The fresh notices stay: they may still name a live certificate.
    expect(Object.keys(r.state.ssh_revoke_pending ?? {}).sort()).toEqual([id("fresh", 0), id("fresh", 1), id("fresh", 2)])
  })

  it("keeps a server install's notice past the TTL when its host team is not known, and a notice exactly at it", () => {
    const s = seed(0, 0, 2)
    const atEdge = { ...s, ssh_revoke_pending: { ...s.ssh_revoke_pending, edge: { user: USER, teams, at: NOW - KRL_NOTICE_TTL_MS } } }
    expect(dropStaleKrlNotices(atEdge, NOW)).toBe(atEdge)
  })

  // Probe run cmuxterm-hq 46285071916 (11-29, after cmux#67828 deployed): sign-in still answered owner.state_full,
  // because a revoked VM install's notice waited on every team of the user for good.
  it("narrows a server install's notice past the TTL to its host team, and drops one whose host team is not named", () => {
    const s = seed(0, 0, 2)
    const withHosts = { ...s, installs: { [id("srv", 0)]: { id: id("srv", 0), kind: "vm", bound_team: teams[2] }, [id("srv", 1)]: { id: id("srv", 1), kind: "vm", bound_team: "team_elsewhere0000000000" } } } as unknown as UserState
    const out = dropStaleKrlNotices(withHosts, NOW)
    expect(out.ssh_revoke_pending).toEqual({ [id("srv", 0)]: { user: USER, teams: [teams[2]], at: 0, server: true } })
    // Narrowed once, it is stable: the next commit changes nothing.
    expect(dropStaleKrlNotices(out, NOW)).toBe(out)
  })

  it("the alarm asks only a stale server notice's host team, and keeps it until that team confirms", async () => {
    const s = { ...seed(0, 0, 1), installs: { [id("srv", 0)]: { id: id("srv", 0), kind: "vm", bound_team: teams[1] } } } as unknown as UserState
    const asked: Array<string> = []
    const env = { TEAM_DO: { idFromName: (t: string) => t, get: (t: string) => ({ revokeInstallCerts: async () => (asked.push(t), { ok: false }) }) } } as unknown as Env
    const retry = { at: null, attempts: 0 }
    expect(krlDueAt(s, retry, NOW)).toBe(NOW)
    await deliverKrlNotices(env, s, retry, NOW, () => {})
    expect(asked).toEqual([teams[1]])
    expect(retry.attempts).toBe(1)
  })

  it("stays bounded under a steady revoke stream that no team ever confirms", () => {
    let s = seed(0, 0)
    let at = 0
    const perHour = 60
    for (let h = 0; h < 24 * 5; h++) {
      const pending: Record<string, KrlNotice> = { ...s.ssh_revoke_pending }
      for (let k = 0; k < perHour; k++) pending[`i${h}_${k}`] = { user: USER, teams, at: at + k }
      at += 3_600_000
      s = dropStaleKrlNotices({ ...s, ssh_revoke_pending: pending }, at)
      expect(Object.keys(s.ssh_revoke_pending ?? {}).length).toBeLessThanOrEqual(perHour * 25)
    }
  })

  it("install.ssh_revoke_done drops stale notices in the same commit", () => {
    const s = seed(5, 1)
    const r = userDomain.reduce(s, "install.ssh_revoke_done", { install: "unknown", teams }, ctx(system))
    expect(r.ok).toBe(true)
    if (!r.ok) return
    expect(r.changed).not.toBe(false)
    expect(Object.keys(r.state.ssh_revoke_pending ?? {})).toEqual([id("fresh", 0)])
  })

  it("the alarm asks no team about a stale notice and does not wake for one", async () => {
    const asked: Array<string> = []
    const env = { TEAM_DO: { idFromName: (t: string) => t, get: (t: string) => ({ revokeInstallCerts: async (_t: string, _u: string, install: string) => (asked.push(`${t}:${install}`), { ok: true }) }) } } as unknown as Env
    const done: Array<string> = []
    const retry = { at: null, attempts: 0 }
    expect(krlDueAt(seed(3, 0), retry, NOW)).toBeNull()
    expect(krlDueAt(seed(3, 1), retry, NOW)).toBe(NOW)
    await deliverKrlNotices(env, seed(3, 1), retry, NOW, (install) => done.push(install))
    expect(done).toEqual([id("fresh", 0)])
    expect(asked.every((a) => a.endsWith(id("fresh", 0)))).toBe(true)
  })
})
