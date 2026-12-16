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
 *
 * The cap is fixed by default. PROVIDER_CREATE_ADMISSION "adaptive" learns it instead, leases a slot for the expected
 * answer time and moves a create past that to a bounded slow lane, shares slots between teams by weight and keeps a
 * share for spare fills: AdaptiveSettings below has the rules and why.
 */
import { Schema } from "effect";
import type { LedgerStorage } from "./storage.ts";
import { CreateQueueLastHour, CreateQueueTally, type RefusalReason } from "./create-tally.ts";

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
 * 225 s, not 150 s: production 2026-12-01, accepted creates were cut at 150 s (`createVm (no response)`, about 60
 * polls answering 202) and one machine existed only 198 s after its create; the cut threw away creates the provider
 * finished later and left their machines to the orphan sweep. 225 s is the caller's 300 s less the margin, the most
 * the deadline allows (Leo, 2026-12-01: "normal cloud working is the gate to launch").
 */
export const PROVIDER_CREATE_ANSWER_WAIT_MS = 225_000;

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
  /** PROVIDER_CREATE_ADMISSION "adaptive": `cap` is where the learned limit starts. Unset: `cap` is the fixed cap. */
  readonly adaptive?: AdaptiveSettings;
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

/**
 * PROVIDER_CREATE_ADMISSION "adaptive": the limit is learned, not fixed. Unset (or "fixed") keeps the fixed `cap`.
 *
 * Why not a bigger fixed number (2026-12-01): every user's create goes through the one provider key, a burst of 10
 * through this queue made 3 of 10 while the provider took 10 of 10 directly, and one create the provider held kept its
 * slot for the whole 45 s budget, so three slow creates stopped every user.
 *
 * The limit (AIMD, between `floor` and `ceiling`, starting at `cap`):
 * - up by one after `limit` creates answered before their soft deadline while the limit was what held creates back
 *   (every slot taken, or anyone waiting), so quiet hours do not grow it to a number no burst has tested;
 * - down to three quarters when the provider refuses for load (429 or 503) before the soft deadline, or when creates
 *   go slow far more often than they usually do: 6 or more of the last 16 sends, and 25 points over the long-run share
 *   (learned over about the last 100 sends, one in ten to begin with, never taken as more than 3 in 10). A refusal that comes after the soft deadline was
 *   already read as slow, once, and creates sent before a cut are not read again.
 * - After a cut at N the limit does not pass N - 1 for a minute; a cut at the same N when it next gets there doubles
 *   that, to 16 minutes, so a real wall is probed less and less while a chance cut costs a minute.
 * A latency gradient was not used: the provider's own tail is two modes (about 1.5 s, and 95 to 120 s for about one
 * create in ten, also when sent one at a time), so a limiter that reads latency alone takes the slow mode for
 * congestion and sits at its floor. Nor is every slow create a cut, as loss is in TCP: at one in ten that also ends at
 * the floor. What tells congestion from that tail is a burst of slow creates against the usual share.
 *
 * The soft deadline: a slot is held for the expected answer time (learned from the answers under the 45 s budget:
 * their mean plus three deviations, 5 to 30 s), not for the budget. A create past it moves to the slow lane: it keeps
 * its record until it ends (or SLOW_LANE_LEASE_MS) but no longer counts against new admissions, up to `slowLane` of
 * them; past that the slow ones count again, so what the provider holds for us stays under limit + slowLane.
 */
export interface AdaptiveSettings {
  /** The limit never goes under this: the measured-safe fixed cap (3). */
  readonly floor: number;
  readonly ceiling: number;
  /** Creates past their soft deadline that do not count against new admissions. */
  readonly slowLane: number;
  /** A fixed soft deadline; unset: learned. */
  readonly softMs?: number;
}

export const DEFAULT_ADAPTIVE_FLOOR = DEFAULT_CREATE_CONCURRENCY;
/** 2026-12-01, directly at the provider: 10 of 10 at once in 2.7 s, 48 of 50 at once but held to 131 s. */
export const DEFAULT_ADAPTIVE_CEILING = 24;
export const ADAPTIVE_DECREASE = 0.75;
export const ADAPTIVE_HOLD_MS = 60_000;
export const ADAPTIVE_HOLD_MAX_MS = 16 * 60_000;
/** The window of the last sends, and what in it reads as congestion. */
export const ADAPTIVE_WINDOW = 16;
export const ADAPTIVE_SLOW_COUNT = 6;
export const ADAPTIVE_SLOW_MARGIN = 0.25;
/** The long-run slow share before any is seen: one in ten (2026-12-01, p95 105 s). */
export const INITIAL_BASE_SLOW = 0.1;
export const MAX_BASE_SLOW = 0.3;
export const SOFT_MIN_MS = 5_000;
export const SOFT_MAX_MS = 30_000;
/** A slow-lane record frees itself once the provider can no longer answer the create (a Worker that died). */
export const SLOW_LANE_LEASE_MS = PROVIDER_CREATE_ANSWER_WAIT_MS + 10_000;
/** A team's recent admissions count for fairness for about this long (half-life). */
export const FAIR_HALF_LIFE_MS = 60_000;

/**
 * The share of the limit kept for spare fills while one waits: a fifth, at least one slot. A person's create is ahead
 * of every spare, except that people's creates leave this much free for a waiting spare, so a burst of people does not
 * stop the pool from refilling (an empty pool is why the next person's create is cold). With no spare waiting, people
 * take every slot; with no person waiting, spares take all but one (`backgroundCap`).
 */
export const spareShare = (limit: number) => Math.max(1, Math.floor(limit / 5));

/**
 * The holder a hedged send asks under (the second create for a machine whose first is in the slow lane). It queues at
 * the front of the people's creates and is not charged to its team a second time: with the first in the slow lane the
 * pair holds one slot. Sending it and deleting the loser are the hedger's (not this file's).
 */
export const HEDGE_SUFFIX = "~hedge";
export const hedgeHolder = (holder: string) => `${holder}${HEDGE_SUFFIX}`;

/**
 * How a send ended, told on release. answered: the provider made the VM. overloaded: it refused for load (429, 503).
 * timeout: no answer in the budget. failed: any other answer (says nothing about load). No report (a start, a wait
 * given up): nothing is learned.
 */
export const SendOutcome = Schema.Literal("answered", "overloaded", "timeout", "failed");
export type SendOutcome = typeof SendOutcome.Type;

/** What rides beside the fixed settings on the queue object's admitCreate. */
export interface AdmitOptions {
  readonly adaptive?: AdaptiveSettings;
  /** A spare fill: it has the spare share. */
  readonly spare?: boolean;
  /** Our own tenant's background create: behind every other background create. */
  readonly last?: boolean;
  /** The team's weight among teams of its class (default 1). */
  readonly weight?: number;
}

export const CreateAdmitted = Schema.Struct({
  admitted: Schema.Literal(true),
  waitedMs: Schema.Number,
  inFlight: Schema.Number,
  queued: Schema.Number,
  /** The limit this was admitted under (adaptive: the learned one). */
  limit: Schema.optional(Schema.Number),
  /** Adaptive: how long until this create moves to the slow lane; a hedger sends its second create then. */
  softMs: Schema.optional(Schema.Number),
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
  /** How many creates would be served before this one came back now ("starting, N ahead"). */
  ahead: Schema.optional(Schema.Number),
  limit: Schema.optional(Schema.Number),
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
  /** Adaptive only: the learned limit, the creates in the slow lane, the soft deadline, the long-run slow share and the limit it may not pass for now. */
  adaptive: Schema.optional(Schema.Struct({
    limit: Schema.Number, floor: Schema.Number, ceiling: Schema.Number, slowLane: Schema.Number, inSlowLane: Schema.Number,
    softMs: Schema.Number, baseSlow: Schema.Number, heldUnder: Schema.NullOr(Schema.Number),
  })),
  /** The last hour's answers, counted (limits/create-tally.ts); memory only. */
  lastHour: Schema.optional(CreateQueueLastHour),
});
export type CreateQueueSnapshot = typeof CreateQueueSnapshot.Type;

const Slot = Schema.Struct({
  startedMs: Schema.Number, untilMs: Schema.Number, background: Schema.optional(Schema.Boolean), tenant: Schema.optional(Schema.String), start: Schema.optional(Schema.Boolean),
  /** Adaptive: when it moves to the slow lane, that it has, and that it teaches the limit nothing (a start). */
  softAtMs: Schema.optional(Schema.Number), slow: Schema.optional(Schema.Boolean), quiet: Schema.optional(Schema.Boolean), spare: Schema.optional(Schema.Boolean),
});
const isSlot = Schema.is(Slot);
type Slot = typeof Slot.Type;
const PREFIX = "create-slot:";

/** The learned state, kept in the same object's storage (outside the slots' prefix). */
const Limiter = Schema.Struct({
  limit: Schema.Number, credit: Schema.Number, cutMs: Schema.Number, heldUnder: Schema.Number, heldUntilMs: Schema.Number, holdMs: Schema.Number,
  fastMeanMs: Schema.Number, fastDevMs: Schema.Number, baseSlow: Schema.Number,
});
const isLimiter = Schema.is(Limiter);
type Limiter = { -readonly [K in keyof typeof Limiter.Type]: (typeof Limiter.Type)[K] };
const LIMITER_KEY = "create-limiter";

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

const clamp = (value: number, low: number, high: number) => Math.min(Math.max(value, low), Math.max(low, high));

interface Waiter {
  readonly holder: string;
  readonly background: boolean;
  /** A person's start of an existing machine: queued ahead of the people's creates. */
  readonly resume: boolean;
  readonly tenant: string | undefined;
  readonly arrivedMs: number;
  readonly settings: CreateAdmissionSettings;
  readonly spare: boolean;
  readonly last: boolean;
  readonly weight: number;
  /** A hedged send whose first is in the slow lane: next of the people's creates, whatever its team was served. */
  readonly hedge: boolean;
  readonly answer: (outcome: CreateAdmission) => void;
  cancel: () => void;
}

/** What a take needs beside the holder: who it is for and how it queues. */
interface Ask { readonly background: boolean; readonly tenant: string | undefined; readonly resume: boolean; readonly spare: boolean; readonly last: boolean; readonly weight: number }

export class CreateAdmissionQueue {
  private slots: Map<string, Slot> | null = null;
  private loading: Promise<Map<string, Slot>> | null = null;
  private readonly waiters: Array<Waiter> = [];
  private meanHoldMs = INITIAL_HOLD_MS;
  private cancelLeaseTimer: (() => void) | null = null;
  private limiter: Limiter | null = null;
  /** The adaptive settings of the last call that had any: the timers and the operator read use them. */
  private adaptive: AdaptiveSettings | undefined;
  /** The last sends: whether each went slow. Memory only. */
  private recent: Array<{ readonly holder: string; slow: boolean }> = [];
  /** Each team's recent admissions, decayed (FAIR_HALF_LIFE_MS). Memory only. */
  private readonly served = new Map<string, { count: number; atMs: number }>();
  /** The last hour's answers (limits/create-tally.ts). Memory only. */
  private readonly tally: CreateQueueTally;

  constructor(
    private readonly storage: LedgerStorage,
    private readonly clock: AdmissionClock = systemClock,
  ) {
    this.tally = new CreateQueueTally(clock.now());
  }

  /** A refusal decided before the queue (the address reserve, limits/durable-object.ts), counted with the queue's own. */
  countRefusal(reason: RefusalReason): void {
    this.tally.count({ admitted: false, reason, waitedMs: 0, inFlight: this.slots?.size ?? 0, queued: this.waiters.length }, this.clock.now());
  }

  /** Held slots and waiters right now (tests and logs). */
  get state(): { readonly inFlight: number; readonly queued: number; readonly meanHoldMs: number; readonly limit: number | null; readonly inSlowLane: number } {
    return { inFlight: this.slots?.size ?? 0, queued: this.waiters.length, meanHoldMs: this.meanHoldMs, limit: this.limiter === null ? null : Math.floor(this.limiter.limit), inSlowLane: this.slots === null ? 0 : slowHeld(this.slots) };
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
    const adaptive = this.adaptive, limiter = this.limiter;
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
      ...(adaptive === undefined || limiter === null ? {} : { adaptive: {
        limit: clamp(Math.floor(limiter.limit), adaptive.floor, adaptive.ceiling), floor: adaptive.floor, ceiling: adaptive.ceiling, slowLane: adaptive.slowLane,
        inSlowLane: live.filter((slot) => slot.slow === true).length, softMs: Math.round(this.softMs(adaptive)), baseSlow: Math.round(limiter.baseSlow * 1000) / 1000,
        heldUnder: limiter.heldUntilMs > now ? limiter.heldUnder : null,
      } }),
      lastHour: this.tally.read(now),
    };
  }

  /**
   * A slot for `holder`, now or after a first-come wait, or a refusal: at once when the wait ahead is already past
   * `queueWaitMs`, else when that much time passes without a slot. A holder that already has a slot keeps it. A
   * `background` create waits behind every person's create and holds at most `cap - 1` slots with the other background
   * creates (`backgroundCap`). A person's `resume` (a start) waits only behind the starts already waiting.
   */
  async admit(holder: string, settings: CreateAdmissionSettings, background = false, tenant?: string, resume = false, options: Pick<AdmitOptions, "spare" | "last" | "weight"> = {}): Promise<CreateAdmission> {
    // Every answer, at once, from a freed slot, a lease timer, a wait's end or a release, settles this one promise.
    const outcome = await this.admitOnce(holder, settings, background, tenant, resume, options);
    this.tally.count(outcome, this.clock.now());
    return outcome;
  }

  private async admitOnce(holder: string, settings: CreateAdmissionSettings, background: boolean, tenant: string | undefined, resume: boolean, options: Pick<AdmitOptions, "spare" | "last" | "weight">): Promise<CreateAdmission> {
    const slots = await this.load();
    // From here to the end of this step nothing awaits: the check and the take see the same slots.
    const now = this.clock.now();
    if (settings.adaptive !== undefined) this.adaptive = settings.adaptive;
    this.expire(slots, now);
    const limit = this.limitOf(settings);
    const told = settings.adaptive === undefined ? {} : { limit };
    const held = slots.get(holder);
    if (held !== undefined) {
      if (held.slow !== true) this.put(slots, holder, { ...held, untilMs: now + settings.leaseMs });
      return { admitted: true, waitedMs: 0, inFlight: slots.size, queued: this.waiters.length, ...told };
    }
    // Past its deadline (less the margin, queueWaitFor): no create sent now could finish, so nothing is sent, and the
    // refusal says so in its own reason. It used to be queue_full, which the platform retried: staging 2026-11-29
    // 11:41-17:40Z, 127 of 512 refusals were these (retryAfterMs 0, 1 to 3 held, often 0 queued), each one more retry
    // of a create whose deadline had passed, up to attempt 8.
    if (settings.queueWaitMs < 0) {
      return { admitted: false, reason: "past_deadline", waitedMs: 0, inFlight: slots.size, queued: this.waiters.length, retryAfterMs: 0, ...told };
    }
    // Serve eligible older waiters first. A tenant at its share cannot block other tenants.
    this.pump(slots, now);
    const adaptive = settings.adaptive !== undefined;
    const ask: Ask = { background, tenant, resume: resume && !background, spare: adaptive && background && options.spare === true, last: adaptive && background && options.last === true, weight: Math.max(0.01, options.weight ?? 1) };
    // A hedge (HEDGE_SUFFIX) whose first send is in the slow lane goes to the front of the people's creates.
    const hedge = adaptive && !background && !resume && holder.endsWith(HEDGE_SUFFIX) && slots.get(holder.slice(0, -HEDGE_SUFFIX.length))?.slow === true;
    const at = hedge ? this.joinAt(false, true) : this.joinAt(background, resume, ask.last);
    const ownLane = ask.resume && startLane(settings);
    if (ownLane ? startsHeld(slots) < (settings.startSlots ?? 0) : this.canTake(slots, settings, ask)) {
      this.take(slots, holder, now, settings, ask, ownLane, hedge);
      return { admitted: true, waitedMs: 0, inFlight: slots.size, queued: this.waiters.length, ...this.toldOf(settings) };
    }
    // A person's start is not refused on the estimate: it waits its whole budget, since it is near the front and the
    // estimate is learned from creates' holds (see the header).
    const estimate = this.estimateMs(at + 1, slots, now, settings);
    if (!ask.resume && estimate > settings.queueWaitMs) {
      return { admitted: false, reason: "queue_full", waitedMs: 0, inFlight: slots.size, queued: this.waiters.length, retryAfterMs: estimate, ahead: at, ...told };
    }
    return new Promise<CreateAdmission>((answer) => {
      const waiter: Waiter = { holder, background, resume: ask.resume, tenant, arrivedMs: now, settings, spare: ask.spare, last: ask.last, weight: ask.weight, hedge, answer, cancel: () => {} };
      waiter.cancel = this.clock.after(settings.queueWaitMs, () => {
        const index = this.waiters.indexOf(waiter);
        if (index < 0) return;
        this.waiters.splice(index, 1);
        const at = this.clock.now();
        // What a retry would meet: it joins its class again, behind the ones still waiting in it.
        const again = this.joinAt(background, resume, ask.last);
        answer({
          admitted: false, reason: "wait_expired", waitedMs: at - now, inFlight: slots.size, queued: this.waiters.length,
          retryAfterMs: this.estimateMs(adaptive ? again + 1 : this.waiters.length + 1, slots, at, settings), ahead: again,
          ...(adaptive ? { limit: this.limitOf(settings) } : {}),
        });
      });
      // A person's start goes after the starts already waiting; a person's create after the people already waiting and
      // before every background create.
      this.waiters.splice(at, 0, waiter);
      this.tally.observe(slots.size, this.waiters.length, now);
      this.armLeaseTimer(slots);
    });
  }

  /**
   * Gives `holder`'s slot back (a no-op when it has none) and admits the next waiters in arrival order. `outcome`
   * says how the send ended (SendOutcome); the adaptive limit learns from it, the fixed cap ignores it.
   */
  async release(holder: string, outcome?: SendOutcome): Promise<void> {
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
    // A create past its soft deadline is counted slow before its end is read.
    if (this.adaptive !== undefined) this.expire(slots, now);
    const held = slots.get(holder);
    if (held !== undefined) {
      slots.delete(holder);
      const heldMs = Math.max(0, now - held.startedMs);
      // What the next waiter waits for is the time a slot is counted, which for a slow create ends at its soft deadline.
      this.meanHoldMs = 0.8 * this.meanHoldMs + 0.2 * (held.softAtMs === undefined ? heldMs : Math.min(heldMs, Math.max(0, held.softAtMs - held.startedMs)));
      quietly(this.storage.delete(`${PREFIX}${holder}`));
      if (held.softAtMs !== undefined && held.quiet !== true && outcome !== undefined) this.learn(slots, holder, held, heldMs, outcome, now);
    }
    this.pump(slots, now);
  }

  /**
   * Adaptive only: the caller stops holding `holder`'s slot (PROVIDER_CREATE_BUDGET_MS) while the provider may still
   * answer (an accepted create polled on). The record stays, in the slow lane, until its release or the lane's lease,
   * so what the provider still holds for us is counted.
   */
  async park(holder: string): Promise<void> {
    const slots = await this.load();
    const now = this.clock.now();
    const held = slots.get(holder);
    if (held !== undefined && held.softAtMs !== undefined && held.slow !== true) this.slowed(slots, holder, held, now);
    this.pump(slots, now);
  }

  private load(): Promise<Map<string, Slot>> {
    if (this.slots !== null) return Promise.resolve(this.slots);
    this.loading ??= Promise.all([this.storage.list({ prefix: PREFIX }), this.storage.get(LIMITER_KEY)]).then(([stored, limiter]) => {
      const slots = new Map<string, Slot>();
      for (const [key, value] of stored) if (isSlot(value)) slots.set(key.slice(PREFIX.length), value);
      if (this.slots === null && isLimiter(limiter)) this.limiter = { ...limiter };
      this.slots ??= slots;
      return this.slots;
    });
    return this.loading;
  }

  /** The limit this call is decided under: the fixed cap, or the learned limit within its floor and ceiling. */
  private limitOf(settings: CreateAdmissionSettings): number {
    const adaptive = settings.adaptive;
    if (adaptive === undefined) return settings.cap;
    this.limiter ??= { limit: clamp(settings.cap, adaptive.floor, adaptive.ceiling), credit: 0, cutMs: 0, heldUnder: 0, heldUntilMs: 0, holdMs: 0, fastMeanMs: SOFT_MIN_MS, fastDevMs: (INITIAL_HOLD_MS - SOFT_MIN_MS) / 3, baseSlow: INITIAL_BASE_SLOW };
    return clamp(Math.floor(this.limiter.limit), adaptive.floor, adaptive.ceiling);
  }

  private toldOf(settings: CreateAdmissionSettings): { readonly limit?: number; readonly softMs?: number } {
    return settings.adaptive === undefined ? {} : { limit: this.limitOf(settings), softMs: Math.round(this.softMs(settings.adaptive)) };
  }

  /** The soft deadline: the answers under the budget, their mean plus three deviations, 5 to 30 s. */
  private softMs(adaptive: AdaptiveSettings): number {
    if (adaptive.softMs !== undefined) return adaptive.softMs;
    const limiter = this.limiter;
    return limiter === null ? INITIAL_HOLD_MS : clamp(limiter.fastMeanMs + 3 * limiter.fastDevMs, SOFT_MIN_MS, SOFT_MAX_MS);
  }

  private saveLimiter() { if (this.limiter !== null) quietly(this.storage.put(LIMITER_KEY, { ...this.limiter })); }

  /** A send that ended teaches the limit: see AdaptiveSettings. */
  private learn(slots: Map<string, Slot>, holder: string, slot: Slot, heldMs: number, outcome: SendOutcome, now: number) {
    const adaptive = this.adaptive, limiter = this.limiter;
    if (adaptive === undefined || limiter === null) return;
    if (outcome === "answered" && heldMs <= PROVIDER_CREATE_BUDGET_MS) {
      limiter.fastDevMs = 0.9 * limiter.fastDevMs + 0.1 * Math.abs(heldMs - limiter.fastMeanMs);
      limiter.fastMeanMs = 0.9 * limiter.fastMeanMs + 0.1 * heldMs;
      // Counted slow at a soft deadline that was too short for it: it answered inside the budget, so it was not.
      const counted = this.recent.find((entry) => entry.holder === holder);
      if (counted !== undefined) counted.slow = false;
    }
    if (outcome === "overloaded" && slot.slow !== true) this.cut(slot, now);
    else if (outcome === "answered" && slot.slow !== true) {
      this.sample(slot, holder, false, now);
      // The limit held creates back: every slot was taken when this one ended (itself counted), or anyone waits.
      const limit = clamp(Math.floor(limiter.limit), adaptive.floor, adaptive.ceiling);
      if (this.counted(slots, adaptive, true) + 1 >= limit || this.waiters.length > 0) limiter.credit += 1;
      if (limiter.credit >= limit) {
        limiter.credit = 0;
        limiter.limit = Math.min(adaptive.ceiling, limit + 1, now < limiter.heldUntilMs ? Math.max(adaptive.floor, limiter.heldUnder) : Number.POSITIVE_INFINITY);
      }
    } else if (outcome === "timeout" && slot.slow !== true) this.sample(slot, holder, true, now);
    this.saveLimiter();
  }

  /** One more send's verdict, slow or not: into the long-run share and the window, and a cut when the window reads as congestion. */
  private sample(slot: Slot, holder: string, slow: boolean, now: number) {
    const adaptive = this.adaptive, limiter = this.limiter;
    if (adaptive === undefined || limiter === null || slot.quiet === true) return;
    // Sent before the last cut: it was sent under the limit that cut already answered for.
    if (slot.startedMs < limiter.cutMs) return;
    const usual = limiter.baseSlow;
    // At most 3 in 10: past that, slow creates are not the provider's usual tail, and more than half slow always cuts.
    limiter.baseSlow = clamp(0.99 * usual + (slow ? 0.01 : 0), 0.02, MAX_BASE_SLOW);
    this.recent.push({ holder, slow });
    if (this.recent.length > ADAPTIVE_WINDOW) this.recent.shift();
    const slowCount = this.recent.filter((entry) => entry.slow).length;
    // The share is of a full window: six slow of the first seven sends are six of sixteen until more is known.
    if (slow && slowCount >= ADAPTIVE_SLOW_COUNT && slowCount / ADAPTIVE_WINDOW >= usual + ADAPTIVE_SLOW_MARGIN) this.cut(slot, now);
  }

  /** Down to three quarters, once per limit: a send from before the last cut does not cut again. */
  private cut(slot: Slot, now: number) {
    const adaptive = this.adaptive, limiter = this.limiter;
    if (adaptive === undefined || limiter === null || slot.quiet === true || slot.startedMs < limiter.cutMs) return;
    const limit = clamp(Math.floor(limiter.limit), adaptive.floor, adaptive.ceiling);
    limiter.limit = Math.max(adaptive.floor, Math.floor(limit * ADAPTIVE_DECREASE));
    limiter.credit = 0;
    // The same wall as the last cut, met again soon after its hold: wait twice as long before trying it again.
    const again = limiter.holdMs > 0 && limit - 1 === limiter.heldUnder && now - limiter.cutMs <= 2 * ADAPTIVE_HOLD_MAX_MS;
    limiter.holdMs = again ? Math.min(ADAPTIVE_HOLD_MAX_MS, limiter.holdMs * 2) : ADAPTIVE_HOLD_MS;
    limiter.cutMs = now;
    limiter.heldUnder = Math.max(adaptive.floor, limit - 1);
    limiter.heldUntilMs = now + limiter.holdMs;
    this.recent = [];
    this.saveLimiter();
  }

  /** `slot` is past its soft deadline: into the slow lane, with the lane's lease. */
  private slowed(slots: Map<string, Slot>, holder: string, slot: Slot, now: number) {
    this.put(slots, holder, { ...slot, slow: true, untilMs: Math.max(slot.untilMs, slot.startedMs + SLOW_LANE_LEASE_MS) });
    this.sample(slot, holder, true, now);
    this.saveLimiter();
  }

  /** The slots that count against the limit: the ones not in the slow lane (nor a start's own lane), and the slow ones past the lane's size. */
  private counted(slots: Map<string, Slot>, adaptive: AdaptiveSettings | undefined, ownStarts = false): number {
    let fresh = 0, slow = 0;
    for (const slot of slots.values()) {
      if (slot.slow === true) slow += 1;
      else if (!(ownStarts && slot.start === true)) fresh += 1;
    }
    return fresh + Math.max(0, slow - (adaptive?.slowLane ?? 0));
  }

  /** Where a new waiter joins: a person's start after the waiting starts, a person's create after the people, a background create before our own tenants' (`last`), else last. */
  private joinAt(background: boolean, resume: boolean, last = false): number {
    if (background) {
      if (last) return this.waiters.length;
      const first = this.waiters.findIndex((waiter) => waiter.last);
      return first < 0 ? this.waiters.length : first;
    }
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
  private canTake(slots: Map<string, Slot>, settings: CreateAdmissionSettings, ask: Pick<Ask, "background" | "tenant" | "spare" | "resume">): boolean {
    const limit = this.limitOf(settings);
    // A start in its own lane (startSlots) does not hold one of the create slots.
    const counted = this.counted(slots, settings.adaptive, startLane(settings));
    if (counted >= limit) return false;
    if (ask.background && backgroundHeld(slots) >= backgroundCap(limit)) return false;
    // The spare share: while a spare waits and spares hold less than their share, everyone else leaves that much free.
    // A start is ahead of everything, and a spare that could not take the slot anyway (the background cap) is owed none.
    if (settings.adaptive !== undefined && !ask.spare && !ask.resume && backgroundHeld(slots) < backgroundCap(limit)) {
      const owed = this.waiters.some((waiter) => waiter.spare) ? Math.max(0, Math.min(spareShare(limit), backgroundCap(limit)) - sparesHeld(slots)) : 0;
      if (owed > 0 && counted >= limit - owed) return false;
    }
    // A tenant's share (cap - 1) keeps one slot for another tenant. It binds only while another tenant waits: with
    // nobody else queued, a slot the tenant may not take sits idle. Staging 2026-11-29 09:12-09:32Z: vm_create rows
    // showed admitInFlight 2 with admitQueued 11-15 (one team's creates queued, a third slot idle), waits to 155 s.
    const tenant = ask.tenant;
    if (tenant !== undefined && this.otherTenantWaiting(tenant) && [...slots.values()].filter((slot) => slot.tenant === tenant && slot.slow !== true).length >= backgroundCap(limit)) return false;
    return true;
  }

  /** Whether any waiter belongs to a tenant other than `tenant` (a waiter with no tenant counts as another). */
  private otherTenantWaiting(tenant: string): boolean {
    return this.waiters.some((waiter) => waiter.tenant !== tenant);
  }

  private put(slots: Map<string, Slot>, holder: string, slot: Slot) {
    slots.set(holder, slot);
    quietly(this.storage.put(`${PREFIX}${holder}`, slot));
  }

  private take(slots: Map<string, Slot>, holder: string, now: number, settings: CreateAdmissionSettings, ask: Ask, start = false, hedge = false) {
    const adaptive = settings.adaptive;
    // A start is one short call of another kind: it is never moved to the slow lane and teaches the limit nothing.
    const learns = adaptive !== undefined && !start;
    const slot: Slot = {
      startedMs: now, untilMs: now + settings.leaseMs,
      ...(ask.background ? { background: true } : {}), ...(ask.tenant === undefined ? {} : { tenant: ask.tenant }), ...(start ? { start: true } : {}),
      ...(learns ? { softAtMs: now + this.softMs(adaptive) } : {}),
      ...(learns && ask.resume ? { quiet: true } : {}), ...(ask.spare ? { spare: true } : {}),
    };
    this.put(slots, holder, slot);
    if (adaptive !== undefined && !hedge) this.charge(ask.tenant, ask.weight, now);
  }

  /** One more admission for the team, in units of its weight. */
  private charge(tenant: string | undefined, weight: number, now: number) {
    const key = tenant ?? "";
    this.served.set(key, { count: this.servedOf(key, now) + 1 / weight, atMs: now });
    if (this.served.size > 2000) for (const [team] of this.served) if (this.servedOf(team, now) < 0.01) this.served.delete(team);
  }

  private servedOf(key: string, now: number): number {
    const entry = this.served.get(key);
    return entry === undefined ? 0 : entry.count * 0.5 ** ((now - entry.atMs) / FAIR_HALF_LIFE_MS);
  }

  /** Slots past their lease free themselves; adaptive slots past their soft deadline move to the slow lane. */
  private expire(slots: Map<string, Slot>, now: number) {
    for (const [holder, slot] of slots) {
      if (slot.untilMs <= now && !(slot.softAtMs !== undefined && slot.slow !== true && slot.startedMs + SLOW_LANE_LEASE_MS > now)) {
        slots.delete(holder);
        quietly(this.storage.delete(`${PREFIX}${holder}`));
      } else if (slot.softAtMs !== undefined && slot.slow !== true && slot.softAtMs <= now) this.slowed(slots, holder, slot, now);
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
      const index = this.nextFair(slots, now);
      if (index < 0) break;
      const [waiter] = this.waiters.splice(index, 1);
      if (waiter === undefined) break;
      waiter.cancel();
      this.take(slots, waiter.holder, now, waiter.settings, waiter, waiter.resume && startLane(waiter.settings), waiter.hedge);
      waiter.answer({ admitted: true, waitedMs: now - waiter.arrivedMs, inFlight: slots.size, queued: this.waiters.length, ...this.toldOf(waiter.settings) });
    }
    this.armLeaseTimer(slots);
  }

  /**
   * The waiter a free slot goes to: the first one that may take it, in queue order (people's starts, then people's
   * creates, then background creates), except that within that waiter's class the slot goes to the tenant holding the
   * fewest slots now (its oldest waiter), so one team's queue of many never makes another team's one create wait behind
   * all of it. Leo, 2026-12-01: "normal cloud working is the gate to launch"; production 2026-12-01 06:50Z: a person's
   * single create failed after 241-261 s waiting for this queue (createPastDeadline) while other teams' creates filled it.
   *
   * Adaptive: weighted fair queueing. Within the class the slot goes to the team with the least recent admissions per
   * unit of its weight (each admission counts one, halving every FAIR_HALF_LIFE_MS), ties to the oldest waiter. Counting
   * slots held is not enough once creates answer in a second or two: a team's burst holds nothing for long, yet takes
   * every slot as it frees.
   */
  private nextFair(slots: Map<string, Slot>, now: number): number {
    const may = (next: Waiter) => next.resume && startLane(next.settings)
      ? startsHeld(slots) < (next.settings.startSlots ?? 0)
      : this.canTake(slots, next.settings, next);
    const first = this.waiters.findIndex(may);
    if (first < 0) return first;
    const lead = this.waiters[first]!;
    const sameClass = (w: Waiter) => w.background === lead.background && w.resume === lead.resume && w.last === lead.last;
    if (lead.hedge) return first;
    if (lead.settings.adaptive !== undefined) {
      let best = first;
      let least = this.servedOf(lead.tenant ?? "", now);
      const seen = new Set<string | undefined>([lead.tenant]);
      for (let i = first + 1; i < this.waiters.length && least > 0; i++) {
        const w = this.waiters[i]!;
        if (!sameClass(w) || seen.has(w.tenant)) continue;
        seen.add(w.tenant);
        if (!may(w)) continue;
        const count = this.servedOf(w.tenant ?? "", now);
        if (count < least) [best, least] = [i, count];
      }
      return best;
    }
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

  /** While anyone waits, the earliest lease end (a Worker that died mid-create) or soft deadline frees a slot. */
  private armLeaseTimer(slots: Map<string, Slot>) {
    this.cancelLeaseTimer?.();
    this.cancelLeaseTimer = null;
    if (this.waiters.length === 0 || slots.size === 0) return;
    const until = Math.min(...[...slots.values()].map((slot) => slot.softAtMs !== undefined && slot.slow !== true ? Math.min(slot.softAtMs, slot.untilMs) : slot.untilMs));
    this.cancelLeaseTimer = this.clock.after(until - this.clock.now(), () => {
      this.cancelLeaseTimer = null;
      this.pump(slots, this.clock.now());
    });
  }

  /**
   * When the `position`th waiter should get a slot: the slots free one by one, each create holding its slot about
   * `meanHoldMs`, so position p waits for the p-th release, which comes about ceil(p / cap) holds after the oldest
   * create started, less what the oldest has already held. Adaptive: the cap is the learned limit, a hold ends at the
   * soft deadline at the latest (the create moves to the slow lane), and the slow lane's creates are not waited for.
   */
  private estimateMs(position: number, slots: Map<string, Slot>, now: number, settings: CreateAdmissionSettings): number {
    const cap = Math.max(1, this.limitOf(settings));
    const counting = [...slots.values()].filter((slot) => slot.slow !== true);
    const free = Math.max(0, cap - counting.length);
    if (position <= free) return 0;
    const ages = counting.map((slot) => now - slot.startedMs).sort((a, b) => b - a);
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
  for (const slot of slots.values()) if (slot.background === true && slot.slow !== true) held++;
  return held;
};

const sparesHeld = (slots: Map<string, Slot>) => {
  let held = 0;
  for (const slot of slots.values()) if (slot.spare === true && slot.slow !== true) held++;
  return held;
};

const slowHeld = (slots: Map<string, Slot>) => {
  let held = 0;
  for (const slot of slots.values()) if (slot.slow === true) held++;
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
  /** `outcome`: how the send ended (SendOutcome); none for a start or a wait given up. */
  readonly release: (holder: string, outcome?: SendOutcome) => Promise<void>;
  /**
   * Adaptive only (absent with the fixed cap, where the caller releases instead): the caller stops holding the slot
   * while the provider may still answer; `release` still follows at the create's real end.
   */
  readonly park?: (holder: string) => Promise<void>;
}

/** A queue in this isolate (tests, and any host with one process). */
export const localCreateAdmission = (queue: CreateAdmissionQueue, settings: CreateAdmissionSettings): CreateAdmissionClient => ({
  admit: (holder, background, tenant, deadlineAt, takes) =>
    queue.admit(holder, { ...settings, queueWaitMs: queueWaitFor(settings, deadlineAt, Date.now()) }, background === true, tenant, takes === "start", { spare: takes === "spare" }),
  release: (holder, outcome) => queue.release(holder, outcome),
  ...(settings.adaptive === undefined ? {} : { park: (holder: string) => queue.park(holder) }),
});

interface CreateQueueStub {
  admitCreate(holder: string, cap: number, queueWaitMs: number, leaseMs: number, background?: boolean, tenant?: string, internal?: boolean, reserveRatio?: number, resume?: boolean, startSlots?: number, options?: AdmitOptions): Promise<unknown>;
  releaseCreate(holder: string, outcome?: SendOutcome): Promise<unknown>;
  parkCreate?(holder: string): Promise<unknown>;
}

/** Live: the environment's one queue object. The answer crosses an RPC boundary, so it is decoded. */
export const durableObjectCreateAdmission = (stubOf: () => CreateQueueStub, settings: CreateAdmissionSettings, reserve?: AddressReserveSettings): CreateAdmissionClient => ({
  admit: async (holder, background, tenant, deadlineAt, takes) => {
    const ours = tenant !== undefined && reserve?.internalTenants.has(tenant) === true;
    const internal = takes === "spare" || (takes === "create" && ours);
    const queuedBehind = background === true || (ours && reserve?.internalBackground === true);
    // Adaptive: a spare has its share, and our own tenants' background creates wait behind every other one.
    const options: AdmitOptions | undefined = settings.adaptive === undefined ? undefined : { adaptive: settings.adaptive, ...(takes === "spare" ? { spare: true } : queuedBehind && ours ? { last: true } : {}) };
    return Schema.decodeUnknownSync(CreateAdmission)(
      await stubOf().admitCreate(holder, settings.cap, queueWaitFor(settings, deadlineAt, Date.now()), settings.leaseMs, queuedBehind, tenant, internal, reserve?.ratio ?? 0, takes === "start", settings.startSlots ?? 0, ...(options === undefined ? [] : [options])),
    );
  },
  release: async (holder, outcome) => { await (outcome === undefined ? stubOf().releaseCreate(holder) : stubOf().releaseCreate(holder, outcome)); },
  ...(settings.adaptive === undefined ? {} : { park: async (holder: string) => { await stubOf().parkCreate?.(holder); } }),
});

const wholeNumber = (value: string | undefined, low: number, high: number): number | undefined => {
  const raw = value?.trim();
  return raw !== undefined && /^[0-9]{1,4}$/u.test(raw) && Number(raw) >= low && Number(raw) <= high ? Number(raw) : undefined;
};

/**
 * PROVIDER_CREATE_CONCURRENCY: unset is the measured default, "none" (or "0") turns the queue off, else a whole
 * number 1..1000. PROVIDER_CREATE_QUEUE_WAIT_MS: unset is the derived default, else 0..120000. A value that does not
 * parse keeps the default, so a typo never turns the queue off.
 *
 * PROVIDER_CREATE_ADMISSION: "adaptive" learns the limit (AdaptiveSettings), starting from PROVIDER_CREATE_CONCURRENCY;
 * anything else (unset included) is the fixed cap. PROVIDER_CREATE_FLOOR (default 3) and PROVIDER_CREATE_CEILING
 * (default 24, never under the floor) bound it; PROVIDER_CREATE_SLOW_LANE (default twice the ceiling) is how many
 * creates past their soft deadline stop counting.
 */
export const parseCreateAdmission = (concurrency: string | undefined, queueWaitMs: string | undefined, startSlots?: string | undefined, admission?: string | undefined, floor?: string | undefined, ceiling?: string | undefined, slowLane?: string | undefined): CreateAdmissionSettings | null => {
  const raw = concurrency?.trim().toLowerCase();
  if (raw === "none" || raw === "0") return null;
  const cap = wholeNumber(raw, 1, 1000) ?? DEFAULT_CREATE_CONCURRENCY;
  const wait = queueWaitMs?.trim();
  const waitMs = wait !== undefined && /^[0-9]{1,6}$/u.test(wait) && Number(wait) <= 120_000 ? Number(wait) : DEFAULT_CREATE_QUEUE_WAIT_MS;
  const starts = startSlots?.trim();
  const startCount = starts !== undefined && /^[0-9]{1,3}$/u.test(starts) && Number(starts) <= 100 ? Number(starts) : 0;
  const low = wholeNumber(floor, 1, 1000) ?? DEFAULT_ADAPTIVE_FLOOR;
  const high = Math.max(low, wholeNumber(ceiling, 1, 1000) ?? DEFAULT_ADAPTIVE_CEILING);
  const adaptive: AdaptiveSettings | undefined = admission?.trim().toLowerCase() === "adaptive" ? { floor: low, ceiling: high, slowLane: wholeNumber(slowLane, 0, 9999) ?? high * 2 } : undefined;
  return { cap, queueWaitMs: waitMs, leaseMs: CREATE_SLOT_LEASE_MS, ...(startCount > 0 ? { startSlots: startCount } : {}), ...(adaptive === undefined ? {} : { adaptive }) };
};
