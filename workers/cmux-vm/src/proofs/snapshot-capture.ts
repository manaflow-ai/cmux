/** Trusted: operation-specific authority never grants access to unrelated snapshots. */
import { defineProof, type Named, type Proof } from "@gdp-ts/core";
import { Effect, Option } from "effect";
import { SnapshotCreationStatus, SnapshotSummary } from "../api/snapshots.ts";
import { SnapshotStore } from "../db/snapshots.ts";
import { actorRef, carriesRequiredLabels, reachesCloudResource, type Principal } from "../domain/principal.ts";
import { snapshotNotFound, unavailable } from "../errors.ts";
import { parseSnapshotId, type SnapshotId } from "../lib/ids.ts";
import { TenantLimits } from "../limits/service.ts";
import type { SnapshotCapture, SnapshotKeyFence } from "../limits/snapshot-capture.ts";
import { scopedForkSnapshotKey } from "../auth/idempotency-key.ts";
import type { KeyHasScope } from "./key-has-scope.ts";

/** VM write authority delegated only to this fork's exact intermediate snapshot. */
export interface ForkSnapshotAccess<C, S> extends Proof<"ForkSnapshotAccess", [C, S]> {}
const ForkAccess = defineProof("ForkSnapshotAccess");
export type CaptureWriteScope<C, S> = KeyHasScope<C, "snapshot:write"> | ForkSnapshotAccess<C, S>;
export const forkSnapshotAccess = <C, S>(caller: Named<C, Principal>, snapshot: Named<S, SnapshotId>, key: string, _scope: KeyHasScope<C, "vm:write">) => Effect.gen(function* () {
  const parent = yield* (yield* TenantLimits).inspect(caller.value.tenantId, key).pipe(Effect.mapError(unavailable));
  const p = parent?.progress, principal = caller.value;
  if (p?.phase !== "capturing" || p.snapshotId !== snapshot.value || p.captureKey !== (yield* scopedForkSnapshotKey(key))
    || principal.resourceAllowlist !== null || !carriesRequiredLabels(principal, p.receipt.labels)
    || !reachesCloudResource(principal, { labels: p.receipt.labels, createdBy: p.createdBy })
    || (principal.actor.kind === "service" && actorRef(principal.actor) !== p.createdBy)) return yield* Effect.fail(snapshotNotFound());
  return ForkAccess.prove(caller, snapshot);
});

export interface AuthorizedSnapshotCapture<C, S> extends Proof<"AuthorizedSnapshotCapture", [C, S]> {}
const Authorized = defineProof("AuthorizedSnapshotCapture");
const evidence = new WeakMap<object, SnapshotCapture>();
export const snapshotCaptureEvidenceOf = <C, S>(proof: AuthorizedSnapshotCapture<C, S>): SnapshotCapture => {
  const record = evidence.get(proof);
  if (record === undefined) throw new Error("snapshot capture proof was not minted by src/proofs");
  return record;
};
export const authorizedSnapshotCapture = <C, S>(caller: Named<C, Principal>, snapshot: Named<S, SnapshotId>) => Effect.gen(function* () {
  const result = yield* (yield* TenantLimits).snapshotCapture(caller.value.tenantId, { op: "get", id: snapshot.value }).pipe(Effect.mapError(unavailable));
  if (result.state !== "record" || result.record.intent.id !== snapshot.value) return yield* Effect.fail(snapshotNotFound());
  const { record } = result, p = caller.value;
  const originalActor = actorRef(p.actor) === record.intent.createdBy;
  const selected = p.resourceAllowlist === null || p.resourceAllowlist.has(snapshot.value)
    || (originalActor && p.resourceAllowlist.has(record.intent.sourceVmId));
  if (!selected || !carriesRequiredLabels(p, record.intent.labels) || !reachesCloudResource(p, record.intent)
    || (p.actor.kind === "service" && !originalActor)) return yield* Effect.fail(snapshotNotFound());
  const row = yield* (yield* SnapshotStore).inspect(p.tenantId, snapshot.value).pipe(Effect.mapError(unavailable));
  if (Option.isSome(row) && (!carriesRequiredLabels(p, row.value.labels) || !reachesCloudResource(p, row.value) || row.value.createdBy !== record.intent.createdBy)) return yield* Effect.fail(snapshotNotFound());
  const proof: AuthorizedSnapshotCapture<C, S> = Object.freeze({ ...Authorized.prove(caller, snapshot) });
  evidence.set(proof, record);
  return proof;
});

/** A fence carries namespace authority only; it never grants access to a resource. */
export const snapshotFenceAllowed = (principal: Principal, fence: SnapshotKeyFence) =>
  carriesRequiredLabels(principal, fence.labels) && reachesCloudResource(principal, fence)
  && (principal.actor.kind !== "service" || actorRef(principal.actor) === fence.createdBy);

/** A legacy completed key is backed by canonical SQL ownership, never guessed from provider listings. */
export const legacySnapshotCaptureStatus = <C>(caller: Named<C, Principal>, rawId: string) => Effect.gen(function* () {
  const id = parseSnapshotId(rawId);
  if (Option.isNone(id)) return yield* Effect.fail(unavailable());
  const stored = yield* (yield* SnapshotStore).inspect(caller.value.tenantId, id.value).pipe(Effect.mapError(unavailable));
  if (Option.isNone(stored)) return yield* Effect.fail(snapshotNotFound());
  const row = stored.value, principal = caller.value, originalActor = actorRef(principal.actor) === row.createdBy;
  const selected = principal.resourceAllowlist === null || principal.resourceAllowlist.has(row.id)
    || (originalActor && row.sourceVmId !== null && principal.resourceAllowlist.has(row.sourceVmId));
  if (!selected || !carriesRequiredLabels(principal, row.labels) || !reachesCloudResource(principal, row)
    || (principal.actor.kind === "service" && !originalActor)) return yield* Effect.fail(snapshotNotFound());
  return new SnapshotCreationStatus({ id: row.id, state: row.deleted ? "deleted" : "committed", retryCreate: false,
    receipt: new SnapshotSummary({ id: row.id, sourceVmId: row.sourceVmId, displayName: row.displayName, labels: row.labels, createdAt: row.createdAt.toISOString() }) });
});
