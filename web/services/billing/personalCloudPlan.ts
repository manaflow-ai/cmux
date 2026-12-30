import { Effect } from "effect";

import { hasActiveTeamSubscriptionForTeam } from "./pro";

/** Short, because the team list waits on it. */
const LOOKUP_BUDGET = "1 second";

/**
 * Whether the team behind a personal Cloud account has a running plan, so it has to stay in sight: its Billing page is
 * the way to that plan. An answer that failed or came late reads as yes, so a plan never disappears from its owner.
 */
export async function personalCloudHasPlan(teamId: string): Promise<boolean> {
  const result = await Effect.runPromise(Effect.tryPromise(() => hasActiveTeamSubscriptionForTeam(teamId))
    .pipe(Effect.timeout(LOOKUP_BUDGET), Effect.either));
  return result._tag === "Left" || result.right;
}
