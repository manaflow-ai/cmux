import { idFactory, STATE_MAX_BYTES, stateFull, utf8Length, type Principal } from "@cmux/ownership"
import { describe, expect, it } from "vitest"
import { pruneSshRevokePending, SSH_REVOKE_PENDING_TTL_MS, userDomain, type UserState } from "../src/domains/user.ts"

/**
 * cmux-platform#2785: the production probe account's head held 6,296 KRL notices in ssh_revoke_pending
 * (1,397,077 bytes of the 1,500,000 limit) whose delivery never confirmed, so every install.register
 * answered owner.state_full and every Cloud probe on that account failed sign-in. A notice past
 * SSH_REVOKE_PENDING_TTL_MS can revoke nothing (every certificate of the install has expired), so a
 * register, a revoke and a confirmed notice drop them in the same commit and a full head heals.
 */

const USER = "user_aaaaaaaaaaaaaaaaaaaa"
const TEAMS = ["team_aaaaaaaaaaaaaaaaaaaa", "team_bbbbbbbbbbbbbbbbbbbb", "team_cccccccccccccccccccc", "team_dddddddddddddddddddd"]
const NOW = 100 * 24 * 60 * 60_000
const session: Principal = { identity: `session:${USER}`, kind: "session", user: USER }
const system: Principal = { identity: "system:user", kind: "system" }
const id = (prefix: string, k: number) => `${prefix}_${String(k).padStart(20, "0")}`

const seed = (pending: number, at: (k: number) => number, extra: Partial<UserState> = {}): UserState => {
  const ssh_revoke_pending: Record<string, unknown> = {}
  for (let k = 0; k < pending; k++) ssh_revoke_pending[id("inst", k)] = { user: USER, teams: TEAMS, at: at(k) }
  return {
    user: { id: USER, stack_user_id: "s", email: "probe@example.com", email_verified: true, display_name: "probe", personal_team: TEAMS[0] },
    installs: {},
    grants: {},
    ssh_revoke_pending,
    ...extra
  } as unknown as UserState
}

const ctx = (principal: Principal, k: number) => ({ principal, now: NOW, tx: `tx${k}`, newId: idFactory(`tx${k}`) })
const register = (s: UserState, k: number) =>
  userDomain.reduce(s, "install.register", { public_jwk: { kty: "EC", crv: "P-256", x: String(k).padStart(43, "n"), y: "z".repeat(43) }, kind: "mac", name: "cmux", device_name: "probe runner", platform: "macos" }, ctx(session, k))

describe("ssh_revoke_pending drops notices that can no longer revoke anything", () => {
  it("a head full of stale KRL notices heals on its next install.register", () => {
    // Day-old notices, as the probe account had: a fresh app copy per run, each eviction leaving one.
    const full = seed(8_000, (k) => NOW - 24 * 60 * 60_000 + k)
    expect(utf8Length(JSON.stringify(full))).toBeGreaterThan(STATE_MAX_BYTES)
    expect(stateFull(JSON.stringify(full), "user:test", "install.register")).toBeDefined()
    const r = register(full, 1)
    expect(r.ok, JSON.stringify(r).slice(0, 300)).toBe(true)
    if (!r.ok) return
    // The engine refuses exactly when stateFull answers (engine.ts, state-guard.ts).
    expect(stateFull(JSON.stringify(r.state), "user:test", "install.register")).toBeUndefined()
    expect(Object.keys(r.state.ssh_revoke_pending ?? {})).toEqual([])
  })

  it("keeps every notice that may still revoke a live certificate", () => {
    const s = seed(4, (k) => [NOW - SSH_REVOKE_PENDING_TTL_MS - 1, NOW - SSH_REVOKE_PENDING_TTL_MS, NOW - 60_000, NOW][k])
    const after = pruneSshRevokePending(s, NOW)
    expect(Object.keys(after.ssh_revoke_pending ?? {})).toEqual([id("inst", 1), id("inst", 2), id("inst", 3)])
    // Nothing stale: the same object comes back (no write).
    expect(pruneSshRevokePending(after, NOW)).toBe(after)
  })

  it("the TTL outlasts the longest certificate a revoked install can hold", () => {
    // MAX_CERT_MS (1 h) + KRL_GRACE_MS (5 min) is the last moment TeamDO's revokeInstallCerts finds a certificate.
    expect(SSH_REVOKE_PENDING_TTL_MS).toBeGreaterThan(65 * 60_000)
  })

  it("a stale notice for a server install still in the head stays (its delivery signs the server out)", () => {
    const old = NOW - 24 * 60 * 60_000
    const server = { id: id("inst", 0), device: "dev", kind: "daemon", name: "s", device_name: "s", platform: "linux", public_jwk: {}, thumbprint: "t", grant: "g", created_at: 0, revoked_at: old }
    const s = seed(2, () => old, { installs: { [id("inst", 0)]: server } as unknown as UserState["installs"] })
    expect(Object.keys(pruneSshRevokePending(s, NOW).ssh_revoke_pending ?? {})).toEqual([id("inst", 0)])
  })

  it("a confirmed notice drops the stale ones in the same commit", () => {
    const s = seed(3_000, (k) => (k === 0 ? NOW : NOW - 24 * 60 * 60_000))
    const r = userDomain.reduce(s, "install.ssh_revoke_done", { install: id("inst", 0), teams: TEAMS }, ctx(system, 2))
    expect(r.ok, JSON.stringify(r).slice(0, 300)).toBe(true)
    if (r.ok) expect(r.state.ssh_revoke_pending).toEqual({})
  })
})
