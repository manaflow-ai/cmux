/**
 * VM slots still held by service creates that are over. A create whose request died after its send began keeps its slot
 * (limits/ledger.ts): no list shows it, no caller retries it, and it never lapses. A team with a VM limit was then
 * refused 429 while it listed no VM (cmux-vm.yml smoke-production, seen on every run read back to 2026-12-12).
 */
import { Clock, Effect } from "effect";
import type { Named } from "@gdp-ts/core";
import { OwnershipStore } from "../db/stores.ts";
import { actorRef, type Principal } from "../domain/principal.ts";
import { logTimedEvent } from "../lib/timing.ts";
import { TenantLimits } from "../limits/service.ts";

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

/**
 * Logs what a refused service create's team holds, as numbers only: its limit, its live VMs, the slots this service's
 * unfinished creates hold, how many of those are over, and the oldest one's age. Changes nothing, fails nothing.
 */
export const countOverServiceCreations = <C>(caller: Named<C, Principal>, limit: number) =>
  Effect.gen(function* () {
    const { actor, tenantId } = caller.value;
    if (actor.kind !== "service") return;
    const held = yield* (yield* TenantLimits).retainedCreations(tenantId, actorRef(actor), PAGE);
    const live = yield* (yield* OwnershipStore).countLive(tenantId, "vm");
    const now = yield* Clock.currentTimeMillis;
    yield* logTimedEvent("vm_create_over_limit", {
      vmLimit: limit, vmLive: live, heldCreates: held.length,
      overCreates: held.filter((slot) => now - slot.startedMs >= SERVICE_CREATE_OVER_MS).length,
      oldestHeldMin: held[0] === undefined ? 0 : Math.floor((now - held[0].startedMs) / 60_000),
    });
  }).pipe(Effect.catchAll(() => Effect.void));
