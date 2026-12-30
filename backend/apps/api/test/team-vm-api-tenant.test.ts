import { expect, it, vi } from "vitest"
import { vmApiTenantOf } from "../src/team-vm-api-tenant.ts"
import { teamDomain } from "../src/domains/team.ts"
import { personalTeamIdFor, stackTeamIdFor } from "../src/domains/user.ts"
import { call, deliver, mirroredTeam, PROJECT, teamState, teamStub } from "./team-stack-support.ts"
import { inDO } from "./team-ssh-support.ts"
import type { PersonalTenantMarker } from "../src/team-vm-api-personal-store.ts"

interface TenantReader {
  vmApiTenant(entity: string, purpose: "operate" | "cleanup"): Promise<{ team: string; tenant: string; project: string } | null>
}
const reader = (team: string) => teamStub(team) as unknown as TenantReader

it("resolves a mirrored Stack team through its owner, without exposing member data", async () => {
  const t = await mirroredTeam("VM API tenant")
  const before = await teamState(t.team)
  const revision = await inDO(teamStub(t.team), async (instance) => instance.boundEngine.currentSeq)
  expect(await reader(t.team).vmApiTenant(t.team, "operate")).toEqual({ team: t.team, tenant: t.stackTeam, project: PROJECT })
  expect(await teamState(t.team)).toEqual(before)
  expect(await inDO(teamStub(t.team), async (instance) => instance.boundEngine.currentSeq)).toBe(revision)
})

it("does not guess a Stack tenant for a synthetic personal team", async () => {
  const t = await mirroredTeam("Personal guard")
  const personal = personalTeamIdFor(t.user)
  expect((await teamState(personal)).team).toMatchObject({ kind: "personal" })
  expect(await reader(personal).vmApiTenant(personal, "operate")).toBeNull()
  expect(await reader(personal).vmApiTenant(personal, "cleanup")).toBeNull()
})

it("does not create an unknown team or retarget another team's owner", async () => {
  const t = await mirroredTeam("Bound team")
  const unknown = `team_${crypto.randomUUID().replace(/-/g, "").slice(0, 20)}`
  expect(await reader(unknown).vmApiTenant(unknown, "operate")).toBeNull()
  expect((await teamState(unknown)).team).toBeNull()
  expect(await inDO(teamStub(unknown), async (_instance, state) => state.storage.sql.exec("SELECT name FROM sqlite_master WHERE type = 'table' AND (name LIKE 'own_%' OR name = 'do_entity')").toArray())).toEqual([])
  expect(await reader(t.team).vmApiTenant(unknown, "operate")).toBeNull()
  expect(await reader(t.team).vmApiTenant(t.team, "operate")).toEqual({ team: t.team, tenant: t.stackTeam, project: PROJECT })
})

it("denies deleted teams new operations but retains their exact tenant for cleanup", async () => {
  const t = await mirroredTeam("Deleted guard")
  t.w.teams.delete(t.stackTeam)
  expect((await deliver("team.deleted", { id: t.stackTeam })).status).toBe(200)
  expect((await teamState(t.team)).team).toHaveProperty("deleted_at")
  expect(await reader(t.team).vmApiTenant(t.team, "operate")).toBeNull()
  expect(await reader(t.team).vmApiTenant(t.team, "cleanup")).toEqual({ team: t.team, tenant: t.stackTeam, project: PROJECT })
})

it("refuses a stored Stack ID that does not derive this owner in the configured project", async () => {
  const t = await mirroredTeam("Mismatched guard")
  await inDO(teamStub(t.team), async (instance) => {
    instance.submitSystem("team.stack_mirror", { team: t.team, stack_team: crypto.randomUUID(), display_name: "Mismatch" }, crypto.randomUUID())
  })
  expect(await reader(t.team).vmApiTenant(t.team, "operate")).toBeNull()
  expect(await reader(t.team).vmApiTenant(t.team, "cleanup")).toBeNull()
})

it("keeps the Stack tenant out of the public team membership view", async () => {
  const t = await mirroredTeam("Public guard")
  const response = await call(t.token, "/v1/read", { op: "team.directory", params: {} }, t.team)
  expect(response.status).toBe(200)
  expect(response.body).toMatchObject({ value: { team: t.team } })
  expect(JSON.stringify(response.body)).not.toContain(t.stackTeam)
})

it("refuses an unknown RPC purpose rather than treating it as cleanup", async () => {
  const t = await mirroredTeam("Purpose guard")
  const malformed = teamStub(t.team) as unknown as { vmApiTenant(entity: string, purpose: string): Promise<unknown> }
  expect(await malformed.vmApiTenant(t.team, "execute-as-cleanup")).toBeNull()
})

it("does not route a valid mirror through a different configured Stack project", () => {
  const tenant = crypto.randomUUID()
  const entity = stackTeamIdFor(PROJECT, tenant)
  const state = { ...teamDomain.initial(), team: { id: entity, kind: "stack" as const, display_name: "Fixture", stack_team: tenant } }
  expect(vmApiTenantOf(state, entity, PROJECT, "operate")).toEqual({ team: entity, tenant, project: PROJECT })
  // Even cleanup cannot use a mapping whose project does not derive its owner.
  expect(vmApiTenantOf(state, entity, "different-project", "cleanup")).toBeNull()
})

it("answers a personal tenant read whose Stack member list failed with a throw (retry), never null (no tenant)", async () => {
  // cmux-platform takes null as final: staging's idle-pause probe got "no Cloud provider is configured on this
  // deployment" (2026-11-28 17:49Z) and "the creation or owner route is no longer active" (20:48Z) from one blip.
  const t = await mirroredTeam("Personal transient")
  const personal = personalTeamIdFor(t.user), tenant = crypto.randomUUID()
  await inDO(teamStub(personal), async (owner) => {
    let found: Array<{ id: string; marker: PersonalTenantMarker }> = []
    let fail = false
    owner.personalStack = {
      find: async () => found,
      members: async () => { if (fail) throw new Error("Stack answered 503"); return [t.stackUser] },
      create: async (marker: PersonalTenantMarker) => { const receipt = { id: tenant, marker }; found = [receipt]; return receipt },
    }
    expect(await owner.ensureVmApiTenant(personal)).toMatchObject({ status: "ready", target: { team: personal, tenant } })
    const solo = (owner as unknown as { personalSolo: { checked: unknown } }).personalSolo
    fail = true
    solo.checked = undefined
    await expect(owner.vmApiTenant(personal, "operate")).rejects.toThrow("Stack answered 503")
    expect(await owner.vmApiTenant(personal, "cleanup")).toMatchObject({ team: personal, tenant })
    fail = false
    expect(await owner.vmApiTenant(personal, "operate")).toMatchObject({ team: personal, tenant })
    // A definite answer stays null: someone else joined the tenant's Stack team.
    owner.personalStack = { ...owner.personalStack!, members: async () => [t.stackUser, crypto.randomUUID()] }
    solo.checked = undefined
    expect(await owner.vmApiTenant(personal, "operate")).toBeNull()
  })
})

it("shares one Stack member-list read among concurrent personal tenant reads, and logs the step that failed", async () => {
  // Staging cmuxterm-hq#40294 (2026-11-29 06:32Z): "TeamDO's tenant read did not answer" named no inner read.
  const t = await mirroredTeam("Personal burst")
  const personal = personalTeamIdFor(t.user), tenant = crypto.randomUUID()
  await inDO(teamStub(personal), async (owner) => {
    let found: Array<{ id: string; marker: PersonalTenantMarker }> = []
    let reads = 0, fail = false
    let gate: Promise<void> | undefined
    let release: () => void = () => undefined
    const hold = () => { gate = new Promise<void>((done) => { release = () => { gate = undefined; done() } }) }
    owner.personalStack = {
      find: async () => found,
      members: async () => { reads += 1; if (gate) await gate; if (fail) throw new Error("Stack answered 503"); return [t.stackUser] },
      create: async (marker: PersonalTenantMarker) => { const receipt = { id: tenant, marker }; found = [receipt]; return receipt },
    }
    const solo = (owner as unknown as { personalSolo: { checked: unknown } }).personalSolo
    expect(await owner.ensureVmApiTenant(personal)).toMatchObject({ status: "ready" })
    solo.checked = undefined
    reads = 0
    hold()
    const burst = [owner.vmApiTenant(personal, "operate"), owner.vmApiTenant(personal, "operate"), owner.vmApiTenant(personal, "operate")]
    await vi.waitFor(() => expect(reads).toBe(1))
    release()
    for (const answer of await Promise.all(burst)) expect(answer).toMatchObject({ team: personal, tenant })
    expect(reads).toBe(1)
    solo.checked = undefined
    reads = 0
    fail = true
    hold()
    const logged = vi.spyOn(console, "error").mockImplementation(() => undefined)
    try {
      const failing = owner.vmApiTenant(personal, "operate")
      await vi.waitFor(() => expect(reads).toBe(1))
      release()
      await expect(failing).rejects.toThrow("Stack answered 503")
      const line = logged.mock.calls.map((args) => String(args[0])).find((text) => text.includes("personal tenant read step failed"))
      expect(JSON.parse(line ?? "{}")).toMatchObject({ team: personal, step: "stackMembers", error: "Error" })
    } finally {
      logged.mockRestore()
    }
  })
})

it("refuses a personal tenant whose owner left its Stack team, with the owner's records all in order", async () => {
  const t = await mirroredTeam("Personal left")
  const personal = personalTeamIdFor(t.user), tenant = crypto.randomUUID(), canonical = stackTeamIdFor(PROJECT, tenant)
  await inDO(teamStub(personal), async (owner) => {
    let found: Array<{ id: string; marker: PersonalTenantMarker }> = []
    let members = [t.stackUser]
    owner.personalStack = {
      find: async () => found,
      members: async () => members,
      create: async (marker: PersonalTenantMarker) => { const receipt = { id: tenant, marker }; found = [receipt]; return receipt },
    }
    expect(await owner.ensureVmApiTenant(personal)).toMatchObject({ status: "ready", target: { tenant } })
    members = [] // what leaving does
    ;(owner as unknown as { personalSolo: { checked: unknown } }).personalSolo.checked = undefined
    // What cmux-platform reads (VmApiTenant.ts): the read and the ensure refuse, each like a team that never had one.
    expect(await owner.vmApiTenant(personal, "operate")).toBeNull()
    expect(await owner.ensureVmApiTenant(personal)).toEqual({ status: "unavailable" })
    expect(await owner.membership(personal, t.user)).toMatchObject({ kind: "personal", role: "owner" })
    // Only the cleanup read still knows the tenant.
    expect(await owner.vmApiTenant(personal, "cleanup")).toMatchObject({ team: personal, tenant })
  })
  expect(await (teamStub(canonical) as unknown as { vmApiTenantState(entity: string): Promise<string> }).vmApiTenantState(canonical)).toBe("unknown")
})

it("says in one line why a personal tenant that was ready is refused, and says it once", async () => {
  const t = await mirroredTeam("Personal refused")
  const personal = personalTeamIdFor(t.user), tenant = crypto.randomUUID()
  await inDO(teamStub(personal), async (owner) => {
    let found: Array<{ id: string; marker: PersonalTenantMarker }> = []
    let members = [t.stackUser]
    owner.personalStack = {
      find: async () => found,
      members: async () => members,
      create: async (marker: PersonalTenantMarker) => { const receipt = { id: tenant, marker }; found = [receipt]; return receipt },
    }
    const solo = (owner as unknown as { personalSolo: { checked: unknown } }).personalSolo
    const logged = vi.spyOn(console, "warn").mockImplementation(() => undefined)
    const said = () => logged.mock.calls.map((args) => String(args[0])).filter((text) => text.includes("personal vm api tenant not ready")).map((text) => JSON.parse(text) as unknown)
    const line = (reason: string) => ({ msg: "personal vm api tenant not ready", team: personal, status: "unavailable", reason, had: true })
    try {
      expect(await owner.ensureVmApiTenant(personal)).toMatchObject({ status: "ready" })
      expect(said()).toEqual([])
      // The person left the team behind their account: refused as before, now with a line, on the read and on the ensure.
      members = []
      solo.checked = undefined
      expect(await owner.vmApiTenant(personal, "operate")).toBeNull()
      expect(await owner.ensureVmApiTenant(personal)).toEqual({ status: "unavailable" })
      expect(said()).toEqual([line("Stack team has 0 members, not only the owner")])
      members = [t.stackUser, crypto.randomUUID()]
      expect(await owner.vmApiTenant(personal, "operate")).toBeNull()
      expect(said()).toHaveLength(2)
      expect(said()[1]).toEqual(line("Stack team has 2 members, not only the owner"))
      expect(JSON.stringify(said())).not.toContain(tenant)
      expect(JSON.stringify(said())).not.toContain(t.stackUser)
      // Cleanup still gets the tenant, and says nothing.
      expect(await owner.vmApiTenant(personal, "cleanup")).toMatchObject({ team: personal, tenant })
      expect(said()).toHaveLength(2)
      members = [t.stackUser]
      expect(await owner.vmApiTenant(personal, "operate")).toMatchObject({ team: personal, tenant })
    } finally {
      logged.mockRestore()
    }
  })
})
