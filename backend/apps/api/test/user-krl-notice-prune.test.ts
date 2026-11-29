import { idFactory, STATE_MAX_BYTES, stateFull, utf8Length, type Principal } from "@cmux/ownership"
import { describe, expect, it } from "vitest"
import { KRL_NOTICE_MAX_MS, pruneExpiredKrlNotices, userDomain, type UserState } from "../src/domains/user.ts"
import { deliverKrlNotices, KRL_BATCH } from "../src/user-krl.ts"

/**
 * 2026-11-29: the production Cloud journey's probe account answered every install.register with
 * owner.state_full: "ssh_revoke_pending 1399417/6306" of a 1500000-byte limit. Each run evicts a stale
 * install and leaves a KRL notice, and the alarm never drained them. A notice past the 1 h certificate
 * life and TeamDO's 24 h record has nothing left to revoke, so register drops those in its own commit.
 */

const USER = "user_aaaaaaaaaaaaaaaaaaaa"
const id = (prefix: string, k: number) => `${prefix}_${String(k).padStart(20, "0")}`
const teams = Array.from({ length: 4 }, (_, k) => id("team", k))
const NOW = 10 * KRL_NOTICE_MAX_MS
const session: Principal = { identity: `session:${USER}`, kind: "session", user: USER }

const head = (notices: number, at: (k: number) => number, extra: Partial<UserState> = {}): UserState => {
  const ssh_revoke_pending: Record<string, { user: string; teams: Array<string>; at: number }> = {}
  for (let k = 0; k < notices; k++) ssh_revoke_pending[id("inst", k)] = { user: USER, teams, at: at(k) }
  return {
    user: { id: USER, stack_user_id: "s", email: "probe@example.com", email_verified: true, display_name: "probe", personal_team: teams[0] },
    installs: {},
    grants: {},
    ssh_revoke_pending,
    ...extra
  } as unknown as UserState
}

describe("KRL notices past their life leave the user head", () => {
  it("a head full of old notices heals on its next install.register", () => {
    const full = head(6_306, () => NOW - KRL_NOTICE_MAX_MS - 1)
    expect(utf8Length(JSON.stringify(full))).toBeGreaterThan(STATE_MAX_BYTES)
    const r = userDomain.reduce(full, "install.register", { public_jwk: { kty: "EC", crv: "P-256", x: "n".repeat(43), y: "z".repeat(43) }, kind: "mac", name: "cmux", device_name: "probe runner", platform: "macos" }, { principal: session, now: NOW, tx: "tx1", newId: idFactory("tx1") })
    expect(r.ok, JSON.stringify(r).slice(0, 300)).toBe(true)
    if (!r.ok) return
    expect(stateFull(JSON.stringify(r.state), "user:test", "install.register")).toBeUndefined()
    expect(Object.keys(r.state.ssh_revoke_pending ?? {})).toHaveLength(0)
  })

  it("a notice younger than its life stays, as does a paired server's", () => {
    const s = head(3, (k) => (k === 0 ? NOW - 1_000 : NOW - KRL_NOTICE_MAX_MS - 1), {
      installs: { [id("inst", 2)]: { id: id("inst", 2), kind: "daemon", revoked_at: 1 } }
    } as unknown as Partial<UserState>)
    const after = pruneExpiredKrlNotices(s, NOW)
    expect(Object.keys(after.ssh_revoke_pending ?? {}).sort()).toEqual([id("inst", 0), id("inst", 2)])
    const fresh = head(2, () => NOW)
    expect(pruneExpiredKrlNotices(fresh, NOW)).toBe(fresh)
  })

  it("one wake delivers a bounded batch, oldest first", async () => {
    const s = head(KRL_BATCH * 3, (k) => NOW - k)
    const asked: Array<string> = []
    const env = { TEAM_DO: { idFromName: (t: string) => t, get: () => ({ revokeInstallCerts: async (_t: string, _u: string, install: string) => (asked.push(install), { ok: true }) }) } }
    const done: Array<string> = []
    await deliverKrlNotices(env as never, s, { at: null, attempts: 0 }, NOW, (install) => done.push(install))
    expect(done).toHaveLength(KRL_BATCH)
    expect(done[0]).toBe(id("inst", KRL_BATCH * 3 - 1))
    expect(new Set(asked).size).toBe(KRL_BATCH)
  })
})
