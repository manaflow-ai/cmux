import type { PersonalTenantStack } from "./team-vm-api-personal-stack.ts"

/** How long one confirmed solo-membership read of a personal VM tenant is reused. */
const PERSONAL_SOLO_CACHE_MS = 30_000
/**
 * A personal tenant read's inner step slower than this is logged by name. cmux-platform gives the whole read 10 s
 * (OwnerRpc.ts TEAM_TENANT_READ_TIMEOUT_MS) and answers "TeamDO's tenant read did not answer" past it, which never
 * said which of the three remote reads (UserDO, the Stack mirror, Stack's member list) failed or ran long (staging
 * cmuxterm-hq#40294, 2026-11-29 06:32Z).
 */
const PERSONAL_TENANT_STEP_SLOW_MS = 2_000

export type PersonalTenantStep = "stackUser" | "mirrorState" | "stackMembers"

/** One inner step of a personal tenant read: a throw or a slow answer is logged with its step and time, then kept. */
export const personalTenantStep = async <T>(team: string, step: PersonalTenantStep, read: () => Promise<T>): Promise<T> => {
  const startedAt = Date.now()
  try {
    const answer = await read()
    const ms = Date.now() - startedAt
    if (ms >= PERSONAL_TENANT_STEP_SLOW_MS) console.warn(JSON.stringify({ msg: "personal tenant read step slow", team, step, ms }))
    return answer
  } catch (e) {
    console.error(JSON.stringify({ msg: "personal tenant read step failed", team, step, ms: Date.now() - startedAt, error: e instanceof Error ? e.name : "unknown" }))
    throw e
  }
}

/** How often one object says the same refusal again: a caller may ask every few seconds. */
const REFUSED_AGAIN_MS = 600_000

/**
 * Says why a personal team that already has its tenant gets no answer now, on the line `ensurePersonalTenant` writes
 * for one that has none yet. These refusals were silent. The sentences are fixed (cmux-platform-prod-logs.py
 * CAUSE_WORDS), with no id but the team's.
 */
export class PersonalTenantRefusals {
  private readonly said = new Map<string, number>()

  say(team: string, reason: string, now = Date.now()): void {
    const last = this.said.get(reason)
    if (last !== undefined && now - last < REFUSED_AGAIN_MS) return
    this.said.set(reason, now)
    console.warn(JSON.stringify({ msg: "personal vm api tenant not ready", team, status: "unavailable", reason, had: true }))
  }
}

export type SoloAnswer = { readonly solo: true } | { readonly solo: false; readonly why: string }

/**
 * Whether a personal tenant's Stack team still has the owner as its only member. Solo membership is re-read (briefly
 * cached), not trusted from provisioning: anyone added to the tenant's Stack team could otherwise reach the owner's
 * personal VMs through the VM API. A burst of creates shares the one member-list read in flight, never a past answer.
 */
export class PersonalTenantSolo {
  constructor(private readonly stackOf: () => PersonalTenantStack | undefined) {}
  checked: { readonly key: string; readonly at: number } | undefined
  private reading: { readonly key: string; readonly answer: Promise<SoloAnswer> } | undefined

  async solo(tenant: string, stackUser: string): Promise<SoloAnswer> {
    const key = `${tenant}\n${stackUser}`, now = Date.now()
    if (this.checked?.key === key && now - this.checked.at < PERSONAL_SOLO_CACHE_MS) return { solo: true }
    this.checked = undefined
    if (this.reading?.key === key) return this.reading.answer
    const answer = this.read(key, tenant, stackUser, now)
    this.reading = { key, answer }
    try { return await answer } finally { if (this.reading?.answer === answer) this.reading = undefined }
  }

  private async read(key: string, tenant: string, stackUser: string, now: number): Promise<SoloAnswer> {
    const stack = this.stackOf()
    if (!stack) return { solo: false, why: "no Stack server key" }
    const members = await stack.members(tenant)
    if (members.length !== 1 || members[0] !== stackUser) return { solo: false, why: `Stack team has ${members.length} members, not only the owner` }
    this.checked = { key, at: now }
    return { solo: true }
  }
}
