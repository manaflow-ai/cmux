// TeamDO.vmApiTenant's personal-tenant reads: the step timer and the solo-membership check (split from team-do.ts).
import type { PersonalTenantStack } from "./team-vm-api-personal-stack.ts"

/**
 * A personal tenant read's inner step slower than this is logged by name. cmux-platform gives the whole read 10 s
 * (OwnerRpc.ts TEAM_TENANT_READ_TIMEOUT_MS) and answers "TeamDO's tenant read did not answer" past it, which never
 * said which of the three remote reads (UserDO, the Stack mirror, Stack's member list) failed or ran long (staging
 * cmuxterm-hq#40294, 2026-11-29 06:32Z).
 */
const PERSONAL_TENANT_STEP_SLOW_MS = 2_000

/** One inner step of a personal tenant read: a throw or a slow answer is logged with its step and time, then kept. */
export async function personalTenantStep<T>(team: string, step: "stackUser" | "mirrorState" | "stackMembers", read: () => Promise<T>): Promise<T> {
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

/** How long one confirmed solo-membership read of a personal VM tenant is reused. */
const PERSONAL_SOLO_CACHE_MS = 30_000

/**
 * Whether `stackUser` is the only member of the tenant's Stack team. Re-read (briefly cached), not trusted from
 * provisioning: anyone added to the tenant's Stack team could otherwise reach the owner's personal VMs.
 */
export class PersonalTenantSolo {
  constructor(private readonly stackOf: () => PersonalTenantStack | undefined) {}
  checked: { readonly key: string; readonly at: number } | undefined
  /** The member-list read in flight, by key: a burst of creates shares one Stack call, and never a past answer. */
  private reading: { readonly key: string; readonly answer: Promise<boolean> } | undefined

  async check(tenant: string, stackUser: string): Promise<boolean> {
    const key = `${tenant}\n${stackUser}`, now = Date.now()
    if (this.checked?.key === key && now - this.checked.at < PERSONAL_SOLO_CACHE_MS) return true
    this.checked = undefined
    if (this.reading?.key === key) return this.reading.answer
    const answer = this.read(key, tenant, stackUser, now)
    this.reading = { key, answer }
    try { return await answer } finally { if (this.reading?.answer === answer) this.reading = undefined }
  }

  private async read(key: string, tenant: string, stackUser: string, now: number): Promise<boolean> {
    const stack = this.stackOf()
    if (!stack) return false
    const members = await stack.members(tenant)
    if (members.length !== 1 || members[0] !== stackUser) return false
    this.checked = { key, at: now }
    return true
  }
}
