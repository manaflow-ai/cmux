/**
 * One Durable Object per tenant (named by tenant id). A Durable Object runs one
 * call at a time, so the ledger's read-modify-write steps cannot interleave:
 * two concurrent creates cannot both take the last quota slot, and two
 * requests with the same idempotency key cannot both start.
 */
import type { SnapshotCaptureCommand, SnapshotCaptureResult } from "./snapshot-capture.ts";
import type { MeshCreationCommand, MeshCreationResult } from "./mesh-creation.ts";
import type { AgentSlotOutcome } from "./agent-slots.ts";
import type { GeneratedCreation, GeneratedCreationPage } from "../domain/generated-creation.ts";
import { DurableObject } from "cloudflare:workers";
import { Schema } from "effect";
import type { AddressCensus } from "../upstream/address-census.ts";
import { AddressReserve } from "./address-reserve.ts";
import { CreateAdmissionQueue, SendOutcome, type AdmitOptions, type CreateAdmission, type CreateQueueSnapshot } from "./create-admission.ts";
import {
  TenantLedger,
  type LedgerStorage,
  type CancelCreationDecision,
  type IdempotencyRecord,
  type IdempotencyBegin,
  type IdempotencyProgress,
  type RateClass,
  type RateDecision,
  type RateRule,
  type ReserveDecision,
  type RetainedCreationSlot,
} from "./ledger.ts";

const storageOf = (store: DurableObjectStorage | DurableObjectTransaction): LedgerStorage => ({
  get: (key) => store.get(key), put: (key, value) => store.put(key, value),
  delete: (key) => store.delete(key), list: (options) => store.list(options),
  getMany: (keys) => store.get([...keys]), deleteMany: (keys) => store.delete([...keys]),
  transaction: (run) => "transaction" in store ? store.transaction((tx) => run(storageOf(tx))) : run(storageOf(store)),
});

const isSendOutcome = Schema.is(SendOutcome);

/** Outside the ledger's and the queue's key spaces. */
const ADDRESS_CENSUS_KEY = "address census";

export class TenantLimitsObject extends DurableObject {
  private readonly ledger = new TenantLedger(storageOf(this.ctx.storage));
  /** Used only by the object named PROVIDER_CREATE_QUEUE_NAME: the environment's provider create queue. */
  private readonly createQueue = new CreateAdmissionQueue(storageOf(this.ctx.storage));
  private readonly addressReserve = new AddressReserve();
  private reserveLoaded = false;

  private async loadReserve(): Promise<void> {
    if (this.reserveLoaded) return;
    const census = await this.ctx.storage.get<AddressCensus>(ADDRESS_CENSUS_KEY);
    if (!this.reserveLoaded && census !== undefined) this.addressReserve.record(census);
    this.reserveLoaded = true;
  }

  /**
   * `internal`: ours or a spare, which may not take the customer address reserve (limits/address-reserve.ts) at
   * `reserveRatio`; checked before the queue, and every create the queue admits counts against the free addresses.
   */
  async admitCreate(holder: string, cap: number, queueWaitMs: number, leaseMs: number, background?: boolean, tenant?: string, internal?: boolean, reserveRatio?: number, resume?: boolean, startSlots?: number, options?: AdmitOptions): Promise<CreateAdmission> {
    await this.loadReserve();
    const refusal = this.addressReserve.check(holder, internal === true, reserveRatio ?? 0, Date.now());
    if (refusal !== null) {
      console.log(JSON.stringify({ event: "cmux_vm_address_reserve_refused", tenant: tenant ?? null, background: background === true, free: refusal.free, reserve: refusal.reserve }));
      const { inFlight, queued } = this.createQueue.state;
      this.createQueue.countRefusal("address_reserve");
      return { admitted: false, reason: "address_reserve", waitedMs: 0, inFlight, queued, retryAfterMs: refusal.retryAfterMs };
    }
    const outcome = await this.createQueue.admit(holder, { cap, queueWaitMs, leaseMs, ...(startSlots !== undefined && startSlots > 0 ? { startSlots } : {}), ...(options?.adaptive === undefined ? {} : { adaptive: options.adaptive }) }, background === true, tenant, resume === true, options);
    if (outcome.admitted) this.addressReserve.took(holder);
    return outcome;
  }
  /** `outcome`: how the send ended (create-admission.ts SendOutcome); anything else teaches the limit nothing. */
  releaseCreate(holder: string, outcome?: unknown): Promise<void> { return this.createQueue.release(holder, isSendOutcome(outcome) ? outcome : undefined); }
  parkCreate(holder: string): Promise<void> { return this.createQueue.park(holder); }
  readCreateQueue(): Promise<CreateQueueSnapshot> { return this.createQueue.snapshot(); }
  /** The last address census (src/upstream/address-census.ts), kept by the queue object for admission to read. */
  async recordAddressCensus(census: AddressCensus): Promise<void> {
    await this.ctx.storage.put(ADDRESS_CENSUS_KEY, census);
    this.addressReserve.record(census);
    this.reserveLoaded = true;
  }
  async addressCensus(): Promise<AddressCensus | null> { return (await this.ctx.storage.get<AddressCensus>(ADDRESS_CENSUS_KEY)) ?? null; }

  meshCreation(command: MeshCreationCommand, nowMs: number): Promise<MeshCreationResult> { return this.ledger.meshCreation(command, nowMs); }

  snapshotCapture(command: SnapshotCaptureCommand, nowMs: number): Promise<SnapshotCaptureResult> { return this.ledger.snapshotCapture(command, nowMs); }

  beginCreateSend(key: string, vmId: string, token: string, nowMs: number): Promise<boolean> { return this.ledger.beginCreateSend(key, vmId, token, nowMs); }
  settleAbsentCancellation(key: string, vmId: string, nowMs: number): Promise<boolean> { return this.ledger.settleAbsentCancellation(key, vmId, nowMs); }
  retainedCreations(createdBy: string, limit: number): Promise<ReadonlyArray<RetainedCreationSlot>> { return this.ledger.retainedCreations(createdBy, limit); }
  endOverCreation(key: string, vmId: string, startedMs: number, overMs: number, nowMs: number): Promise<boolean> { return this.ledger.endOverCreation(key, vmId, startedMs, overMs, nowMs); }
  readmitCreation(key: string, vmId: string, limit: number, liveCount: number, nowMs: number): Promise<"readmitted" | "over_quota" | "none"> { return this.ledger.readmitCreation(key, vmId, limit, liveCount, nowMs); }
  rejectCreateSend(key: string, vmId: string, token: string): Promise<boolean> { return this.ledger.rejectCreateSend(key, vmId, token); }
  creationActive(key: string, vmId: string): Promise<boolean> { return this.ledger.creationActive(key, vmId); }
  cancelCreation(key: string, vmId: string): Promise<CancelCreationDecision> { return this.ledger.cancelCreation(key, vmId); }
  settleCancellation(key: string, vmId: string): Promise<boolean> { return this.ledger.settleCancellation(key, vmId); }

  inspect(key: string): Promise<IdempotencyRecord | null> { return this.ledger.inspect(key); }
  quarantineForkClaim(key: string, nowMs: number): Promise<boolean> { return this.ledger.quarantineForkClaim(key, nowMs); }

  async settleCreation(key: string, vmId: string, nowMs: number): Promise<boolean> {
    try { await this.ledger.settleCreation(key, vmId, nowMs); return true; }
    catch { return false; }
  }

  creationReservation(key: string, vmId: string): Promise<string | null> { return this.ledger.creationReservation(key, vmId); }

  rate(rateClass: RateClass, rule: RateRule, nowMs: number): Promise<RateDecision> {
    return this.ledger.rate(rateClass, rule, nowMs);
  }

  reserve(kind: string, limit: number, liveCount: number, nowMs: number, reservationId: string): Promise<ReserveDecision> {
    return this.ledger.reserve(kind, limit, liveCount, nowMs, reservationId);
  }

  admitAgentSlot(agent: string, limit: number, ownedVmIds: ReadonlyArray<string>, nowMs: number, slotId: string, heldBoundMs?: number): Promise<boolean> { return this.ledger.admitAgentSlot(agent, limit, ownedVmIds, nowMs, slotId, heldBoundMs); }
  describeAgentSlots(agent: string, ownedVmIds: ReadonlyArray<string>, nowMs: number): Promise<ReadonlyArray<string>> { return this.ledger.describeAgentSlots(agent, ownedVmIds, nowMs); }
  settleAgentSlot(agent: string, slotId: string, outcome: AgentSlotOutcome, nowMs: number): Promise<void> { return this.ledger.settleAgentSlot(agent, slotId, outcome, nowMs); }
  bindAgentCreation(agent: string, creationKey: string, vmId: string, nowMs: number): Promise<void> { return this.ledger.bindAgentCreation(agent, creationKey, vmId, nowMs); }
  forgetAgentVm(vmId: string, creationKey: string | null): Promise<void> { return this.ledger.forgetAgentVm(vmId, creationKey); }

  release(reservationId: string): Promise<void> {
    return this.ledger.release(reservationId);
  }

  listGenerated(scope: string, cursor: string | undefined, limit: number, pending?: boolean): Promise<GeneratedCreationPage> { return this.ledger.listGenerated(scope, cursor, limit, pending); }

  begin(key: string, fingerprint: string, nowMs: number, clientFingerprint?: string, generated?: GeneratedCreation, holder?: string): Promise<IdempotencyBegin> {
    return this.ledger.begin(key, fingerprint, nowMs, clientFingerprint, generated, holder);
  }

  /** true, or the ledger's refusal reason (never swallowed: a bare false became an anonymous 503 on staging). */
  async advance(key: string, progress: IdempotencyProgress, nowMs: number, holder?: string): Promise<true | string> {
    // Expected stale/conflicting claims return a receipt rather than a rejected RPC promise.
    try { await this.ledger.advance(key, progress, nowMs, holder); return true; }
    catch (cause) { return cause instanceof Error && cause.message !== "" ? cause.message : "allocation journal write was not confirmed"; }
  }

  renew(key: string, nowMs: number, holder?: string): Promise<void> {
    return this.ledger.renew(key, nowMs, holder);
  }

  abandon(key: string, nowMs: number, holder?: string): Promise<void> {
    return this.ledger.abandon(key, nowMs, holder);
  }

  lock(key: string, holder: string, leaseMs: number, nowMs: number): Promise<boolean> {
    return this.ledger.lock(key, holder, leaseMs, nowMs);
  }

  unlock(key: string, holder: string): Promise<void> {
    return this.ledger.unlock(key, holder);
  }

  lockUnlessCovered(key: string, holder: string, leaseMs: number, nowMs: number, coverageKey: string, need: number): Promise<"taken" | "busy" | "covered"> {
    return this.ledger.lockUnlessCovered(key, holder, leaseMs, nowMs, coverageKey, need);
  }

  coverageWant(key: string): Promise<number> { return this.ledger.coverageWant(key); }
  coverageWanted(key: string): Promise<number> { return this.ledger.coverageWanted(key); }
  coverageApplied(key: string, upTo: number): Promise<void> { return this.ledger.coverageApplied(key, upTo); }
}
