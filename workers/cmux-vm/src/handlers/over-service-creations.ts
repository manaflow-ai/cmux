/**
 * VM slots still held by service creates that are over. A create whose request died after its send began keeps its slot
 * (limits/ledger.ts): no list shows it, no caller retries it, and it never lapses. A team with a VM limit was then
 * refused 429 while it listed no VM (cmux-vm.yml smoke-production, seen on every run read back to 2026-12-12).
 */
import { Clock, Effect, Option } from "effect";
import { name, type Named } from "@gdp-ts/core";
import { OwnershipStore } from "../db/stores.ts";
import { actorRef, type Principal } from "../domain/principal.ts";
import { logTimedEvent } from "../lib/timing.ts";
import { parseVmId } from "../lib/ids.ts";
import type { RetainedCreationSlot } from "../limits/ledger.ts";
import { TenantLimits } from "../limits/service.ts";
import type { KeyHasScope } from "../proofs/key-has-scope.ts";
import { pendingVmCreation, pendingVmCreationEvidenceOf } from "../proofs/vm-creation.ts";
import { UpstreamClient } from "../upstream/client.ts";
import { cleanupForkSnapshot } from "./fork-snapshot-cleanup.ts";

/**
 * What the platform, the one service client that creates for teams, still does under a create's key after a send
 * (cmux-platform, read 2026-12-26; each value names its constant there). Change it there and here together.
 */
export const PLATFORM_CREATE_MS = {
  /** src/server/cloud/domain/Cloud.ts CREATE_RETRY_WINDOW_MS: no retry starts later than this after the create began. */
  retryWindow: 5 * 60_000,
  /** src/server/cloud/domain/Cloud.ts CREATE_RETRY_DELAY_CAP_MS: the longest wait before a retry decided inside it. */
  retryDelay: 30_000,
  /** src/server/cloud/vmapi/CloudProvider.ts CREATE_TIMEOUT_MS: how long that last retry waits for our answer. */
  call: 270_000,
  /** src/server/cloud/domain/Cloud.ts CANCEL_FIND_WINDOW_MS: a create a delete cancelled is looked for this long. */
  cancelFind: 5 * 60_000,
  /** src/server/cloud/domain/Cloud.ts CANCEL_FIND_CALL_BOUND_MS: the last such look. */
  cancelFindCall: 60_000,
} as const;

/** From a create's last send to where nobody works on it any more: all of the above in a row (16 min), twice over. */
export const SERVICE_CREATE_OVER_MS = 2 * Object.values(PLATFORM_CREATE_MS).reduce((sum, ms) => sum + ms, 0);

/** The ledger's largest page of held creates. */
const PAGE = 64;
/** Creates ended per refused create, each with two provider reads: the caller waits for them. The rest go next time. */
const ENDED_PER_REFUSAL = 8;

/**
 * Ends one create that is over: only when the provider has no VM at its exact slug and no row was written for it. It
 * deletes nothing: a VM that is there keeps its slot, for its own caller to reconcile or cancel.
 */
const endOver = <C>(caller: Named<C, Principal>, scope: KeyHasScope<C, "vm:write">, slot: RetainedCreationSlot) =>
  Effect.gen(function* () {
    const id = parseVmId(slot.vmId);
    if (Option.isNone(id)) return false;
    const { tenantId } = caller.value;
    return yield* name(id.value, (vm) => Effect.gen(function* () {
      const pending = yield* pendingVmCreation(caller, vm, { scoped: slot.key });
      if (pending === null) return false;
      if ((yield* (yield* OwnershipStore).allocationStatus(tenantId, vm.value)) !== "absent") return false;
      if (!(yield* (yield* UpstreamClient).creationAbsent(caller, vm, { pending, scope }))) return false;
      if (!(yield* (yield* TenantLimits).endOverCreation(tenantId, slot.key, vm.value, slot.startedMs, SERVICE_CREATE_OVER_MS))) return false;
      const { snapshotId } = pendingVmCreationEvidenceOf(pending);
      if (snapshotId !== undefined) yield* cleanupForkSnapshot(caller, scope, snapshotId).pipe(Effect.ignore);
      return true;
    }));
  }).pipe(Effect.catchAll(() => Effect.succeed(false)));

/**
 * For a service create refused at its team's limit: ends this service's creates that are over and answers how many, so
 * the caller asks for a slot again. Logs what the team held, as numbers only: its limit, its live VMs, the slots
 * unfinished creates hold, how many of those are over and how many were ended, and the oldest one's age.
 */
export const endOverServiceCreations = <C>(caller: Named<C, Principal>, scope: KeyHasScope<C, "vm:write">, limit: number) =>
  Effect.gen(function* () {
    const { actor, tenantId } = caller.value;
    if (actor.kind !== "service") return 0;
    const held = yield* (yield* TenantLimits).retainedCreations(tenantId, actorRef(actor), PAGE);
    const live = yield* (yield* OwnershipStore).countLive(tenantId, "vm");
    const now = yield* Clock.currentTimeMillis;
    const over = held.filter((slot) => now - slot.startedMs >= SERVICE_CREATE_OVER_MS);
    const ended = (yield* Effect.forEach(over.filter((slot) => !slot.cancelRequested).slice(0, ENDED_PER_REFUSAL), (slot) => endOver(caller, scope, slot), { concurrency: 4 })).filter(Boolean).length;
    yield* logTimedEvent("vm_create_over_limit", {
      vmLimit: limit, vmLive: live, heldCreates: held.length,
      overCreates: over.length, endedCreates: ended,
      oldestHeldMin: held[0] === undefined ? 0 : Math.floor((now - held[0].startedMs) / 60_000),
    });
    return ended;
  }).pipe(Effect.catchAll(() => Effect.succeed(0)));
