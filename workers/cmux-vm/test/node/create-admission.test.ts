/**
 * The provider create queue (src/limits/create-admission.ts) under a burst.
 *
 * The provider model is staging's, 2026-11-27: a create that arrives with at most M = 3 others in flight is answered
 * after `HOLD_MS`; one that arrives past that hangs until our 120 s create timeout, with nothing made. The client model
 * is cmux-platform's: a 503 or a timeout is retried with the same key after min(30 s, 1 s * 2^attempt), for as long as
 * its 5 minute retry window allows. Every create in a burst calls `admit` before any slot is released (the handbook's
 * `burst-admitted-one-per-round.md` ask), and the test reads the time until the last one is admitted.
 */
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  CREATE_SLOT_LEASE_MS,
  CreateAdmissionQueue,
  DEFAULT_ADAPTIVE_CEILING,
  DEFAULT_ADAPTIVE_FLOOR,
  SLOW_LANE_LEASE_MS,
  hedgeHolder,
  spareShare,
  DEFAULT_CREATE_CONCURRENCY,
  DEFAULT_CREATE_QUEUE_WAIT_MS,
  INITIAL_HOLD_MS,
  PROVIDER_CREATE_BUDGET_MS,
  parseCreateAdmission,
  CREATE_CALL_MS,
  CREATE_DEADLINE_MARGIN_MS,
  CREATE_QUEUE_WAIT_CEILING_MS,
  localCreateAdmission,
  queueWaitFor,
  type CreateAdmission,
  type CreateAdmissionSettings,
} from "../../src/limits/create-admission.ts";
import { memoryLedgerStorage } from "../../src/limits/ledger.ts";
import { upstreamConfigOf } from "../../src/upstream/live.ts";
import { sendOutcomeOf } from "../../src/upstream/live-create.ts";
import { Redacted } from "effect";

const PROVIDER_TIMEOUT_MS = 120_000;
const HOLD_MS = 14_000;
const HANGS_PAST = 3;
const RETRY_WINDOW_MS = 5 * 60_000;
const SETTINGS: CreateAdmissionSettings = { cap: DEFAULT_CREATE_CONCURRENCY, queueWaitMs: DEFAULT_CREATE_QUEUE_WAIT_MS, leaseMs: CREATE_SLOT_LEASE_MS };

beforeEach(() => { vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout", "Date"] }); vi.setSystemTime(0); });
afterEach(() => { vi.useRealTimers(); });

const sleep = (ms: number) => new Promise<void>((resolve) => setTimeout(resolve, ms));

/** The staging provider: answers in HOLD_MS with at most HANGS_PAST in flight at arrival, else hangs to the timeout. */
const makeProvider = () => {
  let inFlight = 0, peak = 0, hung = 0;
  return {
    get peak() { return peak; },
    get hung() { return hung; },
    create: async (): Promise<boolean> => {
      inFlight++;
      peak = Math.max(peak, inFlight);
      const hangs = inFlight > HANGS_PAST;
      if (hangs) hung++;
      await sleep(hangs ? PROVIDER_TIMEOUT_MS : HOLD_MS);
      inFlight--;
      return !hangs;
    },
  };
};

interface Burst {
  readonly made: number;
  readonly hung: number;
  readonly peakInFlight: number;
  /** When the last create was admitted to send (its final, successful attempt). */
  readonly lastAdmittedMs: number;
  /** When the last create's VM was made. */
  readonly lastMadeMs: number;
  /** The longest any one attempt took to answer the client, sent or refused. */
  readonly longestAttemptMs: number;
  /** The longest a refusal took to come back. */
  readonly longestRefusalMs: number;
  readonly refusals: number;
}

/** N creates at t = 0 through the platform's retry loop, queued (`settings`) or not (null). */
const burst = async (n: number, settings: CreateAdmissionSettings | null): Promise<Burst> => {
  vi.setSystemTime(0);
  const queue = new CreateAdmissionQueue(memoryLedgerStorage());
  const provider = makeProvider();
  let lastAdmittedMs = 0, lastMadeMs = 0, longestAttemptMs = 0, longestRefusalMs = 0, refusals = 0, made = 0;
  const one = async (holder: string) => {
    for (let attempt = 0; Date.now() < RETRY_WINDOW_MS; attempt++) {
      const started = Date.now();
      const admission: CreateAdmission | null = settings === null ? null : await queue.admit(holder, settings);
      if (admission !== null && !admission.admitted) {
        refusals++;
        longestRefusalMs = Math.max(longestRefusalMs, Date.now() - started);
        longestAttemptMs = Math.max(longestAttemptMs, Date.now() - started);
      } else {
        const admittedAt = Date.now();
        const ok = await provider.create();
        if (settings !== null) await queue.release(holder);
        longestAttemptMs = Math.max(longestAttemptMs, Date.now() - started);
        if (ok) {
          made++;
          lastAdmittedMs = Math.max(lastAdmittedMs, admittedAt);
          lastMadeMs = Math.max(lastMadeMs, Date.now());
          return;
        }
      }
      await sleep(Math.min(30_000, 1000 * 2 ** attempt));
    }
  };
  const all = Promise.all(Array.from({ length: n }, (_, index) => one(`vm_${index}`)));
  await vi.advanceTimersByTimeAsync(RETRY_WINDOW_MS + PROVIDER_TIMEOUT_MS + 60_000);
  await all;
  return { made, hung: provider.hung, peakInFlight: provider.peak, lastAdmittedMs, lastMadeMs, longestAttemptMs, longestRefusalMs, refusals };
};

describe("a burst of creates against a provider that hangs past 3 in flight", () => {
  for (const n of [30, 50]) {
    it(`queued: all ${n} are made, none hangs, every refusal is quick`, async () => {
      const queued = await burst(n, SETTINGS);
      const unqueued = await burst(n, null);
      // The numbers the PR quotes: one model, both arms.
      process.stdout.write(`create-admission burst ${JSON.stringify({ n, queued, unqueued })}\n`);
      expect(queued.made).toBe(n);
      expect(queued.hung).toBe(0);
      expect(queued.peakInFlight).toBeLessThanOrEqual(HANGS_PAST);
      // A refusal is at once or at the end of the bounded wait, never a provider timeout.
      expect(queued.longestRefusalMs).toBeLessThanOrEqual(DEFAULT_CREATE_QUEUE_WAIT_MS);
      expect(queued.longestAttemptMs).toBeLessThan(PROVIDER_TIMEOUT_MS);
      // Without the queue the same burst sends past the provider's limit, and those creates hang to the timeout.
      expect(unqueued.hung).toBeGreaterThan(0);
      expect(unqueued.longestAttemptMs).toBe(PROVIDER_TIMEOUT_MS);
      expect(queued.lastMadeMs).toBeLessThan(unqueued.lastMadeMs);
    });
  }
});

describe("CreateAdmissionQueue", () => {
  const settle = () => vi.advanceTimersByTimeAsync(0);

  it("decides every create of a burst on its first call: cap admitted, the wait that fits queued, the rest refused at once", async () => {
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    const answers: Array<CreateAdmission | null> = Array.from({ length: 30 }, () => null);
    const calls = answers.map((_, index) => queue.admit(`vm_${index}`, SETTINGS).then((answer) => { answers[index] = answer; }));
    await settle();
    expect(answers.slice(0, 3).every((answer) => answer?.admitted === true && answer.waitedMs === 0)).toBe(true);
    // With 3 slots held a hold of 14 s each, the next 3 expect a slot within 14 s (under 25 s): they queue.
    expect(answers.slice(3, 6)).toEqual([null, null, null]);
    // The 7th would wait two holds (28 s), past the 25 s budget: refused now, nothing waited.
    expect(answers.slice(6).every((answer) => answer?.admitted === false && answer.reason === "queue_full" && answer.waitedMs === 0)).toBe(true);
    expect(queue.state).toMatchObject({ inFlight: 3, queued: 3 });
    // Releases hand slots over in arrival order.
    await vi.advanceTimersByTimeAsync(5_000);
    await queue.release("vm_1");
    await settle();
    expect(answers[3]).toMatchObject({ admitted: true, waitedMs: 5_000 });
    expect(answers[4]).toBeNull();
    await queue.release("vm_0");
    await queue.release("vm_2");
    await settle();
    expect(answers[4]).toMatchObject({ admitted: true });
    expect(answers[5]).toMatchObject({ admitted: true });
    await Promise.all(calls);
  });

  it("answers a queued create whose slot does not come within the budget with wait_expired, at the budget", async () => {
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    for (const holder of ["a", "b", "c"]) expect(await queue.admit(holder, SETTINGS)).toMatchObject({ admitted: true });
    const waiting = queue.admit("d", SETTINGS);
    await vi.advanceTimersByTimeAsync(DEFAULT_CREATE_QUEUE_WAIT_MS);
    expect(await waiting).toMatchObject({ admitted: false, reason: "wait_expired", waitedMs: DEFAULT_CREATE_QUEUE_WAIT_MS });
    expect(queue.state.queued).toBe(0);
    // Its slot was never taken: a release later admits nobody stale.
    await queue.release("a");
    expect(queue.state.inFlight).toBe(2);
  });

  it("frees the slot of a create whose Worker never released it once its lease ends, and admits the next waiter", async () => {
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    const lease: CreateAdmissionSettings = { ...SETTINGS, cap: 1, queueWaitMs: 20_000, leaseMs: 10_000 };
    expect(await queue.admit("dead", lease)).toMatchObject({ admitted: true });
    const waiting = queue.admit("next", lease);
    await vi.advanceTimersByTimeAsync(10_000);
    expect(await waiting).toMatchObject({ admitted: true, waitedMs: 10_000 });
  });

  it("keeps a slot whose create is still polled as a background request (cmux#61044, up to its whole budget): no fourth create in", async () => {
    expect(CREATE_SLOT_LEASE_MS).toBeGreaterThan(PROVIDER_CREATE_BUDGET_MS);
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    for (const holder of ["a", "b", "c"]) expect(await queue.admit(holder, SETTINGS)).toMatchObject({ admitted: true });
    // Every slot is still inside its provider call for the whole of the next create's wait; the old 130 s lease had
    // freed all three long before.
    await vi.advanceTimersByTimeAsync(PROVIDER_CREATE_BUDGET_MS - DEFAULT_CREATE_QUEUE_WAIT_MS - 1_000);
    const waiting = queue.admit("d", SETTINGS);
    await settle();
    expect(queue.state.inFlight).toBe(3);
    await vi.advanceTimersByTimeAsync(DEFAULT_CREATE_QUEUE_WAIT_MS);
    expect(await waiting).toMatchObject({ admitted: false });
  });

  it("keeps the slots it handed out across a restart of its object", async () => {
    const storage = memoryLedgerStorage();
    const first = new CreateAdmissionQueue(storage);
    for (const holder of ["a", "b", "c"]) await first.admit(holder, SETTINGS);
    await settle();
    const restarted = new CreateAdmissionQueue(storage);
    expect(await restarted.admit("d", { ...SETTINGS, queueWaitMs: 0 })).toMatchObject({ admitted: false, reason: "queue_full", inFlight: 3 });
    await restarted.release("a");
    expect(await restarted.admit("d", SETTINGS)).toMatchObject({ admitted: true, inFlight: 3 });
  });

  it("lets a create that already holds a slot (a retry after a lost answer) keep it instead of queueing behind itself", async () => {
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    const one: CreateAdmissionSettings = { ...SETTINGS, cap: 1 };
    expect(await queue.admit("a", one)).toMatchObject({ admitted: true });
    expect(await queue.admit("a", one)).toMatchObject({ admitted: true, inFlight: 1, queued: 0 });
  });

  it("learns the hold from releases: fast creates let more wait inside the budget", async () => {
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    for (let round = 0; round < 20; round++) {
      await queue.admit("x", SETTINGS);
      await vi.advanceTimersByTimeAsync(2_000);
      await queue.release("x");
    }
    expect(queue.state.meanHoldMs).toBeLessThan(INITIAL_HOLD_MS / 4);
    for (const holder of ["a", "b", "c"]) await queue.admit(holder, SETTINGS);
    const answers: Array<CreateAdmission | null> = Array.from({ length: 12 }, () => null);
    answers.forEach((_, index) => { void queue.admit(`w${index}`, SETTINGS).then((answer) => { answers[index] = answer; }); });
    await settle();
    expect(queue.state.queued).toBeGreaterThan(3);
  });
});

describe("background creates (spares) behind people's creates", () => {
  const settle = () => vi.advanceTimersByTimeAsync(0);

  it("leaves one slot of the cap for a person: background creates hold at most cap - 1", async () => {
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    expect(await queue.admit("spare_0", SETTINGS, true)).toMatchObject({ admitted: true });
    expect(await queue.admit("spare_1", SETTINGS, true)).toMatchObject({ admitted: true });
    let third: CreateAdmission | null = null;
    void queue.admit("spare_2", SETTINGS, true).then((answer) => { third = answer; });
    await settle();
    expect(third).toBeNull();
    expect(queue.state).toMatchObject({ inFlight: 2, queued: 1 });
    // The person's create takes the slot the spares left, at once, past the waiting spare.
    expect(await queue.admit("person", SETTINGS)).toMatchObject({ admitted: true, waitedMs: 0, inFlight: 3 });
    // A background slot coming back goes to the waiting spare.
    await queue.release("spare_0");
    await settle();
    expect(third).toMatchObject({ admitted: true });
  });

  it("serves a person's create queued after background creates first", async () => {
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    for (const holder of ["a", "b", "c"]) await queue.admit(holder, SETTINGS);
    const order: Array<string> = [];
    const spare = queue.admit("spare", SETTINGS, true).then((answer) => { if (answer.admitted) order.push("spare"); });
    await settle();
    const person = queue.admit("person", SETTINGS).then((answer) => { if (answer.admitted) order.push("person"); });
    await settle();
    await queue.release("a");
    await settle();
    expect(order).toEqual(["person"]);
    await queue.release("b");
    await settle();
    expect(order).toEqual(["person", "spare"]);
    await Promise.all([spare, person]);
  });

  it("serves a person's start of an existing machine ahead of the people's creates queued before it, starts in arrival order", async () => {
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    for (const holder of ["a", "b", "c"]) await queue.admit(holder, SETTINGS);
    const order: Array<string> = [];
    const wait = (holder: string, background: boolean, resume: boolean) =>
      queue.admit(holder, SETTINGS, background, undefined, resume).then((answer) => { if (answer.admitted) order.push(holder); });
    const waiting = [wait("spare", true, false), wait("background_start", true, true), wait("create_1", false, false), wait("create_2", false, false), wait("start_1", false, true), wait("start_2", false, true)];
    await settle();
    for (const holder of ["a", "b", "c", "start_1", "start_2", "create_1"]) { await queue.release(holder); await settle(); }
    // A background start stays behind every person's create, as a spare does.
    expect(order).toEqual(["start_1", "start_2", "create_1", "create_2", "spare", "background_start"]);
    await Promise.all(waiting);
  });

  it("production 07:45Z: with PROVIDER_START_SLOTS a person's start does not wait behind 3 creates, nor hold a create slot", async () => {
    const lane: CreateAdmissionSettings = { ...SETTINGS, startSlots: 1 };
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    for (const holder of ["a", "b", "c"]) await queue.admit(holder, lane);
    // Off (today): the start waits for a create's slot.
    let shared: CreateAdmission | null = null;
    void queue.admit("start_off", SETTINGS, false, undefined, true).then((answer) => { shared = answer; });
    await settle();
    expect(shared).toBeNull();
    // On: the start takes its own slot at once.
    expect(await queue.admit("start_1", lane, false, undefined, true)).toMatchObject({ admitted: true, waitedMs: 0 });
    // Its lane holds startSlots: the next start waits for it, not for a create.
    let second: CreateAdmission | null = null;
    void queue.admit("start_2", lane, false, undefined, true).then((answer) => { second = answer; });
    await settle();
    expect(second).toBeNull();
    await queue.release("start_1");
    await settle();
    expect(second).toMatchObject({ admitted: true });
    // A create slot coming back goes to a create, the start lane's slot never counts against the cap.
    await queue.release("start_2");
    await queue.release("a");
    await settle();
    expect(shared).toMatchObject({ admitted: true });
    let create: CreateAdmission | null = null;
    void queue.admit("create", lane).then((answer) => { create = answer; });
    expect(await queue.admit("start_3", lane, false, undefined, true)).toMatchObject({ admitted: true });
    await queue.release("start_off");
    await settle();
    expect(create).toMatchObject({ admitted: true });
  });

  it("RFD 0250 (cmux-platform#2855): under a full queue of creates, an interactive start takes the reserved slot at once", async () => {
    const lane: CreateAdmissionSettings = { ...SETTINGS, startSlots: 1 };
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    for (const holder of ["a", "b", "c"]) await queue.admit(holder, lane);
    const queued: Array<CreateAdmission | null> = [];
    for (let n = 0; n < 10; n++) {
      queued.push(null);
      void queue.admit(`create_${n}`, lane).then((answer) => { queued[n] = answer; });
    }
    await settle();
    expect(queued.some((answer) => answer?.admitted === true)).toBe(false);
    expect(await queue.admit("person_start", lane, false, undefined, true)).toMatchObject({ admitted: true, waitedMs: 0 });
    // The start's slot is its own: no queued create (waiting or refused by the queue's bound) got a create slot.
    await settle();
    expect(queued.some((answer) => answer?.admitted === true)).toBe(false);
    await queue.release("person_start");
    await settle();
    expect(queued.some((answer) => answer?.admitted === true)).toBe(false);
    await queue.release("a");
    await settle();
    expect(queued.filter((answer) => answer?.admitted === true)).toHaveLength(1);
  });

  it("parses PROVIDER_START_SLOTS: unset, 0 or a typo is off", () => {
    expect(parseCreateAdmission(undefined, undefined)?.startSlots).toBeUndefined();
    expect(parseCreateAdmission(undefined, undefined, "0")?.startSlots).toBeUndefined();
    expect(parseCreateAdmission(undefined, undefined, "two")?.startSlots).toBeUndefined();
    expect(parseCreateAdmission(undefined, undefined, "2")?.startSlots).toBe(2);
  });

  it("estimates a start's wait from the starts ahead only, so a queue of creates never gets a restore refused", async () => {
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    for (const holder of ["a", "b", "c"]) await queue.admit(holder, SETTINGS);
    let refused: CreateAdmission | null = null;
    for (let index = 0; index < 100 && refused === null; index++) {
      const answer = await Promise.race([queue.admit(`create_${index}`, SETTINGS), settle().then(() => null)]);
      if (answer !== null && !answer.admitted) refused = answer;
    }
    expect(refused).toMatchObject({ admitted: false, reason: "queue_full" });
    let start: CreateAdmission | null = null;
    void queue.admit("start", SETTINGS, false, undefined, true).then((answer) => { start = answer; });
    await settle();
    expect(start).toBeNull();
    await queue.release("a");
    await settle();
    expect(start).toMatchObject({ admitted: true });
  });

  it("staging 07:07Z: creates held 45 s each, so the estimate refused a restore at once; it now waits for the next slot", async () => {
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    // Creates the provider holds for their whole 45 s budget: the learned hold climbs past the 25 s wait.
    for (let round = 0; round < 8; round++) {
      await queue.admit(`held_${round}`, SETTINGS);
      await vi.advanceTimersByTimeAsync(PROVIDER_CREATE_BUDGET_MS);
      await queue.release(`held_${round}`);
    }
    expect(queue.state.meanHoldMs).toBeGreaterThan(DEFAULT_CREATE_QUEUE_WAIT_MS);
    for (const holder of ["a", "b", "c"]) await queue.admit(holder, SETTINGS);
    // A create is still refused at once on that estimate.
    expect(await queue.admit("create", SETTINGS)).toMatchObject({ admitted: false, reason: "queue_full", waitedMs: 0 });
    let start: CreateAdmission | null = null;
    void queue.admit("start", SETTINGS, false, undefined, true).then((answer) => { start = answer; });
    await settle();
    expect(start).toBeNull();
    await vi.advanceTimersByTimeAsync(8_000);
    await queue.release("a");
    await settle();
    expect(start).toMatchObject({ admitted: true, waitedMs: 8_000 });
    // No slot within its budget: it gives up as wait_expired, not later.
    let late: CreateAdmission | null = null;
    void queue.admit("late_start", SETTINGS, false, undefined, true).then((answer) => { late = answer; });
    await vi.advanceTimersByTimeAsync(DEFAULT_CREATE_QUEUE_WAIT_MS);
    expect(late).toMatchObject({ admitted: false, reason: "wait_expired" });
  });

  it("estimates a person's wait from the people ahead only, so spares queued ahead never get it refused", async () => {
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    for (const holder of ["a", "b", "c"]) await queue.admit(holder, SETTINGS);
    for (let index = 0; index < 3; index++) void queue.admit(`spare_${index}`, SETTINGS, true);
    await settle();
    // Three more spares would wait two holds (past the budget): refused at once.
    expect(await queue.admit("spare_late", SETTINGS, true)).toMatchObject({ admitted: false, reason: "queue_full" });
    let person: CreateAdmission | null = null;
    void queue.admit("person", SETTINGS).then((answer) => { person = answer; });
    await settle();
    expect(person).toBeNull();
    expect(queue.state.queued).toBe(4);
  });

  /**
   * Staging's mix, 2026-11-27 14:00-15:00Z, in the provider and client models above: spare fills (the platform's
   * refills, retried like any create) keep the queue full, and people's creates arrive among them. Both arms run
   * the same arrivals; the only difference is whether the spares say `background`.
   */
  const mixed = async (prioritized: boolean) => {
    vi.setSystemTime(0);
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    const provider = makeProvider();
    const people: Array<{ madeMs: number; refusals: number }> = [];
    const one = async (holder: string, background: boolean, arriveMs: number) => {
      await sleep(arriveMs);
      const started = Date.now();
      let refusals = 0;
      for (let attempt = 0; Date.now() < started + RETRY_WINDOW_MS; attempt++) {
        const admission = await queue.admit(holder, SETTINGS, prioritized && background);
        if (admission.admitted) {
          const ok = await provider.create();
          await queue.release(holder);
          if (ok) {
            if (!background) people.push({ madeMs: Date.now() - started, refusals });
            return;
          }
        } else refusals++;
        await sleep(Math.min(30_000, 1000 * 2 ** attempt));
      }
      if (!background) people.push({ madeMs: Infinity, refusals });
    };
    const runs = [
      ...Array.from({ length: 24 }, (_, index) => one(`spare_${index}`, true, index * 2_500)),
      ...Array.from({ length: 6 }, (_, index) => one(`person_${index}`, false, 5_000 + index * 9_000)),
    ];
    await vi.advanceTimersByTimeAsync(RETRY_WINDOW_MS * 2 + PROVIDER_TIMEOUT_MS);
    await Promise.all(runs);
    const made = people.map((p) => p.madeMs).sort((a, b) => a - b);
    return {
      people: people.length,
      peopleRefusals: people.reduce((sum, p) => sum + p.refusals, 0),
      personMedianMs: made[Math.floor(made.length / 2)] ?? Infinity,
      personWorstMs: made[made.length - 1] ?? Infinity,
      hung: provider.hung,
      peakInFlight: provider.peak,
    };
  };

  it("a person's create among spare fills: fewer refusals and made sooner when spares say background", async () => {
    const after = await mixed(true);
    const before = await mixed(false);
    process.stdout.write(`create-admission mixed ${JSON.stringify({ before, after })}\n`);
    expect(after.people).toBe(6);
    expect(after.hung).toBe(0);
    expect(after.peakInFlight).toBeLessThanOrEqual(HANGS_PAST);
    expect(after.peopleRefusals).toBeLessThan(before.peopleRefusals);
    expect(after.personWorstMs).toBeLessThan(before.personWorstMs);
  });
});

describe("parseCreateAdmission", () => {
  it("defaults to the measured cap and the derived wait, turns off only on none or 0, and ignores a value that does not parse", () => {
    expect(parseCreateAdmission(undefined, undefined)).toEqual(SETTINGS);
    expect(parseCreateAdmission("none", undefined)).toBeNull();
    expect(parseCreateAdmission("0", "1000")).toBeNull();
    expect(parseCreateAdmission("8", "5000")).toEqual({ ...SETTINGS, cap: 8, queueWaitMs: 5000 });
    expect(parseCreateAdmission("three", "-1")).toEqual(SETTINGS);
    expect(parseCreateAdmission("100000", "999999")).toEqual(SETTINGS);
  });
});

describe("a create that names its deadline (cmux-platform#2217)", () => {
  /** Three people's creates hold every slot for 50 s (past the 25 s wait, under the 55 s lease), the shape of staging 2026-11-28 01:13Z. */
  const fullQueue = async () => {
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    const client = localCreateAdmission(queue, SETTINGS);
    for (const holder of ["a", "b", "c"]) expect(await client.admit(holder)).toMatchObject({ admitted: true });
    setTimeout(() => { void queue.release("a"); }, 50_000);
    return client;
  };

  it("waits for a slot across the time left before its deadline, where 25 s refused it", async () => {
    const client = await fullQueue();
    const waiting = client.admit("d", false, undefined, Date.now() + 300_000);
    await vi.advanceTimersByTimeAsync(50_000);
    expect(await waiting).toMatchObject({ admitted: true, waitedMs: 50_000 });
  });

  it("with no deadline keeps the configured 25 s wait", async () => {
    const client = await fullQueue();
    const waiting = client.admit("d");
    await vi.advanceTimersByTimeAsync(DEFAULT_CREATE_QUEUE_WAIT_MS);
    expect(await waiting).toMatchObject({ admitted: false, reason: "wait_expired", waitedMs: DEFAULT_CREATE_QUEUE_WAIT_MS });
  });

  it("refuses at once when its deadline is past or too close to finish a create, even with a slot free", async () => {
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    const client = localCreateAdmission(queue, SETTINGS);
    expect(await client.admit("late", false, undefined, Date.now() - 1)).toMatchObject({ admitted: false, reason: "past_deadline", waitedMs: 0 });
    expect(await client.admit("close", false, undefined, Date.now() + CREATE_DEADLINE_MARGIN_MS - 1)).toMatchObject({ admitted: false, reason: "past_deadline" });
    expect(queue.state.inFlight).toBe(0);
  });

  it("staging 01:13Z, before and after: 3 slots held 54 s (under the 55 s lease) refused a person's first 2 tries; with its deadline the first try gets the slot", async () => {
    const tries = async (deadline: boolean) => {
      vi.setSystemTime(0);
      const queue = new CreateAdmissionQueue(memoryLedgerStorage());
      const client = localCreateAdmission(queue, SETTINGS);
      for (const holder of ["a", "b", "c"]) await client.admit(holder);
      setTimeout(() => { void queue.release("a"); }, 54_000);
      const outcome = (async () => {
        for (let attempt = 0; attempt < 4; attempt++) {
          const answer = await client.admit("person", false, undefined, deadline ? 300_000 : undefined);
          if (answer.admitted) return { admittedAtMs: Date.now(), refusals: attempt };
          await sleep(Math.min(30_000, 1000 * 2 ** attempt));
        }
        return { admittedAtMs: null, refusals: 4 };
      })();
      await vi.advanceTimersByTimeAsync(300_000);
      return outcome;
    };
    const before = await tries(false);
    const after = await tries(true);
    process.stdout.write(`create-admission deadline ${JSON.stringify({ before, after })}\n`);
    expect(before).toEqual({ admittedAtMs: 54_000, refusals: 2 });
    expect(after).toEqual({ admittedAtMs: 54_000, refusals: 0 });
  });

  it("production 2026-11-29 20:03Z: queue wait plus the 45 s send plus reads and attach fits the platform's 270 s call, whatever the machine's deadline", () => {
    // The machine's deadline is its 300 s journey, later than this try's 270 s call.
    const wait = queueWaitFor(SETTINGS, 300_000, 0);
    expect(wait + PROVIDER_CREATE_BUDGET_MS + 30_000).toBeLessThanOrEqual(CREATE_CALL_MS);
    expect(queueWaitFor(SETTINGS, 10_000_000, 0) + PROVIDER_CREATE_BUDGET_MS + 30_000).toBeLessThanOrEqual(CREATE_CALL_MS);
    expect(CREATE_DEADLINE_MARGIN_MS).toBeGreaterThanOrEqual(PROVIDER_CREATE_BUDGET_MS + 30_000);
  });

  it("a full queue refuses wait_expired inside the ceiling, before the platform's call is cut", async () => {
    // Holders that outlive the wait (a long lease), so only the wait ends the queue.
    const client = localCreateAdmission(new CreateAdmissionQueue(memoryLedgerStorage()), { ...SETTINGS, leaseMs: 10 * CREATE_CALL_MS });
    for (const holder of ["a", "b", "c"]) await client.admit(holder);
    const waiting = client.admit("p", false, undefined, Date.now() + 300_000);
    await vi.advanceTimersByTimeAsync(CREATE_QUEUE_WAIT_CEILING_MS);
    expect(await waiting).toMatchObject({ admitted: false, reason: "wait_expired" });
    expect(CREATE_QUEUE_WAIT_CEILING_MS).toBeLessThan(CREATE_CALL_MS - PROVIDER_CREATE_BUDGET_MS);
  });

  it("a create still queued when its caller gives up leaves the queue on release and never takes a slot", async () => {
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    const client = localCreateAdmission(queue, SETTINGS);
    for (const holder of ["a", "b", "c"]) await client.admit(holder);
    const waiting = client.admit("gone", false, undefined, Date.now() + 300_000);
    await vi.advanceTimersByTimeAsync(1_000);
    await queue.release("gone");
    expect(await waiting).toMatchObject({ admitted: false, reason: "wait_expired" });
    await queue.release("a");
    expect(queue.state.inFlight).toBe(2);
  });

  it("waits at most the ceiling, under the platform's 270 s call, and ignores a deadline that is not a number", () => {
    expect(queueWaitFor(SETTINGS, 10_000_000, 0)).toBe(CREATE_QUEUE_WAIT_CEILING_MS);
    expect(queueWaitFor(SETTINGS, 100_000, 0)).toBe(100_000 - CREATE_DEADLINE_MARGIN_MS);
    expect(queueWaitFor(SETTINGS, undefined, 0)).toBe(DEFAULT_CREATE_QUEUE_WAIT_MS);
    expect(queueWaitFor(SETTINGS, Number.NaN, 0)).toBe(DEFAULT_CREATE_QUEUE_WAIT_MS);
  });
});

describe("the Worker's upstream config", () => {
  it("hands the provider create queue to the client, with every other field (staging 2026-11-27: the layer dropped it)", () => {
    const createAdmission = { admit: async () => ({ admitted: true as const, waitedMs: 0, inFlight: 1, queued: 0 }), release: async () => {} };
    const fetch = async () => new Response(null);
    const config = upstreamConfigOf({ baseUrl: "https://provider.test/", apiKey: "k", environment: "staging", createAdmission, fetch, timeoutMs: 5, backgroundPollMs: 2, startPollMs: 3 });
    expect(config.createAdmission).toBe(createAdmission);
    expect(config.fetch).toBe(fetch);
    expect({ ...config, apiKey: Redacted.value(config.apiKey) }).toEqual({ baseUrl: "https://provider.test/", apiKey: "k", environment: "staging", createAdmission, fetch, timeoutMs: 5, backgroundPollMs: 2, startPollMs: 3 });
  });
});

describe("reserved provider operations under sustained fleet pressure", () => {
  it("admits independent interactive accounts throughout 240 fleet allocations", async () => {
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    const provider = makeProvider();
    let fleetDone = 0;
    let peopleDone = 0;
    const fleet = async (worker: number) => {
      for (let j = 0; j < 60; j++) {
        const holder = `fleet_${worker}_${j}`;
        for (;;) {
          const answer = await queue.admit(holder, SETTINGS, true, `fleet-team-${worker % 2}`);
          if (answer.admitted) {
            try { expect(await provider.create()).toBe(true); }
            finally { await queue.release(holder); }
            fleetDone++;
            break;
          }
          await sleep(1000);
        }
      }
    };
    const interactive = async (index: number) => {
      await sleep(1000 + index * (HOLD_MS + 1000));
      const holder = `interactive_${index}`;
      const start = Date.now();
      const answer = await queue.admit(holder, SETTINGS, false, `account_${index}`);
      expect(answer).toMatchObject({ admitted: true, waitedMs: 0 });
      if (!answer.admitted) return;
      try { expect(await provider.create()).toBe(true); }
      finally { await queue.release(holder); }
      expect(Date.now() - start).toBe(HOLD_MS);
      expect(fleetDone).toBeLessThan(240);
      peopleDone++;
    };
    const all = Promise.all([
      ...Array.from({ length: 4 }, (_, i) => fleet(i)),
      ...Array.from({ length: 40 }, (_, i) => interactive(i)),
    ]);
    await vi.advanceTimersByTimeAsync(2_500_000);
    await all;
    expect(peopleDone).toBe(40);
    expect(fleetDone).toBe(240);
    expect(provider.peak).toBe(3);
    expect(provider.hung).toBe(0);
  });

  it("skips a queued request of a saturated tenant for a different account", async () => {
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    await queue.admit("bulk-a", SETTINGS, false, "bulk");
    await queue.admit("bulk-b", SETTINGS, false, "bulk");
    await queue.admit("bulk-c", SETTINGS, false, "bulk"); // nobody else waits: the third slot is not left idle
    const waiting = queue.admit("bulk-d", SETTINGS, false, "bulk");
    const chat = queue.admit("chat", SETTINGS, false, "new-account");
    await vi.advanceTimersByTimeAsync(0);
    expect(queue.state).toMatchObject({ inFlight: 3, queued: 2 });
    await queue.release("bulk-a");
    // bulk-d is older, but bulk holds its share while another account waits: the freed slot goes to chat.
    expect(await chat).toMatchObject({ admitted: true });
    await queue.release("bulk-b");
    expect(await waiting).toMatchObject({ admitted: true });
  });

  it("gives a freed slot to the team holding the fewest, not the team with the longest queue (production 2026-12-01)", async () => {
    // Leo, 2026-12-01: "normal cloud working is the gate to launch". A person's one create waited out its whole
    // deadline (createPastDeadline after 241-261 s) while other teams' creates kept the queue full.
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    await queue.admit("a1", SETTINGS, false, "team-a");
    await queue.admit("a2", SETTINGS, false, "team-a");
    await queue.admit("b0", SETTINGS, false, "team-b");
    const b = [1, 2].map((n) => queue.admit(`b${n}`, SETTINGS, false, "team-b"));
    const c = queue.admit("c1", SETTINGS, false, "team-c");
    await vi.advanceTimersByTimeAsync(0);
    expect(queue.position("b1")).toBe(1);
    expect(queue.position("c1")).toBe(3);
    await queue.release("b0");
    // team-b and team-c now hold none each: the older waiter (b1) goes first.
    expect(await b[0]).toMatchObject({ admitted: true });
    await queue.release("a1");
    // team-b holds one, team-c none: c1 goes before b2 though b2 is older.
    expect(await c).toMatchObject({ admitted: true });
    expect(queue.position("b2")).toBe(1);
    await queue.release("a2");
    expect(await b[1]).toMatchObject({ admitted: true });
  });

  it("does not leave a slot idle while one tenant's creates queue (staging 2026-11-29 09:12Z: inFlight 2, queued 11-15)", async () => {
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    for (const id of ["a", "b", "c"]) await queue.admit(id, SETTINGS, false, "bench");
    const waiting = [1, 2, 3].map((n) => queue.admit(`w${n}`, SETTINGS, false, "bench"));
    await vi.advanceTimersByTimeAsync(0);
    await queue.release("a");
    expect(queue.state).toMatchObject({ inFlight: 3, queued: 2 });
    await queue.release("b");
    await queue.release("c");
    expect(queue.state).toMatchObject({ inFlight: 3, queued: 0 });
    expect(await Promise.all(waiting)).toEqual(expect.arrayContaining([expect.objectContaining({ admitted: true })]));
  });

  it("preserves background classification and tenant through renewal and restart", async () => {
    const storage = memoryLedgerStorage();
    const queue = new CreateAdmissionQueue(storage);
    await queue.admit("spare-a", SETTINGS, true, "fleet");
    await queue.admit("spare-b", SETTINGS, true, "fleet");
    await queue.admit("spare-a", SETTINGS, false, "fleet");
    const restarted = new CreateAdmissionQueue(storage);
    const waiting = restarted.admit("spare-c", SETTINGS, true, "another-fleet");
    await vi.advanceTimersByTimeAsync(0);
    expect(restarted.state).toMatchObject({ inFlight: 2, queued: 1 });
    expect(await restarted.admit("chat", SETTINGS, false, "new-account")).toMatchObject({ admitted: true, waitedMs: 0 });
    await restarted.release("spare-a");
    expect(await waiting).toMatchObject({ admitted: true });
  });
});

describe("the adaptive limit (PROVIDER_CREATE_ADMISSION adaptive)", () => {
  const settle = () => vi.advanceTimersByTimeAsync(0);
  const SOFT_MS = 10_000;
  const adaptive = (cap: number, more: Partial<NonNullable<CreateAdmissionSettings["adaptive"]>> = {}, queueWaitMs = 60_000): CreateAdmissionSettings =>
    ({ cap, queueWaitMs, leaseMs: CREATE_SLOT_LEASE_MS, adaptive: { floor: 3, ceiling: 8, slowLane: 8, softMs: SOFT_MS, ...more } });
  const watch = (call: Promise<CreateAdmission>) => { const seen: { answer: CreateAdmission | null } = { answer: null }; void call.then((answer) => { seen.answer = answer; }); return seen; };

  it("is off unless asked for, and reads its floor, ceiling and slow lane", () => {
    expect(parseCreateAdmission("10", undefined)?.adaptive).toBeUndefined();
    expect(parseCreateAdmission("10", undefined, undefined, "fixed")?.adaptive).toBeUndefined();
    expect(parseCreateAdmission("10", undefined, undefined, "adaptive")).toMatchObject({ cap: 10, adaptive: { floor: DEFAULT_ADAPTIVE_FLOOR, ceiling: DEFAULT_ADAPTIVE_CEILING, slowLane: DEFAULT_ADAPTIVE_CEILING * 2 } });
    expect(parseCreateAdmission("10", undefined, undefined, " Adaptive ", "2", "40", "5")?.adaptive).toEqual({ floor: 2, ceiling: 40, slowLane: 5 });
    // A ceiling under the floor is the floor; "none" still turns the queue off.
    expect(parseCreateAdmission(undefined, undefined, undefined, "adaptive", "6", "4")?.adaptive).toMatchObject({ floor: 6, ceiling: 6 });
    expect(parseCreateAdmission("none", undefined, undefined, "adaptive")).toBeNull();
  });

  it("a create past its soft deadline stops holding its slot: the next create is admitted then, not at the 45 s budget", async () => {
    const A = adaptive(3);
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    for (const holder of ["a", "b", "c"]) expect(await queue.admit(holder, A)).toMatchObject({ admitted: true, limit: 3, softMs: SOFT_MS });
    const fourth = watch(queue.admit("d", A));
    await vi.advanceTimersByTimeAsync(SOFT_MS - 1);
    expect(fourth.answer).toBeNull();
    await vi.advanceTimersByTimeAsync(1);
    expect(fourth.answer).toMatchObject({ admitted: true, waitedMs: SOFT_MS });
    expect(queue.state).toMatchObject({ inFlight: 4, inSlowLane: 3 });
    // The fixed cap holds the same three for the whole budget.
    const fixedQueue = new CreateAdmissionQueue(memoryLedgerStorage());
    for (const holder of ["a", "b", "c"]) await fixedQueue.admit(holder, { ...SETTINGS, queueWaitMs: 60_000 });
    const held = watch(fixedQueue.admit("d", { ...SETTINGS, queueWaitMs: 60_000 }));
    await vi.advanceTimersByTimeAsync(PROVIDER_CREATE_BUDGET_MS);
    expect(held.answer).toBeNull();
  });

  it("the slow lane is bounded: slow creates past its size count against the limit again", async () => {
    const A = adaptive(3, { slowLane: 2 });
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    for (const holder of ["a", "b", "c"]) await queue.admit(holder, A);
    await vi.advanceTimersByTimeAsync(SOFT_MS);
    // Three slow, a lane of two: one still counts, so two more fit and the third waits.
    expect(await queue.admit("d", A)).toMatchObject({ admitted: true });
    expect(await queue.admit("e", A)).toMatchObject({ admitted: true });
    const waits = watch(queue.admit("f", A));
    await settle();
    expect(waits.answer).toBeNull();
    // A slow create that ends frees the room.
    await queue.release("a", "answered");
    await settle();
    expect(waits.answer).toMatchObject({ admitted: true });
  });

  it("a slow-lane record frees itself at the lane's lease when its Worker died", async () => {
    const A = adaptive(3, { slowLane: 0 });
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    for (const holder of ["a", "b", "c"]) await queue.admit(holder, A);
    const waits = watch(queue.admit("d", { ...A, queueWaitMs: SLOW_LANE_LEASE_MS + 60_000 }));
    await vi.advanceTimersByTimeAsync(SLOW_LANE_LEASE_MS - 1);
    expect(waits.answer).toBeNull();
    await vi.advanceTimersByTimeAsync(1);
    expect(waits.answer).toMatchObject({ admitted: true });
  });

  it("grows by one after `limit` fast answers while every slot was taken, and not while slots sat free", async () => {
    const A = adaptive(3);
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    // One at a time, never full: nothing grows.
    for (let i = 0; i < 12; i++) { await queue.admit(`idle_${i}`, A); await vi.advanceTimersByTimeAsync(1_000); await queue.release(`idle_${i}`, "answered"); }
    expect(queue.state.limit).toBe(3);
    for (const holder of ["a", "b", "c"]) await queue.admit(holder, A);
    for (const [done, next] of [["a", "d"], ["b", "e"], ["c", "f"]] as const) {
      await vi.advanceTimersByTimeAsync(1_000);
      await queue.release(done, "answered");
      expect(await queue.admit(next, A)).toMatchObject({ admitted: true });
    }
    expect(queue.state.limit).toBe(4);
    expect(await queue.admit("g", A)).toMatchObject({ admitted: true, limit: 4 });
  });

  it("never passes the ceiling", async () => {
    const A = adaptive(8);
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    for (let i = 0; i < 8; i++) await queue.admit(`h_${i}`, A);
    for (let i = 0; i < 40; i++) { await queue.release(`h_${i}`, "answered"); await queue.admit(`h_${i + 8}`, A); }
    expect(queue.state.limit).toBe(8);
  });

  it("a refusal for load before the soft deadline cuts the limit to three quarters, once per limit, and holds it under the cut", async () => {
    const A = adaptive(8);
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    for (let i = 0; i < 8; i++) await queue.admit(`h_${i}`, A);
    await vi.advanceTimersByTimeAsync(2_000);
    await queue.release("h_0", "overloaded");
    expect(queue.state.limit).toBe(6);
    // The rest of that burst was sent under the old limit: it does not cut again.
    await queue.release("h_1", "overloaded");
    expect(queue.state.limit).toBe(6);
    expect((await queue.snapshot()).adaptive).toMatchObject({ limit: 6, heldUnder: 7, floor: 3, ceiling: 8 });
    // A create sent after the cut that is refused cuts again, never under the floor.
    for (let i = 2; i < 8; i++) await queue.release(`h_${i}`, "failed");
    for (const round of [0, 1, 2, 3]) { await vi.advanceTimersByTimeAsync(10); await queue.admit(`late_${round}`, A); await vi.advanceTimersByTimeAsync(10); await queue.release(`late_${round}`, "overloaded"); }
    expect(queue.state.limit).toBe(3);
  });

  it("a burst of slow creates cuts the limit; the provider's usual one slow create in ten does not", async () => {
    const A = adaptive(8);
    const burst = new CreateAdmissionQueue(memoryLedgerStorage());
    for (let i = 0; i < 8; i++) await burst.admit(`h_${i}`, A);
    await vi.advanceTimersByTimeAsync(SOFT_MS);
    await burst.admit("next", A);
    // Six of the eight read as congestion; the other two were sent before the cut.
    expect(burst.state.limit).toBe(6);

    const usual = new CreateAdmissionQueue(memoryLedgerStorage());
    for (let i = 0; i < 40; i++) {
      await usual.admit(`u_${i}`, A);
      await vi.advanceTimersByTimeAsync(i % 10 === 0 ? SOFT_MS + 1 : 1_000);
      await usual.release(`u_${i}`, "answered");
    }
    expect(usual.state.limit).toBe(8);
  });

  it("a refusal that comes after the soft deadline was already read as slow: it does not cut by itself", async () => {
    const A = adaptive(8);
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    await queue.admit("a", A);
    await vi.advanceTimersByTimeAsync(120_000);
    await queue.release("a", "overloaded");
    expect(queue.state.limit).toBe(8);
  });

  it("park keeps an accepted create in the slow lane until its real end; the fixed cap has no park", async () => {
    const A = adaptive(3);
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    const client = localCreateAdmission(queue, A);
    expect(localCreateAdmission(queue, SETTINGS).park).toBeUndefined();
    await client.admit("a");
    await client.park!("a");
    expect(queue.state).toMatchObject({ inFlight: 1, inSlowLane: 1 });
    // The same key's retry meets its own record, not a second slot.
    expect(await client.admit("a")).toMatchObject({ admitted: true });
    expect(queue.state.inFlight).toBe(1);
    await client.release("a", "answered");
    expect(queue.state).toMatchObject({ inFlight: 0, inSlowLane: 0 });
  });

  it("a waiting spare gets its share of a people's burst, and people take every slot when no spare waits", async () => {
    const A = adaptive(5);
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    for (let i = 0; i < 5; i++) expect(await queue.admit(`p_${i}`, A, false, `team_${i}`)).toMatchObject({ admitted: true });
    const people = [5, 6, 7].map((i) => watch(queue.admit(`p_${i}`, A, false, `team_${i}`)));
    const spare = watch(queue.admit("spare", A, true, "pool", false, { spare: true }));
    await settle();
    await queue.release("p_0", "answered");
    await settle();
    // The one slot that freed is the spare's share (a fifth of 5), though three people were ahead of it.
    expect(spare.answer).toMatchObject({ admitted: true });
    expect(people.every((person) => person.answer === null)).toBe(true);
    await queue.release("p_1", "answered");
    await settle();
    expect(people[0]!.answer).toMatchObject({ admitted: true });
    expect(spareShare(3)).toBe(1);
    expect(spareShare(10)).toBe(2);
    expect(spareShare(24)).toBe(4);
  });

  it("our own tenants' background creates wait behind every other background create", async () => {
    const A = adaptive(3);
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    for (const holder of ["a", "b", "c"]) await queue.admit(holder, A, false, holder);
    const ours = watch(queue.admit("ours", A, true, "manaflow", false, { last: true }));
    const spare = watch(queue.admit("spare", A, true, "pool", false, { spare: true }));
    await settle();
    expect(queue.position("spare")).toBe(1);
    expect(queue.position("ours")).toBe(2);
    await queue.release("a", "answered");
    await settle();
    expect(spare.answer).toMatchObject({ admitted: true });
    expect(ours.answer).toBeNull();
  });

  it("fair between teams by recent admissions: a team that was just served many waits behind one that was not", async () => {
    const A = adaptive(3);
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    for (let i = 0; i < 6; i++) { await queue.admit(`big_old_${i}`, A, false, "big"); await queue.release(`big_old_${i}`); }
    for (const holder of ["x", "y", "z"]) await queue.admit(holder, A, false, holder);
    const big = [0, 1, 2, 3].map((i) => watch(queue.admit(`big_${i}`, A, false, "big")));
    const small = watch(queue.admit("small", A, false, "small"));
    await settle();
    // The big team holds no slot now, so slots held would send its oldest waiter first; its six recent admissions do not.
    await queue.release("x");
    await settle();
    expect(small.answer).toMatchObject({ admitted: true });
    expect(big.every((waiter) => waiter.answer === null)).toBe(true);
    // A heavier team is charged less for each admission.
    const weighted = new CreateAdmissionQueue(memoryLedgerStorage());
    for (let i = 0; i < 4; i++) { await weighted.admit(`heavy_old_${i}`, A, false, "heavy", false, { weight: 8 }); await weighted.release(`heavy_old_${i}`); }
    await weighted.admit("light_old", A, false, "light"); await weighted.release("light_old");
    for (const holder of ["x", "y", "z"]) await weighted.admit(holder, A, false, holder);
    const light = watch(weighted.admit("light", A, false, "light"));
    const heavy = watch(weighted.admit("heavy", A, false, "heavy", false, { weight: 8 }));
    await settle();
    await weighted.release("x");
    await settle();
    expect(heavy.answer).toMatchObject({ admitted: true });
    expect(light.answer).toBeNull();
  });

  it("a refusal says how many are ahead and the limit, with an estimate that ends at the soft deadline", async () => {
    const A = adaptive(3, {}, 1_000);
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    for (const holder of ["a", "b", "c"]) await queue.admit(holder, A);
    const refused = await queue.admit("d", A);
    expect(refused).toMatchObject({ admitted: false, reason: "queue_full", ahead: 0, limit: 3 });
    const waiting = adaptive(3);
    const first = watch(queue.admit("e", waiting));
    await settle();
    const behind = await queue.admit("f", { ...waiting, queueWaitMs: 1_000 });
    expect(behind).toMatchObject({ admitted: false, reason: "queue_full", ahead: 1 });
    expect(first.answer).toBeNull();
  });

  it("a hedge of a create in the slow lane goes to the front of the people's creates", async () => {
    const A = adaptive(3, { slowLane: 0 });
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    for (const holder of ["a", "b", "c"]) await queue.admit(holder, A, false, holder);
    await vi.advanceTimersByTimeAsync(SOFT_MS);
    const person = watch(queue.admit("p", A, false, "p"));
    const hedge = watch(queue.admit(hedgeHolder("a"), A, false, "a"));
    await settle();
    expect(queue.position(hedgeHolder("a"))).toBe(1);
    await queue.release("b", "answered");
    await settle();
    expect(hedge.answer).toMatchObject({ admitted: true });
    expect(person.answer).toBeNull();
  });

  it("the learned limit outlives the object: a new queue on the same storage starts from it", async () => {
    const A = adaptive(8);
    const storage = memoryLedgerStorage();
    const queue = new CreateAdmissionQueue(storage);
    await queue.admit("a", A);
    await queue.release("a", "overloaded");
    expect(queue.state.limit).toBe(6);
    const again = new CreateAdmissionQueue(storage);
    expect(await again.admit("b", A)).toMatchObject({ admitted: true, limit: 6 });
  });

  it("a start teaches the limit nothing", async () => {
    const A = adaptive(8);
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    await queue.admit("start:1", A, false, "t", true);
    await queue.release("start:1", "overloaded");
    expect(queue.state.limit).toBe(8);
  });

  it("names what a failed send says about load", () => {
    expect(sendOutcomeOf({ status: 429 })).toBe("overloaded");
    expect(sendOutcomeOf({ status: 503 })).toBe("overloaded");
    expect(sendOutcomeOf({ status: 500, kind: "capacity_overloaded" })).toBe("overloaded");
    expect(sendOutcomeOf({ status: null })).toBe("timeout");
    expect(sendOutcomeOf({ status: 400 })).toBe("failed");
  });
});
