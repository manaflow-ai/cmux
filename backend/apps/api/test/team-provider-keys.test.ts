import { env } from "cloudflare:workers"
import { runInDurableObject } from "cloudflare:test"
import { afterEach, describe, expect, it, onTestFinished, vi } from "vitest"
import type { Env } from "../src/env.ts"
import { handProviders, withProviderKey } from "../src/hand-providers.ts"
import { fakeProviderPlatform } from "./machine-providers-fake.ts"
import { setTestProviderPlatform } from "../src/machine-providers.ts"
import { pickSandboxProvider } from "../src/hand-sandbox.ts"
import { providerKeyProblem, resolveTeamProviderKey } from "../src/team-provider-keys.ts"
import { deliver, call } from "./team-stack-support.ts"
import { codeOf, op, read, rolesTeam, STACK_MEMBER } from "./team-roles-support.ts"

/**
 * Team sandbox provider keys (bring your own key): owners and admins set, replace, test and remove
 * the team's own E2B, Daytona or Freestyle key; members see only whether one is set; the key never
 * sits in the ledger, events, state or an answer; the team's hand sandboxes use it ahead of the
 * deployment's HAND_*_API_KEY.
 */
const testEnv = env as unknown as Env & { TEAM_DO: DurableObjectNamespace }
const inDO = runInDurableObject as unknown as <T>(stub: unknown, cb: (instance: any, state: DurableObjectState) => Promise<T>) => Promise<T>
const teamStub = (team: string) => testEnv.TEAM_DO.get(testEnv.TEAM_DO.idFromName(team))
const KEY = "e2b_team_own_0123456789_abcd"
const OTHER = "e2b_team_own_9876543210_wxyz"
const DAYTONA = "dtn_team_own_0123456789_dddd"

afterEach(() => vi.restoreAllMocks())

describe("team sandbox provider keys (bring your own key)", { timeout: 60_000 }, () => {
  it("an owner sets, replaces and removes a key; status never returns it; resolve does", async () => {
    const t = await rolesTeam()
    const empty = await read(t.creator.token, "team.provider_key.status", {}, t.team)
    expect(empty.body.value).toMatchObject({ team: t.team, can_manage: true, providers: [{ provider: "e2b", set: false, hint: null }, { provider: "daytona", set: false }, { provider: "freestyle", set: false }] })
    expect(await resolveTeamProviderKey(testEnv, t.team, "e2b")).toBeNull()

    const set = await op(t.creator.token, "team.provider_key.set", { provider: "e2b", secret: KEY }, t.team)
    expect(set.body).toMatchObject({ ok: true, value: { provider: "e2b", set: true, generation: 1, hint: "abcd", updated_by: t.creator.user } })
    expect(JSON.stringify(set.body)).not.toContain(KEY)
    expect(await resolveTeamProviderKey(testEnv, t.team, "e2b")).toBe(KEY)
    expect(await resolveTeamProviderKey(testEnv, t.team, "daytona")).toBeNull()
    expect(await resolveTeamProviderKey(testEnv, t.team, "modal"), "not a provider with team keys").toBeNull()

    expect((await op(t.creator.token, "team.provider_key.set", { provider: "e2b", secret: OTHER }, t.team)).body.value).toMatchObject({ generation: 2, hint: "wxyz" })
    expect(await resolveTeamProviderKey(testEnv, t.team, "e2b")).toBe(OTHER)
    const status = await read(t.creator.token, "team.provider_key.status", {}, t.team)
    expect(JSON.stringify(status.body)).not.toContain(KEY)
    expect(JSON.stringify(status.body)).not.toContain(OTHER)

    expect((await op(t.creator.token, "team.provider_key.remove", { provider: "e2b" }, t.team)).body.value).toEqual({ provider: "e2b", removed: true })
    expect((await op(t.creator.token, "team.provider_key.remove", { provider: "e2b" }, t.team)).body.value).toEqual({ provider: "e2b", removed: false })
    expect(await resolveTeamProviderKey(testEnv, t.team, "e2b")).toBeNull()
    expect((await op(t.creator.token, "team.provider_key.set", { provider: "e2b", secret: KEY }, t.team)).body.value).toMatchObject({ generation: 4 })

    await inDO(teamStub(t.team), async (_instance, state) => {
      const everything = JSON.stringify(["own_events", "own_ledger", "own_state", "own_outbox"].map((table) => state.storage.sql.exec(`SELECT * FROM ${table}`).toArray()))
      expect(everything).not.toContain(KEY)
      expect(everything).not.toContain(OTHER)
      expect(everything).toContain("team.provider_key.audit")
      const sealed = state.storage.sql.exec("SELECT sealed FROM team_provider_keys").toArray()
      expect(sealed.length).toBe(1)
      expect(String(sealed[0]?.sealed)).not.toContain(KEY)
    })
  })

  it("a member sees status without the hint and may not change or test a key; the wire path is refused", async () => {
    const t = await rolesTeam()
    const member = await t.join("Member", STACK_MEMBER)
    expect((await op(t.creator.token, "team.provider_key.set", { provider: "daytona", secret: DAYTONA }, t.team)).body.ok).toBe(true)
    const status = await read(member.token, "team.provider_key.status", {}, t.team)
    expect(status.body.value).toMatchObject({ can_manage: false, providers: [{ provider: "e2b", set: false }, { provider: "daytona", set: true, hint: null }, { provider: "freestyle", set: false }] })
    expect(codeOf(await op(member.token, "team.provider_key.set", { provider: "daytona", secret: OTHER }, t.team))).toBe("auth.forbidden")
    expect(codeOf(await op(member.token, "team.provider_key.remove", { provider: "daytona" }, t.team))).toBe("auth.forbidden")
    expect(codeOf(await op(member.token, "team.provider_key.test", { provider: "daytona" }, t.team))).toBe("auth.forbidden")
    await inDO(teamStub(t.team), async (instance) => {
      const frames = instance.submitSystem("team.provider_key.set", { provider: "daytona", secret: OTHER }, "wire").frames
      expect(frames.find((f: { t: string }) => f.t === "reject")).toBeTruthy()
    })
  })

  it("a removed member, a guest and a non-member do not get the team's key for a sandbox", async () => {
    const t = await rolesTeam()
    const member = await t.join("Member", STACK_MEMBER)
    const guest = await t.join("Guest", [...STACK_MEMBER, "cmux:guest"])
    const outsider = await rolesTeam()
    expect((await op(t.creator.token, "team.provider_key.set", { provider: "e2b", secret: KEY }, t.team)).body.ok).toBe(true)
    expect(codeOf(await call(outsider.creator.token, "/v1/read", { op: "team.provider_key.status", params: {} }, t.team))).toBe("team.not_member")
    expect(await resolveTeamProviderKey(testEnv, t.team, "e2b", { user: member.user })).toBe(KEY)
    expect(await resolveTeamProviderKey(testEnv, t.team, "e2b", { user: guest.user })).toBeNull()
    expect(await resolveTeamProviderKey(testEnv, t.team, "e2b", { user: outsider.creator.user })).toBeNull()
    t.w.members.delete(`${t.stackTeam}:${member.stackUser}`)
    expect((await deliver("team_membership.deleted", { team_id: t.stackTeam, user_id: member.stackUser })).status).toBe(200)
    expect(await resolveTeamProviderKey(testEnv, t.team, "e2b", { user: member.user })).toBeNull()
  })

  it("a team's sandbox runs on the team's key ahead of the deployment's, and falls back without one", async () => {
    const t = await rolesTeam()
    const { platform } = fakeProviderPlatform()
    const base = { ...testEnv, PLATFORM: platform, HAND_E2B_API_KEY: "deployment-e2b-key", HAND_DAYTONA_API_KEY: "deployment-daytona-key" } as Env
    const caller = { kind: "owner", user: t.creator.user } as never

    const none = await pickSandboxProvider(base, caller, "e2b", t.team)
    expect(none).toMatchObject({ provider: { id: "e2b" }, keyTeam: null })
    expect(none!.env.HAND_E2B_API_KEY).toBe("deployment-e2b-key")

    expect((await op(t.creator.token, "team.provider_key.set", { provider: "e2b", secret: KEY }, t.team)).body.ok).toBe(true)
    const own = await pickSandboxProvider(base, caller, "e2b", t.team)
    expect(own).toMatchObject({ provider: { id: "e2b" }, keyTeam: t.team })
    expect(own!.env.HAND_E2B_API_KEY).toBe(KEY)
    // The other provider still uses the deployment's key.
    expect((await pickSandboxProvider(base, caller, "daytona", t.team))!.env.HAND_DAYTONA_API_KEY).toBe("deployment-daytona-key")
    // No provider named: the one the team has a key for goes first, even on a deployment with no key of its own.
    const bare = { ...testEnv, PLATFORM: platform, HAND_E2B_API_KEY: undefined, HAND_DAYTONA_API_KEY: undefined, HAND_FREESTYLE_API_KEY: undefined } as unknown as Env
    expect(await pickSandboxProvider(bare, caller, undefined, t.team)).toMatchObject({ provider: { id: "e2b" }, keyTeam: t.team })
    // No team: the deployment's key.
    expect((await pickSandboxProvider(base, caller, "e2b", undefined))!.env.HAND_E2B_API_KEY).toBe("deployment-e2b-key")
  })

  it("a deployment with only a provider key's neutral name (catalog aliases) is ready and sends it", async () => {
    const t = await rolesTeam()
    const { platform, calls } = fakeProviderPlatform()
    const neutral = { ...testEnv, PLATFORM: platform, HAND_FREESTYLE_API_KEY: undefined, HAND_VM_API_KEY: "deployment-neutral-key", HAND_SANDBOX_SNAPSHOT: "snap" } as unknown as Env
    setTestProviderPlatform(platform)
    onTestFinished(() => setTestProviderPlatform(null))
    const picked = await pickSandboxProvider(neutral, { kind: "owner", user: t.creator.user } as never, "freestyle", undefined)
    expect(picked?.provider.ready(picked.env)).toBe(true)
    await picked!.provider.pause(picked!.env, "vm-1")
    expect(calls.at(-1)?.env).toMatchObject({ HAND_VM_API_KEY: "deployment-neutral-key" })
    expect(calls.at(-1)?.env).not.toHaveProperty("HAND_FREESTYLE_API_KEY")
  })

  it("test makes one read with the team's key and never echoes it", async () => {
    const t = await rolesTeam()
    expect((await op(t.creator.token, "team.provider_key.test", { provider: "e2b" }, t.team)).body.value).toMatchObject({ ok: false, status: null, message: "no key is set for this provider" })
    expect((await op(t.creator.token, "team.provider_key.set", { provider: "e2b", secret: KEY }, t.team)).body.ok).toBe(true)
    const keys: Array<string | undefined> = []
    const fake = fakeProviderPlatform((c) => {
      if (c.kind !== "hand" || c.method !== "probe" || c.provider !== "e2b") return { ok: false, error: { code: "unexpected", message: "unexpected", final: true } }
      keys.push(c.env.HAND_E2B_API_KEY)
      return { ok: true, value: keys.length === 1 ? { ok: true, status: 200 } : { ok: false, status: 401 } }
    })
    setTestProviderPlatform(fake.platform)
    onTestFinished(() => setTestProviderPlatform(null))
    const ok = await op(t.creator.token, "team.provider_key.test", { provider: "e2b" }, t.team)
    expect(ok.body.value).toEqual({ provider: "e2b", ok: true, status: 200, message: "the provider accepted the key" })
    const refused = await op(t.creator.token, "team.provider_key.test", { provider: "e2b" }, t.team)
    expect(refused.body.value).toMatchObject({ ok: false, status: 401, message: "the provider refused the key" })
    expect(keys).toEqual([KEY, KEY])
    expect(JSON.stringify([ok.body, refused.body])).not.toContain(KEY)
  })

  it("bad keys are refused before sealing; withProviderKey swaps only that provider's var", async () => {
    const t = await rolesTeam()
    expect(codeOf(await op(t.creator.token, "team.provider_key.set", { provider: "e2b", secret: "has a space in it" }, t.team))).toBe("validation.invalid")
    expect(codeOf(await op(t.creator.token, "team.provider_key.set", { provider: "modal", secret: KEY }, t.team))).toBe("validation.invalid")
    expect(codeOf(await op(t.creator.token, "team.provider_key.set", { provider: "e2b", secret: "short" }, t.team))).toBe("validation.invalid")
    expect(providerKeyProblem(KEY)).toBeUndefined()
    const e = { HAND_E2B_API_KEY: "a", HAND_DAYTONA_API_KEY: "b", PLATFORM: fakeProviderPlatform().platform } as unknown as Env
    const all = await handProviders(e)
    expect(withProviderKey(e, all.daytona, "c")).toMatchObject({ HAND_E2B_API_KEY: "a", HAND_DAYTONA_API_KEY: "c" })
    expect(withProviderKey(e, all.unknown, "c")).toBe(e)
  })
})
