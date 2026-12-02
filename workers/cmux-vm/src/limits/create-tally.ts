/**
 * The provider create queue's last hour, counted (limits/create-admission.ts): how many asks for a slot were admitted
 * (and how many of those waited first), how many were refused and why, and the most in flight, queued and waiting
 * seen. The operator read (GET /v1/internal/create-queue) answers it as `last_hour`, so the platform's census can show
 * how often the provider limit, not the person, decided a create.
 *
 * Leo, 2026-12-01: "honestly if users start creating stuff and they're all hitting our api key, we can't be doing
 * this low level of concurrency". A snapshot shows only this instant; these counts show whether the limit is binding.
 *
 * Memory only, in 12 five-minute buckets: a queue object evicted and started again starts from zero, and `sinceMs`
 * says from when the counts run (the later of the object's start and an hour ago). Counts only, never an id.
 */
import { Schema } from "effect";

export const TALLY_BUCKET_MS = 5 * 60_000;
export const TALLY_BUCKETS = 12;
export const TALLY_WINDOW_MS = TALLY_BUCKET_MS * TALLY_BUCKETS;

const Refused = Schema.Struct({
  queue_full: Schema.Number, wait_expired: Schema.Number, address_reserve: Schema.Number, past_deadline: Schema.Number,
});

export const CreateQueueLastHour = Schema.Struct({
  windowMs: Schema.Number,
  sinceMs: Schema.Number,
  admitted: Schema.Number,
  /** Admitted after waiting in the queue (waitedMs above 0). */
  admittedAfterWait: Schema.Number,
  refused: Refused,
  peakInFlight: Schema.Number,
  peakQueued: Schema.Number,
  maxWaitMs: Schema.Number,
});
export type CreateQueueLastHour = typeof CreateQueueLastHour.Type;

export type RefusalReason = keyof typeof Refused.Type;

/** What one answer tells the tally: the CreateAdmission fields it reads. */
export interface TalliedAnswer {
  readonly admitted: boolean;
  readonly reason?: RefusalReason;
  readonly waitedMs: number;
  readonly inFlight: number;
  readonly queued: number;
}

interface Bucket {
  index: number;
  admitted: number;
  admittedAfterWait: number;
  refused: Record<RefusalReason, number>;
  peakInFlight: number;
  peakQueued: number;
  maxWaitMs: number;
}

const emptyBucket = (index: number): Bucket => ({
  index, admitted: 0, admittedAfterWait: 0,
  refused: { queue_full: 0, wait_expired: 0, address_reserve: 0, past_deadline: 0 },
  peakInFlight: 0, peakQueued: 0, maxWaitMs: 0,
});

export class CreateQueueTally {
  private readonly buckets: Array<Bucket> = [];

  constructor(private readonly startedMs: number) {}

  /** One answer to an ask for a slot, at `now`. */
  count(answer: TalliedAnswer, now: number): void {
    const bucket = this.bucketAt(now);
    if (answer.admitted) {
      bucket.admitted += 1;
      if (answer.waitedMs > 0) bucket.admittedAfterWait += 1;
    } else if (answer.reason !== undefined) {
      bucket.refused[answer.reason] += 1;
    }
    bucket.peakInFlight = Math.max(bucket.peakInFlight, answer.inFlight);
    bucket.peakQueued = Math.max(bucket.peakQueued, answer.queued);
    bucket.maxWaitMs = Math.max(bucket.maxWaitMs, Math.max(0, Math.round(answer.waitedMs)));
  }

  /** The queue's size seen between answers (a waiter joining), for the peaks. */
  observe(inFlight: number, queued: number, now: number): void {
    const bucket = this.bucketAt(now);
    bucket.peakInFlight = Math.max(bucket.peakInFlight, inFlight);
    bucket.peakQueued = Math.max(bucket.peakQueued, queued);
  }

  read(now: number): CreateQueueLastHour {
    const live = this.live(now);
    const sum = (pick: (b: Bucket) => number) => live.reduce((total, b) => total + pick(b), 0);
    const max = (pick: (b: Bucket) => number) => live.reduce((most, b) => Math.max(most, pick(b)), 0);
    return {
      windowMs: TALLY_WINDOW_MS,
      sinceMs: Math.max(this.startedMs, now - TALLY_WINDOW_MS),
      admitted: sum((b) => b.admitted),
      admittedAfterWait: sum((b) => b.admittedAfterWait),
      refused: {
        queue_full: sum((b) => b.refused.queue_full),
        wait_expired: sum((b) => b.refused.wait_expired),
        address_reserve: sum((b) => b.refused.address_reserve),
        past_deadline: sum((b) => b.refused.past_deadline),
      },
      peakInFlight: max((b) => b.peakInFlight),
      peakQueued: max((b) => b.peakQueued),
      maxWaitMs: max((b) => b.maxWaitMs),
    };
  }

  /** The buckets inside the window ending at `now`; older ones are dropped. */
  private live(now: number): Array<Bucket> {
    const oldest = Math.floor(now / TALLY_BUCKET_MS) - (TALLY_BUCKETS - 1);
    while (this.buckets.length > 0 && this.buckets[0]!.index < oldest) this.buckets.shift();
    return this.buckets;
  }

  private bucketAt(now: number): Bucket {
    const index = Math.floor(now / TALLY_BUCKET_MS);
    const live = this.live(now);
    const last = live[live.length - 1];
    if (last !== undefined && last.index === index) return last;
    const bucket = emptyBucket(index);
    live.push(bucket);
    return bucket;
  }
}
