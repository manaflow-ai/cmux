/**
 * The provider create queue end to end: the Worker's create path, the queue in a real TENANT_LIMITS Durable Object
 * (over RPC, as deployed), and a stub provider that answers only 3 creates in flight and hangs the rest.
 */
import { env } from "cloudflare:workers";
import { afterEach, expect, it, vi } from "vitest";
import { durableObjectCreateAdmission, type CreateAdmissionSettings } from "../../src/limits/create-admission.ts";
import { bearer } from "../support/endpoints.ts";
import { makeHarness } from "../support/harness.ts";

type Harness = Awaited<ReturnType<typeof makeHarness>>;
let current: Harness | undefined;
afterEach(async () => { await current?.dispose(); current = undefined; });

const N = 30;
const M = 3;
/** A team alone in the queue may hold all M slots: its cap-1 share (#64283) binds only while another tenant waits. */
const SHARE = M;
const QUEUE_WAIT_MS = 1_000;

/** One queue object per test: a fresh name, so tests never share slots. */
const admission = (settings: CreateAdmissionSettings) => {
  const name = `provider creates ${crypto.randomUUID()}`;
  return durableObjectCreateAdmission(() => env.TENANT_LIMITS.get(env.TENANT_LIMITS.idFromName(name)), settings);
};

/** A provider that answers once `open` is called, and hangs (never answers) any create past M in flight. */
const gatedProvider = (t: Harness) => {
  let inFlight = 0, peak = 0, hung = 0;
  let open: () => void = () => {};
  const opened = new Promise<void>((resolve) => { open = resolve; });
  t.upstream.hooks.beforeCreate = async () => {
    inFlight++;
    peak = Math.max(peak, inFlight);
    if (inFlight > M) { hung++; return new Promise<Response>(() => {}); }
    await opened;
    inFlight--;
    return null;
  };
  return { open: () => open(), get peak() { return peak; }, get hung() { return hung; } };
};

const lines = (event: string) => {
  const seen: Array<Record<string, unknown>> = [];
  const spy = vi.spyOn(console, "error").mockImplementation((line: unknown) => {
    if (typeof line !== "string" || !line.startsWith("{")) return;
    const parsed: unknown = JSON.parse(line);
    if (typeof parsed === "object" && parsed !== null && Reflect.get(parsed, "event") === event) seen.push(Object.fromEntries(Object.entries(parsed)));
  });
  return { seen, restore: () => spy.mockRestore() };
};

it(`answers a burst of ${N} creates from one team with at most its share of ${M} sent, and a quick named retryable 503 for the rest; the same keys then create`, async () => {
  const t = (current = await makeHarness({ createAdmission: admission({ cap: M, queueWaitMs: QUEUE_WAIT_MS, leaseMs: 130_000 }) }));
  const key = await t.addKey("team_alpha", ["vm:write"]);
  const provider = gatedProvider(t);
  const create = (index: number) => t.request("/v1/vms", { ...bearer(key), "idempotency-key": `burst-${index}` }, { method: "POST", body: { labels: { role: "burst" } } });
  const log = lines("vm_create");
  try {
    const answers = Array.from({ length: N }, (_, index) => create(index).then(async (response) => ({ index, status: response.status, body: await response.text() })));
    // Everything but the sent creates answers while those are still held by the provider (`open` comes after this), so
    // none waited for it. No wall clock here: a busy runner took 45 s for this file's usual 1.4 s, and 26 of the 27 had
    // answered at a 10 s bound. The queue's own timing runs on a hand-driven clock (test/node/create-admission.test.ts).
    const refused: Array<{ index: number; status: number; body: string }> = [];
    await new Promise<void>((resolve, reject) => {
      for (const answer of answers) void answer.then((done) => { if (refused.push(done) === N - SHARE) resolve(); }, reject);
    });
    expect(provider.peak).toBe(SHARE);
    expect(provider.hung).toBe(0);
    for (const answer of refused) {
      expect(answer.status).toBe(503);
      expect(JSON.parse(answer.body)).toMatchObject({ message: "The cmux VM service is temporarily unavailable (vm-provider.createQueueFull)" });
    }
    expect(t.upstream.callsTo("POST", /^\/v5\/vms$/)).toHaveLength(SHARE);
    provider.open();
    const sent = (await Promise.all(answers)).filter((answer) => answer.status !== 503);
    expect(sent.map((answer) => answer.status)).toEqual(Array.from({ length: SHARE }, () => 201));
    // Over its share a team's create is refused at once (queue_full) or after the bounded wait (wait_expired).
    const refusedLines = log.seen.filter((line) => line["admission"] !== undefined);
    expect(refusedLines.length).toBe(N - SHARE);
    expect(refusedLines.every((line) => typeof line["admitWaitMs"] === "number" && line["createMs"] === null && (line["admission"] === "queue_full" || line["admission"] === "wait_expired"))).toBe(true);
    // The refused keys retry, a few at a time as their slots free, and each makes one VM.
    for (let index = 0; index < N; index += SHARE) {
      const batch = await Promise.all(Array.from({ length: Math.min(SHARE, N - index) }, (_, offset) => create(index + offset)));
      expect(batch.map((response) => response.status).every((status) => status === 201 || status === 200)).toBe(true);
    }
    expect(t.upstream.vms.size).toBe(N);
    expect(t.upstream.callsTo("POST", /^\/v5\/vms$/)).toHaveLength(N);
    expect(provider.hung).toBe(0);
  } finally {
    log.restore();
  }
});

it("gives a freed slot to a start of an existing machine before a create queued ahead of it, over the queue object's RPC", async () => {
  // A wait long enough that neither waiter is refused at once behind three fresh slots (INITIAL_HOLD_MS each).
  const queue = admission({ cap: M, queueWaitMs: 30_000, leaseMs: 130_000 });
  for (const holder of ["a", "b", "c"]) expect(await queue.admit(holder)).toMatchObject({ admitted: true });
  const order: Array<string> = [];
  const create = queue.admit("create", false, undefined, undefined, "create").then((answer) => { order.push(answer.admitted ? "create" : `create refused ${answer.reason}`); });
  await new Promise((resolve) => setTimeout(resolve, 50));
  const start = queue.admit("start:vm", false, undefined, undefined, "start").then((answer) => { order.push(answer.admitted ? "start" : `start refused ${answer.reason}`); });
  await new Promise((resolve) => setTimeout(resolve, 50));
  expect(order).toEqual([]);
  await queue.release("a");
  await start;
  expect(order).toEqual(["start"]);
  await queue.release("b");
  await create;
  expect(order).toEqual(["start", "create"]);
});

it("queues a create behind a full queue and sends it when a slot frees within the wait", async () => {
  const t = (current = await makeHarness({ createAdmission: admission({ cap: 1, queueWaitMs: 20_000, leaseMs: 130_000 }) }));
  const key = await t.addKey("team_alpha", ["vm:write"]);
  const provider = gatedProvider(t);
  const create = (name: string) => t.request("/v1/vms", { ...bearer(key), "idempotency-key": name }, { method: "POST", body: { labels: { role: "burst" } } });
  const first = create("first");
  await vi.waitFor(() => { expect(t.upstream.callsTo("POST", /^\/v5\/vms$/)).toHaveLength(1); }, { timeout: 5_000, interval: 20 });
  const second = create("second");
  await new Promise((resolve) => setTimeout(resolve, 200));
  expect(t.upstream.callsTo("POST", /^\/v5\/vms$/)).toHaveLength(1);
  provider.open();
  expect((await first).status).toBe(201);
  expect((await second).status).toBe(201);
  expect(provider.peak).toBe(1);
});

it("refuses a create past its own deadline once, as createPastDeadline (not the retryable createQueueFull), and sends nothing", async () => {
  // Staging 2026-11-29 11:41-17:40Z: 127 of 512 refusals were creates already past their deadline, named
  // createQueueFull, so the platform retried each, up to attempt 8, though no retry under that deadline could finish.
  const t = (current = await makeHarness({ createAdmission: admission({ cap: M, queueWaitMs: QUEUE_WAIT_MS, leaseMs: 130_000 }) }));
  const key = await t.addKey("team_alpha", ["vm:write"]);
  const log = lines("vm_create");
  try {
    const made = await t.request("/v1/vms", { ...bearer(key), "idempotency-key": "late", "x-cmux-create-deadline": String(Date.now() - 1) }, { method: "POST", body: { labels: { role: "late" } } });
    expect(made.status).toBe(503);
    expect(await made.json()).toMatchObject({ message: "The cmux VM service is temporarily unavailable (vm-provider.createPastDeadline)" });
    expect(t.upstream.callsTo("POST", /^\/v5\/vms$/)).toHaveLength(0);
    expect(log.seen.filter((line) => line["admission"] !== undefined).map((line) => line["admission"])).toEqual(["past_deadline"]);
  } finally {
    log.restore();
  }
});

it("refuses a create with a retryable 503 when the queue cannot be reached, and sends nothing", async () => {
  const unreachable = { admit: () => Promise.reject(new Error("queue object unavailable")), release: () => Promise.resolve() };
  const t = (current = await makeHarness({ createAdmission: unreachable }));
  const key = await t.addKey("team_alpha", ["vm:write"]);
  const log = lines("vm_create_admission_unavailable");
  try {
    const made = await t.request("/v1/vms", bearer(key), { method: "POST", body: { labels: { role: "burst" } } });
    // #64283: an unreachable gate answers a retryable refusal rather than bypassing it.
    expect(made.status).toBe(503);
    expect(await made.json()).toMatchObject({ message: "The cmux VM service is temporarily unavailable (vm-provider.createQueueFull)" });
    expect(t.upstream.callsTo("POST", /^\/v5\/vms$/)).toHaveLength(0);
    expect(log.seen).toHaveLength(1);
  } finally {
    log.restore();
  }
});

it("refuses a same-key retry the send fence will refuse before it takes a slot, and names the failed step on vm_create", async () => {
  // Production 2026-11-28 17:25-17:55Z: 111 of 153 admitted creates failed in under 1 s at the send fence, each
  // holding one of the 3 slots first. A patch: the root is provider latency holding sends to the 45 s cut.
  const inner = admission({ cap: 1, queueWaitMs: QUEUE_WAIT_MS, leaseMs: 130_000 });
  let admits = 0;
  const counted = { ...inner, admit: (...args: Parameters<typeof inner.admit>) => { admits++; return inner.admit(...args); } };
  const t = (current = await makeHarness({ createAdmission: counted }));
  const key = await t.addKey("team_alpha", ["vm:write"]);
  // The provider answers a 5xx: the outcome is unknown, so the dispatch stays sent inside the resend window.
  t.upstream.hooks.beforeCreate = () => Promise.resolve(new Response(JSON.stringify({ message: "provider busy" }), { status: 500, headers: { "content-type": "application/json" } }));
  const create = () => t.request("/v1/vms", { ...bearer(key), "idempotency-key": "fenced" }, { method: "POST", body: { labels: { role: "burst" } } });
  const log = lines("vm_create");
  try {
    const first = await create();
    expect(first.status).toBeGreaterThanOrEqual(500);
    expect(admits).toBe(1);
    const retry = await create();
    expect(retry.status).toBe(503);
    // The retry never asked the queue for a slot, and nothing more was sent.
    expect(admits).toBe(1);
    expect(t.upstream.callsTo("POST", /^\/v5\/vms$/)).toHaveLength(1);
    expect(log.seen).toHaveLength(2);
    expect(log.seen[0]).toMatchObject({ ok: false, failedStep: "createVm", failedStatus: 500 });
    expect(log.seen[1]).toMatchObject({ ok: false, failedStep: "createSendUncertain", failedStatus: null });
    expect(log.seen[1]?.["admitWaitMs"] ?? null).toBeNull();
  } finally {
    log.restore();
  }
});

it("gives a create's slot back once when an accepted (202) create answers, so the next create takes it", async () => {
  // The slot goes back at the 45 s budget or when the call ends, whichever is first (upstream/live-create.ts): once.
  const inner = admission({ cap: 1, queueWaitMs: QUEUE_WAIT_MS, leaseMs: 130_000 });
  let releases = 0;
  const counted = { ...inner, release: (holder: string) => { releases++; return inner.release(holder); } };
  const t = (current = await makeHarness({ createAdmission: counted }));
  const key = await t.addKey("team_alpha", ["vm:write"]);
  t.upstream.faults.slowCreates = 1;
  const create = (name: string) => t.request("/v1/vms", { ...bearer(key), "idempotency-key": name }, { method: "POST", body: { labels: { role: "burst" } } });
  const started = performance.now();
  expect((await create("accepted")).status).toBe(201);
  // At its answer, not at the 45 s slot timer (a timer fiber that could not be interrupted held every create 45 s).
  expect(performance.now() - started).toBeLessThan(10_000);
  expect(releases).toBe(1);
  expect((await create("next")).status).toBe(201);
  expect(releases).toBe(2);
});
