/**
 * VM lifecycle endpoints. Each handler names the caller and the resource,
 * proves scope and ownership (handlers/common.ts), and only then calls the
 * upstream client, which does not compile without those proofs.
 *
 * The provider has no stop, resume or fork operation, so:
 * - start: the provider's start (it boots a stopped VM and resumes a paused one);
 * - resume: the provider's start, only for a paused VM;
 * - stop: a `poweroff` inside the guest (the provider leaves a VM powered off
 *   from inside stopped and does not restart it);
 * - fork: a snapshot of the source, then a create from that snapshot, then
 *   deleting the snapshot. Not atomic; see `forkVm` below.
 */
import { HttpApiBuilder } from "@effect/platform";
import { creationResult, issueCreation } from "./generated-creation.ts";
import { cancelCreationAs, continueCancellation } from "./creation-cancellation.ts";
import { endOverServiceCreations } from "./over-service-creations.ts";
import { scopedCreationKey, scopedForkSnapshotKey } from "../auth/idempotency-key.ts";
import { acquireForkSnapshot } from "./fork-capture.ts";
import { cleanupForkSnapshot } from "./fork-snapshot-cleanup.ts";
import { recoverWithdrawnImage } from "./image-recovery.ts";
import { replayVm } from "./replay-vm.ts";
import { retireVm } from "./retire.ts";
import { setVmIdleTimeout } from "./idle-timeout.ts";
import { VmInstanceIdentity } from "../api/instance-identity.ts";
import { INSTANCE_IDENTITY_SCHEME } from "../../../../libs/vm-instance-identity/src/identity.ts";
import { name, type Named } from "@gdp-ts/core";
import { Cause, Clock, Effect, Either, Exit, Fiber, FiberRef, Option, Schema } from "effect";
import { idempotent, requestFingerprint } from "./idempotency.ts";
import type { VmCreationProbe, RetainedVmCreation } from "../domain/vm-creation.ts";
import { CREATE_SEND_GRACE_MS, createSendOpen, type IdempotencyProgress, type ForkCaptureProgress } from "../limits/ledger.ts";
import { resizeVm } from "./resize.ts";
import { toVm } from "./vm-view.ts";
import { replaceVmHttpsProxy } from "./https-proxies.ts";
import { allowVmPublicEgress, getVmPublicEgress, revokeVmPublicEgress } from "./public-egress.ts";
import { VmImageList } from "../api/images.ts";
import { visibleVmImages, vmImageAllowed, vmImageEvidenceOf, type VmImageAllowed } from "../proofs/vm-image.ts";
import { CmuxVmApi, CreatedVm, Vm, VmList, type CreateVmRequest, type ForkVmRequest, type VmState } from "../api.ts";
import { OwnershipStore, ownershipConflictOf } from "../db/stores.ts";
import { afterResponse, StoreError } from "../db/sql.ts";
import { MeshStore, type MeshMemberRow } from "../db/mesh.ts";
import { MeshConfig } from "../mesh/config.ts";
import { UpstreamMesh } from "../upstream/mesh.ts";
import { agentBudgetAllows, agentSlotOwner, agentStartAllows, ciSizeAllowed, revokeVmClientSessions, withAgentLabels, withRunCap } from "./agent-sandboxes.ts";
import { actorRef, carriesRequiredLabels, CurrentPrincipal, type Principal } from "../domain/principal.ts";
import {
  badRequest,
  conflict,
  Forbidden,
  missingScope,
  NotFound,
  ForkIncomplete,
  PaymentRequired,
  QuotaExceeded,
  snapshotNotFound,
  unavailable,
  vmNotFound,
  type BadRequest,
  Conflict,
  ServiceUnavailable,
} from "../errors.ts";
import { newSnapshotId, newVmId, parseMeshId, parseSnapshotId, parseVmId, TenantId, type MeshId, type SnapshotId, type VmId } from "../lib/ids.ts";
import { logTimedEvent, timedPhase, type TimedPhases } from "../lib/timing.ts";
import { UpstreamTime } from "../upstream/timing.ts";
import { TenantLimits } from "../limits/service.ts";
import { resolveIdleTimeout, TenantPolicy } from "../policy.ts";
import { keyHasScope, type KeyHasScope } from "../proofs/key-has-scope.ts";
import { vmNetworkAllowed, vmNetworkEvidenceOf, type VmNetworkAllowed } from "../proofs/vm-network.ts";
import { tenantMayCreate, type TenantMayCreate } from "../proofs/tenant-may-create.ts";
import { tenantDeletedVm, tenantOwnsMesh, tenantOwnsSnapshot, tenantOwnsVm, visitOwnedVms, type TenantOwnsResource } from "../proofs/tenant-owns-resource.ts";
import { CREATE_EDGE_RULE_MISSING, CREATE_EDGE_RULE_PENDING, CREATE_PAST_DEADLINE, CREATE_QUEUE_FULL, UpstreamClient, UpstreamError, type SizeRequest, type StartSlot } from "../upstream/client.ts";
import { ORPHAN_MIN_AGE_MS } from "../upstream/orphan-sweep.ts";
import { audited, auditableVmId, dependencyDown, withCaller, withOwnedVm } from "./common.ts";
import { meshEnabledFor } from "./mesh.ts";

/** Provider failures on an existing VM: 404 means the VM is gone; 409 is the given conflict; the rest is ours. */
const onVm =
  (conflictMessage: string) =>
  (error: UpstreamError): NotFound | Conflict | ServiceUnavailable =>
    error.status === 404 ? vmNotFound() : error.status === 409 ? conflict(conflictMessage) : unavailable(error);

/** Provider failures reading a VM: 404 means it is gone; anything else is ours. */
const onRead = (error: UpstreamError): NotFound | ServiceUnavailable => (error.status === 404 ? vmNotFound() : unavailable(error));

/** The 503's dependency name for a create the provider refused for room; read by the platform, so it never changes. */
export const CAPACITY_FULL_DEPENDENCY = "vm-provider.capacityFull";

/** Provider failures on a create. */
const onCreate = (error: UpstreamError): BadRequest | Conflict | NotFound | QuotaExceeded | ServiceUnavailable => {
  // The key's ledger refused the create intent for good: a 503 here was retried by the platform until create_overdue
  // (staging 2026-11-27, ask-6b8661d57a). The same key can never get past it, so the answer says so, once.
  const refused = finalCreateRefusal(error.operation);
  if (refused !== undefined)
    return new Conflict({ message: `This VM creation's record refuses this attempt (${refused}); retrying this Idempotency-Key never creates it`, code: "creation.intent_refused" });
  // The provider create queue had no slot within the create's budget (limits/create-admission.ts): nothing was sent,
  // and the same key's retry is welcome. Named, so the platform's line says why instead of "(no response)".
  // It carries the estimated wait and how many are ahead, so a client can say "starting, N ahead" instead of failing.
  if (error.operation === CREATE_QUEUE_FULL) {
    const refused = unavailable(`vm-provider.${CREATE_QUEUE_FULL}`);
    return error.queue === undefined ? refused : new ServiceUnavailable({ message: refused.message, retryAfterMs: error.queue.retryAfterMs, ...(error.queue.ahead === undefined ? {} : { queueAhead: Math.max(0, Math.round(error.queue.ahead)) }) });
  }
  // The create's own deadline (x-cmux-create-deadline, less the margin) has passed: nothing was sent, and no retry under
  // that deadline can finish. Its own name, so the platform fails the create at once instead of retrying it
  // (cmux-platform vmapi/CloudProvider.ts createPastDeadline). Still a 503: a platform from before the name retries it
  // as it did createQueueFull.
  if (error.operation === CREATE_PAST_DEADLINE) return unavailable(`vm-provider.${CREATE_PAST_DEADLINE}`);
  // The VM this key's create took over had none of its TLS edge rule and was deleted (upstream/live-create.ts
  // CREATE_EDGE_RULE_MISSING). Named, so the platform sends the create once more under a fresh key, never this one.
  if (error.operation === CREATE_EDGE_RULE_MISSING) return unavailable(`vm-provider.${CREATE_EDGE_RULE_MISSING}`);
  // The VM it took over has no rule yet but its create may still be finishing (CREATE_EDGE_RULE_PENDING): kept, and the
  // same key's retry is welcome; it reads the rule again and deletes the VM only once that create is past its time.
  if (error.operation === CREATE_EDGE_RULE_PENDING) return unavailable(`vm-provider.${CREATE_EDGE_RULE_PENDING}`);
  // The provider had no room (its start queue, its hosts or the team's network full) and made nothing: named in fixed
  // words, so the platform can place the machine on another provider at once (src/server/cloud/vmapi/CloudProvider.ts).
  if (error.kind === "capacity_overloaded") return unavailable(CAPACITY_FULL_DEPENDENCY);
  // The source snapshot expired upstream after it was recorded.
  if (error.status === 404) return snapshotNotFound();
  if (error.status === 400) return badRequest("The VM could not be created as asked (check its snapshot and sizes)");
  if (error.status === 409) return conflict("No capacity is available for a new VM right now; retry later");
  if (error.status === 429) return new QuotaExceeded({ message: "VM capacity is exhausted for now; retry later", retryAfterSeconds: 60, budget: "capacity" });
  return unavailable(error);
};

const forbidAllowlisted = (principal: Principal) =>
  principal.resourceAllowlist === null
    ? Effect.void
    : Effect.fail(new Forbidden({ message: "A key limited to specific resources cannot create VMs" }));

/** A service key (cx-b4h.13) creates only VMs that carry its labels, e.g. role=chief. */
const requireServiceLabels = (principal: Principal, labels: Readonly<Record<string, string>>) =>
  carriesRequiredLabels(principal, labels)
    ? Effect.void
    : Effect.fail(
        new Forbidden({
          message: `This service key creates only VMs labelled ${Object.entries(principal.requiredLabels ?? {})
            .map(([key, value]) => `${key}=${value}`)
            .join(", ")}`,
        }),
      );

const idleOrFail = (principal: Principal, requested: number | undefined) =>
  Effect.flatMap(TenantPolicy, (policy) => {
    const idle = resolveIdleTimeout(policy, principal.tenantId, requested);
    return idle.ok ? Effect.succeed(idle.seconds) : Effect.fail(badRequest(idle.message));
  });

const sortedLabels = (labels: Readonly<Record<string, string>> | undefined) =>
  labels === undefined ? null : Object.fromEntries(Object.entries(labels).sort(([a], [b]) => (a < b ? -1 : 1)));

/** Everything a create and a fork need to make one VM. */
interface NewVm {
  readonly displayName: string | null;
  readonly labels: Readonly<Record<string, string>>;
  readonly idleTimeoutSeconds: number;
  readonly maxRunSeconds: number | undefined;
  readonly autoDeleteSeconds: number | undefined;
  readonly ttlSeconds: number | undefined;
  readonly size: SizeRequest | undefined;
  /** `x-cmux-create-priority: background`: a create no one is waiting on (a spare), queued behind everyone else's. */
  readonly background?: boolean;
  /** `x-cmux-create-deadline` (epoch ms): when the caller stops waiting; the create's wait for a provider slot spans it. */
  readonly deadlineAt?: number;
}

/**
 * Asks for a create slot: billing first (402), then the tenant's VM quota
 * (429). Runs `k` with the proof and releases the slot afterwards, by which
 * time a created VM is counted in the ownership table.
 */
const withCreateSlot = <C, A, E, R>(caller: Named<C, Principal>, scope: KeyHasScope<C, "vm:write">, k: (proof: TenantMayCreate<C, "vm">) => Effect.Effect<A, E, R>, resume?: { readonly key: string; readonly vmId: string }) =>
  Effect.gen(function* () {
    const ask = tenantMayCreate(caller, "vm", resume).pipe(Effect.mapError(unavailable));
    let decision = yield* ask;
    // At the limit, a service's creates that are over give their slots back, and the slot is asked for once more.
    if (decision._tag === "over_quota" && (yield* endOverServiceCreations(caller, scope, decision.limit)) > 0) decision = yield* ask;
    if (decision._tag === "not_entitled") {
      return yield* Effect.fail(new PaymentRequired({ message: "This team's plan does not include VMs" }));
    }
    if (decision._tag === "over_quota") {
      return yield* Effect.fail(
        new QuotaExceeded({
          message: `This team already has its limit of ${decision.limit} VMs; delete one first`,
          retryAfterSeconds: 60,
          budget: "vms",
        }),
      );
    }
    const limits = yield* TenantLimits;
    return yield* k(decision.proof).pipe(Effect.ensuring(limits.release(caller.value.tenantId, decision.proof.reservationId)));
  });

/**
 * Once a VM has its tombstone, the creation intent that made it gives up its quota slot: a cancelled intent
 * settles its cancellation, any other unfinished one settles as finished (the tombstone is its outcome), and a
 * fork's intermediate snapshot is cleaned up. Both settlements are idempotent, so a retried delete never frees
 * a slot twice; a deleted committed VM whose intent already finished changes nothing.
 */
const settleDeletedCreation = <C>(caller: Named<C, Principal>, scope: KeyHasScope<C, "vm:write">, vmId: string) =>
  Effect.gen(function* () {
    const tenantId = caller.value.tenantId;
    const key = yield* (yield* OwnershipStore).creationKey(tenantId, vmId).pipe(Effect.mapError(unavailable));
    const limits = yield* TenantLimits;
    // A deleted VM, or its cancelled create, no longer counts against an agent key's budget. Best effort: the
    // delete already happened, and a slot left behind lapses on its own.
    yield* limits.forgetAgentVm(tenantId, vmId, key).pipe(Effect.ignore);
    if (key === null) return;
    const progress = (yield* limits.inspect(tenantId, key).pipe(Effect.mapError(unavailable)))?.progress;
    if ((progress?.phase !== "creating" && progress?.phase !== "cancelled") || progress.vmId !== vmId) return;
    const settle = progress.phase === "cancelled" || progress.cancelRequested === true ? limits.settleCancellation : limits.settleCreation;
    yield* settle(tenantId, key, vmId).pipe(Effect.mapError(unavailable));
    if (progress.snapshotId !== undefined) yield* cleanupForkSnapshot(caller, scope, progress.snapshotId);
  });

/**
 * Creates the VM upstream (tagged with the tenant), grows it to the requested
 * size, and records it in the ownership table. Keyed creates retain an intent
 * and quota slot before I/O; retries recover the same allocation. Requests
 * without a client key receive a server-issued recovery handle. A failed grow
 * records the VM uncommitted.
 */
const createRecorded = <C, S, M = never>(
  caller: Named<C, Principal>,
  spec: NewVm,
  proofs: {
    readonly mayCreate: TenantMayCreate<C, "vm">;
    readonly scope: KeyHasScope<C, "vm:write">;
    readonly network?: VmNetworkAllowed<C>;
    readonly image?: VmImageAllowed<C>;
    readonly source?: { readonly snapshot: Named<S, SnapshotId>; readonly owns: TenantOwnsResource<C, S> };
    readonly mesh?: MeshToJoin<C, M>;
  },
  attempt: { readonly key: string; readonly prior: IdempotencyProgress | null; readonly snapshotId?: string; readonly entered?: number; readonly holder?: string },
) =>
  Effect.gen(function* () {
    const started = yield* Clock.currentTimeMillis;
    // Where this create's time goes, logged once as vm_create when it reached the provider (success or failure).
    const phases: TimedPhases = {};
    return yield* createRecordedTimed(caller, spec, proofs, attempt, phases).pipe(
      Effect.onExit((exit) => "recoverMs" in phases || "verifyImageMs" in phases || "admitWaitMs" in phases || "createMs" in phases
        ? Effect.flatMap(Clock.currentTimeMillis, (at) => logTimedEvent("vm_create", vmCreateLine(phases, {
            ok: Exit.isSuccess(exit), enteredAt: attempt.entered ?? started, preMs: started - (attempt.entered ?? started),
            totalMs: at - (attempt.entered ?? started), meshId: proofs.mesh?.mesh.value ?? null, failure: createFailureOf(exit, providerFailures.get(phases)),
          })))
        : Effect.void),
    );
  });

/** The create path's UpstreamError, by its phases, kept before it is mapped to the API error the caller gets. */
const providerFailures = new WeakMap<TimedPhases, UpstreamError>();

/**
 * Which step failed a create, for its vm_create line: the UpstreamError's operation (an internal name, never provider
 * text) and the provider's HTTP status, kept before onCreate maps it, or else the error's tag. Production 2026-11-28 17:25-17:55Z logged 111 admitted
 * creates failing in under a second with no field naming why; the send fence (createSendUncertain) was read off code.
 */
const createFailureOf = (exit: Exit.Exit<unknown, unknown>, provider: UpstreamError | undefined): { readonly step: string; readonly status: number | null } | null => {
  if (Exit.isSuccess(exit)) return null;
  if (provider !== undefined) return { step: provider.operation, status: provider.status };
  const failure = Cause.failureOption(exit.cause);
  if (Option.isNone(failure)) return { step: Cause.isInterruptedOnly(exit.cause) ? "interrupted" : "defect", status: null };
  const error = failure.value;
  if (error instanceof UpstreamError) return { step: error.operation, status: error.status };
  const tag = typeof error === "object" && error !== null ? Reflect.get(error, "_tag") : undefined;
  // A 503 after the provider call (the grow, the journal fence or the ownership write of a found VM) carries its
  // dependency's name in its message (errors.ts unavailable). Staging 2026-11-29 06:25-06:28Z: 9 retries that found
  // their cut create's VM failed in 0.4-17 s with failedStep "ServiceUnavailable" only, so no line said which step.
  const dependency = tag === "ServiceUnavailable" ? FAILED_DEPENDENCY.exec(String(Reflect.get(Object(error), "message")))?.slice(1) : undefined;
  if (dependency?.[0] !== undefined) return { step: dependency[0], status: dependency[1] === undefined ? null : Number(dependency[1]) };
  return { step: typeof tag === "string" ? tag : "unknown", status: null };
};
/** The dependency name and its HTTP status at the end of a ServiceUnavailable message (errors.ts dependencyOf). */
const FAILED_DEPENDENCY = /\(([A-Za-z][A-Za-z0-9._-]{0,63})(?: \((?:HTTP (\d{3})|no response)\))?\)$/;

/**
 * The vm_create line: one per create that reached the provider. A phase that made no provider call is null
 * (recoverMs and verifyImageMs for a caller whose creates send no read first, verifyImageMs without an approved image,
 * createMs when the VM was recovered, resizeMs without a grow: the VM booted at the size asked). `imageVariant` says
 * which snapshot of an approved image booted: "large" (the one baked at the size asked), "base", or "unlisted" (a retry
 * that recovered a VM from a snapshot its entry no longer lists); null without one. `oversized`: a large boot answered
 * bigger than was asked and was refused. `admit*` (only with the provider create queue on, limits/create-admission.ts):
 * how long the create waited for a send slot, the creates sent and waiting when it was answered, and, on a refusal,
 * `admission` (queue_full or wait_expired) with the estimated wait; a refused create has no createMs.
 * Why a sent create failed, numbers and fixed tokens only: `failStatus` the provider's HTTP status ("none": no answer),
 * `failKind` its classification (capacity_overloaded), `createCut` given up unanswered at CREATE_SEND_TIMEOUT_MS, and
 * `send` what the provider answered the POST (live-http.ts CallTrail: first status and ms, a cut's timeout or network
 * error, a 202's polls). A recovered create keeps the failure it recovered from. `growStartReads`: the reads a VM found
 * at its slug took to run before its disk grow, `growFoundState` the state it was found in when not running and
 * `growStarted` whether the grow started it (live-create.ts grow).
 * A failed create also names the step that failed: `failedStep` (createSendUncertain, createQueueFull, createVm, ...)
 * and `failedStatus`, including a failure before any provider call.
 */
const vmCreateLine = (phases: TimedPhases, request: { readonly ok: boolean; readonly enteredAt: number; readonly preMs: number; readonly totalMs: number; readonly meshId: string | null; readonly failure: ReturnType<typeof createFailureOf> }) => ({
  vmId: phases["vmId"] ?? null,
  ok: request.ok,
  recovered: phases["recovered"] ?? null,
  enteredAt: request.enteredAt,
  preMs: request.preMs,
  recoverMs: phases["recoverMs"] ?? null,
  verifyImageMs: phases["verifyImageMs"] ?? null,
  imageVariant: phases["imageVariant"] ?? null,
  oversized: phases["oversized"] ?? false,
  ...("admitWaitMs" in phases ? {
    admitWaitMs: phases["admitWaitMs"], admitQueueMs: phases["admitQueueMs"] ?? null,
    admitInFlight: phases["admitInFlight"] ?? null, admitQueued: phases["admitQueued"] ?? null,
    ...(phases["admission"] === undefined ? {} : { admission: phases["admission"], admitRetryAfterMs: phases["admitRetryAfterMs"] ?? null, admitAhead: phases["admitAhead"] ?? null }),
    ...(phases["admitLimit"] === undefined ? {} : { admitLimit: phases["admitLimit"], admitSoftMs: phases["admitSoftMs"] ?? null }),
  } : {}),
  createMs: phases["createMs"] ?? null,
  ...("send" in phases ? { send: phases["send"] } : {}),
  ...("failStatus" in phases ? { failStatus: phases["failStatus"], ...(phases["failKind"] === undefined ? {} : { failKind: phases["failKind"] }), createCut: phases["createCut"] ?? false } : {}),
  recoverAfterMs: phases["recoverAfterMs"] ?? null,
  resizeMs: phases["resizeMs"] ?? null,
  ...("growStartReads" in phases ? { growStartReads: phases["growStartReads"] } : {}),
  ...("growFoundState" in phases ? { growFoundState: phases["growFoundState"], growStarted: phases["growStarted"] ?? false } : {}),
  recordMs: phases["recordMs"] ?? null,
  ...("recordConflict" in phases ? { recordConflict: phases["recordConflict"] } : {}),
  meshAtCreate: request.meshId !== null,
  ...(request.meshId === null ? {} : { meshId: request.meshId, meshJoined: phases["meshJoined"] ?? false, memberMs: phases["memberMs"] ?? null }),
  providerTotalMs: phases["providerTotalMs"] ?? null,
  providerTimingsMs: phases["providerTimingsMs"] ?? null,
  totalMs: request.totalMs,
  ...(request.failure === null ? {} : { failedStep: request.failure.step, failedStatus: request.failure.status }),
});

/** A mesh of the caller's tenant that a create joins, with the proofs an attach of an existing VM needs. */
interface MeshToJoin<C, M> {
  readonly mesh: Named<M, MeshId>;
  readonly owns: TenantOwnsResource<C, M>;
  readonly scope: KeyHasScope<C, "mesh:write">;
}

const createRecordedTimed = <C, S, M>(
  caller: Named<C, Principal>,
  spec: NewVm,
  proofs: {
    readonly mayCreate: TenantMayCreate<C, "vm">;
    readonly scope: KeyHasScope<C, "vm:write">;
    readonly network?: VmNetworkAllowed<C>;
    readonly image?: VmImageAllowed<C>;
    readonly source?: { readonly snapshot: Named<S, SnapshotId>; readonly owns: TenantOwnsResource<C, S> };
    readonly mesh?: MeshToJoin<C, M>;
  },
  attempt: { readonly key: string; readonly prior: IdempotencyProgress | null; readonly snapshotId?: string; readonly holder?: string },
  phases: TimedPhases,
) =>
  Effect.gen(function* () {
    const upstream = yield* UpstreamClient;
    const store = yield* OwnershipStore;
    const policy = yield* TenantPolicy;
    const parsed = (attempt.prior?.phase === "creating" || attempt.prior?.phase === "capturing") ? parseVmId(attempt.prior.vmId) : Option.some(newVmId());
    if (Option.isNone(parsed)) return yield* Effect.fail(unavailable());
    const cmuxId = parsed.value;
    phases["vmId"] = cmuxId;
    const createdBy = (attempt.prior?.phase === "creating" || attempt.prior?.phase === "capturing") ? attempt.prior.createdBy : actorRef(caller.value.actor);
    const limits = yield* TenantLimits;
    const createdAt = attempt.prior?.phase === "capturing" ? new Date(attempt.prior.createdAt) : new Date(yield* Clock.currentTimeMillis);
    let intent: RetainedVmCreation | undefined = attempt.prior?.phase === "creating" ? attempt.prior.intent : undefined;
    const dispatch = attempt.prior?.phase === "creating" ? attempt.prior.dispatch : { state: "ready" as const, token: crypto.randomUUID() };
    const priorSendFence = Effect.gen(function* () {
      // A recorded allocation is never sent again. Nothing at its exact slug may only be propagation until the
      // send's grace window has passed; after it, the recorded upstream id is checked before the VM counts as gone.
      if (attempt.prior?.phase === "creating") {
        const recorded = yield* store.allocationStatus(caller.value.tenantId, cmuxId).pipe(Effect.mapError(() => new UpstreamError({ operation: "createFence", status: null })));
        if (recorded !== "absent") {
          const sent = attempt.prior.dispatch, now = yield* Clock.currentTimeMillis;
          const settled = recorded === "pending" && sent !== undefined && (sent.state !== "sent" || (sent.at !== undefined && now - sent.at >= CREATE_SEND_GRACE_MS));
          return yield* Effect.fail(new UpstreamError({ operation: settled ? "createGone" : "createSendUncertain", status: null }));
        }
      }
    });
    const journal = {
      active: limits.creationActive(caller.value.tenantId, attempt.key, cmuxId).pipe(
        Effect.mapError(() => new UpstreamError({ operation: "createFence", status: null })),
        Effect.flatMap((active) => active ? Effect.void : Effect.fail(new UpstreamError({ operation: "createCancelled", status: null }))),
      ),
      checkSend: () => Effect.gen(function* () {
        yield* priorSendFence;
        // The read-only half of beginCreateSend's gate, before the provider create slot is taken (live-create.ts): a
        // retry whose send the gate would refuse answers createSendUncertain at once and holds no slot. Production
        // 2026-11-28 17:25-17:55Z: 111 of 153 admitted creates failed here within a second of taking a slot, behind 35
        // provider sends cut at 45 s, while people's creates were refused queue_full.
        const record = yield* limits.inspect(caller.value.tenantId, attempt.key).pipe(Effect.mapError(() => new UpstreamError({ operation: "createFence", status: null })));
        if (!createSendOpen(record, cmuxId, yield* Clock.currentTimeMillis)) return yield* Effect.fail(new UpstreamError({ operation: "createSendUncertain", status: null }));
      }),
      beginSend: () => Effect.gen(function* () {
        yield* priorSendFence;
        const token = crypto.randomUUID();
        const allowed = yield* limits.beginCreateSend(caller.value.tenantId, attempt.key, cmuxId, token).pipe(Effect.mapError(() => new UpstreamError({ operation: "createFence", status: null })));
        if (!allowed) return yield* Effect.fail(new UpstreamError({ operation: "createSendUncertain", status: null }));
        return token;
      }),
      rejected: (token: string) => limits.rejectCreateSend(caller.value.tenantId, attempt.key, cmuxId, token).pipe(Effect.mapError(() => new UpstreamError({ operation: "createSendReceipt", status: null }))),
      context: attempt.prior?.phase === "creating" ? attempt.prior.context : null,
      // Minted above, not resumed: no attempt before this request can have sent a create for this id's slug.
      minted: attempt.prior?.phase !== "creating" && attempt.prior?.phase !== "capturing",
      source: attempt.prior?.phase === "creating" ? attempt.prior.intent?.probe.source ?? null : null,
      request: attempt.prior?.phase === "creating" ? attempt.prior.intent?.probe.request ?? null : null,
      sentAt: attempt.prior?.phase === "creating" && attempt.prior.dispatch?.state === "sent" ? attempt.prior.dispatch.at ?? null : null,
      beforeSend: (context: string, probe: VmCreationProbe) => {
        intent ??= { receipt: attempt.prior?.phase === "capturing" ? attempt.prior.receipt : { id: cmuxId, displayName: spec.displayName, labels: spec.labels, idleTimeoutSeconds: spec.idleTimeoutSeconds,
          ...(proofs.image === undefined ? {} : { bootImage: vmImageEvidenceOf(proofs.image).receipt }),
          ...(proofs.network === undefined ? {} : { initialNetwork: vmNetworkEvidenceOf(proofs.network).receipt }),
        }, probe, floors: spec.size ?? {}, createdAt: createdAt.toISOString() };
        return limits.advance(caller.value.tenantId, attempt.key, { phase: "creating", vmId: cmuxId, reservationId: proofs.mayCreate.reservationId, context, createdBy, intent, ...(dispatch === undefined ? {} : { dispatch }), ...(attempt.snapshotId === undefined ? {} : { snapshotId: attempt.snapshotId }) }, attempt.holder).pipe(
          // Name the ledger's refusal (claim expired, intent changed, reservation expired, ...): an anonymous
          // "persistCreateIntent (no response)" 503 left staging creates retrying blind until create_overdue.
          Effect.tapError((e) => Effect.logWarning("create_intent_refused", { vmId: cmuxId, reason: createIntentRefusal(e) })),
          Effect.mapError((e) => new UpstreamError({ operation: `persistCreateIntent: ${createIntentRefusal(e)}`, status: null })),
        );
      },
    };
    const attempted = yield* upstream
      .createVm(
        caller,
        {
          cmuxId,
          createdBy,
          idleTimeoutSeconds: spec.idleTimeoutSeconds,
          ...(spec.maxRunSeconds === undefined ? {} : { maxRunSeconds: spec.maxRunSeconds }),
          ...(spec.autoDeleteSeconds === undefined ? {} : { autoDeleteSeconds: spec.autoDeleteSeconds }),
          ...(spec.ttlSeconds === undefined ? {} : { ttlSeconds: spec.ttlSeconds }),
          ...(spec.size === undefined ? {} : { size: spec.size }),
          environment: policy.environment,
          ...(caller.value.actor.kind === "service" && policy.createsWithoutReads(caller.value.actor.serviceId) ? { withoutReads: true } : {}),
          ...(spec.background === true ? { background: true } : {}),
          ...(spec.deadlineAt === undefined ? {} : { deadlineAt: spec.deadlineAt }),
          journal,
          phases,
        },
        proofs,
      )
      .pipe(Effect.either);
    if (Either.isLeft(attempted)) {
      const error = attempted.left;
      providerFailures.set(phases, error);
      if (error.operation === "createGone") {
        // The uncommitted VM was deleted provider-side (e.g. by autoDeleteSeconds) only if its recorded id is gone
        // too; any other answer keeps it pending. Then tombstone it and settle its intent once, so the retry
        // answers like any deleted allocation and nothing new is created.
        const vanished = yield* name(cmuxId, (vm) => Effect.gen(function* () {
          const owns = yield* tenantOwnsVm(caller, vm).pipe(Effect.mapError(unavailable));
          if (owns === null) return false;
          return yield* upstream.getVmForWrite(vm, { owns, scope: proofs.scope }).pipe(
            Effect.as(false),
            Effect.catchAll((failure) => failure.status === 404 ? Effect.succeed(true) : Effect.fail(unavailable(failure))),
          );
        }));
        if (!vanished) return yield* Effect.fail(unavailable());
        yield* store.markDeleted(caller.value.tenantId, "vm", cmuxId, new Date(yield* Clock.currentTimeMillis)).pipe(Effect.mapError(unavailable));
        yield* settleDeletedCreation(caller, proofs.scope, cmuxId);
        return yield* Effect.fail(vmNotFound());
      }
      return yield* Effect.fail(proofs.image !== undefined && (error.status === 400 || error.status === 404) ? unavailable(error) : onCreate(error));
    }
    const created = attempted.right;
    const grown = spec.size === undefined ? Either.right(created.vm) : yield* Effect.either(created.grow(spec.size));
    const record = (committed: boolean) => journal.active.pipe(Effect.zipRight(store.record({
      tenantId: caller.value.tenantId,
      kind: "vm",
      cmuxId,
      upstreamId: created.upstreamId,
      createdBy,
      createdAt: intent === undefined ? createdAt : new Date(intent.createdAt),
      ...(intent === undefined ? {} : { creation: { key: attempt.key, receipt: intent.receipt } }),
      displayName: spec.displayName,
      labels: spec.labels,
      ...(committed ? {} : { committed: false }),
    })));
    // A record that wrote nothing because the id is already recorded otherwise (stores.ts OwnershipConflict) can never
    // pass on a retry of this key: the row is fixed. It is named on the vm_create line (`recordConflict`, column names
    // only) and answered as the key's final refusal (409 creation.intent_refused, which the platform stops retrying at
    // once), or as a deleted VM for a tombstoned row. Any other store failure stays a retryable 503.
    const noteConflict = (error: StoreError) => Effect.gen(function* () {
      const fields = ownershipConflictOf(error);
      if (fields === undefined) return undefined;
      phases["recordConflict"] = fields.join(",");
      yield* Effect.logWarning("ownership_record_conflict", { vmId: cmuxId, fields: fields.join(","), resumed: attempt.prior?.phase === "creating" });
      return fields;
    });
    const recordRefusal = (error: StoreError) => Effect.map(noteConflict(error), (fields) =>
      fields === undefined ? unavailable(error)
        : fields.includes("deleted") ? vmNotFound()
        : new Conflict({ message: "This VM creation's record refuses this attempt (recorded allocation differs); retrying this Idempotency-Key never creates it", code: "creation.intent_refused" }));
    if (Either.isLeft(grown)) {
      // Recorded but uncommitted: the owner can list and delete it while the intent keeps its quota slot;
      // only a same-key retry or reconcile that reaches the floors commits it. A failed write leaves the intent.
      yield* timedPhase(phases, "recordMs", record(false)).pipe(Effect.tapError((error) => error instanceof StoreError ? noteConflict(error) : Effect.void), Effect.ignore);
      return yield* Effect.fail(grown.left.status === 429
        ? new QuotaExceeded({ message: "VM capacity is exhausted for now; retry later", retryAfterSeconds: 60, budget: "capacity" })
        : unavailable(grown.left));
    }
    yield* timedPhase(phases, "recordMs", record(true)).pipe(Effect.catchAll((error) => error instanceof StoreError ? Effect.flatMap(recordRefusal(error), Effect.fail) : Effect.fail(unavailable(error))));
    // A VM the provider created on the mesh's network is recorded as that mesh's member, as attachMeshVm records one
    // after its provider attach: the platform's attach then finds the row, makes no provider attach call and only
    // applies the mesh's rules. Written only for a committed VM whose provider answer showed it on exactly this
    // network with an address. Best effort: with no row (a failed write, an answer that showed no network) the attach
    // sets the network itself, which the provider treats as declarative, so the VM keeps its address. The mesh is
    // proven again first: the create took seconds, and a mesh deleted meanwhile must not gain a member row.
    const joining = proofs.mesh;
    if (joining !== undefined && created.joined !== null) {
      const row = { meshId: joining.mesh.value, vmId: cmuxId, ipv4: created.joined.ipv4, attachedAt: new Date(yield* Clock.currentTimeMillis) };
      yield* timedPhase(phases, "memberMs", Effect.gen(function* () {
        if ((yield* tenantOwnsMesh(caller, joining.mesh)) === null) return;
        if (yield* (yield* MeshStore).attachMember(caller.value.tenantId, row)) phases["meshJoined"] = true;
      })).pipe(Effect.ignore);
    }
    return toVm(cmuxId, spec, grown.right);
    // Uninterruptible: a client that disconnects mid-create must not leave an
    // upstream VM that is neither recorded nor discarded.
  }).pipe(Effect.uninterruptible);

/**
 * A committed ownership row repairs completion without allocating again, including after deletion.
 * An uncommitted row is resumed like an unrecorded allocation: the retry grows the same VM.
 */
const replayRecordedAttempt = <C>(caller: Named<C, Principal>, scope: KeyHasScope<C, "vm:write">, prior: IdempotencyProgress | null, key: string | null, holder: string | null) => Effect.gen(function* () {
  if (prior?.phase !== "creating" || key === null) return null;
  const status = yield* (yield* OwnershipStore).allocationStatus(caller.value.tenantId, prior.vmId).pipe(Effect.mapError(unavailable));
  if (status === "absent" || status === "pending") return null;
  yield* (yield* TenantLimits).advance(caller.value.tenantId, key, { phase: "done", vmId: prior.vmId }, holder ?? undefined).pipe(Effect.mapError(unavailable));
  if (status === "deleted") return yield* Effect.fail(vmNotFound());
  return yield* replayVm(caller, scope, prior.vmId);
});

/**
 * Settles an agent create's slot (limits/agent-slots.ts) by how it ended: a recorded VM keeps the slot naming it; a
 * create whose send began (its intent is `creating`, dispatch `sent`) may exist upstream unrecorded, so the slot stays, naming the
 * intent's VM id and bound to the creation key, until that VM is deleted or a retry records it; any other failure
 * gives the slot back. Best effort: a slot left unsettled
 * lapses on its own, after the longest create.
 */
const settleAgentCreate = <C>(caller: Named<C, Principal>, slot: { readonly agent: string; readonly slotId: string }, key: string, exit: Exit.Exit<{ readonly id: string }, unknown>) =>
  Effect.gen(function* () {
    const limits = yield* TenantLimits;
    const tenantId = caller.value.tenantId;
    if (Exit.isSuccess(exit)) return yield* limits.settleAgentSlot(tenantId, slot.agent, slot.slotId, { recorded: exit.value.id });
    const progress = (yield* limits.inspect(tenantId, key))?.progress;
    // Only a send that began (dispatch `sent`, or a legacy intent with no receipt) may have made a VM. A send the
    // provider definitely rejected (400/429), or one that never left `ready` (the create queue refused it, 503
    // vm-provider.createQueueFull, or the fence or image read failed first), made nothing: its slot goes back.
    const outcome = progress?.phase === "done" ? { recorded: progress.vmId }
      : progress?.phase === "creating" && (progress.dispatch === undefined || progress.dispatch.state === "sent") ? { held: key, vmId: progress.vmId }
      : "released" as const;
    return yield* limits.settleAgentSlot(tenantId, slot.agent, slot.slotId, outcome);
  }).pipe(Effect.ignore);

/**
 * A resumed agent create: one that recorded its VM binds the slot its first attempt held to that VM; one whose send
 * the provider definitely rejected, or that never sent, made nothing, so that held slot goes back.
 */
const resumedAgentCreate = <C>(caller: Named<C, Principal>, key: string, exit: Exit.Exit<{ readonly id: string }, unknown>) =>
  Effect.gen(function* () {
    const limits = yield* TenantLimits;
    const tenantId = caller.value.tenantId;
    if (Exit.isSuccess(exit)) return yield* limits.bindAgentCreation(tenantId, agentSlotOwner(caller.value), key, exit.value.id);
    const progress = (yield* limits.inspect(tenantId, key))?.progress;
    if (progress?.phase === "creating" && (progress.dispatch?.state === "rejected" || progress.dispatch?.state === "ready")) yield* limits.forgetAgentVm(tenantId, progress.vmId, key);
  }).pipe(Effect.ignore);

const resumeSlot = (key: string | null, prior: IdempotencyProgress | null) => key !== null && (prior?.phase === "creating" || prior?.phase === "capturing") ? { key, vmId: prior.vmId } : undefined;

/**
 * A CI job's VMs pause within its run cap and the provider deletes them once stopped, so a job cancelled before its
 * cleanup leaves a row the provider no longer has. Before a CI principal creates, each of its own VMs the provider
 * answers 404 for goes through the ordinary delete (which forgets a gone VM), so those rows stop holding its quota.
 */
const reclaimGoneCiVms = <C>(caller: Named<C, Principal>, scope: KeyHasScope<C, "vm:write">) =>
  Effect.gen(function* () {
    const budget = caller.value.agent;
    if (caller.value.maxRunSeconds === undefined || budget === undefined) return;
    const upstream = yield* UpstreamClient;
    const page = yield* visitOwnedVms(caller, { limit: budget.maxVms + 5, after: null, labels: null }, (vm, owns) =>
      upstream.getVmForWrite(vm, { owns, scope }).pipe(
        Effect.as(Option.none<string>()),
        Effect.catchAll((error) => (error.status === 404 ? Effect.succeed(Option.some<string>(vm.value)) : Effect.fail(unavailable(error)))),
      ),
    ).pipe(Effect.catchTag("StoreError", (error) => Effect.fail(unavailable(error))));
    for (const gone of page.results) {
      if (Option.isSome(gone)) yield* deleteVmById(gone.value);
    }
    yield* reclaimStaleCiCreations(caller, scope, caller.value.maxRunSeconds);
  });

/**
 * A CI create whose request died after its send began (the job timed out or was cancelled mid-create) keeps its
 * retained quota slot: no row lists it, the job never retries its key, and a retained slot never lapses. Every later
 * create of the team was refused 429 while listing no VM (cmux-vm.yml smoke-production from 2026-11-23 12:27Z).
 * Once such a create is older than the principal's run cap plus the send grace, the job that made it is over, so
 * the principal's own next create cancels it through the ordinary verified cancellation (exact-slug lookup, delete,
 * tombstone, settle). Best effort: what cannot be settled now is left for the next create.
 */
const reclaimStaleCiCreations = <C>(caller: Named<C, Principal>, scope: KeyHasScope<C, "vm:write">, maxRunSeconds: number) =>
  Effect.gen(function* () {
    const limits = yield* TenantLimits;
    const now = yield* Clock.currentTimeMillis;
    const stale = (yield* limits.retainedCreations(caller.value.tenantId, actorRef(caller.value.actor), 8))
      .filter((slot) => now - slot.startedMs >= maxRunSeconds * 1000 + CREATE_SEND_GRACE_MS);
    for (const slot of stale) {
      const key = { scoped: slot.key };
      yield* (slot.cancelRequested ? continueCancellation(caller, scope, key) : cancelCreationAs(caller, scope, key)).pipe(
        Effect.tap((status) => Effect.logInfo("reclaimed a stale CI creation").pipe(Effect.annotateLogs({ vmId: slot.vmId, state: status.state }))),
        Effect.catchAll((error) => Effect.logWarning("stale CI creation not reclaimed yet").pipe(Effect.annotateLogs({ vmId: slot.vmId, error: String(error) }))),
      );
    }
  }).pipe(Effect.catchAll((error) => Effect.logWarning("stale CI creations not listed").pipe(Effect.annotateLogs({ error: String(error) }))));

/**
 * The mesh a create asked to join (`meshId`), proven as attachMeshVm proves it: the mesh experiment is on for the
 * caller, the key has mesh:write, and the mesh is the caller's tenant's. Every refusal comes before quota,
 * persistence or a provider request; a mesh that is not the caller's is as absent as any other (404).
 */
const withMeshToJoin = <C, A, E, R>(
  caller: Named<C, Principal>,
  rawMeshId: string | undefined,
  k: <M>(mesh: MeshToJoin<C, M> | undefined) => Effect.Effect<A, E, R>,
) =>
  Effect.gen(function* () {
    if (rawMeshId === undefined) return yield* k<never>(undefined);
    const meshNotFound = () => new NotFound({ message: "Mesh not found" });
    // The mesh routes' order: the experiment gate (a team without it sees no mesh at all), then the scope.
    if (!(yield* meshEnabledFor(caller.value.tenantId, actorRef(caller.value.actor)))) return yield* Effect.fail(meshNotFound());
    const granted = keyHasScope(caller, "mesh:write");
    if (granted === null) return yield* Effect.fail(missingScope("mesh:write"));
    const parsed = parseMeshId(rawMeshId);
    if (Option.isNone(parsed)) return yield* Effect.fail(meshNotFound());
    return yield* name(parsed.value, (mesh) =>
      Effect.gen(function* () {
        const owns = yield* tenantOwnsMesh(caller, mesh).pipe(Effect.catchAll(dependencyDown("ownership.find")));
        if (owns === null) return yield* Effect.fail(meshNotFound());
        return yield* k({ mesh, owns, scope: granted });
      }),
    );
  });

/** `x-cmux-create-deadline`: epoch ms, a whole number; anything else is no deadline (the configured queue wait). */
const createDeadlineOf = (raw: string | undefined): number | undefined =>
  raw !== undefined && /^[0-9]{13}$/u.test(raw.trim()) ? Number(raw.trim()) : undefined;

const createVm = (requested: CreateVmRequest, idempotencyKey: string | undefined, background = false, deadlineAt?: number) =>
  withCaller("vm:write", "create", (caller, scope) =>
    Effect.flatMap(Clock.currentTimeMillis, (entered) =>
    Effect.gen(function* () {
      const principal = caller.value;
      yield* forbidAllowlisted(principal);
      // An agent key's VMs get its labels without asking; a label naming another agent is refused.
      // A CI trust row's VMs pause within its run cap and are deleted once stopped, whatever was asked.
      const payload = withRunCap(principal, yield* withAgentLabels(principal, requested));
      yield* ciSizeAllowed(principal, payload);
      yield* requireServiceLabels(principal, payload.labels ?? {});
      if (payload.image !== undefined && payload.snapshotId !== undefined) return yield* Effect.fail(badRequest("Choose either an approved image or a tenant snapshot"));
      const network = payload.initialNetwork === undefined ? undefined : yield* vmNetworkAllowed(caller, payload.initialNetwork);
      const networkIntent = network === undefined ? undefined : vmNetworkEvidenceOf(network);
      const request = [
        "createVm",
        payload.displayName ?? null,
        payload.snapshotId ?? null,
        payload.resources === undefined ? null : [payload.resources.vcpus ?? null, payload.resources.memoryMib ?? null, payload.resources.diskMib ?? null],
        payload.idleTimeoutSeconds ?? null,
        payload.maxRunSeconds ?? null,
        payload.autoDeleteSeconds ?? null,
        sortedLabels(payload.labels),
      ];
      // Omitted network must keep the exact fingerprint of pre-feature creates.
      if (networkIntent !== undefined) request.push(networkIntent.fingerprint);
      // Likewise an omitted mesh: only a create that names one carries it, so a key is never replayed onto another mesh.
      if (payload.meshId !== undefined) request.push(`mesh:${payload.meshId}`);
      // And an omitted deadline, so every create from before the field keeps its fingerprint.
      if (payload.ttlSeconds !== undefined) request.push(`ttl:${payload.ttlSeconds}`);
      const clientFingerprint = payload.image === undefined ? undefined : yield* requestFingerprint(["createVm:client:v1", request, payload.image.id, payload.image.revision]);
      // A listed service's image create may boot the image's large snapshot, by the size it asks for.
      const sizedFor = principal.actor.kind === "service" && (yield* TenantPolicy).bootsSizedImage(principal.actor.serviceId) ? payload.resources : undefined;
      const imageDecision = payload.image === undefined ? undefined : yield* Effect.either(vmImageAllowed(caller, payload.image, sizedFor));
      if (imageDecision?._tag === "Left" && payload.image !== undefined) {
        return yield* recoverWithdrawnImage(caller, scope, idempotencyKey, clientFingerprint, payload.image, imageDecision.left);
      }
      const image = imageDecision?._tag === "Right" ? imageDecision.right : undefined;
      const imageIntent = image === undefined ? undefined : vmImageEvidenceOf(image);
      const idleTimeoutSeconds = yield* idleOrFail(principal, payload.idleTimeoutSeconds);
      const spec: NewVm = {
        displayName: payload.displayName ?? null,
        labels: payload.labels ?? {},
        idleTimeoutSeconds,
        maxRunSeconds: payload.maxRunSeconds,
        autoDeleteSeconds: payload.autoDeleteSeconds,
        ttlSeconds: payload.ttlSeconds,
        size: payload.resources,
        ...(background ? { background: true } : {}),
        ...(deadlineAt === undefined ? {} : { deadlineAt }),
      };
      if (imageIntent !== undefined) request.push(`image:${imageIntent.fingerprint}`);
      const generated = idempotencyKey === undefined ? yield* issueCreation(principal, "create", payload) : undefined;
      const effectiveKey = generated?.key ?? idempotencyKey;
      if (effectiveKey === undefined) return yield* Effect.fail(unavailable());
      return yield* creationResult(principal, effectiveKey, idempotent(
        principal,
        effectiveKey,
        request,
        (prior, key, holder) =>
          Effect.gen(function* () {
            const existing = yield* replayRecordedAttempt(caller, scope, prior, key, holder);
            if (existing !== null) return existing;
            if (key === null) return yield* Effect.fail(unavailable());
            // The mesh is proven here, after the replay above: a retry of a create that already finished answers its
            // VM even when the mesh has since been deleted or the key has lost mesh:write, as a retry whose snapshot or
            // image has gone does. A create that still has work to do is refused before quota or a provider request.
            return yield* withMeshToJoin(caller, payload.meshId, (mesh) => Effect.gen(function* () {
            // A fresh allocation by an agent key must fit its live-VM and $/h budget; a resumed one already counted.
            // Its slot is settled by how the create ends (settleAgentCreate), so concurrent creates count it.
            let agentSlot: { readonly agent: string; readonly slotId: string } | undefined;
            // A retry of a send the provider rejected, or of one that never sent (its slot went back), allocates afresh,
            // so an agent key is admitted again, atomically.
            const rejectedRetry = prior?.phase === "creating" && (prior.dispatch?.state === "rejected" || prior.dispatch?.state === "ready");
            if (resumeSlot(key, prior) === undefined || (rejectedRetry && caller.value.agent !== undefined)) {
              yield* reclaimGoneCiVms(caller, scope);
              agentSlot = yield* agentBudgetAllows(caller, scope, payload.resources);
            }
            const attempt = { key, prior, entered, ...(holder === null ? {} : { holder }) };
            const joining = mesh === undefined ? {} : { mesh };
            const create = payload.snapshotId === undefined
              ? withCreateSlot(caller, scope, (mayCreate) => createRecorded(caller, spec, { mayCreate, scope, ...(network === undefined ? {} : { network }), ...(image === undefined ? {} : { image }), ...joining }, attempt), resumeSlot(key, prior))
              : name(payload.snapshotId, (snapshot) =>
                Effect.gen(function* () {
                  const owns = yield* tenantOwnsSnapshot(caller, snapshot).pipe(Effect.mapError(unavailable));
                  if (owns === null) return yield* Effect.fail(snapshotNotFound());
                  return yield* withCreateSlot(caller, scope, (mayCreate) =>
                    createRecorded(caller, spec, { mayCreate, scope, source: { snapshot, owns }, ...(network === undefined ? {} : { network }), ...joining }, attempt),
                    resumeSlot(key, prior),
                  );
                }),
              );
            if (agentSlot === undefined) {
              // A resumed agent create recorded its VM: the slot held for it now names that VM.
              if (caller.value.agent === undefined) return yield* create;
              return yield* create.pipe(Effect.onExit((exit) => resumedAgentCreate(caller, key, exit)));
            }
            const slot = agentSlot;
            return yield* create.pipe(Effect.onExit((exit) => settleAgentCreate(caller, slot, key, exit)));
            }));
          }),
        (vmId) => replayVm(caller, scope, vmId),
        clientFingerprint,
        generated,
      ).pipe(Effect.map((vm) => new CreatedVm({ ...vm, ...(networkIntent === undefined ? {} : { initialNetwork: networkIntent.receipt }), ...(imageIntent === undefined ? {} : { bootImage: imageIntent.receipt }) }))), generated);
    })),
  );

/**
 * Runs a start or resume and logs its vm_start line once the provider's start was called (success or failure): the
 * state before when the route read it (resume does; start does not, and a read only for the log would cost a provider
 * round trip), the start call's time, and the handler's total including its caller gate, ownership read and audit.
 * ownMs is entry to proven ownership (scope, rate limit, ownership read); gateMs is a budgeted key's running and spend
 * check (it reads the VM and the key's live VMs only when the key sets a cap), so totalMs - startMs names its step.
 */
/**
 * Records ownMs: the time from the handler's entry to proven ownership, once the route is inside withOwnedVm. Its two
 * halves, which withOwnedVm runs at once, go on the line too: rateMs the tenant limits object's rate spend, ownReadMs
 * the Postgres ownership read (the request's `rate` and `read` steps). Staging 2026-11-28 18:51-19:10Z: ownMs was
 * ~0.1 s in 12 of 19 starts and 0.9-1.7 s in 7, and the line could not say which read held it. dbConnectMs is the
 * request's Postgres handshake up to then, which the ownership read waits for when it is the request's first query.
 */
const ownedAt = (phases: TimedPhases) =>
  Effect.flatMap(Clock.currentTimeMillis, (at) => Effect.flatMap(FiberRef.get(UpstreamTime), (tally) => Effect.sync(() => {
    if (typeof phases["enteredAt"] === "number") phases["ownMs"] = at - phases["enteredAt"];
    const steps = tally?.steps;
    if (steps?.["rate"] !== undefined) phases["rateMs"] = Math.round(steps["rate"]);
    if (steps?.["read"] !== undefined) phases["ownReadMs"] = Math.round(steps["read"]);
    if (steps?.["connect"] !== undefined) phases["dbConnectMs"] = Math.round(steps["connect"]);
  })));

/**
 * admitMs is the start's wait for a provider slot (the request's `admit` step, upstream/live.ts startVm). The slot is
 * asked for beside the ownership read (withStartSlot below), so the wait can begin before startMs's clock and overlap
 * ownMs: admitMs is within totalMs, not startMs (run 48234338008: admitMs 42, startMs 41). Staging 2026-11-29 04:14-04:22Z: startMs was p50
 * 2.0 s and 15-36 s in 4 of 23 starts, while the creates beside them waited 0.8-53 s for a slot in 29 of 54; the line
 * could not say whether a start's time was that queue or the provider. Absent when the environment has no queue.
 */
const admitOf = Effect.map(FiberRef.get(UpstreamTime), (tally) => tally?.steps?.["admit"]);

/** The queue the start's slot came from (UpstreamTally.admission), as vm_start fields; none without a queue. */
const admissionOf = Effect.map(FiberRef.get(UpstreamTime), (tally) => tally?.admission === undefined ? {} : {
  admitInFlight: tally.admission.inFlight, admitQueued: tally.admission.queued, admitQueueMs: tally.admission.queueMs,
});

/**
 * RFD 0250, paused-VM address release (cmux-platform#2854): the cron detaches a long-paused mesh VM from its private
 * network so it holds no address, and the live mesh member row keeps its network and address. On a start or resume
 * this puts the VM back on that network, at the recorded address when it is still free (a fresh one otherwise, which
 * the member row then records). A no-op unless CMUX_VM_ADDRESS_RELEASE turns re-attach on, for a VM in no mesh, or for
 * one already attached. A failed re-attach fails the start: a VM that boots off its mesh is unreachable to its peers.
 *
 * The member row's network_held (migration 0020) skips the provider read: a start that found or put the VM on its
 * network sets it after the answer, and the release sweep clears it before it takes an address
 * (upstream/address-release.ts beforeRelease). The read was a provider round trip in series before every member VM's
 * start and resume, while only a VM paused past the release threshold can be off its network. A VM a start finds held
 * but released anyway (a release racing that start) wakes off its network, and the sweep's heal puts it back, as for
 * a VM the provider woke for a request.
 *
 * It runs beside the provider's start (startBesideReattach), not before it.
 */
const reattachMeshAddress = <C, V>(caller: Named<C, Principal>, vm: Named<V, VmId>,
  proofs: { readonly owns: TenantOwnsResource<C, V>; readonly scope: KeyHasScope<C, "vm:write"> }, member0: MemberRead) =>
  Effect.gen(function* () {
    if (!(yield* MeshConfig).reattachAddresses) return;
    const tenant = caller.value.tenantId, store = yield* MeshStore;
    // The member row withStartSlot read beside the ownership read, when it read this VM's for this tenant; else read now.
    const read = member0 !== undefined && member0.vmId === vm.value && member0.tenantId === tenant ? member0.read : store.memberForStart(tenant, vm.value);
    const member = yield* read.pipe(Effect.catchAll(dependencyDown("mesh.memberForStart")));
    if (Option.isNone(member) || member.value.networkHeld) return;
    const parsed = parseMeshId(member.value.meshId);
    if (Option.isNone(parsed)) return;
    yield* name(parsed.value, (mesh) => Effect.gen(function* () {
      const ownsMesh = yield* tenantOwnsMesh(caller, mesh).pipe(Effect.catchAll(dependencyDown("ownership.find")));
      if (ownsMesh === null) return;
      const upstream = yield* UpstreamMesh;
      const { ipv4, sent } = yield* upstream.reattachVm(mesh, vm, { ownsMesh, ownsVm: proofs.owns, vmScope: proofs.scope }, member.value.ipv4)
        .pipe(Effect.mapError(unavailable));
      if (sent) yield* logTimedEvent("cmux_vm_address_reattached", { vmId: vm.value, meshId: mesh.value, renumbered: ipv4 !== member.value.ipv4 });
      if (ipv4 !== member.value.ipv4) {
        yield* store.updateMemberAddress(tenant, member.value, ipv4).pipe(Effect.catchAll(dependencyDown("mesh.updateMemberAddress")));
      }
      // Off the answer's path; a failed write only means the next start reads the provider again.
      yield* afterResponse(store.markNetworkHeld(tenant, member.value).pipe(Effect.ignore));
    }));
  });

/**
 * Runs a start's re-attach (reattachMeshAddress) beside the provider's start instead of before it. In series it was
 * 0.3 to 0.8 s of every member VM's start before the start was sent (cmuxterm-hq#53259, production 2026-12-11 04:10Z),
 * though for nearly every start it only reads that the VM is on its network. Both run only after ownership, scope,
 * rate and the gate passed, as before. The answer waits for both, so a renumbered VM's member row names its new
 * address before the caller hears it runs. The provider applies a network change to a paused VM on resume and to a
 * starting or running one at once (the release sweep's heal), so a VM put back meanwhile comes up on its network.
 * A failed start answers as it did, the re-attach left to finish (on a VM still paused, as in series). A re-attach
 * that fails while the start succeeds is tried once more against the running VM; failing again fails the start, as
 * in series: the VM runs off its mesh until the sweep's heal (one cron pass) or the next start puts it back.
 */
const startBesideReattach = <A, E, R, E2, R2>(reattach: Effect.Effect<void, E2, R2>, start: Effect.Effect<A, E, R>) =>
  Effect.gen(function* () {
    const [attached, started] = yield* Effect.all([Effect.either(reattach), Effect.either(start)], { concurrency: 2 });
    if (Either.isLeft(started)) return yield* Effect.fail(started.left);
    if (Either.isLeft(attached)) yield* reattach;
    return started.right;
  });

/**
 * The start's provider slot (the `admit` step), asked for as soon as the caller's rate spend passes, so it waits beside
 * the ownership read (withOwnedVm's `read`) instead of after it: the two are independent, and a start paid both in turn
 * (cmuxterm-hq goals/cloud-resume-gap.md). The ask acts on no VM; the start is still sent only after ownership and every
 * check pass, and in the slot. A caller refused scope or rate never asks. `run` gets `onRated` for withOwnedVm and the
 * slot, an effect that answers once it is granted, which upstream startVm waits for before its call and gives back
 * after it. A route that ends without taking the slot (not found, state, budget, re-attach, or any other refusal) stops
 * the ask and gives back a slot already granted before it answers. A queue refusal still answers only once the start
 * would have been sent: a VM the caller does not own is a 404, never a queue answer.
 */
const withStartSlot = <A, E, R>(
  headers: { readonly "x-cmux-create-priority"?: string | undefined },
  rawVmId: string,
  run: (onRated: Effect.Effect<void>, slot: Effect.Effect<StartSlot, UpstreamError>, member: MemberRead) => Effect.Effect<A, E, R>,
) =>
  Effect.gen(function* () {
    const upstream = yield* UpstreamClient;
    const principal = yield* CurrentPrincipal;
    const ask = upstream.admitStart({ tenant: principal.tenantId, background: startsInBackground(headers, principal) });
    let asked: Fiber.RuntimeFiber<StartSlot, UpstreamError> | undefined;
    let taken = false;
    const prefetch = yield* memberPrefetch(principal.tenantId, rawVmId);
    // Daemons: the rate leg that starts them ends long before they answer. Every path below joins or stops them.
    const onRated = Effect.zipRight(
      Effect.flatMap(Effect.forkDaemon(ask), (fiber) => Effect.sync(() => { asked = fiber; })),
      prefetch === undefined ? Effect.void : prefetch.start,
    );
    const slot = Effect.suspend(() => asked === undefined ? ask : Fiber.join(asked)).pipe(Effect.tap(() => Effect.sync(() => { taken = true; })));
    return yield* run(onRated, slot, prefetch?.member).pipe(Effect.onExit(() => Effect.zipRight(
      prefetch === undefined ? Effect.void : prefetch.stop,
      taken || asked === undefined
        ? Effect.void
        : Effect.flatMap(Fiber.interrupt(asked), (exit) => Exit.isSuccess(exit) ? exit.value() : Effect.void),
    )));
  });

/** The caller's member row for the VM a start names, read or being read (reattachMeshAddress). */
type MemberRead = { readonly tenantId: TenantId; readonly vmId: VmId; readonly read: Effect.Effect<Option.Option<MeshMemberRow & { readonly networkHeld: boolean }>, StoreError> } | undefined;

/**
 * Reads the start's mesh member row beside the ownership read (withOwnedVm's `read`), once the rate spend passes, for
 * reattachMeshAddress: it read the row only after ownership, then the mesh's ownership, then the provider's network, all
 * in turn, a database round trip each, between ownMs and startMs (cmuxterm-hq#53259). The row is the caller's own tenant's
 * (the query is keyed on it), it acts on nothing, and nothing reads its answer until ownership is proven, so a VM the
 * caller does not own is still a 404 and a failed read still fails only an owned start. None when re-attach is off.
 */
const memberPrefetch = (tenantId: TenantId, rawVmId: string) =>
  Effect.gen(function* () {
    if (!(yield* MeshConfig).reattachAddresses) return undefined;
    const vmId = parseVmId(rawVmId);
    if (Option.isNone(vmId)) return undefined;
    const store = yield* MeshStore;
    const query = store.memberForStart(tenantId, vmId.value);
    let fiber: Fiber.RuntimeFiber<Option.Option<MeshMemberRow & { readonly networkHeld: boolean }>, StoreError> | undefined;
    return {
      start: Effect.flatMap(Effect.forkDaemon(query), (forked) => Effect.sync(() => { fiber = forked; })),
      stop: Effect.suspend(() => fiber === undefined ? Effect.void : Effect.asVoid(Fiber.interrupt(fiber))),
      member: { tenantId, vmId: vmId.value, read: Effect.suspend(() => fiber === undefined ? query : Fiber.join(fiber)) },
    };
  });

/** A start queues behind interactive ones when the caller asked for it, or is an agent or a run-capped key. */
const startsInBackground = (headers: { readonly "x-cmux-create-priority"?: string | undefined }, caller: Principal) =>
  headers["x-cmux-create-priority"] === "background" || caller.agent !== undefined || caller.maxRunSeconds !== undefined;

const timedStart = <A, E, R>(route: "start" | "resume", run: (phases: TimedPhases) => Effect.Effect<A, E, R>) =>
  Effect.flatMap(Clock.currentTimeMillis, (entered) => {
    const phases: TimedPhases = { enteredAt: entered };
    return run(phases).pipe(Effect.onExit((exit) => "startMs" in phases
      ? Effect.flatMap(Effect.all([Clock.currentTimeMillis, admitOf, admissionOf]), ([at, admit, admission]) => logTimedEvent("vm_start", {
          vmId: phases["vmId"] ?? null, route, ok: Exit.isSuccess(exit), stateBefore: phases["stateBefore"] ?? null, stateAfter: phases["stateAfter"] ?? null,
          ...("readMs" in phases ? { readMs: phases["readMs"] } : {}),
          ...("reattachMs" in phases ? { reattachMs: phases["reattachMs"] } : {}),
          ...("ownMs" in phases ? { ownMs: phases["ownMs"] } : {}), ...("gateMs" in phases ? { gateMs: phases["gateMs"] } : {}),
          ...("rateMs" in phases ? { rateMs: phases["rateMs"] } : {}), ...("ownReadMs" in phases ? { ownReadMs: phases["ownReadMs"] } : {}),
          ...("dbConnectMs" in phases ? { dbConnectMs: phases["dbConnectMs"] } : {}),
          ...(admit === undefined ? {} : { admitMs: Math.round(admit) }), ...admission,
          startMs: phases["startMs"], totalMs: at - entered,
        }))
      : Effect.void));
  });

const FORK_INCOMPLETE_MESSAGE =
  "The snapshot was taken but the VM allocation could not be confirmed. The snapshot is kept in your team; inspect or retry with the original Idempotency-Key or returned creationKey.";

/**
 * Fork = snapshot + create + delete the snapshot. Not atomic:
 * - snapshot acquisition is journaled before I/O. Unknown outcomes hold both
 *   quotas; retries recover the same intermediate, even after source deletion.
 * - snapshot succeeds, create fails: 503 ForkIncomplete naming the snapshot,
 *   which stays in the ownership table for the caller's tenant (and expires
 *   upstream after a day unused). With an Idempotency-Key the key remembers
 *   the snapshot, so a retry creates from it without taking a second one.
 * - both succeed: the snapshot is deleted by its exact id; a failed cleanup
 *   leaves it to expire.
 */
const forkVm = (rawVmId: string, payload: ForkVmRequest, idempotencyKey: string | undefined) =>
  withCaller("vm:write", "create", (caller, scope) =>
    Effect.gen(function* () {
      const parsedSource = parseVmId(rawVmId);
      if (Option.isNone(parsedSource)) return yield* Effect.fail(vmNotFound());
      return yield* name(parsedSource.value, (source) => Effect.gen(function* () {
        const principal = caller.value;
        if (principal.agent !== undefined) {
          return yield* Effect.fail(new Forbidden({ message: "An agent key cannot fork; create a VM instead" }));
        }
        const request = [
          "forkVm",
          source.value,
          payload.displayName ?? null,
          payload.idleTimeoutSeconds ?? null,
          payload.maxRunSeconds ?? null,
          payload.autoDeleteSeconds ?? null,
          sortedLabels(payload.labels),
        ];
        // Only a fork that names a deadline carries it, so every fork from before the field keeps its fingerprint.
        if (payload.ttlSeconds !== undefined) request.push(`ttl:${payload.ttlSeconds}`);
        const limits = yield* TenantLimits;
        const generated = idempotencyKey === undefined ? yield* issueCreation(principal, "fork", payload, source.value) : undefined;
        const effectiveKey = generated?.key ?? idempotencyKey;
        if (effectiveKey === undefined) return yield* Effect.fail(unavailable());
        // An older fork may have sent its snapshot while still merely "claimed".
        // Never turn that missing capture receipt into permission to take another one.
        if (principal.resourceAllowlist === null) {
          const priorKey = yield* scopedCreationKey(principal, effectiveKey);
          const prior = yield* limits.inspect(principal.tenantId, priorKey).pipe(Effect.mapError(unavailable));
          if ((prior?.progress.phase === "claimed" || prior?.progress.phase === "pending")
            && (yield* limits.quarantineForkClaim(principal.tenantId, priorKey).pipe(Effect.mapError(unavailable))))
            return yield* Effect.fail(conflict("This fork has no durable capture receipt; its earlier outcome needs reconciliation"));
        }
        return yield* creationResult(principal, effectiveKey, idempotent(
          principal,
          effectiveKey,
          request,
          (resumeFrom, keyed, holder) => Effect.gen(function* () {
            if (keyed === null) return yield* Effect.fail(unavailable());
            // Once a snapshot is retained, the source is no longer an input to this attempt.
            // Completed retries authorize the destination above; fresh forks still prove the source.
            const retainedSnapshot = resumeFrom?.phase === "snapshotted" || resumeFrom?.phase === "creating" || resumeFrom?.phase === "capturing";
            const sourceOwns = retainedSnapshot ? null : yield* tenantOwnsVm(caller, source).pipe(Effect.mapError(unavailable));
            if (!retainedSnapshot && sourceOwns === null) return yield* Effect.fail(vmNotFound());
            yield* forbidAllowlisted(principal);
            yield* requireServiceLabels(principal, payload.labels ?? {});
            const existing = yield* replayRecordedAttempt(caller, scope, resumeFrom, keyed, holder);
            if (existing !== null) {
              if (resumeFrom?.phase === "creating" && resumeFrom.snapshotId !== undefined) yield* cleanupForkSnapshot(caller, scope, resumeFrom.snapshotId);
              return existing;
            }
            const idleTimeoutSeconds = yield* idleOrFail(principal, payload.idleTimeoutSeconds);
            const spec: NewVm = {
              displayName: payload.displayName ?? null,
              labels: payload.labels ?? {},
              idleTimeoutSeconds,
              maxRunSeconds: payload.maxRunSeconds,
              autoDeleteSeconds: payload.autoDeleteSeconds,
              ttlSeconds: payload.ttlSeconds,
              size: undefined,
            };
            return yield* withCreateSlot(caller, scope, (mayCreate) =>
              Effect.gen(function* () {
                let snapshotId: string;
                if (resumeFrom?.phase === "creating") {
                  if (resumeFrom.snapshotId === undefined) return yield* Effect.fail(unavailable());
                  snapshotId = resumeFrom.snapshotId;
                } else if (resumeFrom?.phase === "snapshotted") {
                  snapshotId = resumeFrom.snapshotId;
                } else {
                  let parent: ForkCaptureProgress;
                  if (resumeFrom?.phase === "capturing") parent = resumeFrom;
                  else {
                    if (sourceOwns === null) return yield* Effect.fail(vmNotFound());
                    const vmId = newVmId();
                    parent = { phase: "capturing", vmId, sourceVmId: source.value, snapshotId: newSnapshotId(),
                      captureKey: yield* scopedForkSnapshotKey(keyed), reservationId: mayCreate.reservationId,
                      createdBy: actorRef(principal.actor), createdAt: new Date(yield* Clock.currentTimeMillis).toISOString(),
                      receipt: { id: vmId, displayName: spec.displayName, labels: spec.labels, idleTimeoutSeconds: spec.idleTimeoutSeconds } };
                    yield* limits.advance(principal.tenantId, keyed, parent, holder ?? undefined).pipe(Effect.mapError(unavailable));
                  }
                  snapshotId = yield* acquireForkSnapshot(caller, source, scope, keyed, parent, generated !== undefined);
                  resumeFrom = parent;
                }
                const parsed = parseSnapshotId(snapshotId);
                if (Option.isNone(parsed)) return yield* Effect.fail(unavailable());
                return yield* name(parsed.value, (snapshot) =>
                  Effect.gen(function* () {
                    const owns = yield* tenantOwnsSnapshot(caller, snapshot).pipe(Effect.mapError(unavailable));
                    if (owns === null) {
                      return yield* Effect.fail(conflict("The snapshot from the first attempt is gone; retry with a new Idempotency-Key"));
                    }
                    const vm = yield* createRecorded(caller, spec, { mayCreate, scope, source: { snapshot, owns } }, { key: keyed, prior: resumeFrom, snapshotId, ...(holder === null ? {} : { holder }) }).pipe(
                      Effect.mapError(() => new ForkIncomplete({ message: FORK_INCOMPLETE_MESSAGE, snapshotId: snapshot.value })),
                    );
                    yield* cleanupForkSnapshot(caller, scope, snapshot.value);
                    return vm;
                  }),
                );
              }),
              resumeSlot(keyed, resumeFrom),
            );
          }),
          (vmId) => forbidAllowlisted(principal).pipe(
            Effect.zipRight(requireServiceLabels(principal, payload.labels ?? {})),
            Effect.zipRight(replayVm(caller, scope, vmId)),
          ),
          undefined,
          generated,
        ), generated);
      }));
    }),
  );

const LIST_DEFAULT_LIMIT = 50;

const ListCursor = Schema.Struct({ v: Schema.Literal(1), t: Schema.String, c: Schema.String, i: Schema.String });
const decodeCursorJson = Schema.decodeUnknownOption(Schema.parseJson(ListCursor));

const encodeCursor = (tenantId: string, position: { readonly createdAt: Date; readonly cmuxId: string }) =>
  btoa(JSON.stringify({ v: 1, t: tenantId, c: position.createdAt.toISOString(), i: position.cmuxId }))
    .replaceAll("+", "-")
    .replaceAll("/", "_")
    .replace(/=+$/u, "");

/** A cursor names a position in the caller's own list; another tenant's or a garbled one is 400. */
const decodeCursor = (tenantId: string, cursor: string) => {
  let text: string;
  try {
    text = atob(cursor.replaceAll("-", "+").replaceAll("_", "/"));
  } catch {
    return Option.none();
  }
  return decodeCursorJson(text).pipe(
    Option.filter((parsed) => parsed.t === tenantId && Option.isSome(parseVmId(parsed.i)) && !Number.isNaN(Date.parse(parsed.c))),
    Option.map((parsed) => ({ createdAt: new Date(parsed.c), cmuxId: parsed.i })),
  );
};

const parseLabelSelectors = (selectors: ReadonlyArray<string> | undefined): Readonly<Record<string, string>> | null => {
  if (selectors === undefined || selectors.length === 0) return null;
  return Object.fromEntries(
    selectors.map((selector) => {
      const at = selector.indexOf("=");
      return [selector.slice(0, at), selector.slice(at + 1)];
    }),
  );
};

/**
 * The record half of a delete, once the provider no longer has the VM (its delete answered, or a read answered 404):
 * the tombstone, the mesh membership, the creation intent's slot, the client sessions. The delete path and a list
 * that finds a long-committed VM gone (listVms) both forget it here.
 */
const forgetDeletedVm = <C>(caller: Named<C, Principal>, scope: KeyHasScope<C, "vm:write">, vmId: string) =>
  Effect.gen(function* () {
    const store = yield* OwnershipStore;
    const tenantId = TenantId.make(caller.value.tenantId);
    const now = new Date(yield* Clock.currentTimeMillis);
    yield* store.markDeleted(tenantId, "vm", vmId, now).pipe(Effect.mapError(unavailable));
    // A deleted VM leaves its mesh: a member row left behind would make every later ACL reconcile name a
    // VM that is gone, and every attach to that mesh would answer 409.
    const meshes = yield* MeshStore;
    const membership = yield* meshes.memberOf(tenantId, vmId).pipe(Effect.mapError(unavailable));
    if (Option.isSome(membership)) {
      yield* meshes.detachMember(tenantId, membership.value.meshId, vmId, now).pipe(Effect.mapError(unavailable));
    }
    yield* settleDeletedCreation(caller, scope, vmId);
    // Its client-session tokens die with it; a failed revoke is retried by the reaper.
    yield* revokeVmClientSessions(tenantId, vmId).pipe(Effect.ignore);
  });

/**
 * How old a committed row must be before a list's 404 forgets it: the orphan sweep's own floor (ORPHAN_MIN_AGE_MS,
 * past a create's idempotency lease and send grace), so no create that could still be making that VM is running.
 */
export const LIST_FORGET_MIN_AGE_MS = ORPHAN_MIN_AGE_MS;
/** Rows one list forgets at most, so a backlog adds bounded time to one answer and drains over later lists. */
export const LIST_FORGET_MAX = 25;

const listVms = (params: {
  readonly createdBy?: "caller" | undefined;
  readonly limit?: number | undefined;
  readonly cursor?: string | undefined;
  readonly state?: VmState | undefined;
  readonly label?: ReadonlyArray<string> | undefined;
}) =>
  withCaller("vm:read", "read", (caller, scope) =>
    Effect.gen(function* () {
      const upstream = yield* UpstreamClient;
      const tenantId = caller.value.tenantId;
      let after: { readonly createdAt: Date; readonly cmuxId: string } | null = null;
      if (params.cursor !== undefined) {
        const decoded = decodeCursor(tenantId, params.cursor);
        if (Option.isNone(decoded)) return yield* Effect.fail(badRequest("cursor is not valid for this list"));
        after = decoded.value;
      }
      const limit = params.limit ?? LIST_DEFAULT_LIMIT;
      const now = yield* Clock.currentTimeMillis;
      const gone: Array<string> = [];
      const page = yield* visitOwnedVms(caller, { limit, after, labels: parseLabelSelectors(params.label), createdByCaller: params.createdBy === "caller" }, (vm, owns, row) =>
        upstream.getVm(vm, { owns, scope }).pipe(
          Effect.map((current) => Option.some(toVm(vm.value, row, current))),
          // A VM gone upstream is left out. A committed row older than any create still running is remembered and
          // forgotten below; a fresh or uncommitted one may be a creation the provider has not made yet, kept as is.
          Effect.catchIf(
            (error) => error.status === 404,
            () => Effect.sync(() => {
              if (row.committed !== false && now - row.createdAt.getTime() >= LIST_FORGET_MIN_AGE_MS) gone.push(vm.value);
              return Option.none<Vm>();
            }),
          ),
          Effect.mapError(unavailable),
        ),
      ).pipe(Effect.catchTag("StoreError", (error) => Effect.fail(unavailable(error))));
      // Staging and preview VMs are deleted by the provider once idle for a day (NON_PRODUCTION_AUTO_DELETE_SECONDS),
      // and nothing else tombstones their rows: every list read each one again, 4,703 provider 404s in one minute on
      // cmux-vm-staging (2026-11-28 17:51Z, ask-6b8661d57a). A caller that may delete forgets them through the
      // delete path's record half, so the next list reads only VMs the provider has. Best effort: one left for later.
      const writer = keyHasScope(caller, "vm:write");
      if (writer !== null && gone.length > 0) {
        const forgetting = gone.slice(0, LIST_FORGET_MAX);
        let forgot = 0;
        for (const vmId of forgetting)
          yield* forgetDeletedVm(caller, writer, vmId).pipe(Effect.tap(() => Effect.sync(() => { forgot += 1; })), Effect.ignore);
        yield* logTimedEvent("vm_list_forgot_gone", { gone: gone.length, forgot });
      }
      const items = page.results.flatMap((item) =>
        Option.isSome(item) && (params.state === undefined || item.value.state === params.state) ? [item.value] : [],
      );
      return new VmList({
        items,
        nextCursor: page.fetched === limit && page.last !== null ? encodeCursor(tenantId, page.last) : null,
      });
    }),
  );

/**
 * Whether the caller's tenant already deleted this VM (same allowlist and service-label rules as a live one).
 * A delete that failed after its tombstone left the slot settlement to this retry.
 */
const deletedEarlier = (rawId: string) =>
  Effect.gen(function* () {
    const principal = yield* CurrentPrincipal;
    const parsed = parseVmId(rawId);
    if (Option.isNone(parsed)) return false;
    return yield* name(principal, parsed.value, (caller, vm) => Effect.gen(function* () {
      const gone = yield* tenantDeletedVm(caller, vm).pipe(Effect.mapError(unavailable));
      const scope = keyHasScope(caller, "vm:write");
      if (gone && scope !== null) yield* settleDeletedCreation(caller, scope, vm.value);
      return gone;
    }));
  });

/**
 * Deletes one VM the current principal owns: fences an uncommitted creation,
 * deletes it upstream, records the tombstone, settles its creation intent and
 * revokes its client sessions. Idempotent for the caller's own deleted VM.
 * The HTTP handler and the agent reaper share it.
 */
export const deleteVmById = (rawVmId: string) =>
  audited(
    "vm.delete",
    auditableVmId(rawVmId),
    withOwnedVm(rawVmId, "vm:write", "write", (caller, vm, proofs) =>
      Effect.gen(function* () {
        const upstream = yield* UpstreamClient;
        const store = yield* OwnershipStore;
        const limits = yield* TenantLimits;
        const tenantId = TenantId.make(caller.value.tenantId);
        // Deleting an uncommitted VM cancels its creation: fence the intent first so a retry cannot commit it.
        const pending = proofs.owns.committed ? null : yield* store.creationKey(tenantId, vm.value).pipe(Effect.mapError(unavailable));
        if (pending !== null) yield* limits.cancelCreation(tenantId, pending, vm.value).pipe(Effect.mapError(unavailable));
        // "gone" (already deleted upstream) still forgets the VM here.
        yield* upstream.deleteVm(vm, proofs).pipe(Effect.mapError(unavailable));
        yield* forgetDeletedVm(caller, proofs.scope, vm.value);
      }),
    ).pipe(
      // Idempotent: the caller's own already-deleted VM answers 204 again, so a lost 204 never wedges the retry.
      Effect.catchTag("NotFound", (missing) =>
        deletedEarlier(rawVmId).pipe(Effect.flatMap((gone) => (gone ? Effect.void : Effect.fail(missing)))),
      ),
    ),
  );

export const vmsHandlers = HttpApiBuilder.group(CmuxVmApi, "vms", (handlers) =>
  handlers
    .handle("getVmInstanceIdentity", ({ path, urlParams }) => withOwnedVm(path.vmId, "vm:read", "read", (_caller, vm, proofs) => Effect.gen(function* () {
      const upstream = yield* UpstreamClient;
      const fingerprint = yield* upstream.instanceFingerprint(vm, proofs);
      const presence = urlParams.checkPresence === "true" ? yield* upstream.getVm(vm, proofs).pipe(
        Effect.map(() => "present" as const),
        Effect.catchAll((error) => error.status === 404 ? Effect.succeed("missing" as const) : Effect.fail(unavailable(error))),
      ) : undefined;
      return new VmInstanceIdentity({ id: vm.value, scheme: INSTANCE_IDENTITY_SCHEME, fingerprint, ...(presence === undefined ? {} : { presence }) });
    })))
    .handle("retireVm", ({ path }) => audited("vm.retire", auditableVmId(path.vmId), retireVm(path.vmId)))
    .handle("setVmIdleTimeout", ({ path, payload }) =>
      audited("vm.idle_timeout", auditableVmId(path.vmId), setVmIdleTimeout(path.vmId, payload.idleTimeoutSeconds)))
    .handle("getVm", ({ path }) =>
      withOwnedVm(path.vmId, "vm:read", "read", (_caller, vm, proofs) =>
        Effect.gen(function* () {
          const upstream = yield* UpstreamClient;
          const current = yield* upstream.getVm(vm, proofs).pipe(Effect.mapError(onRead));
          return toVm(vm.value, proofs.owns, current);
        }),
      ),
    )
    .handle("createVm", ({ payload, headers }) =>
      audited("vm.create", null, createVm(payload, headers["idempotency-key"], headers["x-cmux-create-priority"] === "background", createDeadlineOf(headers["x-cmux-create-deadline"])), (vm) => vm.id),
    )
    .handle("listVms", ({ urlParams }) => listVms(urlParams))
    .handle("resizeVm", ({ path, payload, headers }) =>
      audited("vm.resize", auditableVmId(path.vmId), resizeVm(path.vmId, payload, headers["idempotency-key"])),
    )
    .handle("listVmImages", () => withCaller("vm:read", "read", (caller) => visibleVmImages(caller).pipe(Effect.map((items) => new VmImageList({ order: "configured", items })))))
    .handle("replaceVmHttpsProxy", ({ path, payload, headers }) =>
      audited("vm.https_proxy.replace", auditableVmId(path.vmId), replaceVmHttpsProxy(path.vmId, path.hostname, payload, headers["idempotency-key"]), (receipt) => receipt.id),
    )
    .handle("getVmPublicEgress", ({ path }) => getVmPublicEgress(path.vmId))
    .handle("allowVmPublicEgress", ({ path }) =>
      audited("vm.public_egress.allow", auditableVmId(path.vmId), allowVmPublicEgress(path.vmId), (receipt) => receipt.id),
    )
    .handle("revokeVmPublicEgress", ({ path }) =>
      audited("vm.public_egress.revoke", auditableVmId(path.vmId), revokeVmPublicEgress(path.vmId), (receipt) => receipt.id),
    )
    .handle("startVm", ({ path, headers }) =>
      timedStart("start", (phases) => audited(
        "vm.start",
        auditableVmId(path.vmId),
        withStartSlot(headers, path.vmId, (onRated, slot, member) => withOwnedVm(path.vmId, "vm:write", "write", (caller, vm, proofs) =>
          Effect.gen(function* () {
            const upstream = yield* UpstreamClient;
            yield* ownedAt(phases);
            phases["vmId"] = vm.value;
            // A team key's running and spend caps (RFD 0016): read the VM only when the key sets one.
            yield* timedPhase(phases, "gateMs", agentStartAllows(caller, proofs.scope, upstream.getVmForWrite(vm, proofs).pipe(Effect.mapError(onRead))));
            const started = yield* startBesideReattach(
              timedPhase(phases, "reattachMs", reattachMeshAddress(caller, vm, proofs, member)),
              timedPhase(phases, "startMs", upstream.startVm(vm, proofs, {
                tenant: caller.value.tenantId,
                background: startsInBackground(headers, caller.value),
                slot,
              })).pipe(Effect.mapError(onVm("The VM cannot start now: it no longer exists or no capacity is available"))),
            );
            phases["stateAfter"] = started.state;
            return toVm(vm.value, proofs.owns, started);
          }),
          onRated,
        )),
      )),
    )
    .handle("resumeVm", ({ path, headers }) =>
      timedStart("resume", (phases) => audited(
        "vm.resume",
        auditableVmId(path.vmId),
        withStartSlot(headers, path.vmId, (onRated, slot, member) => withOwnedVm(path.vmId, "vm:write", "write", (caller, vm, proofs) =>
          Effect.gen(function* () {
            const upstream = yield* UpstreamClient;
            yield* ownedAt(phases);
            const current = yield* timedPhase(phases, "readMs", upstream.getVmForWrite(vm, proofs)).pipe(Effect.mapError(onRead));
            if (current.state !== "paused") {
              return yield* Effect.fail(conflict("Only a paused VM can be resumed; use start to boot a stopped VM"));
            }
            phases["vmId"] = vm.value;
            phases["stateBefore"] = current.state;
            yield* timedPhase(phases, "gateMs", agentStartAllows(caller, proofs.scope, Effect.succeed(current)));
            const resumed = yield* startBesideReattach(
              timedPhase(phases, "reattachMs", reattachMeshAddress(caller, vm, proofs, member)),
              timedPhase(phases, "startMs", upstream.startVm(vm, proofs, {
                tenant: caller.value.tenantId,
                background: startsInBackground(headers, caller.value),
                slot,
              })).pipe(Effect.mapError(onVm("The VM cannot resume now: no capacity is available"))),
            );
            phases["stateAfter"] = resumed.state;
            return toVm(vm.value, proofs.owns, resumed);
          }),
          onRated,
        )),
      )),
    )
    .handle("pauseVm", ({ path }) =>
      audited(
        "vm.pause",
        auditableVmId(path.vmId),
        withOwnedVm(path.vmId, "vm:write", "write", (_caller, vm, proofs) =>
          Effect.gen(function* () {
            const upstream = yield* UpstreamClient;
            const paused = yield* upstream.pauseVm(vm, proofs).pipe(Effect.mapError(onVm("Only a running VM can be paused")));
            return toVm(vm.value, proofs.owns, paused);
          }),
        ),
      ),
    )
    .handle("stopVm", ({ path }) =>
      audited(
        "vm.stop",
        auditableVmId(path.vmId),
        withOwnedVm(path.vmId, "vm:write", "write", (_caller, vm, proofs) =>
          Effect.gen(function* () {
            const upstream = yield* UpstreamClient;
            const current = yield* upstream.getVmForWrite(vm, proofs).pipe(Effect.mapError(onRead));
            if (current.state === "stopped") return toVm(vm.value, proofs.owns, current);
            if (current.state !== "running") {
              return yield* Effect.fail(conflict("Only a running VM can be stopped; resume a paused VM first"));
            }
            const shut = yield* upstream.shutdownVm(vm, proofs).pipe(Effect.either);
            // The provider failed the request: nothing ran.
            if (Either.isLeft(shut) && shut.left.status !== null) {
              return yield* Effect.fail(onVm("The VM did not accept the shutdown")(shut.left));
            }
            const after = yield* upstream.getVmForWrite(vm, proofs).pipe(Effect.mapError(onRead));
            // The poweroff answered a failure (status null) and the VM is not stopped: never say it stopped.
            // A failure status from a guest that did go down (it reads stopped) is a stop.
            if (Either.isLeft(shut) && after.state !== "stopped") {
              return yield* Effect.fail(unavailable(shut.left));
            }
            return toVm(vm.value, proofs.owns, after);
          }),
        ),
      ),
    )
    .handle("forkVm", ({ path, payload, headers }) =>
      audited(
        "vm.fork",
        auditableVmId(path.vmId),
        forkVm(path.vmId, payload, headers["idempotency-key"]),
        (vm) => vm.id,
        (error) => (error instanceof ForkIncomplete ? error.snapshotId : null),
      ),
    )
    .handle("deleteVm", ({ path }) => deleteVmById(path.vmId))
);

/** The ledger's reason for refusing a create-intent write, from LimitsUnavailable's cause. */
const createIntentRefusal = (e: { readonly cause: unknown }): string => {
  const cause = e.cause;
  const text = cause instanceof Error ? cause.message : typeof cause === "string" ? cause : "unknown";
  return text.replace(/[^a-z0-9 .:_-]/gi, "").slice(0, 80) || "unknown";
};

/**
 * The ledger refusals (limits/ledger.ts advance) that hold for every later attempt under the same key. "idempotency
 * claim expired" is not one: the next begin re-leases the claim, so that refusal stays a retryable 503.
 */
const FINAL_CREATE_REFUSALS: ReadonlyArray<string> = [
  "allocation intent changed",
  "allocation intent cannot be replaced",
  "a completed idempotency record cannot change",
  "creation cancellation is fenced",
  "allocation reservation expired",
  "fork capture intent changed",
  "fork destination identity changed",
];
export const finalCreateRefusal = (operation: string): string | undefined => {
  const prefix = "persistCreateIntent: ";
  if (!operation.startsWith(prefix)) return undefined;
  const reason = operation.slice(prefix.length);
  return FINAL_CREATE_REFUSALS.includes(reason) ? reason : undefined;
};
