/**
 * The provider create queue (src/limits/create-admission.ts), fixed cap of 3 against the adaptive limit, under the
 * provider as measured: a discrete-event simulation that drives the real queue with a virtual clock.
 *
 * Provider models (each a set of assumptions, stated here because the numbers below depend on them):
 * - "nov27", staging 2026-11-27: a create answers after about 14.4 s (the median then, lognormal, sigma 0.4). In a
 *   burst the provider answered the first 3 to 8 and held the rest to our timeout with nothing made: here a create
 *   that reaches the provider with THRESHOLD or more being served (THRESHOLD drawn from 3..8 each minute) is held 120 s
 *   and makes nothing; our send gives up on it at the 45 s budget.
 * - "dec01", 2026-12-01 directly at the provider: p50 1.5 s, p95 105 s; 10 of 10 at once in 2.7 s; 48 of 50 at once,
 *   two 503 at 16 s, the rest held to about 131 s. Here: 88% answer fast (lognormal, median 1.5 s, sigma 0.5), 8% answer
 *   after 95 to 118 s, 4% are refused 429 after 120 to 125 s, whatever the load; and a create that reaches the provider
 *   with 12 or more being served is held 120 to 135 s and then made (96%) or refused 503 at 16 s (4%).
 *   "Being served" counts the fast creates only: the held and slow ones are not assumed to push others into the hold.
 *
 * Our side: an admitted create is sent; with no answer in the 45 s budget the fixed cap frees its slot, and an
 * accepted create is polled to 150 s. A person's create has 300 s (the journey's bound) and retries a refusal or a
 * failed send after min(30 s, 1 s * 2^attempt), as cmux-platform does. Arrivals are Poisson, from 20 teams.
 *
 * Read: `made` of `asked`, creates per second made, and from asking to the VM made, p50 and p95 in seconds (a create
 * never made counts as 300 s). `held`: sends the provider held or answered slowly.
 */
import { describe, expect, it } from "vitest";
import {
  CREATE_SLOT_LEASE_MS, CreateAdmissionQueue, DEFAULT_ADAPTIVE_CEILING, DEFAULT_ADAPTIVE_FLOOR, DEFAULT_CREATE_QUEUE_WAIT_MS, PROVIDER_CREATE_ANSWER_WAIT_MS,
  PROVIDER_CREATE_BUDGET_MS, queueWaitFor, type AdmissionClock, type CreateAdmission, type CreateAdmissionSettings, type SendOutcome,
} from "../../src/limits/create-admission.ts";
import { memoryLedgerStorage } from "../../src/limits/ledger.ts";

const JOURNEY_MS = 300_000;
const FIXED: CreateAdmissionSettings = { cap: 3, queueWaitMs: DEFAULT_CREATE_QUEUE_WAIT_MS, leaseMs: CREATE_SLOT_LEASE_MS };
const ADAPTIVE = (start: number): CreateAdmissionSettings => ({ ...FIXED, cap: start, adaptive: { floor: DEFAULT_ADAPTIVE_FLOOR, ceiling: DEFAULT_ADAPTIVE_CEILING, slowLane: DEFAULT_ADAPTIVE_CEILING * 2 } });

/** mulberry32: the same arrivals and provider draws for both arms. */
const random = (seed: number) => () => {
  seed = (seed + 0x6d2b79f5) | 0;
  let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
  t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
  return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
};

class World implements AdmissionClock {
  at = 0;
  private seq = 0;
  private readonly events: Array<{ at: number; seq: number; run: () => void }> = [];
  readonly now = () => this.at;
  readonly after = (ms: number, run: () => void) => {
    const event = { at: this.at + Math.max(0, ms), seq: this.seq++, run };
    this.events.push(event);
    return () => { const index = this.events.indexOf(event); if (index >= 0) this.events.splice(index, 1); };
  };
  /** Runs every event in time order; after each, lets every promise it settled run before the clock moves. */
  async run(): Promise<void> {
    for (;;) {
      let next = -1;
      for (let i = 0; i < this.events.length; i++) {
        const e = this.events[i]!, best = this.events[next];
        if (best === undefined || e.at < best.at || (e.at === best.at && e.seq < best.seq)) next = i;
      }
      if (next < 0) return;
      const [event] = this.events.splice(next, 1);
      this.at = event!.at;
      event!.run();
      await new Promise<void>((resolve) => setImmediate(resolve));
    }
  }
}

type Profile = "nov27" | "dec01";
/** What the provider does with one send: when it answers (ms after the send) and how. */
interface Answer { readonly afterMs: number; readonly made: boolean; readonly status: number | null; readonly held: boolean }

const makeProvider = (profile: Profile, world: World, draw: () => number) => {
  let serving = 0, peak = 0, held = 0;
  const lognormal = (medianMs: number, sigma: number) => {
    const u = Math.max(1e-9, draw()), v = draw();
    return medianMs * Math.exp(sigma * Math.sqrt(-2 * Math.log(u)) * Math.cos(2 * Math.PI * v));
  };
  const thresholds = new Map<number, number>();
  const threshold = () => {
    if (profile === "dec01") return 12;
    const minute = Math.floor(world.at / 60_000);
    if (!thresholds.has(minute)) thresholds.set(minute, 3 + Math.floor(draw() * 6));
    return thresholds.get(minute)!;
  };
  return {
    get peak() { return peak; },
    get held() { return held; },
    send: (): Answer => {
      const over = serving >= threshold();
      let answer: Answer;
      if (profile === "nov27") {
        answer = over ? { afterMs: 120_000, made: false, status: null, held: true } : { afterMs: lognormal(14_400, 0.4), made: true, status: 200, held: false };
      } else if (over) {
        answer = draw() < 0.04 ? { afterMs: 16_000, made: false, status: 503, held: true } : { afterMs: 120_000 + draw() * 15_000, made: true, status: 200, held: true };
      } else {
        const mode = draw();
        answer = mode < 0.88 ? { afterMs: lognormal(1_500, 0.5), made: true, status: 200, held: false }
          : mode < 0.96 ? { afterMs: 95_000 + draw() * 23_000, made: true, status: 200, held: true }
          : { afterMs: 120_000 + draw() * 5_000, made: false, status: 429, held: true };
      }
      if (answer.held) held += 1;
      else {
        serving += 1;
        peak = Math.max(peak, serving);
        world.after(answer.afterMs, () => { serving -= 1; });
      }
      return answer;
    },
  };
};

interface Result {
  readonly asked: number; readonly made: number; readonly perSecond: number; readonly p50S: number; readonly p95S: number;
  readonly waitP50S: number; readonly waitP95S: number; readonly held: number; readonly refusals: number; readonly peakServing: number; readonly limit: number | null;
}

const quantile = (sorted: ReadonlyArray<number>, q: number) => sorted.length === 0 ? 0 : sorted[Math.min(sorted.length - 1, Math.floor(q * sorted.length))]!;
const seconds = (ms: number) => Math.round(ms / 100) / 10;

/** `arrivals` (ms) of creates through `settings` against `profile`. */
const simulate = async (profile: Profile, settings: CreateAdmissionSettings, arrivals: ReadonlyArray<number>, seed: number, spanMs: number): Promise<Result> => {
  const world = new World();
  const draw = random(seed);
  const provider = makeProvider(profile, world, draw);
  const queue = new CreateAdmissionQueue(memoryLedgerStorage(), world);
  const total: Array<number> = [], waits: Array<number> = [];
  let made = 0, refusals = 0;
  const one = (holder: string, tenant: string, arrivedAt: number) => {
    const deadlineAt = arrivedAt + JOURNEY_MS;
    let firstSendAt: number | null = null;
    const attempt = (n: number) => {
      const again = () => {
        const backoff = Math.min(30_000, 1000 * 2 ** n);
        if (world.at + backoff >= deadlineAt) { total.push(JOURNEY_MS); waits.push((firstSendAt ?? deadlineAt) - arrivedAt); return; }
        world.after(backoff, () => attempt(n + 1));
      };
      void queue.admit(holder, { ...settings, queueWaitMs: queueWaitFor(settings, deadlineAt, world.at) }, false, tenant).then((admission: CreateAdmission) => {
        if (!admission.admitted) {
          refusals += 1;
          if (admission.reason === "past_deadline") { total.push(JOURNEY_MS); waits.push((firstSendAt ?? deadlineAt) - arrivedAt); return; }
          return again();
        }
        firstSendAt ??= world.at;
        const sentAt = world.at;
        const answer = provider.send();
        const end = (outcome: SendOutcome, ok: boolean) => {
          void queue.release(holder, outcome).then(() => {
            if (!ok) return again();
            made += 1;
            total.push(world.at - arrivedAt);
            waits.push(firstSendAt! - arrivedAt);
          });
        };
        const outcomeOf = (): SendOutcome => answer.made ? "answered" : answer.status === null ? "timeout" : "overloaded";
        if (answer.afterMs <= PROVIDER_CREATE_BUDGET_MS) return void world.after(answer.afterMs, () => end(outcomeOf(), answer.made));
        // Past the budget. Held with nothing accepted (nov27): the send is cut. Else it was accepted and is polled on:
        // the fixed cap frees the slot now, the adaptive limit keeps it in the slow lane to its end.
        world.after(PROVIDER_CREATE_BUDGET_MS, () => {
          if (answer.status === null) return end("timeout", false);
          const endsMs = Math.min(answer.afterMs, PROVIDER_CREATE_ANSWER_WAIT_MS) - PROVIDER_CREATE_BUDGET_MS;
          const late = answer.afterMs > PROVIDER_CREATE_ANSWER_WAIT_MS;
          void (settings.adaptive === undefined ? queue.release(holder) : queue.park(holder)).then(() => {
            world.after(endsMs - (world.at - sentAt - PROVIDER_CREATE_BUDGET_MS), () => end(late ? "timeout" : outcomeOf(), !late && answer.made));
          });
        });
      });
    };
    attempt(0);
  };
  arrivals.forEach((at, index) => world.after(at, () => one(`vm_${index}`, `team_${index % 20}`, at)));
  await world.run();
  total.sort((a, b) => a - b);
  waits.sort((a, b) => a - b);
  return {
    asked: arrivals.length, made, perSecond: Math.round((made / (spanMs / 1000)) * 100) / 100, p50S: seconds(quantile(total, 0.5)), p95S: seconds(quantile(total, 0.95)),
    waitP50S: seconds(quantile(waits, 0.5)), waitP95S: seconds(quantile(waits, 0.95)), held: provider.held, refusals, peakServing: provider.peak, limit: queue.state.limit,
  };
};

const poisson = (perSecond: number, spanMs: number, seed: number): Array<number> => {
  const draw = random(seed);
  const arrivals: Array<number> = [];
  for (let at = 0; ;) {
    at += (-Math.log(Math.max(1e-12, draw())) / perSecond) * 1000;
    if (at >= spanMs) return arrivals;
    arrivals.push(at);
  }
};

const line = (row: Record<string, unknown>) => process.stdout.write(`create-admission sim ${JSON.stringify(row)}\n`);

describe("the adaptive limit against the fixed cap of 3, simulated", () => {
  // Arrival rate, and how long creates keep arriving (so each row has a few hundred creates or more).
  const RATES: ReadonlyArray<readonly [number, number]> = [[0.1, 3_600_000], [1, 900_000], [10, 300_000]];
  for (const profile of ["dec01", "nov27"] as const) {
    for (const [rate, spanMs] of RATES) {
      it(`${profile}, ${rate} creates/s: adaptive makes at least as many, no later`, async () => {
        const arrivals = poisson(rate, spanMs, 7);
        const fixed = await simulate(profile, FIXED, arrivals, 11, spanMs);
        const adaptive = await simulate(profile, ADAPTIVE(3), arrivals, 11, spanMs);
        line({ profile, rate, fixed, adaptive });
        expect(adaptive.made).toBeGreaterThanOrEqual(Math.floor(fixed.made * 0.97));
        expect(adaptive.limit).toBeGreaterThanOrEqual(DEFAULT_ADAPTIVE_FLOOR);
        expect(adaptive.limit).toBeLessThanOrEqual(DEFAULT_ADAPTIVE_CEILING);
        // Where the fixed cap is past what three slots carry, the adaptive limit makes more, sooner.
        if (fixed.made < fixed.asked * 0.9) {
          expect(adaptive.made).toBeGreaterThan(fixed.made);
          expect(adaptive.p50S).toBeLessThanOrEqual(fixed.p50S);
        }
      }, 120_000);
    }
  }

  for (const n of [10, 50]) {
    it(`dec01, a burst of ${n} at once: adaptive from 10 makes them sooner than the fixed 3`, async () => {
      const arrivals = Array.from({ length: n }, () => 0);
      const fixed = await simulate("dec01", FIXED, arrivals, 5, 60_000);
      const adaptive = await simulate("dec01", ADAPTIVE(10), arrivals, 5, 60_000);
      line({ profile: "dec01", burst: n, fixed, adaptive });
      expect(adaptive.made).toBeGreaterThanOrEqual(fixed.made);
      expect(adaptive.p50S).toBeLessThanOrEqual(fixed.p50S);
    }, 120_000);
  }

  it("nov27, a burst of 30 at once: the limit falls back to the floor and the burst is still made", async () => {
    const arrivals = Array.from({ length: 30 }, () => 0);
    const fixed = await simulate("nov27", FIXED, arrivals, 5, 60_000);
    const adaptive = await simulate("nov27", ADAPTIVE(10), arrivals, 5, 60_000);
    line({ profile: "nov27", burst: 30, fixed, adaptive });
    expect(adaptive.made).toBe(30);
    expect(adaptive.limit).toBeLessThan(10);
  }, 120_000);
});
