import { idFactory, STATE_MAX_BYTES, stateFull, utf8Length, type Principal } from "@cmux/ownership"
import { describe, expect, it } from "vitest"
import { expireRevokePending, SSH_REVOKE_PENDING_TTL_MS, userDomain, type UserState } from "../src/domains/user.ts"

/**
 * A KRL notice in ssh_revoke_pending used to leave only when every team it named confirmed, so a team
 * that kept refusing held its notices for good: a journey account's head reached 6304 of them (1.4 MB)
 * and every install.register answered owner.state_full. A notice now expires after
 * SSH_REVOKE_PENDING_TTL_MS (every certificate it could revoke has expired by then), and a register on
 * a full head heals it in that commit.
 */

const USER = "user_aaaaaaaaaaaaaaaaaaaa"
const TEAM = "team_aaaaaaaaaaaaaaaaaaaa"
const NOW = 100_000_000
const session: Principal = { identity: `session:${USER}`, kind: "session", user: USER }
const id = (prefix: string, k: number) => `${prefix}_${String(k).padStart(20, "0")}`
const teams = Array.from({ length: 8 }, (_, t) => id("team", t))

const seed = (stale: number, fresh: number): UserState => {
  const pending: Record<string, { user: string; teams: ReadonlyArray<string>; at: number }> = {}
  for (let k = 0; k < stale; k++) pending[id("inst", k)] = { user: USER, teams, at: NOW - SSH_REVOKE_PENDING_TTL_MS - k }
  for (let k = 0; k < fresh; k++) pending[id("fresh", k)] = { user: USER, teams, at: NOW - k }
  return {
    user: { id: USER, stack_user_id: "s", email: "probe@example.com", email_verified: true, display_name: "probe", personal_team: TEAM },
    installs: {},
    grants: {},
    ssh_revoke_pending: pending
  } as unknown as UserState
}

describe("ssh_revoke_pending notices expire", () => {
  it("drops only notices past the TTL", () => {
    const s = expireRevokePending(seed(5, 3), NOW)
    expect(Object.keys(s.ssh_revoke_pending ?? {}).sort()).toEqual([id("fresh", 0), id("fresh", 1), id("fresh", 2)])
  })

  it("returns the same head when nothing expired", () => {
    const s = seed(0, 3)
    expect(expireRevokePending(s, NOW)).toBe(s)
  })

  it("a head already past the size limit heals on its next install.register", () => {
    const full = seed(6_500, 2)
    expect(utf8Length(JSON.stringify(full))).toBeGreaterThan(STATE_MAX_BYTES)
    const r = userDomain.reduce(full, "install.register", { public_jwk: { kty: "EC", crv: "P-256", x: "n".repeat(43), y: "z".repeat(43) }, kind: "cli", name: "cmux probe", device_name: "probe runner", platform: "linux" }, { principal: session, now: NOW, tx: "tx1", newId: idFactory("tx1") })
    expect(r.ok, JSON.stringify(r).slice(0, 300)).toBe(true)
    if (!r.ok) return
    expect(Object.keys(r.state.ssh_revoke_pending ?? {})).toHaveLength(2)
    expect(stateFull(JSON.stringify(r.state), `user:${USER}`, "install.register")).toBeUndefined()
  })
})
