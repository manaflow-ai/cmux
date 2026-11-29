/** TeamDO's personal tenant read, step by step: which of its remote reads failed or ran long. */

import type { PersonalTenantStack } from "./team-vm-api-personal-stack.ts"

/** How long one confirmed solo-membership read of a personal VM tenant is reused. */
export const PERSONAL_SOLO_CACHE_MS = 30_000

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

/** Whether Stack lists exactly this one member on the tenant's team; no Stack configured is not solo. */
export async function stackSoloMember(stack: PersonalTenantStack | undefined, tenant: string, stackUser: string): Promise<boolean> {
  if (!stack) return false
  const members = await stack.members(tenant)
  return members.length === 1 && members[0] === stackUser
}
