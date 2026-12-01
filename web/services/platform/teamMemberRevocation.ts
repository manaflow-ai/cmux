import { deleteIdentitySnapshot } from "../auth/identitySnapshot";
import { revokeRouteTokensForTeam, revokeRouteTokensForTeamMember } from "../coderouter/repository";
import { invalidateNativeAuthCacheForUser } from "./auth";

/**
 * What removing someone from a team revokes, in one place.
 *
 * - Their identity snapshot is deleted, so every snapshot-backed check asks
 *   Stack again instead of reusing a team list up to ten minutes old.
 * - This instance's native verification cache drops their entries.
 * - Their CodeRouter CLI sessions for the team end (revoked_at), instead of
 *   living out their 30-day lifetime.
 */
export type TeamRevocationDependencies = {
  readonly deleteIdentitySnapshot: (userId: string) => Promise<void>;
  readonly invalidateAuthCache: (userId: string) => void;
  readonly revokeCoderouterSessions: (input: { readonly teamId: string; readonly userId?: string }) => Promise<void>;
};

const defaultDependencies: TeamRevocationDependencies = {
  deleteIdentitySnapshot: (userId) => deleteIdentitySnapshot(userId, undefined, { throwOnError: true }),
  invalidateAuthCache: invalidateNativeAuthCacheForUser,
  revokeCoderouterSessions: ({ teamId, userId }) =>
    userId === undefined ? revokeRouteTokensForTeam(teamId) : revokeRouteTokensForTeamMember({ teamId, userId }),
};

/** Revoke one member's access to one team. Idempotent; throws when a step failed so the caller can retry. */
export async function revokeTeamMemberAccess(
  input: { readonly teamId: string; readonly userId: string },
  dependencies: TeamRevocationDependencies = defaultDependencies,
): Promise<void> {
  dependencies.invalidateAuthCache(input.userId);
  const [snapshot, sessions] = await Promise.allSettled([
    dependencies.deleteIdentitySnapshot(input.userId),
    dependencies.revokeCoderouterSessions({ teamId: input.teamId, userId: input.userId }),
  ]);
  if (snapshot.status === "rejected") throw snapshot.reason;
  if (sessions.status === "rejected") throw sessions.reason;
}

/** A deleted team: its CodeRouter sessions end. Members' snapshots expire on their own. */
export async function revokeTeamAccess(
  input: { readonly teamId: string },
  dependencies: TeamRevocationDependencies = defaultDependencies,
): Promise<void> {
  await dependencies.revokeCoderouterSessions({ teamId: input.teamId });
}
