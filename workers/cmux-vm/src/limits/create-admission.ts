/**
 * Provider create admission: at most `cap` provider creates (`POST /v5/vms`) in flight per environment, the rest
 * queued first come, first served, for no longer than the caller can wait.
 *
 * Why (staging, 2026-11-27): when many creates reached the provider within a second or two, it answered the first 3 to
 * 8 and held the rest until our 120 s create timeout, with nothing made (54 of 162 creates in three windows). With at
 * most 3 in flight when a create arrived, no burst create hung. A create that waits here a few seconds and then gets
 * an answer beats one that is sent at once and hangs for 120 s; a create that cannot get a slot within its budget is
 * refused at once (a retryable 503 the platform retries with the same key) instead of hanging.
 *
 * One queue serves the whole environment: it lives in one Durable Object (TENANT_LIMITS under a name no tenant id can
 * take, `PROVIDER_CREATE_QUEUE_NAME`), which runs one call at a time. Every decision is made in one synchronous step
 * against the slots held at that moment (no version compare, handbook `burst-admitted-one-per-round.md`), so N
 * creates arriving together are each admitted, queued or refused on their first call.
 *
 * Slots are written through to storage, since the object may be evicted while a create holds one, and each slot is a
 * lease: a Worker that dies mid-create gives its slot back once `leaseMs` passes. Waiters live in memory only; a
 * waiter's call is pending, which keeps the object alive, and a lost waiter (the object restarted) fails its RPC,
 * which the caller treats as a retryable admission failure.
 *
 * A background create (a spare the platform makes ahead of anyone asking, `x-cmux-create-priority: background`) waits
 * behind every person's create: it joins the queue after them, and background creates hold at most `cap - 1` slots, so
 * one slot is always left for a person. Staging, 2026-11-27 14:00-15:00Z: the platform's spare fills made 123 VMs
 * while 341 creates were admitted and 1089 of 1430 attempts were refused (queue_full or wait_expired); a person's or a
 * journey's create was refused behind spares no one was waiting on.
 *
 * A person's start of a machine they already have (`resume`) goes ahead of every person's create: it joins the queue
 * after the starts already waiting and before the first create, so a restore does not wait out a burst of new
 * machines. Staging 2026-11-29 04:30-04:38Z: 23 starts took startMs 85 ms-38 s (8 past 13 s) while the person's
 * creates beside them waited 10-61 s for a slot with up to 28 queued, and failed creates held a slot each for their
 * whole 45 s provider budget. A start is one short provider call, so it delays the creates behind it by about that.
 * The cap is the same: a start still takes a slot.
 *
 * Such a start is never refused at once on the estimated wait; it waits up to its budget, then wait_expired. The
 * estimate counts holds learned from creates, which the provider can hold for their whole 45 s budget, so it said
 * "past 25 s" while a slot was a few seconds away. Staging 2026-11-29 07:07-07:11Z (after the change above): 10 of
 * 14 starts failed in 68-90 ms with no provider call, while 3 slots were held by creates (one held 45 s) and the 4
 * starts admitted waited 0.1-19.9 s.
 */
import { Schema } from "effect";
import type { LedgerStorage } from "./storage.ts";

/** The Durable Object name of the environment's queue: the space keeps it out of every tenant id (`[A-Za-z0-9_-]+`). */
export const PROVIDER_CREATE_QUEUE_NAME = "provider creates";

/**
 * Creates in flight per environment, from staging 2026-11-27: the provider answered at least the first 3 of every
 * burst (3, 5 and 8 in three bursts) and hung the rest, and no create that arrived with 3 or fewer in flight hung in a
 * burst. Override with PROVIDER_CREATE_CONCURRENCY ("none" turns the queue off).
 */
export const DEFAULT_CREATE_CONCURRENCY = 3;

/**
 * The longest a create waits for a slot. cmux-platform waits 270 s for a create (CloudProvider CREATE_TIMEOUT_MS);
 * a create here may spend 120 s on the provider create and 120 s on a resize, and about 5 s on reads and records:
 * 270 - 120 - 120 - 5 = 25 s. Override with PROVIDER_CREATE_QUEUE_WAIT_MS.
 */
export const DEFAULT_CREATE_QUEUE_WAIT_MS = 25_000;

/** cmux-platform's call for a create (CloudProvider CREATE_TIMEOUT_MS). The wait is counted from this try's arrival, not from the machine's deadline, which is the 300 s of the whole journey. */
export const CREATE_CALL_MS = 270_000;

/**
 * What a create needs after its slot comes: the provider create at its staging median (14.4 s at 1 to 3 in flight),
 * reads and records, and the platform's attach after it. A create that names its deadline (`x-cmux-create-deadline`)
 * waits for a slot until this long before it, so an admitted create still has time to finish.
 *
 * 75 s = PROVIDER_CREATE_BUDGET_MS (the send, which may go unanswered its whole 45 s) + 30 s for reads, records and
 * the attach. It was 30 s, less than the send alone: production 2026-11-29 20:03Z (vm_e138e83c552df7f001a7, cmux run
 * 46300449309) waited up to 240 s for a slot and then sent for 45 s, past the platform's 270 s call, so the call was
 * cut with no answer and tries 2-8 met the first try's claim until create_overdue at 300 s.
 */
export const CREATE_DEADLINE_MARGIN_MS = 75_000;

/**
 * The longest a create that names its deadline waits for a slot: under the platform's 270 s call (CloudProvider
 * CREATE_TIMEOUT_MS) less the margin above.
 */
export const CREATE_QUEUE_WAIT_CEILING_MS = CREATE_CALL_MS - CREATE_DEADLINE_MARGIN_MS;

/**
 * How long this create may wait for a slot. With no deadline: the configured wait. With one: the time left before it
 * less the margin, at most the ceiling; negative when even an admitted create could not finish in time, which the
 * queue refuses at once. Staging 2026-11-28 01:13Z (cmux-platform#2217, synthetic-probes run 46090609354): with a
 * fixed 25 s per try, 3 slots held up to 250 s refused all 4 tries of a person's create until create_overdue at 300 s.
 */
export const queueWaitFor = (settings: CreateAdmissionSettings, deadlineAt: number | undefined, now: number): number =>
  deadlineAt === undefined || !Number.isFinite(deadlineAt)
    ? settings.queueWaitMs
    : Math.min(CREATE_QUEUE_WAIT_CEILING_MS, Math.floor(deadlineAt - now - CREATE_DEADLINE_MARGIN_MS));

/**
 * How long a create may hold its slot, and its POST may go unanswered (upstream/live-create.ts): under the 300 s a
 * caller's create waits. The lease derives from it. 45 s, not 240 s: a create the provider holds gives its slot back
 * sooner (CREATE_SEND_TIMEOUT_MS has the staging data; a patch, not the cause). A create the provider accepted (202)
 * gives its slot back here too but is polled on, to PROVIDER_CREATE_ANSWER_WAIT_MS.
 */
export const PROVIDER_CREATE_BUDGET_MS = 45_000;

/**
 * How long after its send a create the provider accepted (202) is polled for its answer (upstream/live-create.ts
 * createAnswerBy), held under the caller's deadline less CREATE_DEADLINE_MARGIN_MS. Its slot is not held for this.
 */
export const PROVIDER_CREATE_ANSWER_WAIT_MS = 150_000;

/**
 * A slot outlives the longest provider call it covers, then frees itself (a Worker that died mid-create). It was a
 * fixed 130 s, sized for the old 120 s cut; once a slow create became a background request polled for up to
 * PROVIDER_CREATE_BUDGET_MS (cmux#61044), a 130 s lease freed a slot still in use and let a fourth create in.
 */
export const CREATE_SLOT_LEASE_MS = PROVIDER_CREATE_BUDGET_MS + 10_000;

/** The first hold estimate: the median staging create at 1 to 3 in flight (14.4 s). Learned from releases after. */
export const INITIAL_HOLD_MS = 14_000;

export interface CreateAdmissionSettings {
  readonly cap: number;
  readonly queueWaitMs: number;
  readonly leaseMs: number;
  /**
   * PROVIDER_START_SLOTS (default 0, off): slots for a person's start of a machine they already have, beside the
   * `cap` create slots instead of inside them. With it off a start takes one of the `cap` slots, so with all of them
   * held by creates (each up to PROVIDER_CREATE_BUDGET_MS) a resume waits for a create to finish. Production
   * 2026-11-29 07:45Z (cmuxterm-hq run 46239432160, paused-claim probe): vm_admit 6371 ms of a 16982 ms vm_call, the
   * resume's whole 7.3 s over the provider's own time. The cap's data (above) is about the provider holding creates
   * (`POST /v5/vms`); a start is one short provider call.
   */
  readonly startSlots?: number;
}

/** Who may not take the customer address reserve (limits/address-reserve.ts), and its share of the network. */
export interface AddressReserveSettings {
  readonly internalTenants: ReadonlySet<string>;
  readonly ratio: number;
  /**
   * INTERNAL_CREATES_BACKGROUND (A5, default off): our own tenants' creates and starts queue as background, so with
   * spares and agent keys they hold at most `cap - 1` slots and the last one is kept for a customer's person-started
   * create, start or AutoCloud takeover. Leo: "We should ensure new users can start Cloud chats reliably even when
   * we're running hundreds of agents ourselves."
   */
  readonly internalBackground?: boolean;
}

/** INTERNAL_CREATES_BACKGROUND: "1" or "true" turns it on; anything else (unset included) keeps it off. */
export const parseInternalBackground = (value: string | undefined): boolean => /^(1|true)$/iu.test(value?.trim() ?? "");

export const CreateAdmitted = Schema.Struct({
  admitted: Schema.Literal(true),
  waitedMs: Schema.Number,
  inFlight: Schema.Number,
  queued: Schema.Number,
});
export const CreateRefused = Schema.Struct({
  admitted: Schema.Literal(false),
  /**
   * queue_full: the wait ahead was already past the budget; wait_expired: queued, and no slot came in time;
   * address_reserve: ours or a spare, and the network's free addresses are down to the customer reserve
   * (limits/address-reserve.ts); past_deadline: the create's own deadline (`x-cmux-create-deadline`, less
   * CREATE_DEADLINE_MARGIN_MS) has already passed, so no create sent now, or on any later try under that deadline, could
   * finish: the caller should stop retrying it.
   */
  reason: Schema.Literal("queue_full", "wait_expired", "address_reserve", "past_deadline"),
  waitedMs: Schema.Number,
  inFlight: Schema.Number,
  queued: Schema.Number,
  /** The estimated wait for a slot when refused; the platform's own backoff decides when it comes back. */
  retryAfterMs: Schema.Number,
});
export const CreateAdmission = Schema.Union(CreateAdmitted, CreateRefused);
export type CreateAdmission = typeof CreateAdmission.Type;

/** The queue's counts right now (CreateAdmissionQueue.snapshot); decoded where it crosses the RPC boundary. */
export const CreateQueueSnapshot = Schema.Struct({
  inFlight: Schema.Number,
  inFlightInteractive: Schema.Number,
  inFlightBackground: Schema.Number,
  queued: Schema.Number,
  queuedInteractive: Schema.Number,
  queuedBackground: Schema.Number,
  /** Distinct tenants holding a slot (a slot with no tenant counts as one). */
  tenantsHolding: Schema.Number,
  meanHoldMs: Schema.Number,
  /** How long the longest-held live slot has been held; 0 with none. */
  oldestHoldMs: Schema.Number,
  /** How long the longest waiter has waited; 0 with none. */
  oldestWaitMs: Schema.Number,
});
export type CreateQueueSnapshot = typeof CreateQueueSnapshot.Type;

const Slot = Schema.Struct({ startedMs: Schema.Number, untilMs: Schema.Number, background: Schema.optional(Schema.Boolean), tenant: Schema.optional(Schema.String), start: Schema.optional(Schema.Boolean) });
const isSlot = Schema.is(Slot);
type Slot = typeof Slot.Type;
const PREFIX = "create-slot:";

export interface AdmissionClock {
  readonly now: () => number;
  /** Runs `run` after `ms`; the answer cancels it. */
  readonly after: (ms: number, run: () => void) => () => void;
}

export const systemClock: AdmissionClock = {
  now: () => Date.now(),
  after: (ms, run) => {
    const timer = setTimeout(run, Math.max(0, ms));
    return () => clearTimeout(timer);
  },
};

/** A slot write is ordered before the object's next answer (its output gate); a failed one resets the object. */
const quietly = (write: Promise<unknown>) => { write.catch(() => undefined); };

interface Waiter {
  readonly holder: string;
  readonly background: boolean;
  /** A person's start of an existing machine: queued ahead of the people's creates. */
  readonly resume: boolean;
  readonly tenant: string | undefined;
  readonly arrivedMs: number;
  readonly settings: CreateAdmissionSettings;
  readonly answer: (outcome: CreateAdmission) => void;
  cancel: () => void;
}

export class CreateAdmissionQueue {
  private slots: Map<string, Slot> | null = null;
  private loading: Promise<Map<string, Slot>> | null = null;
  private readonly waiters: Array<Waiter> = [];
  private meanHoldMs = INITIAL_HOLD_MS;
  private cancelLeaseTimer: (() => void) | null = null;

  constructor(
    private readonly storage: LedgerStorage,
    private readonly clock: AdmissionClock = systemClock,
  ) {}

  /** Held slots and waiters right now (tests and logs). */
  get state(): { readonly inFlight: number; readonly queued: number; readonly meanHoldMs: number } {
    return { inFlight: this.slots?.size ?? 0, queued: this.waiters.length, meanHoldMs: this.meanHoldMs };
  }

  /**
   * The operator read (GET /v1/internal/create-queue): counts only, never a holder or tenant id. Slots past their
   * lease are left out (they free on the next admit), and the counts split people's creates from background ones.
   */
  async snapshot(): Promise<CreateQueueSnapshot> {
    const slots = await this.load();
    const now = this.clock.now();
    const live = [...slots.values()].filter((slot) => slot.untilMs > now);
    const background = live.filter((slot) => slot.background === true).length;
    const queuedInteractive = this.foregroundWaiting();
    const oldest = (ages: Array<number>) => (ages.length === 0 ? 0 : Math.max(0, ...ages));
    return {
      inFlight: live.length,
      inFlightInteractive: live.length - background,
      inFlightBackground: background,
      queued: this.waiters.length,
      queuedInteractive,
      queuedBackground: this.waiters.length - queuedInteractive,
      tenantsHolding: new Set(live.map((slot) => slot.tenant ?? "")).size,
      meanHoldMs: Math.round(this.meanHoldMs),
      oldestHoldMs: oldest(live.map((slot) => now - slot.startedMs)),
      oldestWaitMs: oldest(this.waiters.map((waiter) => now - waiter.arrivedMs)),
    };
  }

  /**
   * A slot for `holder`, now or after a first-come wait, or a refusal: at once when the wait ahead is already past
   * `queueWaitMs`, else when that much time passes without a slot. A holder that already has a slot keeps it. A
   * `background` create waits behind every person's create and holds at most `cap - 1` slots with the other background
   * creates (`backgroundCap`). A person's `resume` (a start) waits only behind the starts already waiting.
   */
  async admit(holder: string, settings: CreateAdmissionSettings, background = false, tenant?: string, resume = false): Promise<CreateAdmission> {
    const slots = await this.load();
    // From here to the end of this step nothing awaits: the check and the take see the same slots.
    const now = this.clock.now();
    this.expire(slots, now);
    const held = slots.get(holder);
    if (held !== undefined) {
      this.take(slots, holder, held.startedMs, now, settings, held.background === true, held.tenant, held.start === true);
      return { admitted: true, waitedMs: 0, inFlight: slots.size, queued: this.waiters.length };
    }
    // Past its deadline (less the margin, queueWaitFor): no create sent now could finish, so nothing is sent, and the
    // refusal says so in its own reason. It used to be queue_full, which the platform retried: staging 2026-11-29
    // 11:41-17:40Z, 127 of 512 refusals were these (retryAfterMs 0, 1 to 3 held, often 0 queued), each one more retry
    // of a create whose deadline had passed, up to attempt 8.
    if (settings.queueWaitMs < 0) {
      return { admitted: false, reason: "past_deadline", waitedMs: 0, inFlight: slots.size, queued: this.waiters.length, retryAfterMs: 0 };
    }
    // Serve eligible older waiters first. A tenant at its share cannot block other tenants.
    this.pump(slots, now);
    const ahead = this.joinAt(background, resume);
    const ownLane = resume && !background && startLane(settings);
    if (ownLane ? startsHeld(slots) < (settings.startSlots ?? 0) : this.canTake(slots, settings, background, tenant)) {
      this.take(slots, holder, now, now, settings, background, tenant, ownLane);
      return { admitted: true, waitedMs: 0, inFlight: slots.size, queued: this.waiters.length };
    }
    // A person's start is not refused on the estimate: it waits its whole budget, since it is near the front and the
    // estimate is learned from creates' holds (see the header).
    const estimate = this.estimateMs(ahead + 1, slots, now, settings);
    if (!(resume && !background) && estimate > settings.queueWaitMs) {
      return { admitted: false, reason: "queue_full", waitedMs: 0, inFlight: slots.size, queued: this.waiters.length, retryAfterMs: estimate };
    }
    return new Promise<CreateAdmission>((answer) => {
      const waiter: Waiter = { holder, background, resume: resume && !background, tenant, arrivedMs: now, settings, answer, cancel: () => {} };
      waiter.cancel = this.clock.after(settings.queueWaitMs, () => {
        const index = this.waiters.indexOf(waiter);
        if (index < 0) return;
        this.waiters.splice(index, 1);
        const at = this.clock.now();
        answer({
          admitted: false, reason: "wait_expired", waitedMs: at - now, inFlight: slots.size, queued: this.waiters.length,
          retryAfterMs: this.estimateMs(this.waiters.length + 1, slots, at, settings),
        });
      });
      // A person's start goes after the starts already waiting; a person's create after the people already waiting and
      // before every background create.
      this.waiters.splice(this.joinAt(background, resume), 0, waiter);
      this.armLeaseTimer(slots);
    });
  }

  /** Gives `holder`'s slot back (a no-op when it has none) and admits the next waiters in arrival order. */
  async release(holder: string): Promise<void> {
    const slots = await this.load();
    const now = this.clock.now();
    // A create still queued whose caller gave up leaves the queue now, not when its wait ends: it would otherwise
    // take a slot for nobody and keep the key's claim.
    const waiting = this.waiters.findIndex((w) => w.holder === holder);
    if (waiting >= 0) {
      const [waiter] = this.waiters.splice(waiting, 1);
      waiter!.cancel();
      waiter!.answer({ admitted: false, reason: "wait_expired", waitedMs: now - waiter!.arrivedMs, inFlight: slots.size, queued: this.waiters.length, retryAfterMs: 0 });
    }
    const held = slots.get(holder);
    if (held !== undefined) {
      slots.delete(holder);
      this.meanHoldMs = 0.8 * this.meanHoldMs + 0.2 * Math.max(0, now - held.startedMs);
      quietly(this.storage.delete(`${PREFIX}${holder}`));
    }
    this.pump(slots, now);
  }

  private load(): Promise<Map<string, Slot>> {
    if (this.slots !== null) return Promise.resolve(this.slots);
    this.loading ??= this.storage.list({ prefix: PREFIX }).then((stored) => {
      const slots = new Map<string, Slot>();
      for (const [key, value] of stored) if (isSlot(value)) slots.set(key.slice(PREFIX.length), value);
      this.slots ??= slots;
      return this.slots;
    });
    return this.loading;
  }

  /** Where a new waiter joins: a person's start after the waiting starts, a person's create after the people, else last. */
  private joinAt(background: boolean, resume: boolean): number {
    if (background) return this.waiters.length;
    if (!resume) return this.foregroundWaiting();
    const first = this.waiters.findIndex((waiter) => !waiter.resume);
    return first < 0 ? this.waiters.length : first;
  }

  /** The people's waiters (starts, then creates): they are always the front of the queue. */
  private foregroundWaiting(): number {
    const first = this.waiters.findIndex((waiter) => waiter.background);
    return first < 0 ? this.waiters.length : first;
  }

  /** Protect the same lane from both speculative work and a single tenant's burst. This is a transient
   * provider-operation limit, independent of how many running machines a team is entitled to hold. */
  private canTake(slots: Map<string, Slot>, settings: CreateAdmissionSettings, background: boolean, tenant?: string): boolean {
    // A start in its own lane (startSlots) does not hold one of the create slots.
    if (slots.size - (startLane(settings) ? startsHeld(slots) : 0) >= settings.cap) return false;
    if (background && backgroundHeld(slots) >= backgroundCap(settings.cap)) return false;
    // A tenant's share (cap - 1) keeps one slot for another tenant. It binds only while another tenant waits: with
    // nobody else queued, a slot the tenant may not take sits idle. Staging 2026-11-29 09:12-09:32Z: vm_create rows
    // showed admitInFlight 2 with admitQueued 11-15 (one team's creates queued, a third slot idle), waits to 155 s.
    if (tenant !== undefined && this.otherTenantWaiting(tenant) && [...slots.values()].filter((slot) => slot.tenant === tenant).length >= backgroundCap(settings.cap)) return false;
    return true;
  }

  /** Whether any waiter belongs to a tenant other than `tenant` (a waiter with no tenant counts as another). */
  private otherTenantWaiting(tenant: string): boolean {
    return this.waiters.some((waiter) => waiter.tenant !== tenant);
  }

  private take(slots: Map<string, Slot>, holder: string, startedMs: number, now: number, settings: CreateAdmissionSettings, background = false, tenant?: string, start = false) {
    const slot: Slot = { startedMs, untilMs: now + settings.leaseMs, ...(background ? { background: true } : {}), ...(tenant === undefined ? {} : { tenant }), ...(start ? { start: true } : {}) };
    slots.set(holder, slot);
    quietly(this.storage.put(`${PREFIX}${holder}`, slot));
  }

  private expire(slots: Map<string, Slot>, now: number) {
    for (const [holder, slot] of slots) {
      if (slot.untilMs > now) continue;
      slots.delete(holder);
      quietly(this.storage.delete(`${PREFIX}${holder}`));
    }
  }

  /**
   * Free slots go to the waiters in queue order (people's starts, then people's creates, then background creates, each
   * in arrival order); each
   * one's own cap is the cap it asked under, and a background create also its `backgroundCap`.
   */
  private pump(slots: Map<string, Slot>, now: number) {
    this.expire(slots, now);
    for (;;) {
      const index = this.nextFair(slots);
      if (index < 0) break;
      const [waiter] = this.waiters.splice(index, 1);
      if (waiter === undefined) break;
      waiter.cancel();
      this.take(slots, waiter.holder, now, now, waiter.settings, waiter.background, waiter.tenant, waiter.resume && startLane(waiter.settings));
      waiter.answer({ admitted: true, waitedMs: now - waiter.arrivedMs, inFlight: slots.size, queued: this.waiters.length });
    }
    this.armLeaseTimer(slots);
  }

  /**
   * The waiter a free slot goes to: the first one that may take it, in queue order (people's starts, then people's
   * creates, then background creates), except that within that waiter's class the slot goes to the tenant holding the
   * fewest slots now (its oldest waiter), so one team's queue of many never makes another team's one create wait behind
   * all of it. Leo, 2026-12-01: "normal cloud working is the gate to launch"; production 2026-12-01 06:50Z: a person's
   * single create failed after 241-261 s waiting for this queue (createPastDeadline) while other teams' creates filled it.
   */
  private nextFair(slots: Map<string, Slot>): number {
    const may = (next: Waiter) => next.resume && startLane(next.settings)
      ? startsHeld(slots) < (next.settings.startSlots ?? 0)
      : this.canTake(slots, next.settings, next.background, next.tenant);
    const first = this.waiters.findIndex(may);
    if (first < 0) return first;
    const lead = this.waiters[first]!;
    const sameClass = (w: Waiter) => w.background === lead.background && w.resume === lead.resume;
    const held = (tenant: string | undefined) => [...slots.values()].filter((slot) => slot.tenant === tenant).length;
    let best = first;
    let bestHeld = held(lead.tenant);
    for (let i = first + 1; i < this.waiters.length && bestHeld > 0; i++) {
      const w = this.waiters[i]!;
      if (!sameClass(w) || w.tenant === lead.tenant || !may(w)) continue;
      const h = held(w.tenant);
      if (h < bestHeld) [best, bestHeld] = [i, h];
    }
    return best;
  }

  /** Where `holder` waits now (1 = next), or 0 when it is not queued. */
  position(holder: string): number {
    return this.waiters.findIndex((w) => w.holder === holder) + 1;
  }

  /** While anyone waits, the earliest lease end frees a slot (a Worker that died mid-create). */
  private armLeaseTimer(slots: Map<string, Slot>) {
    this.cancelLeaseTimer?.();
    this.cancelLeaseTimer = null;
    if (this.waiters.length === 0 || slots.size === 0) return;
    const until = Math.min(...[...slots.values()].map((slot) => slot.untilMs));
    this.cancelLeaseTimer = this.clock.after(until - this.clock.now(), () => {
      this.cancelLeaseTimer = null;
      this.pump(slots, this.clock.now());
    });
  }

  /**
   * When the `position`th waiter should get a slot: the slots free one by one, each create holding its slot about
   * `meanHoldMs`, so position p waits for the p-th release, which comes about ceil(p / cap) holds after the oldest
   * create started, less what the oldest has already held.
   */
  private estimateMs(position: number, slots: Map<string, Slot>, now: number, settings: CreateAdmissionSettings): number {
    const cap = Math.max(1, settings.cap);
    const free = Math.max(0, cap - slots.size);
    if (position <= free) return 0;
    const ages = [...slots.values()].map((slot) => now - slot.startedMs).sort((a, b) => b - a);
    const rounds = Math.ceil((position - free) / cap);
    const column = (position - free - 1) % cap;
    const age = ages[column] ?? 0;
    return Math.max(0, rounds * this.meanHoldMs - Math.min(age, this.meanHoldMs));
  }
}

/** The slots background creates may hold together: all but one, so a person's create always has one (a cap of 1: it). */
export const backgroundCap = (cap: number) => Math.max(1, cap - 1);

/** Whether a person's start takes a slot of its own (PROVIDER_START_SLOTS above 0), not one of the `cap` create slots. */
const startLane = (settings: CreateAdmissionSettings) => (settings.startSlots ?? 0) > 0;

const startsHeld = (slots: Map<string, Slot>) => {
  let held = 0;
  for (const slot of slots.values()) if (slot.start === true) held += 1;
  return held;
};

const backgroundHeld = (slots: Map<string, Slot>) => {
  let held = 0;
  for (const slot of slots.values()) if (slot.background === true) held++;
  return held;
};

/** What a provider create asks before it sends (live-create.ts); null in UpstreamConfig means no queue. */
export interface CreateAdmissionClient {
  /** `tenant`: whose share the slot counts against. `deadlineAt` (epoch ms): when the caller stops waiting for this create; the wait for a slot spans it (queueWaitFor). */
  /**
   * `takes`: what new address this asks for: a `create` (a spare made ahead of anyone asking: `spare`). A spare, or our
   * own tenant's create, may not take the customer address reserve; a start of an existing VM (`start`) takes none and
   * queues ahead of the people's creates.
   */
  readonly admit: (holder: string, background?: boolean, tenant?: string, deadlineAt?: number, takes?: "create" | "spare" | "start") => Promise<CreateAdmission>;
  readonly release: (holder: string) => Promise<void>;
}

/** A queue in this isolate (tests, and any host with one process). */
export const localCreateAdmission = (queue: CreateAdmissionQueue, settings: CreateAdmissionSettings): CreateAdmissionClient => ({
  admit: (holder, background, tenant, deadlineAt, takes) =>
    queue.admit(holder, { ...settings, queueWaitMs: queueWaitFor(settings, deadlineAt, Date.now()) }, background === true, tenant, takes === "start"),
  release: (holder) => queue.release(holder),
});

interface CreateQueueStub {
  admitCreate(holder: string, cap: number, queueWaitMs: number, leaseMs: number, background?: boolean, tenant?: string, internal?: boolean, reserveRatio?: number, resume?: boolean, startSlots?: number): Promise<unknown>;
  releaseCreate(holder: string): Promise<unknown>;
}

/** Live: the environment's one queue object. The answer crosses an RPC boundary, so it is decoded. */
export const durableObjectCreateAdmission = (stubOf: () => CreateQueueStub, settings: CreateAdmissionSettings, reserve?: AddressReserveSettings): CreateAdmissionClient => ({
  admit: async (holder, background, tenant, deadlineAt, takes) => {
    const ours = tenant !== undefined && reserve?.internalTenants.has(tenant) === true;
    const internal = takes === "spare" || (takes === "create" && ours);
    const queuedBehind = background === true || (ours && reserve?.internalBackground === true);
    return Schema.decodeUnknownSync(CreateAdmission)(
      await stubOf().admitCreate(holder, settings.cap, queueWaitFor(settings, deadlineAt, Date.now()), settings.leaseMs, queuedBehind, tenant, internal, reserve?.ratio ?? 0, takes === "start", settings.startSlots ?? 0),
    );
  },
  release: async (holder) => { await stubOf().releaseCreate(holder); },
});

/**
 * PROVIDER_CREATE_CONCURRENCY: unset is the measured default, "none" (or "0") turns the queue off, else a whole
 * number 1..1000. PROVIDER_CREATE_QUEUE_WAIT_MS: unset is the derived default, else 0..120000. A value that does not
 * parse keeps the default, so a typo never turns the queue off.
 */
export const parseCreateAdmission = (concurrency: string | undefined, queueWaitMs: string | undefined, startSlots?: string | undefined): CreateAdmissionSettings | null => {
  const raw = concurrency?.trim().toLowerCase();
  if (raw === "none" || raw === "0") return null;
  const cap = raw !== undefined && /^[0-9]{1,4}$/u.test(raw) && Number(raw) >= 1 && Number(raw) <= 1000 ? Number(raw) : DEFAULT_CREATE_CONCURRENCY;
  const wait = queueWaitMs?.trim();
  const waitMs = wait !== undefined && /^[0-9]{1,6}$/u.test(wait) && Number(wait) <= 120_000 ? Number(wait) : DEFAULT_CREATE_QUEUE_WAIT_MS;
  const starts = startSlots?.trim();
  const startCount = starts !== undefined && /^[0-9]{1,3}$/u.test(starts) && Number(starts) <= 100 ? Number(starts) : 0;
  return { cap, queueWaitMs: waitMs, leaseMs: CREATE_SLOT_LEASE_MS, ...(startCount > 0 ? { startSlots: startCount } : {}) };
};
