import { afterEach, expect, it, vi } from "vitest";
import { SERVICE_CREATE_OVER_MS } from "../../src/handlers/over-service-creations.ts";
import { Effect, Layer, Schema } from "effect";
import { CREATE_SEND_GRACE_MS, IDEMPOTENCY_HEARTBEAT_MS } from "../../src/limits/ledger.ts";
import { memoryLimitsLayer, TenantLimits, type TenantLimitsService } from "../../src/limits/service.ts";
import { TenantId } from "../../src/lib/ids.ts";
import { makeHarness } from "../support/harness.ts";

type Harness = Awaited<ReturnType<typeof makeHarness>>;
let h: Harness | undefined;
afterEach(async () => { vi.restoreAllMocks(); await h?.dispose(); h = undefined; });

const TEAM = Schema.decodeSync(TenantId)("team_alpha"), SERVICE = "service:cloud-chief";
const retained = () => (l: TenantLimitsService) => l.retainedCreations(TEAM, SERVICE, 8);
const inspect = (key: string) => (l: TenantLimitsService) => l.inspect(TEAM, key);
const renew = (key: string, holder: string) => (l: TenantLimitsService) => l.renew(TEAM, key, holder);
/** One service key on a team with a VM limit, on a clock that moves only when told to. */
const setup = async (maxVms = 1) => {
  const service = await Effect.runPromise(Effect.provide(TenantLimits, memoryLimitsLayer()));
  h = await makeHarness({ maxVms, limits: Layer.succeed(TenantLimits, service) });
  const t = h, secret = await t.addServiceKey({ labels: { role: "cloud" } });
  let at = Date.now();
  vi.spyOn(Date, "now").mockImplementation(() => at);
  const lines: Array<Record<string, unknown>> = [];
  vi.spyOn(console, "error").mockImplementation((line: unknown) => { try { lines.push(JSON.parse(String(line))); } catch { /* not a line of ours */ } });
  const headers = (key: string) => ({ authorization: `Bearer ${secret}`, "x-cmux-team-id": TEAM, "idempotency-key": key });
  const create = (key: string) => t.request("/v1/vms", headers(key), { method: "POST", body: { displayName: key, labels: { role: "cloud" } } });
  const status = async (key: string) => (await t.request("/v1/vm-creations/by-key", headers(key))).json();
  const limits = <A, E>(use: (l: TenantLimitsService) => Effect.Effect<A, E>) => Effect.runPromise(use(service));
  return { ...t, create, status, limits, pass: (ms: number) => { at += ms; }, counted: () => lines.filter((l) => l["event"] === "vm_create_over_limit") };
};

it("waits longer than the platform and the provider can still work on a create", () => {
  expect(SERVICE_CREATE_OVER_MS).toBe(32 * 60_000);
  expect(SERVICE_CREATE_OVER_MS).toBeGreaterThan(CREATE_SEND_GRACE_MS);
});

it("a create that is over gives its slot back to the next one, and not a millisecond earlier", async () => {
  const t = await setup(); t.upstream.fail("create", 503);
  expect((await t.create("died")).status).toBe(503);
  t.pass(SERVICE_CREATE_OVER_MS - 1);
  expect((await t.create("early")).status).toBe(429);
  t.pass(1);
  expect((await t.create("next")).status).toBe(201);
  const base = { event: "vm_create_over_limit", vmLimit: 1, vmLive: 0, heldCreates: 1 };
  expect(t.counted()).toEqual([
    { ...base, overCreates: 0, endedCreates: 0, oldestHeldMin: 31 },
    { ...base, overCreates: 1, endedCreates: 1, oldestHeldMin: 32 },
  ]);
});

it("a retry with the key of an ended create is refused: one VM at most, and never a second send", async () => {
  const t = await setup(2); t.upstream.fail("create", 503);
  expect((await t.create("died")).status).toBe(503);
  t.upstream.fail("create", 503);
  expect((await t.create("died too")).status).toBe(503);
  t.pass(SERVICE_CREATE_OVER_MS);
  expect((await t.create("next")).status).toBe(201);
  const sends = t.upstream.callsTo("POST", /^\/v5\/vms$/).length;
  for (const key of ["died", "died too", "died"]) expect((await t.create(key)).status).toBe(409);
  expect(t.upstream.callsTo("POST", /^\/v5\/vms$/)).toHaveLength(sends);
  expect(t.upstream.vms.size).toBe(1);
  expect(await t.status("died")).toMatchObject({ state: "deleted", cancellation: "completed" });
});

it("a create still running keeps its slot however long it runs, and finishes with its VM", async () => {
  const t = await setup(), upstream = t.upstream.fetch;
  let release = () => {}, entered = () => {};
  const held = new Promise<void>((resolve) => { release = resolve; }), sending = new Promise<void>((resolve) => { entered = resolve; });
  t.upstream.fetch = async (request) => {
    if (request.method === "POST" && new URL(request.url).pathname === "/v5/vms") { entered(); await held; }
    return upstream(request);
  };
  const running = t.create("running"); await sending;
  // Its request renews the key's claim every 20 s of the time that passes.
  const [slot] = await t.limits(retained()); const holder = (await t.limits(inspect(slot!.key)))?.holder;
  for (let ms = 0; ms < SERVICE_CREATE_OVER_MS + 60_000; ms += IDEMPOTENCY_HEARTBEAT_MS) {
    t.pass(IDEMPOTENCY_HEARTBEAT_MS); await t.limits(renew(slot!.key, holder!));
  }
  try { expect((await t.create("next")).status).toBe(429); } finally { release(); }
  expect((await running).status).toBe(201);
  expect(t.upstream.vms.size).toBe(1);
  expect(t.counted().at(-1)).toMatchObject({ overCreates: 1, endedCreates: 0 });
});

it("a VM that is there keeps its slot and is not deleted: only its own caller settles it", async () => {
  const t = await setup(); t.recordFault.before = 1;
  expect((await t.create("made")).status).toBe(503);
  expect(t.upstream.vms.size).toBe(1);
  t.pass(SERVICE_CREATE_OVER_MS);
  expect((await t.create("next")).status).toBe(429);
  expect(t.upstream.vms.size).toBe(1);
  expect(t.upstream.callsTo("DELETE", /^\/v5\/vms\//)).toHaveLength(0);
  expect(await t.status("made")).toMatchObject({ state: "pending" });
});

it("a 404 for a missing provider account is not a missing VM: the slot stays until the account answers again", async () => {
  const t = await setup(); t.upstream.fail("create", 503);
  expect((await t.create("died")).status).toBe(503);
  t.pass(SERVICE_CREATE_OVER_MS);
  const upstream = t.upstream.fetch;
  for (const body of [{ code: "ACCOUNT_NOT_FOUND", message: "no such account" }, { code: "NOT_FOUND", message: "account not found" }]) {
    t.upstream.fetch = async () => Response.json(body, { status: 404 });
    expect((await t.create("next")).status).toBe(429);
    expect(await t.status("died")).toMatchObject({ state: "pending" });
  }
  t.upstream.fetch = upstream;
  expect((await t.create("next")).status).toBe(201);
});

it("another provider account, which knows none of our VMs, is never asked and frees nothing", async () => {
  const t = await setup(); t.upstream.fail("create", 503);
  expect((await t.create("died")).status).toBe(503);
  t.pass(SERVICE_CREATE_OVER_MS);
  const before = t.upstreamRequests.length;
  t.setProviderConfig("https://other-provider.test", "changed-test-key");
  expect((await t.create("next")).status).toBe(429);
  expect(t.upstreamRequests).toHaveLength(before);
  expect(await t.status("died")).toMatchObject({ state: "pending" });
});

it("a VM the account's list still shows under the slug keeps its slot, whatever the read of the slug says", async () => {
  const t = await setup(); t.recordFault.before = 1;
  expect((await t.create("made")).status).toBe(503);
  t.pass(SERVICE_CREATE_OVER_MS);
  const upstream = t.upstream.fetch;
  t.upstream.fetch = async (request) => /^\/v5\/vms\/[^/]+$/.test(new URL(request.url).pathname) ? Response.json({ code: "NOT_FOUND", message: "x" }, { status: 404 }) : upstream(request);
  expect((await t.create("next")).status).toBe(429);
  expect(await t.status("made")).toMatchObject({ state: "pending" });
});

it("a provider that ignores the slug and lists the account's other VMs frees nothing", async () => {
  const t = await setup(2);
  expect((await t.create("other")).status).toBe(201);
  t.upstream.fail("create", 503);
  expect((await t.create("died")).status).toBe(503);
  t.pass(SERVICE_CREATE_OVER_MS);
  const upstream = t.upstream.fetch, listed: Array<number> = [];
  t.upstream.fetch = async (request) => {
    const url = new URL(request.url);
    if (request.method !== "GET" || url.pathname !== "/v5/vms" || !url.searchParams.has("slug")) return upstream(request);
    url.searchParams.delete("slug");
    const answer = await upstream(new Request(url, request));
    listed.push(Schema.decodeUnknownSync(Schema.Struct({ vms: Schema.Array(Schema.Unknown) }))(await answer.clone().json()).vms.length);
    return answer;
  };
  expect((await t.create("next")).status).toBe(429);
  expect(listed).toEqual([1]);
  expect(await t.status("died")).toMatchObject({ state: "pending" });
  t.upstream.fetch = upstream;
  expect((await t.create("next")).status).toBe(201);
});

it("an unread provider frees nothing", async () => {
  const t = await setup(); t.upstream.fail("create", 503);
  expect((await t.create("died")).status).toBe(503);
  t.pass(SERVICE_CREATE_OVER_MS);
  const upstream = t.upstream.fetch;
  t.upstream.fetch = async (request) => request.method === "GET" ? new Response("{}", { status: 503 }) : upstream(request);
  expect((await t.create("next")).status).toBe(429);
  expect(await t.status("died")).toMatchObject({ state: "pending" });
});

it("a team at its limit with real VMs, and a person's key, count nothing as over", async () => {
  const t = await setup();
  expect((await t.create("first")).status).toBe(201);
  expect((await t.create("second")).status).toBe(429);
  expect(t.counted()).toEqual([{ event: "vm_create_over_limit", vmLimit: 1, vmLive: 1, heldCreates: 0, overCreates: 0, endedCreates: 0, oldestHeldMin: 0 }]);
  const key = await t.addKey(TEAM, ["vm:read", "vm:write"]);
  expect((await t.request("/v1/vms", { authorization: `Bearer ${key}` }, { method: "POST", body: {} })).status).toBe(429);
  expect(t.counted()).toHaveLength(1);
});
