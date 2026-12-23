// What the app asks the page for by an event, as its reader comes near it: colours (ink.ts), pictures (pictures.ts).

/** Asks in work at once: what they wait for is shared with the page's own cards. */
const AT_ONCE = 4;
/** Work done in one go before the page gets its turn back. */
export const SLICE_MS = 1;

/** Why the signal of an ask says so when nobody wants its answer any more. */
export const STOPPED = "stopped";

export type AskPorts = { later: (work: () => void) => void; clock: () => number };

export class Asks<Ask> {
  private wanted: Ask[] = [];
  private readonly inWork = new Map<string, AbortController>();
  private queued = false;
  private stopped = false;

  /**
   * `key`: what tells an ask from another. `answer`: does one and never throws; once `limit` ms went by, its signal says so
   * and it is waited for no longer.
   */
  constructor(
    private readonly ports: AskPorts,
    private readonly key: (ask: Ask) => string,
    private readonly answer: (ask: Ask, signal: AbortSignal) => Promise<void>,
    private readonly limit: number,
  ) {}

  /** What the app wants now, the nearest first, in place of what it wanted before. */
  ask(wanted: readonly Ask[]): void {
    this.stopped = false;
    this.wanted = wanted.filter((one) => !this.inWork.has(this.key(one)));
    this.start();
  }

  /** One it will want: before what it wants now. */
  add(one: Ask): void {
    const key = this.key(one);
    if (this.stopped || this.inWork.has(key)) return;
    this.wanted = [one, ...this.wanted.filter((other) => this.key(other) !== key)];
    this.start();
  }

  stop(): void {
    this.stopped = true;
    this.wanted = [];
    for (const wait of this.inWork.values()) wait.abort(STOPPED);
  }

  private start(): void {
    if (this.queued || !this.wanted.length) return;
    this.queued = true;
    this.ports.later(() => {
      this.queued = false;
      const until = this.ports.clock() + SLICE_MS;
      while (this.wanted.length && this.inWork.size < AT_ONCE) {
        if (this.ports.clock() > until) return this.start();
        void this.work(this.wanted.shift()!);
      }
    });
  }

  private async work(ask: Ask): Promise<void> {
    const key = this.key(ask);
    const wait = new AbortController();
    this.inWork.set(key, wait);
    const ended = new Promise<void>((resolve) => {
      wait.signal.addEventListener("abort", () => resolve(), { once: true });
    });
    const timer = setTimeout(() => wait.abort(), this.limit);
    await Promise.race([this.answer(ask, wait.signal), ended]);
    clearTimeout(timer);
    this.inWork.delete(key);
    if (!this.stopped) this.start();
  }
}
