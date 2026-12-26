import { afterEach, expect, it, vi } from "vitest";
import { SERVICE_CREATE_OVER_MS } from "../../src/handlers/over-service-creations.ts";
import { CREATE_SEND_GRACE_MS } from "../../src/limits/ledger.ts";
import { makeHarness } from "../support/harness.ts";

type Harness = Awaited<ReturnType<typeof makeHarness>>;
let h: Harness | undefined;
afterEach(async () => { vi.restoreAllMocks(); await h?.dispose(); h = undefined; });

const TEAM = "team_alpha";
/** One service key on a team with a VM limit, on a clock that moves only when told to. */
const setup = async (maxVms = 1) => {
  h = await makeHarness({ maxVms });
  const t = h, secret = await t.addServiceKey({ labels: { role: "cloud" } });
  let at = Date.now();
  vi.spyOn(Date, "now").mockImplementation(() => at);
  const lines: Array<Record<string, unknown>> = [];
  vi.spyOn(console, "error").mockImplementation((line: unknown) => { try { lines.push(JSON.parse(String(line))); } catch { /* not a line of ours */ } });
  const headers = (key: string) => ({ authorization: `Bearer ${secret}`, "x-cmux-team-id": TEAM, "idempotency-key": key });
  const create = (key: string) => t.request("/v1/vms", headers(key), { method: "POST", body: { displayName: key, labels: { role: "cloud" } } });
  const status = async (key: string) => (await t.request("/v1/vm-creations/by-key", headers(key))).json();
  return { ...t, create, status, pass: (ms: number) => { at += ms; }, counted: () => lines.filter((l) => l["event"] === "vm_create_over_limit") };
};

it("waits longer than the platform and the provider can still work on a create", () => {
  expect(SERVICE_CREATE_OVER_MS).toBe(32 * 60_000);
  expect(SERVICE_CREATE_OVER_MS).toBeGreaterThan(CREATE_SEND_GRACE_MS);
});

it("a create refused at the team's limit logs the held slots, and which of them are over, as numbers only", async () => {
  const t = await setup(); t.upstream.fail("create", 503);
  expect((await t.create("died")).status).toBe(503);
  t.pass(SERVICE_CREATE_OVER_MS - 1);
  expect((await t.create("second")).status).toBe(429);
  t.pass(1);
  expect((await t.create("third")).status).toBe(429);
  const base = { event: "vm_create_over_limit", vmLimit: 1, vmLive: 0, heldCreates: 1 };
  expect(t.counted()).toEqual([
    { ...base, overCreates: 0, oldestHeldMin: 31 },
    { ...base, overCreates: 1, oldestHeldMin: 32 },
  ]);
});

it("a team at its limit with real VMs, and a person's key, count nothing as over", async () => {
  const t = await setup();
  expect((await t.create("first")).status).toBe(201);
  expect((await t.create("second")).status).toBe(429);
  expect(t.counted()).toEqual([{ event: "vm_create_over_limit", vmLimit: 1, vmLive: 1, heldCreates: 0, overCreates: 0, oldestHeldMin: 0 }]);
  const key = await t.addKey(TEAM, ["vm:read", "vm:write"]);
  expect((await t.request("/v1/vms", { authorization: `Bearer ${key}` }, { method: "POST", body: {} })).status).toBe(429);
  expect(t.counted()).toHaveLength(1);
});
