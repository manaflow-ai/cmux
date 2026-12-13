import { afterEach, expect, it } from "vitest";
import { bearer } from "../support/endpoints.ts";
import { makeHarness } from "../support/harness.ts";

// A VM made with no idle timeout gets one in place.
type Harness = Awaited<ReturnType<typeof makeHarness>>;
let current: Harness | undefined;
const harness = async (options: Parameters<typeof makeHarness>[0] = {}) => { current = await makeHarness(options); return current; };
afterEach(async () => { await current?.dispose(); current = undefined; });
const setIdle = (t: Harness, key: string, id: string, idleTimeoutSeconds: unknown) =>
  t.request(`/v1/vms/${id}/idle-timeout`, bearer(key), { method: "POST", body: { idleTimeoutSeconds } });

it("sets a product VM's idle timeout in place, confirmed, audited, without waking or pausing it", async () => {
  const t = await harness({ environment: "production" }), owned = t.addVm("team_alpha");
  const key = await t.addKey("team_alpha", ["vm:write"]);
  const r = await setIdle(t, key, owned.vmId, 1800), text = await r.text();
  expect(r.status).toBe(200);
  expect(JSON.parse(text)).toEqual({ id: owned.vmId, idleTimeoutSeconds: 1800 });
  expect(text).not.toContain(owned.upstreamId);
  expect(t.upstream.callsTo("PATCH", /./).map((c) => [c.path, c.json])).toEqual([[`/v5/vms/${owned.upstreamId}`, { idleTimeoutSeconds: 1800 }]]);
  expect(t.upstream.vms.get(owned.upstreamId)?.idleTimeoutSeconds).toBe(1800);
  expect(t.upstream.vms.get(owned.upstreamId)?.state).toBe("running");
  expect(t.upstream.callsTo("POST", /./)).toHaveLength(0);
  expect(t.audit).toContainEqual(expect.objectContaining({ action: "vm.idle_timeout", cmuxId: owned.vmId, outcome: "ok" }));
});

it("never wakes a paused VM", async () => {
  const t = await harness({ environment: "production" }), owned = t.addVm("team_alpha", "paused");
  const key = await t.addKey("team_alpha", ["vm:write"]);
  expect((await setIdle(t, key, owned.vmId, 1800)).status).toBe(200);
  expect(t.upstream.callsTo("POST", /./)).toHaveLength(0);
  expect(t.upstream.vms.get(owned.upstreamId)?.state).toBe("paused");
});

it("holds a dev/test tenant to the create's rule (1 to 300) and refuses a bad value before any provider call", async () => {
  const t = await harness(), owned = t.addVm("team_alpha");
  const key = await t.addKey("team_alpha", ["vm:write"]);
  for (const v of [301, 0, "x"]) expect((await setIdle(t, key, owned.vmId, v)).status).toBe(400);
  expect(t.upstream.callsTo("PATCH", /./)).toHaveLength(0);
  expect((await setIdle(t, key, owned.vmId, 120)).status).toBe(200);
});
