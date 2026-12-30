// When the plane tries again to make a pool spare whose create failed.
//
// Every failure used to try again 10 s later, for ever: a refusal nobody can wait out (the plan, the sign-in) was
// asked again six times a minute, with the sign-in of the request that began it, long after that had expired.

/** The first wait after a create that may go through later, and the longest. */
export const POOL_RETRY_MS = 10_000;
export const POOL_RETRY_MAX_MS = 10 * 60_000;
/** Each wait is spread this far either side of its length, so planes that failed together do not ask together. */
export const POOL_RETRY_SPREAD = 0.2;
/** Refused sign-ins remembered: one person's devices, each with its own. The oldest goes first. */
const REFUSED_MAX = 32;

/**
 * A refusal the same ask gets again however long it waits: no sign-in or no right to it (401, 403), or an error that
 * says itself it is not retryable (`retryable: false`, a hosted driver's word). Anything else may go through later.
 */
export function finalRefusal(e: unknown): boolean {
  if (typeof e !== "object" || e === null) return false;
  const { status, retryable } = e as { status?: unknown; retryable?: unknown };
  if (typeof retryable === "boolean") return !retryable;
  return status === 401 || status === 403;
}

export type PoolClock = {
  /** Runs `fn` once after `ms`; the returned function drops it. */
  after(ms: number, fn: () => void): () => void;
  now(): number;
  /** 0 up to 1, for the spread. */
  random(): number;
};
export const processClock: PoolClock = {
  after(ms, fn) {
    const t = setTimeout(fn, ms) as unknown as { unref?: () => void };
    t.unref?.();
    return () => clearTimeout(t as unknown as ReturnType<typeof setTimeout>);
  },
  now: Date.now,
  random: Math.random,
};

/** One plane's word on its pool: make spares now, wait for the one timer, or stop until something changes. */
export class PoolRetry {
  private waiting: (() => void) | undefined;
  private failures = 0;
  private ended = false;
  /** Final refusals in a row, and when the next new sign-in may be tried: a sign-in renewed each minute is new each minute. */
  private refusals = 0;
  private notBefore = 0;
  private readonly refused = new Set<string>();

  constructor(
    private readonly refill: () => void,
    /** A mark of the sign-in the current request carries (never the sign-in itself). Undefined: no person asks. */
    private readonly signIn: () => string | undefined = () => undefined,
    private readonly clock: PoolClock = processClock,
  ) {}

  /** Whether spares are made now: not while a try is timed, nor after a final refusal. */
  get open() {
    return !this.ended && !this.waiting;
  }

  /** A spare's create failed. Called in the async chain of that create, so `signIn` is the one it used. */
  failed(e: unknown) {
    if (finalRefusal(e)) {
      this.stop();
      this.ended = true;
      // The first new sign-in is tried at once; after that they wait as a temporary error does.
      this.notBefore = this.refusals ? this.clock.now() + this.wait(this.refusals - 1) : 0;
      this.refusals++;
      const mark = this.signIn();
      if (mark === undefined) return;
      this.refused.delete(mark);
      this.refused.add(mark);
      if (this.refused.size > REFUSED_MAX) this.refused.delete(this.refused.values().next().value!);
      return;
    }
    if (!this.open) return;
    this.waiting = this.clock.after(this.wait(this.failures++), () => {
      this.waiting = undefined;
      this.refill();
    });
  }

  /** A person's request came: after a final refusal their sign-in is tried once, unless it is one already refused. */
  asked() {
    if (!this.ended || this.clock.now() < this.notBefore) return;
    const mark = this.signIn();
    if (mark === undefined || this.refused.has(mark)) return;
    this.ended = false;
    this.failures = 0;
    this.refill();
  }

  /** What was refused may go now: a machine was made, taken or deleted. A timed try keeps its time. */
  changed() {
    this.ended = false;
    this.refusals = 0;
    this.refused.clear();
  }

  /** A spare was made: the next failure starts over. */
  made() {
    this.stop();
    this.failures = 0;
    this.changed();
  }

  /** 10 s doubling to 10 minutes, spread. */
  private wait(n: number) {
    const ms = Math.min(POOL_RETRY_MAX_MS, POOL_RETRY_MS * 2 ** Math.min(n, 16));
    return Math.round(ms * (1 - POOL_RETRY_SPREAD + 2 * POOL_RETRY_SPREAD * this.clock.random()));
  }

  /** Drops the timed try. */
  stop() {
    this.waiting?.();
    this.waiting = undefined;
  }
}
