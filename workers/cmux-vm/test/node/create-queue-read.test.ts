/** The operator read of the provider create queue: its counts, and who may read them (handlers/create-queue-read.ts). */
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { Effect } from "effect";
import { CreateAdmissionQueue, type CreateAdmissionSettings } from "../../src/limits/create-admission.ts";
import { memoryLedgerStorage } from "../../src/limits/ledger.ts";
import { hashApiKey } from "../../src/auth/credentials.ts";
import type { ServiceKey } from "../../src/auth/service-keys.ts";
import { CREATE_QUEUE_READ_PATH, handleCreateQueueRead } from "../../src/handlers/create-queue-read.ts";
import { TenantId } from "../../src/lib/ids.ts";
import type { AddressCensus } from "../../src/upstream/address-census.ts";

const SETTINGS: CreateAdmissionSettings = { cap: 2, queueWaitMs: 60_000, leaseMs: 300_000 };

beforeEach(() => { vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout", "Date"] }); vi.setSystemTime(0); });
afterEach(() => { vi.useRealTimers(); });

const PLATFORM = `cmuxvm_sk_${"p".repeat(43)}`;
const TEAM = `cmuxvm_sk_${"t".repeat(43)}`;
const keyFor = async (id: string, token: string, teams: ReadonlySet<TenantId> | null): Promise<ServiceKey> => ({
  id, sha256: await Effect.runPromise(hashApiKey(token)), scopes: new Set(["vm:read"]), labels: {}, teams,
});

describe("CreateAdmissionQueue.snapshot", () => {
  it("splits held and waiting creates into people's and background ones, with ages and no ids", async () => {
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    expect(await queue.snapshot()).toEqual({
      inFlight: 0, inFlightInteractive: 0, inFlightBackground: 0, queued: 0, queuedInteractive: 0, queuedBackground: 0,
      tenantsHolding: 0, meanHoldMs: expect.any(Number), oldestHoldMs: 0, oldestWaitMs: 0, lastHour: expect.any(Object),
    });
    await queue.admit("a", SETTINGS, false, "team-1");
    vi.setSystemTime(1_000);
    await queue.admit("b", SETTINGS, true, "team-2");
    vi.setSystemTime(2_000);
    void queue.admit("c", SETTINGS, true, "team-2");
    void queue.admit("d", SETTINGS, false, "team-3");
    for (let i = 0; i < 5; i++) await Promise.resolve(); // both reach the queue at 2 s
    vi.setSystemTime(5_000);
    const snapshot = await queue.snapshot();
    expect(snapshot).toMatchObject({
      inFlight: 2, inFlightInteractive: 1, inFlightBackground: 1, queued: 2, queuedInteractive: 1, queuedBackground: 1,
      tenantsHolding: 2, oldestHoldMs: 5_000, oldestWaitMs: 3_000,
    });
    expect(JSON.stringify(snapshot)).not.toMatch(/team-|"a"|"b"/);
  });

  it("leaves out a slot past its lease", async () => {
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    await queue.admit("a", { ...SETTINGS, leaseMs: 1_000 }, false, "team-1");
    vi.setSystemTime(2_000);
    expect(await queue.snapshot()).toMatchObject({ inFlight: 0, tenantsHolding: 0 });
  });
});

describe("CreateAdmissionQueue last hour", () => {
  const refused = (over: Partial<Record<string, number>> = {}) => ({ queue_full: 0, wait_expired: 0, address_reserve: 0, past_deadline: 0, ...over });

  it("counts each answer once: at once, after a wait, a wait's end, a deadline and a queue too long", async () => {
    vi.setSystemTime(1_000);
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    await queue.admit("a", SETTINGS, false, "team-1");
    await queue.admit("b", SETTINGS, false, "team-2");
    const c = queue.admit("c", SETTINGS, false, "team-3"); // waits for a slot
    const d = queue.admit("d", SETTINGS, false, "team-4"); // its caller gives up while it waits
    for (let i = 0; i < 5; i++) await Promise.resolve();
    vi.setSystemTime(6_000);
    await queue.release("d");
    expect(await d).toMatchObject({ admitted: false, reason: "wait_expired" });
    await queue.release("a");
    expect(await c).toMatchObject({ admitted: true });
    expect(await queue.admit("e", { ...SETTINGS, queueWaitMs: -1 }, false, "team-5")).toMatchObject({ reason: "past_deadline" });
    expect(await queue.admit("f", { ...SETTINGS, queueWaitMs: 0 }, false, "team-6")).toMatchObject({ reason: "queue_full" });
    queue.countRefusal("address_reserve");
    const { lastHour } = await queue.snapshot();
    expect(lastHour).toEqual({
      windowMs: 3_600_000, sinceMs: 1_000, admitted: 3, admittedAfterWait: 1,
      refused: refused({ wait_expired: 1, past_deadline: 1, queue_full: 1, address_reserve: 1 }),
      peakInFlight: 2, peakQueued: 2, maxWaitMs: 5_000,
    });
  });

  it("drops what is older than the hour and starts the window an hour back", async () => {
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    await queue.admit("a", SETTINGS, false, "team-1");
    await queue.release("a");
    vi.setSystemTime(30 * 60_000);
    await queue.admit("b", SETTINGS, false, "team-1");
    vi.setSystemTime(61 * 60_000);
    expect((await queue.snapshot()).lastHour).toMatchObject({ sinceMs: 60_000, admitted: 1 });
    vi.setSystemTime(95 * 60_000);
    expect((await queue.snapshot()).lastHour).toMatchObject({ admitted: 0, peakInFlight: 0, refused: refused() });
  });
});

describe("GET /v1/internal/create-queue", () => {
  const request = (token?: string, method = "GET") =>
    new Request(`https://vm.example${CREATE_QUEUE_READ_PATH}`, { method, headers: token === undefined ? {} : { authorization: `Bearer ${token}` } });

  const deps = async (read: () => Promise<unknown> = async () => new CreateAdmissionQueue(memoryLedgerStorage()).snapshot(), settings: CreateAdmissionSettings | null = SETTINGS) => ({
    serviceKeys: [await keyFor("cloud-platform-production", PLATFORM, null), await keyFor("team-key", TEAM, new Set([TenantId.make("team-1")]))],
    settings, read, addresses: async (): Promise<AddressCensus | null> => null, now: () => 42,
  });

  it("answers a platform-wide service key with the counts, cap and background cap", async () => {
    const response = await handleCreateQueueRead(request(PLATFORM), await deps());
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({ enabled: true, generated_at_ms: 42, cap: 2, background_cap: 1, in_flight: 0, queued: 0, queued_interactive: 0 });
  });

  it("answers the last hour as counts, never an id", async () => {
    const queue = new CreateAdmissionQueue(memoryLedgerStorage());
    await queue.admit("vm_secret_holder", SETTINGS, false, "team-secret");
    const body: unknown = await (await handleCreateQueueRead(request(PLATFORM), await deps(() => queue.snapshot()))).json();
    expect(body).toHaveProperty("last_hour", {
      window_ms: 3_600_000, since_ms: 0, admitted: 1, admitted_after_wait: 0,
      refused: { queue_full: 0, wait_expired: 0, address_reserve: 0, past_deadline: 0 },
      peak_in_flight: 1, peak_queued: 0, max_wait_ms: 0,
    });
    expect(JSON.stringify(body)).not.toMatch(/secret/u);
  });

  it("is a 404 for no credential, a team-bound key, an unknown key and a write", async () => {
    for (const r of [request(), request(TEAM), request(`cmuxvm_sk_${"x".repeat(43)}`), request(PLATFORM, "POST"), request("session-token")]) {
      expect((await handleCreateQueueRead(r, await deps())).status).toBe(404);
    }
  });

  it("says the queue is off when PROVIDER_CREATE_CONCURRENCY turns it off", async () => {
    const response = await handleCreateQueueRead(request(PLATFORM), await deps(undefined, null));
    expect(await response.json()).toEqual({ enabled: false, generated_at_ms: 42, addresses: null });
  });

  it("carries the last address census as counts and network ids, never a slug or range", async () => {
    const census: AddressCensus = {
      at: "2026-11-29T03:00:00Z",
      account: { total: 10, running: 6, starting: 1, paused: 1, pausing: 0, stopped: 2, holding: 8 },
      owners: { internal: 5, customer: 3, internalPaused: 1, customerPaused: 0, listed: 10, complete: true },
      networks: [{ id: "net_1", slug: "lane-pool", cidr: "10.8.0.0/22", capacity: 1000, held: 820, ratio: 0.82 }],
      networksComplete: true,
      alerts: [{ id: "net_1", slug: "lane-pool", cidr: "10.8.0.0/22", capacity: 1000, held: 820, ratio: 0.82 }],
    };
    const response = await handleCreateQueueRead(request(PLATFORM), { ...(await deps()), addresses: async () => census });
    const body = await response.json();
    expect(body).toMatchObject({ enabled: true, addresses: {
      at: census.at, account: census.account, owners: census.owners, networks_complete: true, alerts: 1,
      networks: [{ id: "net_1", capacity: 1000, held: 820, ratio: 0.82 }],
    } });
    expect(JSON.stringify(body)).not.toMatch(/lane-pool|10\.8\./u);
  });

  it("is a 503 when the queue object does not answer in shape", async () => {
    vi.spyOn(console, "error").mockImplementation(() => {});
    const response = await handleCreateQueueRead(request(PLATFORM), await deps(async () => ({ inFlight: "x" })));
    expect(response.status).toBe(503);
  });
});
