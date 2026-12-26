/**
 * Per-tenant rate limits, create reservations (quota) and idempotency keys, as
 * an Effect service. The live layer talks to one Durable Object per tenant;
 * the memory layer runs the same ledger in process for tests.
 */
import { SnapshotCaptureResult, type SnapshotCaptureCommand } from "./snapshot-capture.ts";
import type { AgentSlotOutcome } from "./agent-slots.ts";
import { MeshCreationResult, type MeshCreationCommand } from "./mesh-creation.ts";
import { Context, Data, Effect, Layer, Schema } from "effect";
import { GeneratedCreationPage, type GeneratedCreation } from "../domain/generated-creation.ts";
import type { TenantId } from "../lib/ids.ts";
import type { TenantLimitsObject } from "./durable-object.ts";
import {
  CancelCreationDecision,
  IdempotencyBegin,
  IdempotencyRecord,
  memoryLedgerStorage,
  RateDecision,
  ReserveDecision,
  RetainedCreationSlot,
  TenantLedger,
  type IdempotencyProgress,
  type LedgerStorage,
  type RateClass,
  type RateRule,
} from "./ledger.ts";

/** The limits store could not be reached; the request is refused rather than let through. */
export class LimitsUnavailable extends Data.TaggedError("LimitsUnavailable")<{ readonly cause: unknown }> {}

export interface TenantLimitsService {
  readonly meshCreation: (tenantId: TenantId, command: MeshCreationCommand) => Effect.Effect<MeshCreationResult, LimitsUnavailable>;
  readonly quarantineForkClaim: (tenantId: TenantId, key: string) => Effect.Effect<boolean, LimitsUnavailable>;
  readonly snapshotCapture: (tenantId: TenantId, command: SnapshotCaptureCommand) => Effect.Effect<SnapshotCaptureResult, LimitsUnavailable>;
  readonly beginCreateSend: (tenantId: TenantId, key: string, vmId: string, token: string) => Effect.Effect<boolean, LimitsUnavailable>;
  readonly settleAbsentCancellation: (tenantId: TenantId, key: string, vmId: string) => Effect.Effect<boolean, LimitsUnavailable>;
  /** Unfinished creates by `createdBy` that still hold a retained VM slot, oldest first (ledger.retainedCreations). */
  readonly retainedCreations: (tenantId: TenantId, createdBy: string, limit: number) => Effect.Effect<ReadonlyArray<RetainedCreationSlot>, LimitsUnavailable>;
  /** Ends a create that is over and whose slug was read as absent; false when anything about it changed (ledger.endOverCreation). */
  readonly endOverCreation: (tenantId: TenantId, key: string, vmId: string, startedMs: number, overMs: number) => Effect.Effect<boolean, LimitsUnavailable>;
  readonly readmitCreation: (tenantId: TenantId, key: string, vmId: string, limit: number, liveCount: number) => Effect.Effect<"readmitted" | "over_quota" | "none", LimitsUnavailable>;
  readonly rejectCreateSend: (tenantId: TenantId, key: string, vmId: string, token: string) => Effect.Effect<void, LimitsUnavailable>;
  readonly creationActive: (tenantId: TenantId, key: string, vmId: string) => Effect.Effect<boolean, LimitsUnavailable>;
  readonly cancelCreation: (tenantId: TenantId, key: string, vmId: string) => Effect.Effect<CancelCreationDecision, LimitsUnavailable>;
  readonly settleCancellation: (tenantId: TenantId, key: string, vmId: string) => Effect.Effect<void, LimitsUnavailable>;
  readonly inspect: (tenantId: TenantId, key: string) => Effect.Effect<IdempotencyRecord | null, LimitsUnavailable>;
  readonly settleCreation: (tenantId: TenantId, key: string, vmId: string) => Effect.Effect<void, LimitsUnavailable>;
  readonly creationReservation: (tenantId: TenantId, key: string, vmId: string) => Effect.Effect<string | null, LimitsUnavailable>;
  readonly rate: (tenantId: TenantId, rateClass: RateClass, rule: RateRule) => Effect.Effect<RateDecision, LimitsUnavailable>;
  readonly reserve: (tenantId: TenantId, kind: string, limit: number, liveCount: number) => Effect.Effect<ReserveDecision, LimitsUnavailable>;
  readonly release: (tenantId: TenantId, reservationId: string) => Effect.Effect<void>;
  /** An agent key's live-VM budget, admitted atomically (agent-slots.ts): false at `limit`. */
  readonly admitAgentSlot: (tenantId: TenantId, agent: string, limit: number, ownedVmIds: ReadonlyArray<string>, slotId: string, heldBoundMs?: number) => Effect.Effect<boolean, LimitsUnavailable>;
  /** Read only: one line per VM or slot filling an agent key's budget, for the cap refusal (agent-slots.ts). */
  readonly describeAgentSlots: (tenantId: TenantId, agent: string, ownedVmIds: ReadonlyArray<string>) => Effect.Effect<ReadonlyArray<string>, LimitsUnavailable>;
  readonly settleAgentSlot: (tenantId: TenantId, agent: string, slotId: string, outcome: AgentSlotOutcome) => Effect.Effect<void, LimitsUnavailable>;
  readonly bindAgentCreation: (tenantId: TenantId, agent: string, creationKey: string, vmId: string) => Effect.Effect<void, LimitsUnavailable>;
  readonly forgetAgentVm: (tenantId: TenantId, vmId: string, creationKey: string | null) => Effect.Effect<void, LimitsUnavailable>;
  readonly listGenerated: (tenantId: TenantId, scope: string, cursor: string | undefined, limit: number, pending?: boolean) => Effect.Effect<GeneratedCreationPage, LimitsUnavailable>;
  readonly begin: (tenantId: TenantId, key: string, fingerprint: string, clientFingerprint?: string, generated?: GeneratedCreation, holder?: string) => Effect.Effect<IdempotencyBegin, LimitsUnavailable>;
  readonly advance: (tenantId: TenantId, key: string, progress: IdempotencyProgress, holder?: string) => Effect.Effect<void, LimitsUnavailable>;
  readonly abandon: (tenantId: TenantId, key: string, holder?: string) => Effect.Effect<void>;
  /** Heartbeat: keeps this request's claim on `key` alive; a request that dies stops renewing and the claim lapses. */
  readonly renew: (tenantId: TenantId, key: string, holder?: string) => Effect.Effect<void>;
  /** Takes the tenant-scoped lock `key` for `holder` for `leaseMs`; false while another holder has it. */
  readonly lock: (tenantId: TenantId, key: string, holder: string, leaseMs: number) => Effect.Effect<boolean, LimitsUnavailable>;
  /** Releases the lock if `holder` holds it; best effort (the lease ends it otherwise). */
  readonly unlock: (tenantId: TenantId, key: string, holder: string) => Effect.Effect<void>;
  /** `lock`, unless coverage `coverageKey` already applied change `need`: then "covered", and nothing is taken. */
  readonly lockUnlessCovered: (
    tenantId: TenantId, key: string, holder: string, leaseMs: number, coverageKey: string, need: number,
  ) => Effect.Effect<"taken" | "busy" | "covered", LimitsUnavailable>;
  /** Counts one more change that needs an apply under coverage `key`; answers its number. */
  readonly coverageWant: (tenantId: TenantId, key: string) => Effect.Effect<number, LimitsUnavailable>;
  /** The number of the latest change counted under `key`. */
  readonly coverageWanted: (tenantId: TenantId, key: string) => Effect.Effect<number, LimitsUnavailable>;
  /** Records that an apply covering every change up to `upTo` landed. */
  readonly coverageApplied: (tenantId: TenantId, key: string, upTo: number) => Effect.Effect<void, LimitsUnavailable>;
}

export class TenantLimits extends Context.Tag("cmux-vm/TenantLimits")<TenantLimits, TenantLimitsService>() {}

/** The ledger operations, whether a Durable Object stub or an in-process ledger. */
interface LedgerHandle {
  meshCreation(command: MeshCreationCommand, nowMs: number): Promise<MeshCreationResult>;
  quarantineForkClaim(key: string, nowMs: number): Promise<boolean>;
  snapshotCapture(command: SnapshotCaptureCommand, nowMs: number): Promise<SnapshotCaptureResult>;
  beginCreateSend(key: string, vmId: string, token: string, nowMs: number): Promise<boolean>;
  settleAbsentCancellation(key: string, vmId: string, nowMs: number): Promise<boolean>;
  retainedCreations(createdBy: string, limit: number): Promise<ReadonlyArray<RetainedCreationSlot>>;
  endOverCreation(key: string, vmId: string, startedMs: number, overMs: number, nowMs: number): Promise<boolean>;
  readmitCreation(key: string, vmId: string, limit: number, liveCount: number, nowMs: number): Promise<"readmitted" | "over_quota" | "none">;
  rejectCreateSend(key: string, vmId: string, token: string): Promise<boolean>;
  creationActive(key: string, vmId: string): Promise<boolean>;
  cancelCreation(key: string, vmId: string): Promise<CancelCreationDecision>;
  settleCancellation(key: string, vmId: string): Promise<boolean>;
  inspect(key: string): Promise<IdempotencyRecord | null>;
  settleCreation(key: string, vmId: string, nowMs: number): Promise<void>;
  creationReservation(key: string, vmId: string): Promise<string | null>;
  rate(rateClass: RateClass, rule: RateRule, nowMs: number): Promise<RateDecision>;
  reserve(kind: string, limit: number, liveCount: number, nowMs: number, reservationId: string): Promise<ReserveDecision>;
  release(reservationId: string): Promise<void>;
  admitAgentSlot(agent: string, limit: number, ownedVmIds: ReadonlyArray<string>, nowMs: number, slotId: string, heldBoundMs?: number): Promise<boolean>;
  describeAgentSlots(agent: string, ownedVmIds: ReadonlyArray<string>, nowMs: number): Promise<ReadonlyArray<string>>;
  settleAgentSlot(agent: string, slotId: string, outcome: AgentSlotOutcome, nowMs: number): Promise<void>;
  bindAgentCreation(agent: string, creationKey: string, vmId: string, nowMs: number): Promise<void>;
  forgetAgentVm(vmId: string, creationKey: string | null): Promise<void>;
  listGenerated(scope: string, cursor: string | undefined, limit: number, pending?: boolean): Promise<GeneratedCreationPage>;
  begin(key: string, fingerprint: string, nowMs: number, clientFingerprint?: string, generated?: GeneratedCreation, holder?: string): Promise<IdempotencyBegin>;
  advance(key: string, progress: IdempotencyProgress, nowMs: number, holder?: string): Promise<void>;
  renew(key: string, nowMs: number, holder?: string): Promise<void>;
  abandon(key: string, nowMs: number, holder?: string): Promise<void>;
  lock(key: string, holder: string, leaseMs: number, nowMs: number): Promise<boolean>;
  unlock(key: string, holder: string): Promise<void>;
  lockUnlessCovered(key: string, holder: string, leaseMs: number, nowMs: number, coverageKey: string, need: number): Promise<"taken" | "busy" | "covered">;
  coverageWant(key: string): Promise<number>;
  coverageWanted(key: string): Promise<number>;
  coverageApplied(key: string, upTo: number): Promise<void>;
}

const makeService = (ledgerFor: (tenantId: TenantId) => LedgerHandle): TenantLimitsService => {
  const call = <A>(run: (ledger: LedgerHandle, nowMs: number) => Promise<A>) => (tenantId: TenantId) =>
    Effect.flatMap(Effect.clockWith((clock) => clock.currentTimeMillis), (nowMs) =>
      Effect.tryPromise({ try: () => run(ledgerFor(tenantId), nowMs), catch: (cause) => new LimitsUnavailable({ cause }) }),
    );
  const confirmed = (value: boolean) => value ? Effect.void : Effect.fail(new LimitsUnavailable({ cause: "creation write was not confirmed" }));
  return {
    meshCreation: (tenantId, command) => call((ledger, now) => ledger.meshCreation(command, now))(tenantId).pipe(
      Effect.flatMap((value) => Schema.decodeUnknown(MeshCreationResult)(value).pipe(Effect.mapError((cause) => new LimitsUnavailable({ cause })))),
    ),
    quarantineForkClaim: (tenantId, key) => call((ledger, now) => ledger.quarantineForkClaim(key, now))(tenantId),
    snapshotCapture: (tenantId, command) => call((ledger, now) => ledger.snapshotCapture(command, now))(tenantId),
    beginCreateSend: (tenantId, key, vmId, token) => call((ledger, now) => ledger.beginCreateSend(key, vmId, token, now))(tenantId),
    settleAbsentCancellation: (tenantId, key, vmId) => call((ledger, now) => ledger.settleAbsentCancellation(key, vmId, now))(tenantId),
    retainedCreations: (tenantId, createdBy, limit) => call((ledger) => ledger.retainedCreations(createdBy, limit))(tenantId),
    endOverCreation: (tenantId, key, vmId, startedMs, overMs) => call((ledger, now) => ledger.endOverCreation(key, vmId, startedMs, overMs, now))(tenantId),
    readmitCreation: (tenantId, key, vmId, limit, liveCount) => call((ledger, now) => ledger.readmitCreation(key, vmId, limit, liveCount, now))(tenantId),
    rejectCreateSend: (tenantId, key, vmId, token) => call((ledger) => ledger.rejectCreateSend(key, vmId, token))(tenantId).pipe(Effect.flatMap(confirmed)),
    creationActive: (tenantId, key, vmId) => call((ledger) => ledger.creationActive(key, vmId))(tenantId),
    cancelCreation: (tenantId, key, vmId) => call((ledger) => ledger.cancelCreation(key, vmId))(tenantId),
    settleCancellation: (tenantId, key, vmId) => call((ledger) => ledger.settleCancellation(key, vmId))(tenantId).pipe(Effect.flatMap(confirmed)),
    inspect: (tenantId, key) => call((ledger) => ledger.inspect(key))(tenantId),
    settleCreation: (tenantId, key, vmId) => call((ledger, now) => ledger.settleCreation(key, vmId, now))(tenantId),
    creationReservation: (tenantId, key, vmId) => call((ledger) => ledger.creationReservation(key, vmId))(tenantId),
    rate: (tenantId, rateClass, rule) => call((ledger, now) => ledger.rate(rateClass, rule, now))(tenantId),
    reserve: (tenantId, kind, limit, liveCount) =>
      call((ledger, now) => ledger.reserve(kind, limit, liveCount, now, crypto.randomUUID()))(tenantId),
    // Releases are best effort: an unreleased reservation lapses on its own.
    release: (tenantId, reservationId) => call((ledger) => ledger.release(reservationId))(tenantId).pipe(Effect.ignore),
    admitAgentSlot: (tenantId, agent, limit, ownedVmIds, slotId, heldBoundMs) => call((ledger, now) => ledger.admitAgentSlot(agent, limit, ownedVmIds, now, slotId, heldBoundMs))(tenantId),
    describeAgentSlots: (tenantId, agent, ownedVmIds) => call((ledger, now) => ledger.describeAgentSlots(agent, ownedVmIds, now))(tenantId),
    settleAgentSlot: (tenantId, agent, slotId, outcome) => call((ledger, now) => ledger.settleAgentSlot(agent, slotId, outcome, now))(tenantId),
    bindAgentCreation: (tenantId, agent, creationKey, vmId) => call((ledger, now) => ledger.bindAgentCreation(agent, creationKey, vmId, now))(tenantId),
    forgetAgentVm: (tenantId, vmId, creationKey) => call((ledger) => ledger.forgetAgentVm(vmId, creationKey))(tenantId),
    listGenerated: (tenantId, scope, cursor, limit, pending) => call((ledger) => ledger.listGenerated(scope, cursor, limit, pending))(tenantId),
    begin: (tenantId, key, fingerprint, clientFingerprint, generated, holder) => call((ledger, now) => ledger.begin(key, fingerprint, now, clientFingerprint, generated, holder))(tenantId),
    advance: (tenantId, key, progress, holder) => call((ledger, now) => ledger.advance(key, progress, now, holder))(tenantId),
    renew: (tenantId, key, holder) => call((ledger, now) => ledger.renew(key, now, holder))(tenantId).pipe(Effect.ignore),
    // An unabandoned claim lapses after its lease.
    abandon: (tenantId, key, holder) => call((ledger, now) => ledger.abandon(key, now, holder))(tenantId).pipe(Effect.ignore),
    lock: (tenantId, key, holder, leaseMs) => call((ledger, now) => ledger.lock(key, holder, leaseMs, now))(tenantId),
    unlock: (tenantId, key, holder) => call((ledger) => ledger.unlock(key, holder))(tenantId).pipe(Effect.ignore),
    lockUnlessCovered: (tenantId, key, holder, leaseMs, coverageKey, need) =>
      call((ledger, now) => ledger.lockUnlessCovered(key, holder, leaseMs, now, coverageKey, need))(tenantId),
    coverageWant: (tenantId, key) => call((ledger) => ledger.coverageWant(key))(tenantId),
    coverageWanted: (tenantId, key) => call((ledger) => ledger.coverageWanted(key))(tenantId),
    coverageApplied: (tenantId, key, upTo) => call((ledger) => ledger.coverageApplied(key, upTo))(tenantId),
  };
};

/** RPC results cross a serialization boundary; decode them instead of trusting their type. */
const decoded =
  <A, I>(schema: Schema.Schema<A, I>) =>
  async (result: Promise<unknown>): Promise<A> =>
    Schema.decodeUnknownSync(schema)(await result);

/** Live: one Durable Object per tenant, addressed by tenant id. */
export const durableObjectLimitsLayer = (namespace: DurableObjectNamespace<TenantLimitsObject>): Layer.Layer<TenantLimits> =>
  Layer.succeed(
    TenantLimits,
    makeService((tenantId): LedgerHandle => {
      const stub = namespace.get(namespace.idFromName(tenantId));
      return {
        meshCreation: (command, nowMs) => decoded(MeshCreationResult)(stub.meshCreation(command, nowMs)),
        quarantineForkClaim: (key, nowMs) => decoded(Schema.Boolean)(stub.quarantineForkClaim(key, nowMs)),
        snapshotCapture: (command, nowMs) => decoded(SnapshotCaptureResult)(stub.snapshotCapture(command, nowMs)),
        beginCreateSend: (key, vmId, token, nowMs) => decoded(Schema.Boolean)(stub.beginCreateSend(key, vmId, token, nowMs)),
        settleAbsentCancellation: (key, vmId, nowMs) => decoded(Schema.Boolean)(stub.settleAbsentCancellation(key, vmId, nowMs)),
        endOverCreation: (key, vmId, startedMs, overMs, nowMs) => decoded(Schema.Boolean)(stub.endOverCreation(key, vmId, startedMs, overMs, nowMs)),
        retainedCreations: (createdBy, limit) => decoded(Schema.Array(RetainedCreationSlot))(stub.retainedCreations(createdBy, limit)),
        readmitCreation: (key, vmId, limit, liveCount, nowMs) => decoded(Schema.Literal("readmitted", "over_quota", "none"))(stub.readmitCreation(key, vmId, limit, liveCount, nowMs)),
        rejectCreateSend: (key, vmId, token) => decoded(Schema.Boolean)(stub.rejectCreateSend(key, vmId, token)),
        creationActive: (key, vmId) => decoded(Schema.Boolean)(stub.creationActive(key, vmId)),
        cancelCreation: (key, vmId) => decoded(CancelCreationDecision)(stub.cancelCreation(key, vmId)),
        settleCancellation: (key, vmId) => decoded(Schema.Boolean)(stub.settleCancellation(key, vmId)),
        inspect: (key) => decoded(Schema.NullOr(IdempotencyRecord))(stub.inspect(key)),
        settleCreation: async (key, vmId, nowMs) => {
          if (!await decoded(Schema.Boolean)(stub.settleCreation(key, vmId, nowMs))) throw new Error("allocation settlement was not confirmed");
        },
        creationReservation: (key, vmId) => decoded(Schema.NullOr(Schema.String))(stub.creationReservation(key, vmId)),
        rate: (rateClass, rule, nowMs) => decoded(RateDecision)(stub.rate(rateClass, rule, nowMs)),
        reserve: (kind, limit, liveCount, nowMs, reservationId) =>
          decoded(ReserveDecision)(stub.reserve(kind, limit, liveCount, nowMs, reservationId)),
        release: async (reservationId) => {
          await stub.release(reservationId);
        },
        admitAgentSlot: (agent, limit, ownedVmIds, nowMs, slotId, heldBoundMs) => decoded(Schema.Boolean)(stub.admitAgentSlot(agent, limit, [...ownedVmIds], nowMs, slotId, heldBoundMs)),
        describeAgentSlots: (agent, ownedVmIds, nowMs) => decoded(Schema.Array(Schema.String))(stub.describeAgentSlots(agent, [...ownedVmIds], nowMs)),
        settleAgentSlot: async (agent, slotId, outcome, nowMs) => {
          await stub.settleAgentSlot(agent, slotId, outcome, nowMs);
        },
        bindAgentCreation: async (agent, creationKey, vmId, nowMs) => {
          await stub.bindAgentCreation(agent, creationKey, vmId, nowMs);
        },
        forgetAgentVm: async (vmId, creationKey) => {
          await stub.forgetAgentVm(vmId, creationKey);
        },
        listGenerated: (scope, cursor, limit, pending) => decoded(GeneratedCreationPage)(stub.listGenerated(scope, cursor, limit, pending)),
        begin: (key, fingerprint, nowMs, clientFingerprint, generated, holder) => decoded(IdempotencyBegin)(stub.begin(key, fingerprint, nowMs, clientFingerprint, generated, holder)),
        advance: async (key, progress, nowMs, holder) => {
          const confirmed = await decoded(Schema.Union(Schema.Boolean, Schema.String))(stub.advance(key, progress, nowMs, holder));
          if (confirmed !== true) throw new Error(confirmed === false ? "allocation journal write was not confirmed" : confirmed);
        },
        renew: async (key, nowMs, holder) => {
          await stub.renew(key, nowMs, holder);
        },
        abandon: async (key, nowMs, holder) => {
          await stub.abandon(key, nowMs, holder);
        },
        lock: (key, holder, leaseMs, nowMs) => decoded(Schema.Boolean)(stub.lock(key, holder, leaseMs, nowMs)),
        unlock: async (key, holder) => {
          await stub.unlock(key, holder);
        },
        lockUnlessCovered: (key, holder, leaseMs, nowMs, coverageKey, need) =>
          decoded(Schema.Literal("taken", "busy", "covered"))(stub.lockUnlessCovered(key, holder, leaseMs, nowMs, coverageKey, need)),
        coverageWant: (key) => decoded(Schema.Number)(stub.coverageWant(key)),
        coverageWanted: (key) => decoded(Schema.Number)(stub.coverageWanted(key)),
        coverageApplied: async (key, upTo) => {
          await stub.coverageApplied(key, upTo);
        },
      };
    }),
  );

/** In process: the same ledger over memory, one per tenant. */
export const memoryLimitsLayer = (storageFor: (tenantId: TenantId) => LedgerStorage = () => memoryLedgerStorage()): Layer.Layer<TenantLimits> => {
  const ledgers = new Map<string, TenantLedger>();
  return Layer.succeed(
    TenantLimits,
    makeService((tenantId) => {
      const existing = ledgers.get(tenantId);
      if (existing !== undefined) return existing;
      const ledger = new TenantLedger(storageFor(tenantId));
      ledgers.set(tenantId, ledger);
      return ledger;
    }),
  );
};
