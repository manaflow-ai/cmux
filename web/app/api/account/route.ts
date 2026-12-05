import { and, asc, eq, inArray, isNotNull, isNull, lt, not, or, sql } from "drizzle-orm";
import { deleteStackSessionRevocationsForUser } from "../../../services/vms/stackSessionRevocationStore";
import * as Effect from "effect/Effect";

import { getStackServerApp, isStackConfigured } from "../../lib/stack";
import { cloudDb } from "../../../db/client";
import {
  accountDeletionTombstones,
  accountMutationLeases,
  billingEmailClaims,
  cloudVmBaseEvents,
  cloudVmBaseGenerations,
  cloudVmBases,
  cloudRuntimes,
  cloudVmBillingGrants,
  cloudVmLeases,
  cloudVmNotificationDeliveries,
  cloudVmNotificationEvents,
  cloudVmObservedDestroyCleanups,
  cloudVmSessions,
  cloudVmUsageEvents,
  cloudVms,
  deviceTokens,
  devices,
  irohRelayPreferences,
  irohAccountSecurityStates,
  irohEndpointBindings,
  irohRegistrationChallenges,
  notificationSendEvents,
  proWelcomeFulfillments,
  stripeCustomers,
  stripeSubscriptions,
  modelPoolTenants,
  vaultCliAuthRequests,
  vaultSessions,
  vaultSnapshots,
  vaultUploadGrants,
  vaultUploadTombstones,
} from "../../../db/schema";
import {
  ACTIVE_STRIPE_PRO_STATUSES,
  type ProMetadataJson,
  type ProMetadataCustomer,
} from "../../../services/billing/pro";
import { isAscConfigured } from "../../../services/asc/client";
import {
  removeProTesterAccess,
  removeTester,
} from "../../../services/asc/testflight";
import { captureAscError } from "../../../services/errors";
import { isStripeBillingConfigured, stripe } from "../../../services/billing/stripe";
import { deleteObject } from "../../../services/vault/storage";
import { withVaultUserQuotaLock } from "../../../services/vault/usage";
import {
  AccountDeletionAnalyticsForwardInProgressError,
  AccountDeletionUserMutationInProgressError,
  accountDeletionAdvisoryLockKey,
  accountDeletionUserHash,
  assertNoAccountAnalyticsForwardInProgress,
  assertNoAccountDeletionUserMutationInProgress,
  isBlockingAccountDeletionTombstone,
  isStaleAccountDeletionTombstone,
  ACCOUNT_DELETION_TOMBSTONE_LEASE_MS,
} from "../../../services/account/deletionLock";
import {
  unauthorized,
  withModelPoolAuthorizationDeadline,
} from "../../../services/vms/auth";
import {
  VmAccountDeletionIdentityRevocationError,
  isVmAccountDeletionIdentityRevocationError,
  isVmProviderOperationError,
  vmWorkflowErrorCause,
} from "../../../services/vms/errors";
import {
  invalidateCoderouterHandoffAuthority,
} from "../../../services/coderouter/repository";
import type { ProviderCredential, ProviderId } from "../../../services/vms/drivers";
import { gcpCredentialFromRequest } from "../../../services/vms/routeInput";
import { jsonResponse } from "../../../services/vms/routeHelpers";
import {
  publishVmOps,
  publishVmRowsById,
  vmSyncTeamId,
  type VmSyncOp,
} from "../../../services/vms/presencePublisher";
import { authorizeCronRequest } from "../../../services/cronAuth";
import { reportError } from "../../../services/observability/report";
import { createHostedModelPoolClient } from "../../../services/modelPool/hostedClient";
import { OBSERVED_DESTROY_CLEANUP_METADATA_KEY, type CloudVmRow } from "../../../services/vms/repository";
import {
  destroyVm,
  drainProviderCreateCleanups,
  listUserVms,
  deletePrivateNetworkingForAccountDeletion,
  revokeUserIdentityLeasesForAccountDeletion,
  runVmWorkflow,
  type VmModelPlaneRevoker,
} from "../../../services/vms/workflows";
import {
  deleteVmPublicationRowsForAccountDeletion,
  deleteVmPublicationsForAccountDeletion,
} from "../../../services/vm-publications/accountDeletion";
import { vmModelPlaneRevoker } from "../../../services/vms/modelPlaneGateway";


const VAULT_OBJECT_DELETE_BATCH_SIZE = 100;
const DELETED_ACCOUNT_ACTOR_ID = "deleted-account";
const POSTHOG_DEFAULT_API_HOST = "https://us.posthog.com";
const POSTHOG_PERSON_DELETE_TIMEOUT_MS = 10_000;
const HOSTED_TENANT_DELETE_BATCH_SIZE = 2;
const HOSTED_TENANT_DELETE_PHASE_TIMEOUT_MS = 20_000;
// Each resumed deletion repeats idempotent external cleanup (PostHog, Stripe,
// TestFlight, VM providers, Stack), so one cron run finishes only a few.
const ACCOUNT_DELETION_RESUME_BATCH_SIZE = 3;
// attempt_count counts user and cron attempts together. The stuck production
// rows already carry up to 8 user attempts, so the cap leaves each of them
// at least 8 hourly cron attempts before it is reported and parked.
const ACCOUNT_DELETION_RESUME_MAX_ATTEMPTS = 16;
// Stop starting resumes once a run has used this much of maxDuration.
const ACCOUNT_DELETION_RESUME_START_BUDGET_MS = 6 * 60 * 1000;
// Tombstones parked at the retired hosted step.
const HOSTED_CHECKPOINT_STATUSES = ["hosted_delete_pending", "legacy_delete_pending"] as const;
// The account is gone; only its analytics (PostHog) person deletion is left.
// The tombstone keeps the user id (PostHog's distinct id) until the cron's
// retry succeeds, then clears it like any completed deletion.
const ANALYTICS_DELETE_PENDING_STATUS = "analytics_delete_pending";
// Statuses a live attempt holds and refreshes. Once the lease is stale, the
// attempt timed out or crashed, and nothing else would ever pick it up.
const LEASED_ATTEMPT_STATUSES = ["pending", "in_progress", "stack_delete_pending"] as const;

// Three full deletions: each runs PostHog (10 s timeout), Stripe, TestFlight,
// VM provider teardown, vault object deletion, and Stack calls. Matches the
// VM route, whose destroy path this reuses.
export const maxDuration = 600;

type DeletableStackUser = {
  readonly id: string;
  readonly primaryEmail?: string | null;
  readonly selectedTeam?: unknown;
  readonly listTeams?: (options?: StackPaginationOptions) => Promise<StackPaginationPage>;
  readonly delete: () => Promise<void>;
} & ProMetadataCustomer;

type DeletableStackSession = {
  readonly user: DeletableStackUser;
  readonly accessToken: string;
};

type AccountDeletionStackTeam = {
  readonly id: string;
  readonly listUsers?: (options?: StackPaginationOptions) => Promise<StackPaginationPage>;
};

type RetainedTeamBillingOwner = {
  readonly stackTeamId: string;
  readonly stackUserId: string;
};

type PostHogPersonDeletionConfig = {
  readonly apiHost: string;
  readonly environmentId: string;
  readonly personalApiKey: string;
};

type StackPaginationOptions = {
  readonly cursor?: string;
  readonly limit?: number;
};

type StackPaginationPage = readonly unknown[] & {
  readonly nextCursor?: string | null;
};

type AccountDeletionResumeCheckpoint = "hosted" | null;

type AccountDeletionTombstoneStart =
  | {
      readonly kind: "started";
      readonly hostedModelPoolDeletedTeamIds: readonly string[];
      readonly hostedModelPoolDeletionStarted: boolean;
      readonly resumeCheckpoint: AccountDeletionResumeCheckpoint;
    }
  | { readonly kind: "pending" }
  | { readonly kind: "completed" }
  | { readonly kind: "cleanupIncomplete" };

/** The step a deletion attempt last entered; reported to Sentry on failure. */
type AccountDeletionStage =
  | "tombstone"
  | "configuration"
  | "account_scope"
  | "posthog"
  | "stack_metadata"
  | "billing"
  | "testflight"
  | "identity_publications_vms"
  | "networking_vault"
  | "hosted_subrouter"
  | "cmux_rows"
  | "stack_delete"
  | "post_stack_cleanup";

type AccountDeletionProgress = {
  stage: AccountDeletionStage;
  stackMetadataMarked: boolean;
  accountDeletionTombstoneStarted: boolean;
  cmuxOwnedRowsDeleted: boolean;
  analyticsCleanupStarted: boolean;
  destructiveCleanupStarted: boolean;
  resumeCheckpoint: AccountDeletionResumeCheckpoint;
  destroyedVms: number;
  restoreBillingEntitlementsOnFailure: boolean;
  /**
   * The analytics (PostHog) person deletion failed or could not run, and the
   * account deletion went on without it: the tombstone keeps the user id in
   * `analytics_delete_pending` and the resume cron retries it.
   */
  analyticsDeletionDeferred: boolean;
};

type AccountDeletionContext = {
  readonly trigger: "user" | "resume";
  readonly stackUser: DeletableStackUser;
  readonly accessToken: string;
  readonly userId: string;
  readonly originalStackMetadata: DeletableStackUser["clientReadOnlyMetadata"];
  /**
   * A fresh copy of the user's short-lived GCP credential from the deletion
   * request, one per provider workflow (each wipes its own). Absent on cron
   * resumes, so GCP machines and retained GCP creates fail closed there.
   */
  readonly gcpCredential?: () => ProviderCredential | undefined;
};

export async function DELETE(request: Request): Promise<Response> {
  let stackSession: DeletableStackSession | null;
  try {
    stackSession = await currentDeletableStackUser(request);
  } catch (error) {
    console.error("account.delete.stack_auth_unavailable", {
      errorType: error instanceof Error ? error.name : typeof error,
    });
    return jsonResponse({
      error: "account_delete_retryable",
      retryable: true,
      destroyedVms: 0,
    }, 503);
  }
  if (!stackSession) return unauthorized();

  const { user: stackUser, accessToken } = stackSession;
  const context: AccountDeletionContext = {
    trigger: "user",
    stackUser,
    accessToken,
    userId: stackUser.id,
    originalStackMetadata: stackUser.clientReadOnlyMetadata,
    gcpCredential: () => gcpCredentialFromRequest(request),
  };
  const progress = initialAccountDeletionProgress();
  try {
    return await deleteAccount(context, progress);
  } catch (error) {
    return await accountDeletionFailureResponse(context, progress, error);
  }
}

/**
 * Vercel Cron entrypoint. Finishes account deletions that stopped at the
 * hosted model pool gateway tenant step without asking the user to request deletion
 * again. Everything before that step already completed once, and every step
 * is idempotent, so a resume replays the same path with a server-side Stack
 * user. The hosted step needs the user's own Stack token, so resumes run only
 * while hosted model pool gateway is not configured (it is retired).
 */
export async function GET(request: Request): Promise<Response> {
  const auth = authorizeCronRequest(request);
  if (!auth.ok && auth.reason === "cron_secret_missing") {
    return jsonResponse({ error: "service_unavailable" }, 503);
  }
  if (!auth.ok) return jsonResponse({ error: "unauthorized" }, 401);
  try {
    return jsonResponse({ ok: true, ...await resumeStalledAccountDeletions() });
  } catch (error) {
    logAccountDeleteError("account.delete.resume_failed", error);
    return jsonResponse({ error: "account_delete_resume_failed" }, 500);
  }
}

async function resumeStalledAccountDeletions(): Promise<{
  readonly resumed: number;
  readonly completed: number;
  readonly retryable: number;
}> {
  if (hostedModelPoolServiceConfigured()) {
    return { resumed: 0, completed: 0, retryable: 0 };
  }
  const startedAt = Date.now();
  const staleBefore = new Date(startedAt - ACCOUNT_DELETION_TOMBSTONE_LEASE_MS);
  const rows = await cloudDb()
    .select({
      userId: accountDeletionTombstones.userId,
      status: accountDeletionTombstones.status,
      updatedAt: accountDeletionTombstones.updatedAt,
    })
    .from(accountDeletionTombstones)
    .where(and(
      isNotNull(accountDeletionTombstones.userId),
      or(
        inArray(accountDeletionTombstones.status, [...HOSTED_CHECKPOINT_STATUSES, ANALYTICS_DELETE_PENDING_STATUS]),
        and(
          inArray(accountDeletionTombstones.status, [...LEASED_ATTEMPT_STATUSES]),
          lt(accountDeletionTombstones.updatedAt, staleBefore),
        ),
      ),
    ))
    .orderBy(asc(accountDeletionTombstones.updatedAt))
    .limit(ACCOUNT_DELETION_RESUME_BATCH_SIZE);
  let completed = 0;
  let retryable = 0;
  for (const row of rows) {
    if (!row.userId || !isResumableTombstone(row)) continue;
    if (Date.now() - startedAt > ACCOUNT_DELETION_RESUME_START_BUDGET_MS) break;
    const done = row.status === ANALYTICS_DELETE_PENDING_STATUS
      ? await retryDeferredAnalyticsDeletion(row.userId)
      : await resumeAccountDeletion(row.userId, row.status);
    if (done) completed += 1;
    else retryable += 1;
  }
  return { resumed: completed + retryable, completed, retryable };
}

function isResumableTombstone(row: {
  readonly status: string;
  readonly updatedAt: Date | null;
}): boolean {
  if ((HOSTED_CHECKPOINT_STATUSES as readonly string[]).includes(row.status)) return true;
  if (row.status === ANALYTICS_DELETE_PENDING_STATUS) return true;
  return (LEASED_ATTEMPT_STATUSES as readonly string[]).includes(row.status) &&
    isStaleAccountDeletionTombstone(row.updatedAt);
}

/**
 * Returns true once the tombstone is completed. A Stack user that still
 * exists replays the normal deletion: markAccountDeletionTombstonePending
 * takes the per-user advisory lock, refuses a tombstone whose lease is live,
 * and adopts a stale one, and every later step is idempotent.
 */
async function resumeAccountDeletion(userId: string, status: string): Promise<boolean> {
  let stackUser: unknown;
  try {
    stackUser = await getStackServerApp().getUser(userId);
  } catch (error) {
    logAccountDeleteError("account.delete.resume_stack_lookup_failed", error);
    return false;
  }
  if (!stackUser) return await finishAccountDeletionWithoutStackUser(userId, status);
  const candidate = stackUser as Partial<DeletableStackUser>;
  if (typeof candidate.delete !== "function" || typeof candidate.update !== "function") {
    return false;
  }
  const user = stackUser as DeletableStackUser;
  const context: AccountDeletionContext = {
    trigger: "resume",
    stackUser: user,
    // Only the hosted tenant step reads the user's token, and resumes run
    // only while that step is a no-op.
    accessToken: "",
    userId,
    originalStackMetadata: user.clientReadOnlyMetadata,
  };
  const progress = initialAccountDeletionProgress();
  let response: Response;
  try {
    response = await deleteAccount(context, progress);
  } catch (error) {
    response = await accountDeletionFailureResponse(context, progress, error);
  }
  if (response.status === 200) return true;
  await settleFailedAccountDeletionResume(userId);
  return false;
}

/**
 * A resume that fails on a transient error (Stack 429, provider timeout)
 * stays resumable until attempt_count reaches the cap. The normal failure
 * path may have written `failed`; below the cap that becomes a `pending`
 * tombstone, which the cron adopts once its lease is stale. At the cap the
 * tombstone is `failed`, which the cron never selects, and Sentry gets a
 * report. A tombstone held by a live attempt is left alone.
 */
async function settleFailedAccountDeletionResume(
  userId: string,
  options: { readonly restingStatus?: string } = {},
): Promise<void> {
  try {
    const exhausted = await cloudDb().transaction(async (tx) => {
      await tx.execute(sql`select pg_advisory_xact_lock(hashtextextended(${accountDeletionAdvisoryLockKey(userId)}, 0))`);
      const userIdHash = accountDeletionUserHash(userId);
      const [row] = await tx
        .select({
          status: accountDeletionTombstones.status,
          attemptCount: accountDeletionTombstones.attemptCount,
        })
        .from(accountDeletionTombstones)
        .where(eq(accountDeletionTombstones.userIdHash, userIdHash))
        .limit(1)
        .for("update");
      if (
        !row ||
        !(isRestingResumeFailureStatus(row.status) || row.status === options.restingStatus)
      ) return null;
      const now = new Date();
      if (row.attemptCount >= ACCOUNT_DELETION_RESUME_MAX_ATTEMPTS) {
        await tx
          .update(accountDeletionTombstones)
          .set({
            status: "failed",
            updatedAt: now,
            errorMessage: "account deletion resume attempts exhausted",
          })
          .where(eq(accountDeletionTombstones.userIdHash, userIdHash));
        return { attemptCount: row.attemptCount, lastStatus: row.status };
      }
      if (row.status === "failed") {
        await tx
          .update(accountDeletionTombstones)
          .set({ status: "pending", updatedAt: now })
          .where(eq(accountDeletionTombstones.userIdHash, userIdHash));
      }
      return null;
    });
    if (exhausted) {
      reportError(
        new Error("account deletion resume attempts exhausted"),
        {
          operation: "account_deletion_resume",
          attempt_count: exhausted.attemptCount,
          last_status: exhausted.lastStatus,
        },
        { fingerprint: ["account-deletion-resume-exhausted"] },
      );
    }
  } catch (error) {
    logAccountDeleteError("account.delete.resume_settle_failed", error);
  }
}

function isRestingResumeFailureStatus(status: string): boolean {
  return status === "failed" ||
    (HOSTED_CHECKPOINT_STATUSES as readonly string[]).includes(status);
}

/**
 * The Stack user is gone: removed outside this flow after the tombstone
 * reached the hosted step, or by this flow just before a crash in the
 * Stack-delete phase. PostHog, billing, TestFlight, identity, VM, networking,
 * and vault cleanup already ran in both cases.
 *
 * Only the Stack-delete phase also ran deleteCmuxOwnedAccountRows with the
 * full personal-team scope, so only it can complete here. For a hosted
 * checkpoint the personal teams can no longer be listed: the user-keyed rows
 * are still removed, then the tombstone is failed (keeping user_id) and
 * reported so an operator finishes the team-keyed rows.
 */
async function finishAccountDeletionWithoutStackUser(
  userId: string,
  status: string,
): Promise<boolean> {
  const hostedCheckpoint = (HOSTED_CHECKPOINT_STATUSES as readonly string[]).includes(status);
  if (!hostedCheckpoint && status !== "stack_delete_pending") {
    await markAccountDeletionTombstoneFailed(
      userId,
      new Error("Stack user is gone before pre-Stack cleanup was confirmed"),
    );
    return false;
  }
  const start = await markAccountDeletionTombstonePending(userId);
  if (start.kind === "completed") return true;
  if (start.kind !== "started") return false;
  try {
    await finishPostStackAccountCleanup(userId, [userId], {
      deletePostHogPerson: false,
    });
  } catch (error) {
    logAccountDeleteError("account.delete.resume_cleanup_failed", error);
    if (hostedCheckpoint) {
      await markAccountDeletionTombstoneHostedDeletePending(userId);
      await settleFailedAccountDeletionResume(userId);
    } else {
      // Written by this resume under no live attempt (the Stack user is gone),
      // so the cap applies to it as well.
      await markAccountDeletionTombstoneStackDeletePending(userId);
      await settleFailedAccountDeletionResume(userId, {
        restingStatus: "stack_delete_pending",
      });
    }
    return false;
  }
  if (hostedCheckpoint) {
    const error = new Error("account deletion personal-team scope is unknown after the Stack user was removed");
    await markAccountDeletionTombstoneFailed(userId, error);
    reportError(error, { operation: "account_deletion_resume", last_status: status }, {
      fingerprint: ["account-deletion-resume-team-scope-unknown"],
    });
    return false;
  }
  await markAccountDeletionTombstoneCompleted(userId);
  return true;
}

function initialAccountDeletionProgress(): AccountDeletionProgress {
  return {
    stage: "tombstone",
    stackMetadataMarked: false,
    accountDeletionTombstoneStarted: false,
    cmuxOwnedRowsDeleted: false,
    analyticsCleanupStarted: false,
    destructiveCleanupStarted: false,
    resumeCheckpoint: null,
    destroyedVms: 0,
    restoreBillingEntitlementsOnFailure: true,
    analyticsDeletionDeferred: false,
  };
}

async function deleteAccount(
  context: AccountDeletionContext,
  progress: AccountDeletionProgress,
): Promise<Response> {
  const { stackUser, accessToken, userId, originalStackMetadata } = context;
  const tombstoneStart = await markAccountDeletionTombstonePending(userId);
  if (tombstoneStart.kind !== "started") {
    return await accountDeletionResponseForSettledTombstone(tombstoneStart, context);
  }
  progress.accountDeletionTombstoneStarted = true;
  progress.resumeCheckpoint = tombstoneStart.resumeCheckpoint;
  progress.stage = "configuration";
  const hostedModelPool = createHostedModelPoolClient();
  // Validate required production configuration before metadata, billing,
  // access, VM, vault, or tenant cleanup can mutate the account. Pass the
  // validated snapshot to the later request so environment changes cannot
  // introduce a second validation failure after destructive work begins.
  const postHogDeletionConfig = postHogPersonDeletionConfigOrDeferral(context, progress);
  progress.stage = "account_scope";
  const accountScope = await accountDeletionScopeForUser(stackUser);
  progress.stage = "configuration";
  const hostedModelPoolDeletionRequired = hostedModelPoolServiceConfigured();
  if (hostedModelPoolDeletionRequired) {
    hostedModelPool.assertTenantDeletionConfigured();
  }
  progress.stage = "posthog";
  // The tombstone blocks new forwards before this fail-prone external call.
  // Analytics deletion runs first so a working PostHog finishes it before the
  // account goes, but a PostHog that is down, misconfigured or refusing never
  // blocks the account deletion itself (App Store Guideline 5.1.1(v); staging
  // answered every deletion `account_delete_retryable` on 2026-12-03 because
  // its bulk_delete failed). The person deletion is then deferred: the
  // tombstone keeps the user id in `analytics_delete_pending` and the resume
  // cron retries it until it succeeds or reports exhaustion.
  if (!progress.analyticsDeletionDeferred) {
    try {
      await deletePostHogPersonForAccountDeletion(userId, {
        config: postHogDeletionConfig,
        beforeExternalRequest: () => {
          progress.analyticsCleanupStarted = true;
        },
        afterExternalMutation: async () => {
          await markAccountDeletionTombstoneAnalyticsDeleted(userId);
        },
      });
    } catch (error) {
      deferAnalyticsDeletion(context, progress, error);
    }
  }
  progress.stage = "stack_metadata";
  await markAccountDeletingAndClearBillingEntitlements(stackUser);
  progress.stackMetadataMarked = true;
  progress.stage = "billing";
  await resolveUserBillingForAccountDeletion(
    userId,
    accountScope.teamIds,
    accountScope.retainedTeamBillingOwners,
    {
      beforeExternalRequest: () => {
        progress.restoreBillingEntitlementsOnFailure = false;
        progress.destructiveCleanupStarted = true;
      },
      afterExternalMutation: async () => {
        await refreshAccountDeletionTombstoneLease(userId);
      },
    },
  );
  // Do not erase the only user identity and ownership record before every
  // TestFlight revocation is confirmed. ASC timeouts are ambiguous, so the
  // deletion tombstone stays retryable with billing entitlements cleared
  // until this idempotent cleanup succeeds.
  progress.stage = "testflight";
  await removeTestFlightAccessForAccountDeletion(
    stackUser,
    originalStackMetadata,
    {
      beforeExternalMutation: () => {
        progress.restoreBillingEntitlementsOnFailure = false;
        progress.destructiveCleanupStarted = true;
      },
    },
  );
  progress.stage = "identity_publications_vms";
  await deleteAccountIdentityLeasesPublicationsAndVms(userId, accountScope.teamIds, progress, context.gcpCredential);
  progress.stage = "networking_vault";
  await deleteAccountNetworkingAndVault(userId, progress);
  if (hostedModelPoolDeletionRequired) {
    progress.stage = "hosted_subrouter";
    await refreshAccountDeletionTombstoneLease(userId);
    progress.resumeCheckpoint = "hosted";
    const hostedDeletion = await deleteHostedModelPoolTenantsForAccount({
      userId,
      accessToken,
      teamIds: accountScope.teamIds,
      completedTeamIds: tombstoneStart.hostedModelPoolDeletedTeamIds,
      client: hostedModelPool,
      beforeDeletion: () => {
        progress.destructiveCleanupStarted = true;
      },
    });
    if (!hostedDeletion.complete) {
      await markAccountDeletionTombstoneHostedDeletePending(userId);
      return jsonResponse({
        error: "account_delete_retryable",
        retryable: true,
        destroyedVms: progress.destroyedVms,
      }, 503);
    }
    progress.resumeCheckpoint = null;
  }
  return await deleteStackUserAndFinishAccountCleanup(context, accountScope.teamIds, progress);
}

async function accountDeletionResponseForSettledTombstone(
  tombstoneStart: Exclude<AccountDeletionTombstoneStart, { readonly kind: "started" }>,
  context: AccountDeletionContext,
): Promise<Response> {
  if (tombstoneStart.kind === "pending") {
    return jsonResponse({ ok: true, deletionPending: true, destroyedVms: 0 }, 202);
  }
  if (tombstoneStart.kind === "cleanupIncomplete") {
    const accountScope = await accountDeletionScopeForUser(context.stackUser);
    // PostHog deletion completed before the Stack user was removed. A
    // cleanup-incomplete tombstone represents only the idempotent cmux-owned
    // cleanup that follows Stack deletion, so retrying PostHog here can block
    // tombstone completion after the account itself is already gone.
    await finishPostStackAccountCleanup(context.userId, accountScope.teamIds, {
      deletePostHogPerson: false,
    });
    await markAccountDeletionTombstoneCompleted(context.userId);
  }
  return jsonResponse({ ok: true, destroyedVms: 0 }, 200);
}

async function deleteAccountIdentityLeasesPublicationsAndVms(
  userId: string,
  teamIds: readonly string[],
  progress: AccountDeletionProgress,
  gcpCredential?: () => ProviderCredential | undefined,
): Promise<void> {
  await refreshAccountDeletionTombstoneLease(userId);
  try {
    const revokedIdentityLeases = await revokeAccountDeletionIdentityLeases(userId, {
      afterBatch: async () => {
        await refreshAccountDeletionTombstoneLease(userId);
      },
    });
    if (revokedIdentityLeases > 0) progress.destructiveCleanupStarted = true;
  } catch (error) {
    if (isVmAccountDeletionIdentityRevocationError(error)) progress.destructiveCleanupStarted = true;
    throw error;
  }
  await refreshAccountDeletionTombstoneLease(userId);
  try {
    const publications = await deleteVmPublicationsForAccountDeletion({
      ownerUserId: userId,
      beforePublicationTeardown: () => {
        progress.destructiveCleanupStarted = true;
      },
      afterPublicationTeardown: async () => {
        await refreshAccountDeletionTombstoneLease(userId);
      },
    });
    if (publications.publications > 0 || publications.providerRules > 0) {
      progress.destructiveCleanupStarted = true;
    }
  } catch (error) {
    logAccountDeleteError("account.delete.vm_publication_cleanup_failed", error);
    throw error;
  }
  await refreshAccountDeletionTombstoneLease(userId);
  try {
    progress.destroyedVms = await destroyPersonalCloudVms(userId, teamIds, {
      gcpCredential,
      afterVmDestroy: async () => {
        await refreshAccountDeletionTombstoneLease(userId);
      },
    });
    if (progress.destroyedVms > 0) progress.destructiveCleanupStarted = true;
  } catch (error) {
    if (error instanceof AccountDeletionDestructiveCleanupError) {
      progress.destroyedVms = error.destroyedVms;
      progress.destructiveCleanupStarted =
        progress.destructiveCleanupStarted || error.destructiveCleanupStarted;
    }
    throw error;
  }
}

async function deleteAccountNetworkingAndVault(
  userId: string,
  progress: AccountDeletionProgress,
): Promise<void> {
  // After the machines: the provider refuses to delete a network that
  // still has attached VMs, so this must follow destroyPersonalCloudVms.
  // Tunnel deletion revokes every enrolled computer's WireGuard access.
  try {
    const networking = await runVmWorkflow(deletePrivateNetworkingForAccountDeletion(userId));
    if (networking.tunnels > 0 || networking.networks > 0) progress.destructiveCleanupStarted = true;
  } catch (error) {
    logAccountDeleteError("account.delete.private_network_cleanup_failed", error);
    throw error;
  }
  await refreshAccountDeletionTombstoneLease(userId);
  await deleteVaultRowsAndObjectsForAccount(userId, {
    beforeObjectDeletion: () => {
      progress.destructiveCleanupStarted = true;
    },
    afterObjectDeletion: async () => {
      await refreshAccountDeletionTombstoneLease(userId);
    },
  });
}

async function deleteStackUserAndFinishAccountCleanup(
  context: AccountDeletionContext,
  teamIds: readonly string[],
  progress: AccountDeletionProgress,
): Promise<Response> {
  const { stackUser, userId } = context;
  // Delete cmux-owned data before the Stack user so a Stack-side failure does
  // not strand retained app data behind an account the user can no longer use.
  // These deletes are idempotent, so the same signed-in user can retry the
  // final Stack deletion when the distinct response below is returned.
  progress.stage = "cmux_rows";
  await deleteCmuxOwnedAccountRows(userId, teamIds);
  progress.cmuxOwnedRowsDeleted = true;
  progress.stage = "stack_delete";
  try {
    await markAccountDeletionTombstoneStackDeletePending(userId);
    await stackUser.delete();
  } catch (error) {
    logAccountDeleteError("account.delete.stack_user_failed_after_data_delete", error);
    if (progress.accountDeletionTombstoneStarted) {
      await markAccountDeletionFailureCheckpoint(
        userId,
        error,
        progress.resumeCheckpoint,
      );
    }
    reportAccountDeletionFailure(context, progress, error, { retryable: true });
    return jsonResponse({
      error: "account_delete_retryable",
      retryable: true,
      destroyedVms: progress.destroyedVms,
    }, 500);
  }
  progress.stage = "post_stack_cleanup";
  try {
    await finishPostStackAccountCleanup(userId, teamIds, {
      deletePostHogPerson: false,
    });
    if (progress.analyticsDeletionDeferred) {
      await markAccountDeletionTombstoneAnalyticsPending(userId);
    } else {
      await markAccountDeletionTombstoneCompleted(userId);
    }
  } catch (error) {
    logAccountDeleteError("account.delete.post_stack_cleanup_failed", error);
    reportAccountDeletionFailure(context, progress, error, {
      retryable: false,
      tombstoneStatus: "cleanup_incomplete",
    });
    if (progress.accountDeletionTombstoneStarted) {
      try {
        // A deferred analytics deletion keeps the user id for the cron's retry.
        if (progress.analyticsDeletionDeferred) {
          await markAccountDeletionTombstoneAnalyticsPending(userId, error);
        } else {
          await markAccountDeletionTombstoneCleanupIncomplete(userId, error);
        }
      } catch (markIncompleteError) {
        logAccountDeleteError("account.delete.post_stack_cleanup_mark_incomplete", markIncompleteError);
      }
    }
    return jsonResponse({
      ok: true,
      cleanupIncomplete: true,
      destroyedVms: progress.destroyedVms,
    }, 202);
  }
  return jsonResponse({ ok: true, destroyedVms: progress.destroyedVms });
}

async function accountDeletionFailureResponse(
  context: AccountDeletionContext,
  progress: AccountDeletionProgress,
  error: unknown,
): Promise<Response> {
  const { stackUser, userId, originalStackMetadata } = context;
  const { destroyedVms } = progress;
  if (error instanceof AccountDeletionPhonePushDeliveryInProgressError) {
    return await accountDeletionPushDeliveryInProgressResponse(context, progress, error);
  }
  const retryable =
    progress.destructiveCleanupStarted ||
    progress.cmuxOwnedRowsDeleted ||
    progress.analyticsCleanupStarted ||
    error instanceof AccountDeletionAnalyticsForwardInProgressError ||
    error instanceof AccountDeletionUserMutationInProgressError;
  // Report before the tombstone and Stack writes below, which can fail too.
  reportAccountDeletionFailure(context, progress, error, { retryable });
  if (progress.destructiveCleanupStarted || progress.cmuxOwnedRowsDeleted) {
    if (progress.accountDeletionTombstoneStarted) {
      await markAccountDeletionFailureCheckpoint(
        userId,
        error,
        progress.resumeCheckpoint,
      );
    }
    logAccountDeleteError("account.delete.partial_after_destructive_cleanup", error);
    return jsonResponse({
      error: "account_delete_retryable",
      retryable: true,
      destroyedVms,
    }, 500);
  }
  if (progress.stackMetadataMarked) {
    await restoreStackMetadataAfterAccountDeletionFailure(stackUser, originalStackMetadata, {
      restoreBillingEntitlements: progress.restoreBillingEntitlementsOnFailure,
    });
  }
  if (progress.accountDeletionTombstoneStarted) {
    await markAccountDeletionFailureCheckpoint(
      userId,
      error,
      progress.resumeCheckpoint,
    );
  }
  logAccountDeleteError("account.delete.failed", error);
  if (retryable) {
    return jsonResponse({
      error: "account_delete_retryable",
      retryable: true,
      destroyedVms,
    }, 500);
  }
  return jsonResponse({ error: "account_delete_failed" }, 500);
}

async function accountDeletionPushDeliveryInProgressResponse(
  context: AccountDeletionContext,
  progress: AccountDeletionProgress,
  error: AccountDeletionPhonePushDeliveryInProgressError,
): Promise<Response> {
  if (!progress.destructiveCleanupStarted && progress.stackMetadataMarked) {
    await restoreStackMetadataAfterAccountDeletionFailure(
      context.stackUser,
      context.originalStackMetadata,
      { restoreBillingEntitlements: progress.restoreBillingEntitlementsOnFailure },
    );
  }
  if (progress.accountDeletionTombstoneStarted) {
    await markAccountDeletionTombstoneFailed(context.userId, error);
  }
  logAccountDeleteError(
    progress.destructiveCleanupStarted
      ? "account.delete.partial_after_destructive_cleanup"
      : "account.delete.failed",
    error,
  );
  return new Response(
    JSON.stringify({
      error: "account_delete_push_delivery_in_progress",
      retryable: true,
      retryAfterSeconds: error.retryAfterSeconds,
      destroyedVms: progress.destroyedVms,
    }),
    {
      status: 409,
      headers: {
        "content-type": "application/json",
        "retry-after": String(error.retryAfterSeconds),
      },
    },
  );
}

class AccountDeletionStageError extends Error {
  constructor(readonly stage: AccountDeletionStage) {
    super(`account deletion failed at stage ${stage}`);
    this.name = "AccountDeletionStageError";
  }
}

/**
 * Reports a failed deletion attempt to Sentry, grouped by the stage that
 * failed. Erasure requests are legal obligations, so every failure is kept.
 * The event carries a synthetic error and the original error's class name
 * only: messages can embed Stack team ids, and the user id never leaves the
 * tombstone. The sanitized message is in the tombstone's error_message.
 */
/**
 * The PostHog configuration for the analytics person deletion, or null. A
 * configuration error (a production deployment without a personal API key or
 * environment id) no longer stops the account deletion: it is reported and the
 * analytics deletion deferred to the resume cron, which reports again at its
 * attempt cap.
 */
function postHogPersonDeletionConfigOrDeferral(
  context: AccountDeletionContext,
  progress: AccountDeletionProgress,
): PostHogPersonDeletionConfig | null {
  try {
    return postHogPersonDeletionConfig();
  } catch (error) {
    deferAnalyticsDeletion(context, progress, error);
    return null;
  }
}

/** Records that the account deletion goes on without its analytics deletion, and reports why. */
function deferAnalyticsDeletion(
  context: AccountDeletionContext,
  progress: AccountDeletionProgress,
  error: unknown,
): void {
  progress.analyticsDeletionDeferred = true;
  logAccountDeleteError("account.delete.analytics_deferred", error);
  reportAccountDeletionFailure(context, { ...progress, stage: "posthog" }, error, {
    retryable: true,
    tombstoneStatus: ANALYTICS_DELETE_PENDING_STATUS,
  });
}

/**
 * The cron's retry of a deferred analytics (PostHog) person deletion for an
 * account that is already deleted. Returns true once it succeeded and the
 * tombstone is completed. Below the attempt cap a failure leaves the row for
 * the next run; at the cap the row becomes `failed` and Sentry gets a report.
 */
async function retryDeferredAnalyticsDeletion(userId: string): Promise<boolean> {
  try {
    const config = postHogPersonDeletionConfig();
    await deletePostHogPersonForAccountDeletion(userId, { config });
    await markAccountDeletionTombstoneAnalyticsDeleted(userId);
    await markAccountDeletionTombstoneCompleted(userId);
    return true;
  } catch (error) {
    logAccountDeleteError("account.delete.analytics_retry_failed", error);
    try {
      await recordDeferredAnalyticsDeletionFailure(userId, error);
    } catch (recordError) {
      logAccountDeleteError("account.delete.analytics_retry_record_failed", recordError);
    }
    return false;
  }
}

async function recordDeferredAnalyticsDeletionFailure(userId: string, error: unknown): Promise<void> {
  const userIdHash = accountDeletionUserHash(userId);
  const [row] = await cloudDb()
    .select({ attemptCount: accountDeletionTombstones.attemptCount })
    .from(accountDeletionTombstones)
    .where(eq(accountDeletionTombstones.userIdHash, userIdHash))
    .limit(1);
  const attemptCount = (row?.attemptCount ?? 0) + 1;
  const exhausted = attemptCount >= ACCOUNT_DELETION_RESUME_MAX_ATTEMPTS;
  await cloudDb()
    .update(accountDeletionTombstones)
    .set({
      attemptCount,
      updatedAt: new Date(),
      errorMessage: exhausted
        ? "analytics deletion attempts exhausted"
        : sanitizedErrorSummary(error),
      ...(exhausted ? { status: "failed" as const } : {}),
    })
    .where(and(
      eq(accountDeletionTombstones.userIdHash, userIdHash),
      eq(accountDeletionTombstones.status, ANALYTICS_DELETE_PENDING_STATUS),
    ));
  if (exhausted) {
    reportError(
      new AccountDeletionStageError("posthog"),
      {
        operation: "account_deletion",
        stage: "posthog",
        trigger: "resume",
        retryable: false,
        tombstone_status: "failed",
        attempt_count: attemptCount,
        error_name: error instanceof Error ? error.name : typeof error,
      },
      {
        fingerprint: ["account-deletion-analytics-exhausted"],
        tags: { deletion_stage: "posthog" },
      },
    );
  }
}

function reportAccountDeletionFailure(
  context: AccountDeletionContext,
  progress: AccountDeletionProgress,
  error: unknown,
  options: { readonly retryable: boolean; readonly tombstoneStatus?: string },
): void {
  const tombstoneStatus = options.tombstoneStatus ?? (
    !progress.accountDeletionTombstoneStarted
      ? "not_started"
      : progress.resumeCheckpoint === "hosted" ? "hosted_delete_pending" : "failed"
  );
  reportError(
    new AccountDeletionStageError(progress.stage),
    {
      operation: "account_deletion",
      stage: progress.stage,
      trigger: context.trigger,
      retryable: options.retryable,
      tombstone_status: tombstoneStatus,
      destructive_cleanup_started: progress.destructiveCleanupStarted,
      error_name: error instanceof Error ? error.name : typeof error,
    },
    {
      fingerprint: ["account-deletion-failed", progress.stage],
      // reportError drops tag keys containing "account", so the tag is
      // deletion_stage.
      tags: { deletion_stage: progress.stage },
    },
  );
}

/**
 * Hosted model pool gateway tenant deletion runs only while a deployment names the
 * service. The hosted deployments (sr.cmux.com, staging.sr.cmux.com) were
 * retired on 2026-09-30, and a deployment without SUBROUTER_HOSTED_URL has no
 * tenant to delete, so the step completes as a no-op. A named service with a
 * missing control token still fails closed before any mutation.
 */
function hostedModelPoolServiceConfigured(): boolean {
  return Boolean(process.env.SUBROUTER_HOSTED_URL?.trim());
}

async function deleteHostedModelPoolTenantsForAccount(input: {
  readonly userId: string;
  readonly accessToken: string;
  readonly teamIds: readonly string[];
  readonly completedTeamIds: readonly string[];
  readonly client: ReturnType<typeof createHostedModelPoolClient>;
  readonly beforeDeletion: () => void;
}): Promise<{ readonly complete: boolean }> {
  const completed = new Set(input.completedTeamIds);
  const remaining = uniqueNonEmptyStrings(input.teamIds).filter(
    (teamId) => !completed.has(teamId),
  );
  const batch = remaining.slice(0, HOSTED_TENANT_DELETE_BATCH_SIZE);
  const deadline = Date.now() + HOSTED_TENANT_DELETE_PHASE_TIMEOUT_MS;
  let deleted = 0;
  for (const teamId of batch) {
    const remainingMs = deadline - Date.now();
    if (remainingMs <= 0) break;
    input.beforeDeletion();
    await input.client.deleteTenant(input.accessToken, teamId, {
      signal: AbortSignal.timeout(Math.min(remainingMs, 10_000)),
    });
    await markAccountDeletionTombstoneHostedTeamDeleted(input.userId, teamId);
    deleted += 1;
  }
  return { complete: deleted === remaining.length };
}

async function currentDeletableStackUser(request: Request): Promise<DeletableStackSession | null> {
  if (!isStackConfigured()) return null;

  const authHeader = request.headers.get("authorization");
  const refreshHeader = request.headers.get("x-stack-refresh-token");
  if (!authHeader?.toLowerCase().startsWith("bearer ") || !refreshHeader) return null;

  const accessToken = authHeader.slice("bearer ".length).trim();
  const refreshToken = refreshHeader.trim();
  if (!accessToken || !refreshToken) return null;

  const tokenStore = { accessToken, refreshToken };
  const app = getStackServerApp();
  return await withModelPoolAuthorizationDeadline(async () => {
    const user = await app.getUser({ tokenStore });
    const candidate = user as Partial<DeletableStackUser>;
    if (!user || typeof candidate.delete !== "function" || typeof candidate.update !== "function") {
      return null;
    }
    const authoritativeTokens = await app.getAuthJson({ tokenStore });
    if (!authoritativeTokens?.accessToken) return null;
    return {
      user: user as DeletableStackUser,
      accessToken: authoritativeTokens.accessToken,
    };
  });
}

async function markAccountDeletionTombstonePending(userId: string): Promise<AccountDeletionTombstoneStart> {
  const db = cloudDb();
  const now = new Date();
  const userIdHash = accountDeletionUserHash(userId);
  return await db.transaction(async (tx) => {
    await tx.execute(sql`select pg_advisory_xact_lock(hashtextextended(${accountDeletionAdvisoryLockKey(userId)}, 0))`);
    await assertNoAccountDeletionUserMutationInProgress(tx, userId, now);
    // Consume any handoff lease and revoke any route token before inspecting
    // the resumable tombstone state. This also covers tombstones created by
    // an older deployment that did not yet invalidate handoff authority.
    await invalidateCoderouterHandoffAuthority(tx, {
      stackUserId: userId,
    }, now);
    const [existing] = await tx
      .select({
        userIdHash: accountDeletionTombstones.userIdHash,
        status: accountDeletionTombstones.status,
        updatedAt: accountDeletionTombstones.updatedAt,
        hostedModelPoolDeletedTeamIds:
          accountDeletionTombstones.hostedModelPoolDeletedTeamIds,
      })
      .from(accountDeletionTombstones)
      .where(eq(accountDeletionTombstones.userIdHash, userIdHash))
      .limit(1)
      .for("update");
    if (existing?.status === "completed") return { kind: "completed" };
    if (existing?.status === "cleanup_incomplete") return { kind: "cleanupIncomplete" };
    if (
      existing?.status === "legacy_delete_pending" ||
      existing?.status === "hosted_delete_pending"
    ) {
      await tx
        .update(accountDeletionTombstones)
        .set({
          status: "in_progress",
          updatedAt: now,
          attemptCount: sql`${accountDeletionTombstones.attemptCount} + 1`,
          errorMessage: null,
        })
        .where(eq(accountDeletionTombstones.userIdHash, userIdHash));
      return {
        kind: "started",
        hostedModelPoolDeletedTeamIds: uniqueNonEmptyStrings(
          existing.hostedModelPoolDeletedTeamIds ?? [],
        ),
        hostedModelPoolDeletionStarted:
          existing.status === "hosted_delete_pending" ||
          uniqueNonEmptyStrings(existing.hostedModelPoolDeletedTeamIds ?? []).length > 0,
        // The legacy model pool gateway is retired, so a legacy_delete_pending
        // tombstone from an older deployment resumes at the same retryable
        // post-cleanup checkpoint as a hosted one.
        resumeCheckpoint: "hosted",
      };
    }
    if (existing && isBlockingAccountDeletionTombstone(existing, now)) {
      return { kind: "pending" };
    }

    await tx
      .insert(accountDeletionTombstones)
      .values({
        userId,
        userIdHash,
        status: "pending",
        attemptCount: 1,
        updatedAt: now,
        errorMessage: null,
      })
      .onConflictDoUpdate({
        target: accountDeletionTombstones.userIdHash,
        set: {
          userId,
          status: "pending",
          updatedAt: now,
          attemptCount: sql`${accountDeletionTombstones.attemptCount} + 1`,
          errorMessage: null,
        },
      });
    const hostedModelPoolDeletedTeamIds = uniqueNonEmptyStrings(
      existing?.hostedModelPoolDeletedTeamIds ?? [],
    );
    return {
      kind: "started",
      hostedModelPoolDeletedTeamIds,
      hostedModelPoolDeletionStarted:
        hostedModelPoolDeletedTeamIds.length > 0,
      resumeCheckpoint: null,
    };
  });
}

async function markAccountDeletionTombstoneHostedTeamDeleted(
  userId: string,
  teamId: string,
): Promise<void> {
  await cloudDb()
    .update(accountDeletionTombstones)
    .set({
      hostedModelPoolDeletedTeamIds:
        sql`${accountDeletionTombstones.hostedModelPoolDeletedTeamIds} || ${JSON.stringify([teamId])}::jsonb`,
      updatedAt: new Date(),
    })
    .where(eq(accountDeletionTombstones.userIdHash, accountDeletionUserHash(userId)));
}

async function markAccountDeletionTombstoneHostedDeletePending(
  userId: string,
): Promise<void> {
  await cloudDb()
    .update(accountDeletionTombstones)
    .set({
      status: "hosted_delete_pending",
      updatedAt: new Date(),
      errorMessage: null,
    })
    .where(eq(accountDeletionTombstones.userIdHash, accountDeletionUserHash(userId)));
}

async function markAccountDeletionTombstoneCompleted(userId: string): Promise<void> {
  const now = new Date();
  await cloudDb()
    .update(accountDeletionTombstones)
    .set({
      userId: null,
      status: "completed",
      updatedAt: now,
      completedAt: now,
      legacyModelPoolRetiredTenantIds: [],
      hostedModelPoolDeletedTeamIds: [],
      errorMessage: null,
    })
    .where(eq(accountDeletionTombstones.userIdHash, accountDeletionUserHash(userId)));
}

/**
 * The account and its cmux data are deleted; only the deferred analytics
 * deletion is left. Keeps the user id (PostHog's distinct id) for the cron.
 */
async function markAccountDeletionTombstoneAnalyticsPending(userId: string, error?: unknown): Promise<void> {
  const now = new Date();
  await cloudDb()
    .update(accountDeletionTombstones)
    .set({
      status: ANALYTICS_DELETE_PENDING_STATUS,
      updatedAt: now,
      completedAt: now,
      legacyModelPoolRetiredTenantIds: [],
      hostedModelPoolDeletedTeamIds: [],
      errorMessage: error === undefined ? null : sanitizedErrorSummary(error),
    })
    .where(eq(accountDeletionTombstones.userIdHash, accountDeletionUserHash(userId)));
}

async function markAccountDeletionTombstoneAnalyticsDeleted(userId: string): Promise<void> {
  const now = new Date();
  await cloudDb()
    .update(accountDeletionTombstones)
    .set({ analyticsDeletedAt: now, updatedAt: now })
    .where(eq(accountDeletionTombstones.userIdHash, accountDeletionUserHash(userId)));
}

async function markAccountDeletionTombstoneFailed(userId: string, error: unknown): Promise<void> {
  await cloudDb()
    .update(accountDeletionTombstones)
    .set({
      status: "failed",
      updatedAt: new Date(),
      errorMessage: sanitizedErrorSummary(error),
    })
    .where(eq(accountDeletionTombstones.userIdHash, accountDeletionUserHash(userId)));
}

async function markAccountDeletionFailureCheckpoint(
  userId: string,
  error: unknown,
  resumeCheckpoint: AccountDeletionResumeCheckpoint,
): Promise<void> {
  if (resumeCheckpoint === "hosted") {
    await markAccountDeletionTombstoneHostedDeletePending(userId);
    return;
  }
  await markAccountDeletionTombstoneFailed(userId, error);
}

async function markAccountDeletionTombstoneStackDeletePending(userId: string): Promise<void> {
  await cloudDb()
    .update(accountDeletionTombstones)
    .set({
      status: "stack_delete_pending",
      updatedAt: new Date(),
      errorMessage: null,
    })
    .where(eq(accountDeletionTombstones.userIdHash, accountDeletionUserHash(userId)));
}

async function markAccountDeletionTombstoneCleanupIncomplete(userId: string, error: unknown): Promise<void> {
  const now = new Date();
  await cloudDb()
    .update(accountDeletionTombstones)
    .set({
      userId: null,
      status: "cleanup_incomplete",
      updatedAt: now,
      completedAt: now,
      legacyModelPoolRetiredTenantIds: [],
      hostedModelPoolDeletedTeamIds: [],
      errorMessage: sanitizedErrorSummary(error),
    })
    .where(eq(accountDeletionTombstones.userIdHash, accountDeletionUserHash(userId)));
}

async function refreshAccountDeletionTombstoneLease(userId: string): Promise<void> {
  await cloudDb()
    .update(accountDeletionTombstones)
    .set({ updatedAt: new Date() })
    .where(and(
      eq(accountDeletionTombstones.userIdHash, accountDeletionUserHash(userId)),
      inArray(accountDeletionTombstones.status, [
        "pending",
        "in_progress",
        "stack_delete_pending",
        "stack_delete_in_progress",
      ]),
    ));
}

class AccountDeletionDestructiveCleanupError extends Error {
  constructor(
    message: string,
    readonly destroyedVms: number,
    readonly destructiveCleanupStarted: boolean,
  ) {
    super(message);
    this.name = "AccountDeletionDestructiveCleanupError";
  }
}

class AccountDeletionPhonePushDeliveryInProgressError extends Error {
  constructor(readonly retryAfterSeconds: number) {
    super("phone push delivery is in progress");
    this.name = "AccountDeletionPhonePushDeliveryInProgressError";
  }
}

async function revokeAccountDeletionIdentityLeases(
  userId: string,
  options: { readonly afterBatch?: () => Promise<void> } = {},
): Promise<number> {
  return await runVmWorkflow(
    revokeUserIdentityLeasesForAccountDeletion(userId, {
      afterBatch: () =>
        Effect.tryPromise({
          try: async () => {
            await options.afterBatch?.();
          },
          catch: (cause) => new VmAccountDeletionIdentityRevocationError({ cause }),
        }),
    }),
  );
}

async function destroyPersonalCloudVms(
  userId: string,
  accountTeamIds: readonly string[],
  options: {
    readonly afterVmDestroy?: () => Promise<void>;
    readonly gcpCredential?: () => ProviderCredential | undefined;
  } = {},
): Promise<number> {
  // A retained GCP create names an instance only the user's own credential
  // can delete; the account stays undeletable until that delete is confirmed.
  const drainCredential = options.gcpCredential?.();
  if (drainCredential) {
    await runVmWorkflow(drainProviderCreateCleanups({ userId, providerCredential: drainCredential }));
  }
  const vms = await listAccountDeletionCloudVms(userId, accountTeamIds);
  const failures: unknown[] = [];
  let destroyedVms = 0;
  let destructiveCleanupStarted = false;
  for (const vm of vms) {
    try {
      const destroyInput: {
        userId: string;
        billingTeamId?: string | null;
        teamIds: readonly string[];
        providerVmId: string;
        provider: ProviderId;
        afterProviderDestroy: () => void;
        modelPlane: VmModelPlaneRevoker;
        source: "account_deletion";
        providerCredential?: ProviderCredential;
      } = {
        userId,
        teamIds: accountTeamIds,
        providerVmId: vm.providerVmId,
        provider: vm.provider,
        afterProviderDestroy: () => {
          destructiveCleanupStarted = true;
        },
        modelPlane: vmModelPlaneRevoker(),
        source: "account_deletion",
      };
      if (vm.billingTeamId) destroyInput.billingTeamId = vm.billingTeamId;
      if (vm.provider === "gcp") destroyInput.providerCredential = options.gcpCredential?.();
      const destroyProgram = destroyVm(destroyInput);
      await runVmWorkflow(destroyProgram);
      destructiveCleanupStarted = true;
      destroyedVms += 1;
      await options.afterVmDestroy?.();
    } catch (error) {
      if (didVmDestroyReachProvider(error)) destructiveCleanupStarted = true;
      failures.push(error);
      logAccountDeleteError("account.delete.vm_destroy_failed", error);
    }
  }
  if (failures.length > 0) {
    throw new AccountDeletionDestructiveCleanupError(
      `Failed to destroy ${failures.length} personal cloud VM${failures.length === 1 ? "" : "s"}`,
      destroyedVms,
      destructiveCleanupStarted,
    );
  }
  return destroyedVms;
}

function didVmDestroyReachProvider(error: unknown): boolean {
  const workflowError = vmWorkflowErrorCause(error) ?? error;
  return isVmProviderOperationError(workflowError) && workflowError.operation === "destroy";
}

async function listAccountDeletionCloudVms(
  userId: string,
  accountTeamIds: readonly string[],
): Promise<Array<{ readonly providerVmId: string; readonly provider: ProviderId; readonly billingTeamId?: string | null }>> {
  type ListedVm = { readonly providerVmId?: string | null; readonly provider: ProviderId };
  const vms = new Map<
    string,
    { readonly providerVmId: string; readonly provider: ProviderId; readonly billingTeamId?: string | null }
  >();
  const legacyScopedVms: readonly ListedVm[] = await runVmWorkflow(listUserVms(userId));
  for (const vm of legacyScopedVms) {
    const providerVmId = vm.providerVmId;
    if (!providerVmId) continue;
    vms.set(accountDeletionVmKey({ provider: vm.provider, providerVmId }), {
      providerVmId,
      provider: vm.provider,
    });
  }
  for (const teamId of accountTeamIds) {
    if (teamId === userId) continue;
    const teamScopedVms: readonly ListedVm[] = await runVmWorkflow(listUserVms(userId, teamId));
    for (const vm of teamScopedVms) {
      const providerVmId = vm.providerVmId;
      if (!providerVmId) continue;
      vms.set(accountDeletionVmKey({ provider: vm.provider, providerVmId }), {
        providerVmId,
        provider: vm.provider,
        billingTeamId: teamId,
      });
    }
  }
  return [...vms.values()];
}

function accountDeletionVmKey(vm: { readonly provider: ProviderId; readonly providerVmId: string }): string {
  return `${vm.provider}:${vm.providerVmId}`;
}

async function deleteVaultRowsAndObjectsForAccount(
  userId: string,
  options: {
    readonly beforeObjectDeletion?: () => void;
    readonly afterObjectDeletion?: () => Promise<void>;
  } = {},
): Promise<void> {
  const db = cloudDb();
  await withVaultUserQuotaLock(db, userId, async (lockedDb) => {
    await deleteVaultRowsAndObjectsForAccountLocked(lockedDb, userId, options);
  });
}

async function deleteVaultRowsAndObjectsForAccountLocked(
  db: ReturnType<typeof cloudDb>,
  userId: string,
  options: {
    readonly beforeObjectDeletion?: () => void;
    readonly afterObjectDeletion?: () => Promise<void>;
  },
): Promise<void> {
  for (;;) {
    const snapshots = await db
      .select({ id: vaultSnapshots.id, objectKey: vaultSnapshots.objectKey })
      .from(vaultSnapshots)
      .innerJoin(vaultSessions, eq(vaultSnapshots.sessionId, vaultSessions.id))
      .where(eq(vaultSessions.userId, userId))
      .orderBy(asc(vaultSnapshots.id))
      .limit(VAULT_OBJECT_DELETE_BATCH_SIZE);
    if (snapshots.length === 0) break;
    options.beforeObjectDeletion?.();
    await Promise.all(snapshots.map((snapshot) => deleteObject(snapshot.objectKey)));
    await db.delete(vaultSnapshots).where(inArray(vaultSnapshots.id, snapshots.map((snapshot) => snapshot.id)));
    await options.afterObjectDeletion?.();
    if (snapshots.length < VAULT_OBJECT_DELETE_BATCH_SIZE) break;
  }

  for (;;) {
    const grants = await db
      .select({
        id: vaultUploadGrants.id,
        objectKey: vaultUploadGrants.objectKey,
        uploadObjectKey: vaultUploadGrants.uploadObjectKey,
      })
      .from(vaultUploadGrants)
      .where(eq(vaultUploadGrants.userId, userId))
      .orderBy(asc(vaultUploadGrants.id))
      .limit(VAULT_OBJECT_DELETE_BATCH_SIZE);
    if (grants.length === 0) break;
    options.beforeObjectDeletion?.();
    await Promise.all(grants.flatMap((grant) => [
      deleteObject(grant.objectKey),
      deleteObject(grant.uploadObjectKey),
    ]));
    await db.delete(vaultUploadGrants).where(inArray(vaultUploadGrants.id, grants.map((grant) => grant.id)));
    await options.afterObjectDeletion?.();
    if (grants.length < VAULT_OBJECT_DELETE_BATCH_SIZE) break;
  }

  for (;;) {
    const tombstones = await db
      .select({
        id: vaultUploadTombstones.id,
        objectKey: vaultUploadTombstones.objectKey,
        uploadObjectKey: vaultUploadTombstones.uploadObjectKey,
      })
      .from(vaultUploadTombstones)
      .where(eq(vaultUploadTombstones.userId, userId))
      .orderBy(asc(vaultUploadTombstones.id))
      .limit(VAULT_OBJECT_DELETE_BATCH_SIZE);
    if (tombstones.length === 0) break;
    options.beforeObjectDeletion?.();
    await Promise.all(tombstones.flatMap((tombstone) => [
      deleteObject(tombstone.objectKey),
      deleteObject(tombstone.uploadObjectKey),
    ]));
    await db
      .delete(vaultUploadTombstones)
      .where(inArray(vaultUploadTombstones.id, tombstones.map((tombstone) => tombstone.id)));
    await options.afterObjectDeletion?.();
    if (tombstones.length < VAULT_OBJECT_DELETE_BATCH_SIZE) break;
  }

  for (;;) {
    const sessions = await db
      .select({ id: vaultSessions.id, latestObjectKey: vaultSessions.latestObjectKey })
      .from(vaultSessions)
      .where(eq(vaultSessions.userId, userId))
      .orderBy(asc(vaultSessions.id))
      .limit(VAULT_OBJECT_DELETE_BATCH_SIZE);
    if (sessions.length === 0) break;
    options.beforeObjectDeletion?.();
    await Promise.all(sessions.map((session) => deleteObject(session.latestObjectKey)));
    await db.delete(vaultSessions).where(inArray(vaultSessions.id, sessions.map((session) => session.id)));
    await options.afterObjectDeletion?.();
    if (sessions.length < VAULT_OBJECT_DELETE_BATCH_SIZE) break;
  }
}

async function finishPostStackAccountCleanup(
  userId: string,
  accountTeamIds: readonly string[],
  options: { readonly deletePostHogPerson?: boolean } = {},
): Promise<void> {
  await deleteVaultRowsAndObjectsForAccount(userId);
  if (options.deletePostHogPerson !== false) {
    await deletePostHogPersonForAccountDeletion(userId);
  }
  await deleteVmPublicationsForAccountDeletion({ ownerUserId: userId });
  await deleteCmuxOwnedAccountRows(userId, accountTeamIds);
}

async function deletePostHogPersonForAccountDeletion(
  userId: string,
  options: {
    readonly config?: PostHogPersonDeletionConfig | null;
    readonly beforeExternalRequest?: () => void;
    readonly afterExternalMutation?: () => Promise<void>;
  } = {},
): Promise<void> {
  const config = options.config === undefined
    ? postHogPersonDeletionConfig()
    : options.config;
  if (!config) return;

  // The deletion tombstone already blocks new reservations. Reject an older
  // in-flight forward before asking PostHog to delete, so every accepted event
  // is ordered before the bulk-delete request without holding a DB connection
  // across either external request.
  await assertNoAccountAnalyticsForwardInProgress(cloudDb(), userId);
  options.beforeExternalRequest?.();
  const response = await fetch(
    `${config.apiHost}/api/environments/${encodeURIComponent(config.environmentId)}/persons/bulk_delete/`,
    {
      method: "POST",
      headers: {
        "Authorization": `Bearer ${config.personalApiKey}`,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({
        distinct_ids: [userId],
        delete_events: true,
        delete_recordings: true,
        keep_person: false,
      }),
      signal: AbortSignal.timeout(POSTHOG_PERSON_DELETE_TIMEOUT_MS),
    },
  );
  if (!response.ok) {
    throw new Error(`PostHog account deletion failed with status ${response.status}`);
  }
  const summary: unknown = await response.json().catch(() => null);
  if (!isCompletePostHogPersonDeletion(summary)) {
    throw new Error("PostHog account deletion returned an incomplete result");
  }
  await options.afterExternalMutation?.();
}

// PostHog reports these steps in deletion_errors after the person is already
// gone (the activity log write, and the analytics tombstone a weekly job
// repairs); a retry would find nothing to delete.
const POSTHOG_NON_BLOCKING_DELETION_STEPS: ReadonlySet<string> = new Set([
  "log_activity",
  "publish_clickhouse_tombstone",
]);

/**
 * PostHog's bulk_delete returns 202 with a summary. Since PostHog moved person
 * deletion to a background queue, matched persons are reported in
 * persons_queued_for_deletion and persons_deleted is 0; the synchronous path
 * reports them in persons_deleted. Either way every matched person must be
 * accounted for, with no blocking deletion error.
 */
function isCompletePostHogPersonDeletion(summary: unknown): boolean {
  if (!summary || typeof summary !== "object" || Array.isArray(summary)) return false;
  const result = summary as Record<string, unknown>;
  const personsFound = nonNegativeSafeInteger(result.persons_found);
  const personsDeleted = nonNegativeSafeInteger(result.persons_deleted);
  const personsQueued = result.persons_queued_for_deletion === undefined
    ? 0
    : nonNegativeSafeInteger(result.persons_queued_for_deletion);
  if (personsFound === null || personsDeleted === null || personsQueued === null) return false;
  if (personsDeleted + personsQueued !== personsFound) return false;
  if (!hasOnlyNonBlockingPostHogDeletionErrors(result.deletion_errors)) return false;

  // No matching person is already the requested deletion state. PostHog has
  // nothing to enqueue in that case, so both queue flags are legitimately false.
  // With a matched person, PostHog sets each flag to (requested && found > 0)
  // on both the queued and the synchronous path, and nothing else deletes
  // those events or recordings. We always request both, so a false flag for a
  // matched person means its event or recording data is retained: fail.
  return personsFound === 0 ||
    (result.events_queued_for_deletion === true && result.recordings_queued_for_deletion === true);
}

function nonNegativeSafeInteger(value: unknown): number | null {
  return Number.isSafeInteger(value) && (value as number) >= 0 ? value as number : null;
}

function hasOnlyNonBlockingPostHogDeletionErrors(deletionErrors: unknown): boolean {
  if (deletionErrors === undefined) return true;
  if (!Array.isArray(deletionErrors)) return false;
  return deletionErrors.every((entry: unknown) => {
    const step = entry && typeof entry === "object"
      ? (entry as { readonly step?: unknown }).step
      : undefined;
    return typeof step === "string" && POSTHOG_NON_BLOCKING_DELETION_STEPS.has(step);
  });
}

function postHogPersonDeletionConfig(): PostHogPersonDeletionConfig | null {
  const personalApiKey = process.env.POSTHOG_PERSONAL_API_KEY?.trim();
  if (!personalApiKey) {
    if (
      process.env.VERCEL_ENV === "production" ||
      process.env.CMUX_REQUIRE_POSTHOG_PERSON_DELETE === "1"
    ) {
      throw new Error("POSTHOG_PERSONAL_API_KEY is required for account deletion");
    }
    return null;
  }

  const apiHost = (
    process.env.POSTHOG_API_HOST ??
    POSTHOG_DEFAULT_API_HOST
  ).replace(/\/$/, "");
  const environmentId = (
    process.env.POSTHOG_ENVIRONMENT_ID ??
    process.env.POSTHOG_PROJECT_ID ??
    ""
  ).trim();
  if (!environmentId) {
    throw new Error("POSTHOG_ENVIRONMENT_ID is required for account deletion");
  }
  return { apiHost, environmentId, personalApiKey };
}

async function resolveUserBillingForAccountDeletion(
  userId: string,
  accountTeamIds: readonly string[],
  retainedTeamBillingOwners: readonly RetainedTeamBillingOwner[],
  options: {
    readonly beforeExternalRequest?: () => void;
    readonly afterExternalMutation?: () => Promise<void>;
  } = {},
): Promise<void> {
  const db = cloudDb();
  const deletionTeamIds = uniqueNonEmptyStrings([userId, ...accountTeamIds]);
  const retainedOwnerByTeam = new Map(
    retainedTeamBillingOwners.map((owner) => [owner.stackTeamId, owner.stackUserId] as const),
  );
  const subscriptionRows = await db
    .select({
      id: stripeSubscriptions.id,
      stackTeamId: stripeSubscriptions.stackTeamId,
      scope: stripeSubscriptions.scope,
      status: stripeSubscriptions.status,
    })
    .from(stripeSubscriptions)
    .where(or(
      eq(stripeSubscriptions.stackUserId, userId),
      inArray(stripeSubscriptions.stackTeamId, deletionTeamIds),
    ));
  const activeSubscriptions = subscriptionRows.filter((subscription) =>
    stripeSubscriptionBelongsToDeletingAccount(subscription, deletionTeamIds) &&
    stripeSubscriptionIsActive(subscription)
  );
  const retainedTeamSubscriptions = subscriptionRows.filter((subscription) =>
    stripeSubscriptionBelongsToRetainedTeam(subscription, deletionTeamIds)
  );
  const customerRows = await db
    .select({
      id: stripeCustomers.id,
      stackTeamId: stripeCustomers.stackTeamId,
    })
    .from(stripeCustomers)
    .where(or(
      eq(stripeCustomers.stackUserId, userId),
      inArray(stripeCustomers.stackTeamId, deletionTeamIds),
    ));
  const customers = customerRows.filter((customer) =>
    !customer.stackTeamId || deletionTeamIds.includes(customer.stackTeamId)
  );
  const retainedTeamCustomers = customerRows.filter((customer) =>
    customer.stackTeamId && !deletionTeamIds.includes(customer.stackTeamId)
  );
  assertRetainedTeamBillingOwners({
    retainedOwnerByTeam,
    rows: [...retainedTeamCustomers, ...retainedTeamSubscriptions],
  });

  if (
    activeSubscriptions.length === 0 &&
    customers.length === 0 &&
    retainedTeamCustomers.length === 0 &&
    retainedTeamSubscriptions.length === 0
  ) return;
  if (!isStripeBillingConfigured()) {
    throw new Error("Stripe billing cleanup is not configured");
  }

  const client = stripe();
  for (const customer of retainedTeamCustomers) {
    const retainedOwnerId = retainedOwnerByTeam.get(customer.stackTeamId ?? "");
    if (!retainedOwnerId) throw new Error(`retained team billing owner missing for ${customer.stackTeamId}`);
    await client.customers.update(customer.id, {
      email: "",
      metadata: {
        stackUserId: retainedOwnerId,
        deletedAccountId: deletedStripeAccountId(userId),
      },
    });
    await options.afterExternalMutation?.();
    await db
      .update(stripeCustomers)
      .set({
        stackUserId: retainedOwnerId,
        email: null,
        updatedAt: sql`now()`,
      })
      .where(eq(stripeCustomers.id, customer.id));
  }
  for (const subscription of retainedTeamSubscriptions) {
    const retainedOwnerId = retainedOwnerByTeam.get(subscription.stackTeamId ?? "");
    if (!retainedOwnerId) throw new Error(`retained team billing owner missing for ${subscription.stackTeamId}`);
    await client.subscriptions.update(subscription.id, {
      metadata: {
        stackUserId: retainedOwnerId,
        deletedAccountId: deletedStripeAccountId(userId),
      },
    });
    await options.afterExternalMutation?.();
    await db
      .update(stripeSubscriptions)
      .set({
        stackUserId: retainedOwnerId,
        raw: null,
        updatedAt: sql`now()`,
      })
      .where(eq(stripeSubscriptions.id, subscription.id));
  }
  for (const subscription of activeSubscriptions) {
    options.beforeExternalRequest?.();
    await cancelStripeSubscriptionForAccountDeletion(client, subscription.id);
    await options.afterExternalMutation?.();
  }
  for (const customer of customers) {
    options.beforeExternalRequest?.();
    await deleteStripeCustomerForAccountDeletion(client, customer.id);
    await options.afterExternalMutation?.();
  }
}

function stripeSubscriptionBelongsToDeletingAccount(
  subscription: { readonly scope?: string | null; readonly stackTeamId?: string | null },
  deletionTeamIds: readonly string[],
): boolean {
  const scope = subscription.scope ?? "user";
  if (scope === "user") return true;
  return scope === "team" &&
    typeof subscription.stackTeamId === "string" &&
    deletionTeamIds.includes(subscription.stackTeamId);
}

function stripeSubscriptionBelongsToRetainedTeam(
  subscription: { readonly scope?: string | null; readonly stackTeamId?: string | null },
  deletionTeamIds: readonly string[],
): boolean {
  return (subscription.scope ?? "user") === "team" &&
    typeof subscription.stackTeamId === "string" &&
    !deletionTeamIds.includes(subscription.stackTeamId);
}

function stripeSubscriptionIsActive(subscription: { readonly status?: string | null }): boolean {
  return !subscription.status ||
    (ACTIVE_STRIPE_PRO_STATUSES as readonly string[]).includes(subscription.status);
}

function assertRetainedTeamBillingOwners(input: {
  readonly retainedOwnerByTeam: ReadonlyMap<string, string>;
  readonly rows: readonly { readonly stackTeamId: string | null }[];
}): void {
  const missingTeamIds = uniqueNonEmptyStrings(input.rows.flatMap((row) => {
    const stackTeamId = row.stackTeamId;
    return stackTeamId && !input.retainedOwnerByTeam.has(stackTeamId) ? [stackTeamId] : [];
  }));
  if (missingTeamIds.length > 0) {
    throw new Error(`retained team billing owner missing for ${missingTeamIds.join(", ")}`);
  }
}

function deletedStripeAccountId(userId: string): string {
  return `deleted_${accountDeletionUserHash(userId).slice(0, 24)}`;
}

async function removeTestFlightAccessForAccountDeletion(
  user: DeletableStackUser,
  ownershipMetadata: unknown,
  options: { readonly beforeExternalMutation?: () => void } = {},
): Promise<void> {
  if (!isAscConfigured()) return;
  const email = user.primaryEmail?.trim() ?? null;
  try {
    await removeProTesterAccess(
      email,
      ownershipMetadata,
      removeTester,
      { beforeExternalMutation: options.beforeExternalMutation },
    );
  } catch (error) {
    captureAscError(error, {
      route: "/api/account",
      stackUserId: user.id,
      email: email ?? undefined,
    });
    throw error;
  }
}

async function markAccountDeletingAndClearBillingEntitlements(user: DeletableStackUser): Promise<void> {
  const metadata = stackMetadataRecord(user.clientReadOnlyMetadata);
  delete metadata.cmuxPlan;
  metadata.cmuxAccountDeleting = true;
  await user.update({ clientReadOnlyMetadata: metadata as ProMetadataJson });
}

async function restoreStackMetadataAfterAccountDeletionFailure(
  user: DeletableStackUser,
  metadata: unknown,
  options: { readonly restoreBillingEntitlements?: boolean } = {},
): Promise<void> {
  try {
    const restored = stackMetadataRecord(metadata);
    if (options.restoreBillingEntitlements === false) {
      delete restored.cmuxPlan;
    }
    await user.update({ clientReadOnlyMetadata: restored as ProMetadataJson });
  } catch (error) {
    logAccountDeleteError("account.delete.metadata_restore_failed", error);
  }
}

function stackMetadataRecord(metadata: unknown): Record<string, unknown> {
  return metadata && typeof metadata === "object" && !Array.isArray(metadata)
    ? { ...(metadata as Record<string, unknown>) }
    : {};
}

async function cancelStripeSubscriptionForAccountDeletion(
  client: ReturnType<typeof stripe>,
  subscriptionId: string,
): Promise<void> {
  try {
    await client.subscriptions.cancel(subscriptionId);
  } catch (error) {
    if (isStripeAlreadyInDeletionTargetState(error, [/already been canceled/i])) return;
    throw error;
  }
}

async function deleteStripeCustomerForAccountDeletion(
  client: ReturnType<typeof stripe>,
  customerId: string,
): Promise<void> {
  try {
    await client.customers.del(customerId);
  } catch (error) {
    if (isStripeAlreadyInDeletionTargetState(error, [/already deleted/i])) return;
    throw error;
  }
}

function isStripeAlreadyInDeletionTargetState(error: unknown, messagePatterns: readonly RegExp[]): boolean {
  const statusCode =
    error && typeof error === "object"
      ? (error as { statusCode?: unknown; raw?: { statusCode?: unknown } }).statusCode ??
        (error as { raw?: { statusCode?: unknown } }).raw?.statusCode
      : undefined;
  if (statusCode === 404) return true;

  const message =
    error && typeof error === "object" && typeof (error as { message?: unknown }).message === "string"
      ? (error as { message: string }).message
      : String(error);
  return messagePatterns.some((pattern) => pattern.test(message));
}

async function deleteCmuxOwnedAccountRows(userId: string, accountTeamIds: readonly string[]): Promise<void> {
  const db = cloudDb();
  const vmSync = await db.transaction(async (tx) => {
    const now = new Date();
    // Acquire the extra VM/team locks in a stable order. The handoff
    // authority helper below uses the same sorted-team rule; keeping this
    // prelude deterministic prevents two deletion retries with overlapping
    // teams from waiting on one another in opposite orders.
    const deletionTeamIds = [...uniqueNonEmptyStrings([userId, ...accountTeamIds])]
      .sort();
    await tx.execute(
      sql`select pg_advisory_xact_lock(hashtextextended(${accountDeletionAdvisoryLockKey(userId)}, 0))`,
    );
    for (const teamId of deletionTeamIds) {
      await tx.execute(sql`select pg_advisory_xact_lock(hashtextextended(${teamId}, 0))`);
    }
    await invalidateCoderouterHandoffAuthority(tx, {
      stackUserId: userId,
      teamIds: accountTeamIds,
    }, now);
    const userVmRows = await tx
      .select({
        id: cloudVms.id,
        userId: cloudVms.userId,
        ownerTeamId: cloudVms.ownerTeamId,
        billingTeamId: cloudVms.billingTeamId,
        provider: cloudVms.provider,
        providerVmId: cloudVms.providerVmId,
        providerMetadata: cloudVms.providerMetadata,
        status: cloudVms.status,
      })
      .from(cloudVms)
      .where(or(
        eq(cloudVms.userId, userId),
        inArray(cloudVms.billingTeamId, deletionTeamIds),
      ))
      .for("update");
    const personalVmRows = userVmRows.filter((vm) =>
      !vm.billingTeamId || deletionTeamIds.includes(vm.billingTeamId)
    );
    const sharedTeamVmRows = userVmRows.filter((vm) =>
      vm.billingTeamId && !deletionTeamIds.includes(vm.billingTeamId)
    );
    const unsafePersonalVmRows = personalVmRows.filter((vm) => {
      if (vm.status === "destroyed") return false;
      if (vm.status === "failed" && !vm.providerVmId) return false;
      return true;
    });
    if (unsafePersonalVmRows.length > 0) {
      throw new Error(
        `Personal cloud VM provider teardown or creation is still pending for ${unsafePersonalVmRows.length} row${unsafePersonalVmRows.length === 1 ? "" : "s"}`,
      );
    }
    // A GCP machine lives in the user's own project and only the user's
    // credential can delete it, so a shared-team row (or a retained create)
    // cannot be handed to the team as deleted-account.
    const unsafeSharedGcpRows = sharedTeamVmRows.filter((vm) =>
      vm.provider === "gcp" && vm.status !== "destroyed" && !(vm.status === "failed" && !vm.providerVmId)
    );
    if (unsafeSharedGcpRows.length > 0) {
      throw new Error(
        `GCP machines in shared teams must be deleted with the user's credential first (${unsafeSharedGcpRows.length} row${unsafeSharedGcpRows.length === 1 ? "" : "s"})`,
      );
    }
    const pendingExternalCleanupRows = personalVmRows.flatMap((vm) => {
      if (vm.status !== "destroyed") return [];
      const cleanup = observedDestroyCleanupFromMetadata(vm.providerMetadata);
      return cleanup ? [{ vmId: vm.id, provider: vm.provider, cleanup }] : [];
    });
    if (pendingExternalCleanupRows.length > 0) {
      await tx
        .insert(cloudVmObservedDestroyCleanups)
        .values(pendingExternalCleanupRows)
        .onConflictDoUpdate({
          target: cloudVmObservedDestroyCleanups.vmId,
          set: {
            provider: sql`excluded.provider`,
            cleanup: sql`${cloudVmObservedDestroyCleanups.cleanup} || excluded.cleanup`,
            updatedAt: now,
          },
        });
    }
    const personalVmIds = personalVmRows.map((vm) => vm.id);
    const phonePushLeases = await tx
      .select({ deliveryLeaseUntil: deviceTokens.deliveryLeaseUntil })
      .from(deviceTokens)
      .where(and(
        eq(deviceTokens.userId, userId),
        eq(deviceTokens.platform, "ios"),
      ))
      .for("update");
    assertNoActivePhonePushDeliveryLease(phonePushLeases, now);

    await tx.delete(deviceTokens).where(eq(deviceTokens.userId, userId));
    await tx.delete(notificationSendEvents).where(eq(notificationSendEvents.userId, userId));
    // Stack deletes the user and every session; nothing is left to revoke.
    await deleteStackSessionRevocationsForUser(tx, userId);
    await tx.delete(irohRelayPreferences).where(eq(irohRelayPreferences.accountId, userId));
    await tx.delete(irohRegistrationChallenges).where(eq(irohRegistrationChallenges.userId, userId));
    await tx.delete(irohEndpointBindings).where(eq(irohEndpointBindings.userId, userId));
    await tx.delete(irohAccountSecurityStates).where(eq(irohAccountSecurityStates.userId, userId));

    await tx.delete(billingEmailClaims).where(or(
      eq(billingEmailClaims.stackUserId, userId),
      eq(billingEmailClaims.claimedByUserId, userId),
    ));
    await tx
      .delete(proWelcomeFulfillments)
      .where(eq(proWelcomeFulfillments.stackUserId, userId));
    await tx
      .delete(accountMutationLeases)
      .where(eq(accountMutationLeases.userIdHash, accountDeletionUserHash(userId)));
    await tx.delete(stripeSubscriptions).where(or(
      and(
        eq(stripeSubscriptions.stackUserId, userId),
        eq(stripeSubscriptions.scope, "user"),
        isNull(stripeSubscriptions.stackTeamId),
      ),
      and(
        eq(stripeSubscriptions.scope, "team"),
        inArray(stripeSubscriptions.stackTeamId, deletionTeamIds),
      ),
    ));
    await tx.delete(stripeCustomers).where(or(
      and(
        eq(stripeCustomers.stackUserId, userId),
        isNull(stripeCustomers.stackTeamId),
      ),
      inArray(stripeCustomers.stackTeamId, deletionTeamIds),
    ));
    await tx
      .update(stripeSubscriptions)
      .set({ stackUserId: DELETED_ACCOUNT_ACTOR_ID, updatedAt: now })
      .where(and(
        eq(stripeSubscriptions.stackUserId, userId),
        eq(stripeSubscriptions.scope, "team"),
        isNotNull(stripeSubscriptions.stackTeamId),
        not(inArray(stripeSubscriptions.stackTeamId, deletionTeamIds)),
      ));
    await tx
      .update(stripeCustomers)
      .set({ stackUserId: DELETED_ACCOUNT_ACTOR_ID, updatedAt: now })
      .where(and(
        eq(stripeCustomers.stackUserId, userId),
        isNotNull(stripeCustomers.stackTeamId),
        not(inArray(stripeCustomers.stackTeamId, deletionTeamIds)),
      ));

    await tx.delete(cloudVmBillingGrants).where(or(
      and(
        eq(cloudVmBillingGrants.billingCustomerType, "user"),
        eq(cloudVmBillingGrants.billingCustomerId, userId),
      ),
      and(
        eq(cloudVmBillingGrants.billingCustomerType, "team"),
        inArray(cloudVmBillingGrants.billingCustomerId, deletionTeamIds),
      ),
    ));
    await tx.delete(cloudVmNotificationDeliveries).where(eq(cloudVmNotificationDeliveries.userId, userId));
    await tx.delete(cloudVmNotificationEvents).where(
      personalVmIds.length > 0
        ? or(eq(cloudVmNotificationEvents.userId, userId), inArray(cloudVmNotificationEvents.vmId, personalVmIds))
        : eq(cloudVmNotificationEvents.userId, userId),
    );
    await tx.delete(cloudVmUsageEvents).where(
      personalVmIds.length > 0
        ? or(
          eq(cloudVmUsageEvents.userId, userId),
          inArray(cloudVmUsageEvents.billingTeamId, deletionTeamIds),
          inArray(cloudVmUsageEvents.vmId, personalVmIds),
        )
        : or(eq(cloudVmUsageEvents.userId, userId), inArray(cloudVmUsageEvents.billingTeamId, deletionTeamIds)),
    );
    await tx.delete(cloudVmLeases).where(
      personalVmIds.length > 0
        ? or(eq(cloudVmLeases.userId, userId), inArray(cloudVmLeases.vmId, personalVmIds))
        : eq(cloudVmLeases.userId, userId),
    );
    await tx.delete(cloudVmSessions).where(
      personalVmIds.length > 0
        ? or(eq(cloudVmSessions.userId, userId), inArray(cloudVmSessions.vmId, personalVmIds))
        : eq(cloudVmSessions.userId, userId),
    );
    await deleteVmPublicationRowsForAccountDeletion(tx, userId);
    // These are the deleted personal/sole-member team scopes, excluding retained
    // shared teams. Include detached runtimes; billing no longer defines ownership.
    await tx.delete(cloudRuntimes).where(inArray(cloudRuntimes.ownerTeamId, deletionTeamIds));
    if (personalVmRows.length > 0) {
      await tx.delete(cloudVms).where(inArray(cloudVms.id, personalVmRows.map((vm) => vm.id)));
    }
    if (sharedTeamVmRows.length > 0) {
      await tx
        .update(cloudVms)
        .set({ userId: DELETED_ACCOUNT_ACTOR_ID, updatedAt: now })
        .where(inArray(cloudVms.id, sharedTeamVmRows.map((vm) => vm.id)));
    }
    await tx.delete(cloudVmBaseEvents).where(eq(cloudVmBaseEvents.userId, userId));
    await tx.delete(cloudVmBases).where(or(
      and(
        eq(cloudVmBases.scopeType, "user"),
        eq(cloudVmBases.scopeId, userId),
      ),
      and(
        eq(cloudVmBases.scopeType, "team"),
        inArray(cloudVmBases.scopeId, deletionTeamIds),
      ),
    ));
    await tx
      .update(cloudVmBases)
      .set({ createdByUserId: DELETED_ACCOUNT_ACTOR_ID, updatedAt: now })
      .where(eq(cloudVmBases.createdByUserId, userId));
    await tx
      .update(cloudVmBases)
      .set({ lastOpenedByUserId: null, updatedAt: now })
      .where(eq(cloudVmBases.lastOpenedByUserId, userId));
    await tx
      .update(cloudVmBaseGenerations)
      .set({ createdByUserId: DELETED_ACCOUNT_ACTOR_ID, updatedAt: now })
      .where(eq(cloudVmBaseGenerations.createdByUserId, userId));

    await tx.delete(devices).where(or(
      eq(devices.userId, userId),
      inArray(devices.teamId, deletionTeamIds),
    ));
    await tx.delete(modelPoolTenants).where(
      inArray(modelPoolTenants.teamId, deletionTeamIds),
    );
    await tx.delete(vaultCliAuthRequests).where(
      eq(vaultCliAuthRequests.userId, userId),
    );
    return {
      deletedRows: personalVmRows,
      deletedAtMs: now.getTime(),
      rewrittenIds: sharedTeamVmRows.map((vm) => vm.id),
    };
  });
  publishAccountDeletionVmSync(vmSync);
}

/** Best-effort machines-list publication after the deletion commits; a
 * failure here must never fail the account deletion. */
function publishAccountDeletionVmSync(vmSync: {
  readonly deletedRows: readonly Pick<CloudVmRow, "providerVmId" | "ownerTeamId" | "billingTeamId" | "userId">[];
  readonly deletedAtMs: number;
  readonly rewrittenIds: readonly string[];
}): void {
  try {
    // Hard-deleted personal rows: tombstone them at the deletion clock (the
    // rows are gone, so there is nothing to re-read).
    const byTeam = new Map<string, VmSyncOp[]>();
    for (const vm of vmSync.deletedRows) {
      if (!vm.providerVmId) continue;
      const teamId = vmSyncTeamId(vm);
      const op: VmSyncOp = { kind: "delete", id: vm.providerVmId, sourceUpdatedAtMs: vmSync.deletedAtMs };
      byTeam.set(teamId, [...(byTeam.get(teamId) ?? []), op]);
    }
    for (const [teamId, ops] of byTeam) void publishVmOps(teamId, ops);
    // Shared-team rows keep living with a rewritten creator: re-read and republish.
    void publishVmRowsById(vmSync.rewrittenIds);
  } catch (error) {
    console.error("[account] machines list publication skipped after deletion", error);
  }
}

function observedDestroyCleanupFromMetadata(
  providerMetadata: unknown,
): { readonly modelPlane?: true; readonly homeVolume?: string } | null {
  if (!providerMetadata || typeof providerMetadata !== "object" || Array.isArray(providerMetadata)) {
    return null;
  }
  const cleanup = (providerMetadata as Record<string, unknown>)[OBSERVED_DESTROY_CLEANUP_METADATA_KEY];
  if (!cleanup || typeof cleanup !== "object" || Array.isArray(cleanup)) return null;
  const marker = cleanup as Record<string, unknown>;
  const modelPlane = marker.modelPlane === true ? true : undefined;
  const homeVolume = typeof marker.homeVolume === "string" && marker.homeVolume.trim().length > 0
    ? marker.homeVolume.trim()
    : undefined;
  if (!modelPlane && !homeVolume) return null;
  return {
    ...(modelPlane ? { modelPlane } : {}),
    ...(homeVolume ? { homeVolume } : {}),
  };
}

function assertNoActivePhonePushDeliveryLease(
  rows: readonly { readonly deliveryLeaseUntil: Date | null }[],
  now: Date,
): void {
  const blockedUntilMs = rows.reduce(
    (maximum, row) => Math.max(
      maximum,
      row.deliveryLeaseUntil?.getTime() ?? 0,
    ),
    0,
  );
  if (blockedUntilMs <= now.getTime()) return;
  throw new AccountDeletionPhonePushDeliveryInProgressError(
    Math.max(1, Math.ceil((blockedUntilMs - now.getTime()) / 1_000)),
  );
}

async function accountDeletionScopeForUser(user: DeletableStackUser): Promise<{
  readonly teamIds: readonly string[];
  readonly retainedTeamBillingOwners: readonly RetainedTeamBillingOwner[];
}> {
  const listedTeams = await listAllStackTeams(user);
  const teams = uniqueStackTeams([
    stackTeamFromUnknown(user.selectedTeam),
    ...listedTeams.map(stackTeamFromUnknown),
  ]);
  const personalTeamIds: string[] = [];
  const retainedTeamBillingOwners: RetainedTeamBillingOwner[] = [];
  for (const team of teams) {
    const memberIds = await stackTeamMemberIds(team);
    if (!memberIds) {
      throw new Error(`Stack team membership is required for account deletion: ${team.id}`);
    }
    if (memberIds.length === 1 && memberIds[0] === user.id) {
      personalTeamIds.push(team.id);
      continue;
    }
    if (!memberIds.includes(user.id)) continue;
    const retainedOwnerId = memberIds.find((memberId) => memberId !== user.id);
    if (retainedOwnerId) {
      retainedTeamBillingOwners.push({
        stackTeamId: team.id,
        stackUserId: retainedOwnerId,
      });
    }
  }
  return {
    teamIds: uniqueNonEmptyStrings([user.id, ...personalTeamIds]),
    retainedTeamBillingOwners,
  };
}

async function listAllStackTeams(user: DeletableStackUser): Promise<readonly unknown[]> {
  if (typeof user.listTeams !== "function") {
    throw new Error("Stack team listing is required for account deletion");
  }

  const teams: unknown[] = [];
  const seenCursors = new Set<string>();
  const limit = 100;
  let cursor: string | undefined;
  do {
    const page = await user.listTeams({ cursor, limit });
    teams.push(...Array.from(page));
    const nextCursor = normalizedStackCursor(page.nextCursor);
    if (!nextCursor) break;
    if (seenCursors.has(nextCursor)) {
      throw new Error("Stack team pagination looped during account deletion");
    }
    seenCursors.add(nextCursor);
    cursor = nextCursor;
  } while (true);
  return teams;
}

function stackTeamFromUnknown(value: unknown): AccountDeletionStackTeam | null {
  if (!value || typeof value !== "object") return null;
  const id = (value as { readonly id?: unknown }).id;
  if (typeof id !== "string" || !id.trim()) return null;
  const listUsers = (value as { readonly listUsers?: unknown }).listUsers;
  return {
    id: id.trim(),
    listUsers: typeof listUsers === "function"
      ? async (options) => await listUsers.call(value, options)
      : undefined,
  };
}

async function stackTeamMemberIds(team: AccountDeletionStackTeam): Promise<readonly string[] | null> {
  if (typeof team.listUsers !== "function") return null;
  const members: unknown[] = [];
  const seenCursors = new Set<string>();
  const limit = 100;
  let cursor: string | undefined;
  do {
    const page = await team.listUsers({ cursor, limit });
    members.push(...Array.from(page));
    const nextCursor = normalizedStackCursor(page.nextCursor);
    if (!nextCursor) break;
    if (seenCursors.has(nextCursor)) {
      throw new Error(`Stack team ${team.id} membership pagination looped`);
    }
    seenCursors.add(nextCursor);
    cursor = nextCursor;
  } while (true);
  return uniqueNonEmptyStrings(members.flatMap((member) => {
    if (!member || typeof member !== "object") return [];
    const id = (member as { readonly id?: unknown }).id;
    return typeof id === "string" ? [id] : [];
  }));
}

function normalizedStackCursor(value: string | null | undefined): string | undefined {
  const cursor = value?.trim();
  return cursor ? cursor : undefined;
}

function uniqueStackTeams(values: readonly (AccountDeletionStackTeam | null)[]): readonly AccountDeletionStackTeam[] {
  const teams = new Map<string, AccountDeletionStackTeam>();
  for (const team of values) {
    if (!team) continue;
    const existing = teams.get(team.id);
    if (!existing || (typeof existing.listUsers !== "function" && typeof team.listUsers === "function")) {
      teams.set(team.id, team);
    }
  }
  return [...teams.values()];
}

function uniqueNonEmptyStrings(values: readonly (string | null | undefined)[]): readonly string[] {
  return [...new Set(values.map((value) => value?.trim()).filter((value): value is string => !!value))];
}

const SENSITIVE_ERROR_TEXT =
  /(Bearer\s+\S+|eyJ[A-Za-z0-9_-]*\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+|srt_[A-Za-z0-9_-]+|sk-[A-Za-z0-9_-]{8,})/g;

function logAccountDeleteError(label: string, error: unknown): void {
  console.error(label, sanitizedErrorSummary(error));
}

function sanitizedErrorSummary(error: unknown): string {
  const name =
    error && typeof error === "object" && typeof (error as { name?: unknown }).name === "string"
      ? (error as { name: string }).name
      : typeof error;
  const message =
    error && typeof error === "object" && typeof (error as { message?: unknown }).message === "string"
      ? (error as { message: string }).message
      : String(error);
  return `${name}: ${message.replace(SENSITIVE_ERROR_TEXT, "[redacted]")}`;
}
