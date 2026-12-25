/**
 * A Cloud machine (role=cloud) is its creator's. The Cloud service key reaches every one of its team's (the platform
 * decides who shares a machine); a member's own session reaches only a machine labelled with them as its creator, or a
 * resource they made directly. Every other caller sees it as absent, on every VM operation and in every list.
 */
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { bearer, VM_ENDPOINTS, type VmEndpointCase } from "../support/endpoints.ts";
import { memoryLedgerStorage, TenantLedger } from "../../src/limits/ledger.ts";
import { memoryLimitsLayer } from "../../src/limits/service.ts";
import { newVmCreationKey } from "../../src/lib/ids.ts";
import { makeHarness } from "../support/harness.ts";

type Harness = Awaited<ReturnType<typeof makeHarness>>;

const TEAM = "team_alpha";
const CLOUD = { role: "cloud" };
const cloudOf = (user: string) => ({ ...CLOUD, cmux_next_creator: user });

let h: Harness;
beforeEach(async () => {
  h = await makeHarness();
  h.addMember(TEAM, "user_amy");
  h.addMember(TEAM, "user_bob");
});
afterEach(async () => {
  await h.dispose();
});

const as = async (user: string) => ({ ...bearer(await h.sessionToken(user)), "x-cmux-team-id": TEAM });
const call = (endpoint: VmEndpointCase, vmId: string, headers: Record<string, string>) =>
  endpoint.bytes === undefined
    ? h.request(endpoint.path(vmId), headers, { method: endpoint.method, body: endpoint.json })
    : h.send(endpoint.path(vmId), headers, endpoint.method, endpoint.bytes);
const listed = async (headers: Record<string, string>) => {
  const response = await h.request("/v1/vms", headers);
  expect(response.status).toBe(200);
  return (await response.json<{ readonly items: ReadonlyArray<{ readonly id: string }> }>()).items.map((vm) => vm.id);
};

describe("another member's session", () => {
  for (const endpoint of VM_ENDPOINTS) {
    it(`${endpoint.name}: a teammate's Cloud machine is absent and upstream is never called`, async () => {
      const { vmId } = h.addVm(TEAM, "running", cloudOf("user_amy"));
      const response = await call(endpoint, vmId, await as("user_bob"));
      expect(response.status).toBe(404);
      expect(h.upstreamRequests).toHaveLength(0);
    });
  }

  it("reads, deletes and lists none of it", async () => {
    const { vmId } = h.addVm(TEAM, "running", cloudOf("user_amy"));
    const bob = await as("user_bob");
    expect((await h.request(`/v1/vms/${vmId}`, bob)).status).toBe(404);
    expect((await h.request(`/v1/vms/${vmId}`, bob, { method: "DELETE" })).status).toBe(404);
    expect(await listed(bob)).toEqual([]);
    expect(h.upstreamRequests).toHaveLength(0);
    expect(h.resources.some((resource) => resource.cmuxId === vmId)).toBe(true);
  });

  it("does not reach a Cloud machine that names no creator", async () => {
    const { vmId } = h.addVm(TEAM, "running", CLOUD);
    expect((await h.request(`/v1/vms/${vmId}`, await as("user_bob"))).status).toBe(404);
    expect(await listed(await as("user_bob"))).toEqual([]);
  });

  it("still reaches the team's other VMs", async () => {
    const { vmId } = h.addVm(TEAM, "running", { role: "dev" });
    expect((await h.request(`/v1/vms/${vmId}`, await as("user_bob"))).status).toBe(200);
    expect(await listed(await as("user_bob"))).toEqual([vmId]);
  });
});

describe("a team API key", () => {
  it("does not reach a member's Cloud machine", async () => {
    const { vmId } = h.addVm(TEAM, "running", cloudOf("user_amy"));
    const key = await h.addKey(TEAM, ["vm:read", "vm:write", "vm:exec"]);
    expect((await h.request(`/v1/vms/${vmId}`, bearer(key))).status).toBe(404);
    expect(await listed(bearer(key))).toEqual([]);
  });
});

describe("the creator and the Cloud service", () => {
  it("the creator's own session reaches it", async () => {
    const { vmId } = h.addVm(TEAM, "running", cloudOf("user_amy"));
    expect((await h.request(`/v1/vms/${vmId}`, await as("user_amy"))).status).toBe(200);
    expect(await listed(await as("user_amy"))).toEqual([vmId]);
  });

  it("the Cloud service key reaches every Cloud machine of the team, shared by the platform's own rule", async () => {
    const service = await h.addServiceKey({ labels: CLOUD });
    const headers = { ...bearer(service), "x-cmux-team-id": TEAM };
    const mine = h.addVm(TEAM, "running", cloudOf("user_amy")).vmId;
    const unnamed = h.addVm(TEAM, "running", CLOUD).vmId;
    expect((await h.request(`/v1/vms/${mine}`, headers)).status).toBe(200);
    expect((await h.request(`/v1/vms/${unnamed}`, headers)).status).toBe(200);
    expect((await listed(headers)).sort()).toEqual([mine, unnamed].sort());
  });
});

describe("the switch", () => {
  it("off restores the team-wide rule", async () => {
    await h.dispose();
    h = await makeHarness({ cloudCreatorRule: false });
    h.addMember(TEAM, "user_bob");
    const { vmId } = h.addVm(TEAM, "running", cloudOf("user_amy"));
    expect((await h.request(`/v1/vms/${vmId}`, await as("user_bob"))).status).toBe(200);
  });
});

describe("Cloud snapshot captures", () => {
  const createCloudSnapshot = async (service: string, vmId: string, key: string, labels: Readonly<Record<string, string>>, loseReply = false) => {
    if (loseReply) h.upstream.faults.lostSnapshotResponses = 1;
    const headers = { ...bearer(service), "x-cmux-team-id": TEAM, "idempotency-key": key };
    const response = await h.request(`/v1/vms/${vmId}/snapshots`, headers, { method: "POST", body: { labels } });
    return { response, headers };
  };

  it("hides pending Cloud captures from teammates and team API keys and refuses key cancellation", async () => {
    const labels = cloudOf("user_amy");
    const { vmId } = h.addVm(TEAM, "running", labels);
    const service = await h.addServiceKey({ id: "cloud-api", scopes: ["snapshot:read", "snapshot:write"], labels: CLOUD });
    const { response } = await createCloudSnapshot(service, vmId, "cloud-pending", labels, true);
    expect(response.status).toBe(503);
    const { pendingSnapshotId: id } = await response.json<{ pendingSnapshotId: string }>();

    const bob = await as("user_bob");
    const teamKey = bearer(await h.addKey(TEAM, ["snapshot:read", "snapshot:write"]));
    const before = h.upstreamRequests.length;
    for (const caller of [bob, teamKey]) {
      expect(await (await h.request("/v1/snapshot-creations", caller)).json()).toMatchObject({ items: [] });
      expect((await h.request(`/v1/snapshot-creations/${id}`, caller)).status).toBe(404);
      expect((await h.request("/v1/snapshot-creations/by-key", { ...caller, "idempotency-key": "cloud-pending" })).status).toBe(404);
      expect((await h.request(`/v1/snapshot-creations/${id}/reconcile`, caller, { method: "POST" })).status).toBe(404);
      expect((await h.request(`/v1/snapshot-creations/${id}/cancel`, caller, { method: "POST" })).status).toBe(404);
      expect((await h.request("/v1/snapshot-creations/by-key/cancel", { ...caller, "idempotency-key": "cloud-pending" }, { method: "POST", body: { expectedSnapshotId: id } })).status).toBe(404);
    }
    expect(h.upstreamRequests).toHaveLength(before);
    expect(h.upstream.snapshots.size).toBe(1);

    const amy = await as("user_amy");
    expect((await h.request(`/v1/snapshot-creations/${id}`, amy)).status).toBe(200);
    expect(await (await h.request("/v1/snapshot-creations", amy)).json()).toMatchObject({ items: [{ id }] });
  });

  it("prevents teammates and team API keys from deleting a committed Cloud snapshot via by-key cancel", async () => {
    const labels = cloudOf("user_amy");
    const { vmId } = h.addVm(TEAM, "running", labels);
    const service = await h.addServiceKey({ id: "cloud-api", scopes: ["snapshot:read", "snapshot:write"], labels: CLOUD });
    const { response } = await createCloudSnapshot(service, vmId, "cloud-committed", labels, false);
    expect(response.status).toBe(201);
    const { id } = await response.json<{ id: string }>();

    const bob = await as("user_bob");
    const teamKey = bearer(await h.addKey(TEAM, ["snapshot:read", "snapshot:write"]));
    const before = h.upstreamRequests.length;
    for (const caller of [bob, teamKey]) {
      expect((await h.request("/v1/snapshot-creations/by-key/cancel", { ...caller, "idempotency-key": "cloud-committed" }, { method: "POST", body: { expectedSnapshotId: id } })).status).toBe(404);
    }
    expect(h.upstreamRequests).toHaveLength(before);
    expect(h.upstream.snapshots.size).toBe(1);
    expect(h.s3a.snapshotRows(TEAM).map((row) => row.cmuxId)).toEqual([id]);
  });

  it("hides a Cloud service absent-key fence from teammates and team API keys", async () => {
    const service = await h.addServiceKey({ id: "cloud-api", scopes: ["snapshot:read", "snapshot:write"], labels: CLOUD });
    const serviceHeaders = { ...bearer(service), "x-cmux-team-id": TEAM, "idempotency-key": "cloud-absent-fence" };
    expect((await h.request("/v1/snapshot-creations/by-key/cancel", serviceHeaders, { method: "POST", body: { expectedSnapshotId: null } })).status).toBe(200);

    const bob = await as("user_bob");
    const teamKey = bearer(await h.addKey(TEAM, ["snapshot:read", "snapshot:write"]));
    for (const caller of [bob, teamKey]) {
      expect((await h.request("/v1/snapshot-creations/by-key", { ...caller, "idempotency-key": "cloud-absent-fence" })).status).toBe(404);
      expect((await h.request("/v1/snapshot-creations/by-key/cancel", { ...caller, "idempotency-key": "cloud-absent-fence" }, { method: "POST", body: { expectedSnapshotId: null } })).status).toBe(404);
      expect((await h.request("/v1/snapshot-creations/by-key/cancel", { ...caller, "idempotency-key": "cloud-absent-fence" }, { method: "POST", body: { expectedSnapshotId: `snap_${"2".repeat(26)}` } })).status).toBe(404);
    }
  });

  it("hides legacyDone Cloud snapshots without leaking a 409 mismatch oracle on create or key cancel", async () => {
    const storage = memoryLedgerStorage(), ledger = new TenantLedger(storage);
    const local = await makeHarness({ limits: memoryLimitsLayer(() => storage) });
    const digest = async (key: string) =>
      Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(JSON.stringify(["key", key])))), (b) => b.toString(16).padStart(2, "0")).join("");
    try {
      local.addMember(TEAM, "user_amy");
      local.addMember(TEAM, "user_bob");
      const { snapshotId } = local.s3a.addSnapshot(TEAM, { labels: cloudOf("user_amy") });
      const { vmId: bobVm } = local.addVm(TEAM, "running", { role: "dev" });
      const key = await digest("legacy-cloud-snap");
      await ledger.begin(key, "legacy-cloud-fingerprint", 0);
      await ledger.advance(key, { phase: "snapshotDone", snapshotId }, 1);

      const bob = { ...bearer(await local.sessionToken("user_bob")), "x-cmux-team-id": TEAM };
      const teamKey = bearer(await local.addKey(TEAM, ["snapshot:read", "snapshot:write"]));
      const before = local.upstreamRequests.length;
      for (const caller of [bob, teamKey]) {
        expect((await local.request(`/v1/vms/${bobVm}/snapshots`, { ...caller, "idempotency-key": "legacy-cloud-snap" }, { method: "POST", body: { displayName: "probe" } })).status).toBe(404);
        expect((await local.request("/v1/snapshot-creations/by-key", { ...caller, "idempotency-key": "legacy-cloud-snap" })).status).toBe(404);
        expect((await local.request("/v1/snapshot-creations/by-key/cancel", { ...caller, "idempotency-key": "legacy-cloud-snap" }, { method: "POST", body: { expectedSnapshotId: snapshotId } })).status).toBe(404);
        expect((await local.request("/v1/snapshot-creations/by-key/cancel", { ...caller, "idempotency-key": "legacy-cloud-snap" }, { method: "POST", body: { expectedSnapshotId: null } })).status).toBe(404);
      }
      expect(local.upstreamRequests).toHaveLength(before);
      expect(local.s3a.snapshotRows(TEAM).map((row) => row.cmuxId)).toEqual([snapshotId]);
    } finally {
      await local.dispose();
    }
  });

  it("restores team-wide snapshot capture access when CMUX_VM_CLOUD_CREATOR_RULE=off", async () => {
    await h.dispose();
    h = await makeHarness({ cloudCreatorRule: false });
    h.addMember(TEAM, "user_amy");
    h.addMember(TEAM, "user_bob");
    const labels = cloudOf("user_amy");
    const { vmId } = h.addVm(TEAM, "running", labels);
    const service = await h.addServiceKey({ id: "cloud-api", scopes: ["snapshot:read", "snapshot:write"], labels: CLOUD });
    const { response } = await createCloudSnapshot(service, vmId, "cloud-rule-off", labels, false);
    expect(response.status).toBe(201);
    const { id } = await response.json<{ id: string }>();

    const bob = await as("user_bob");
    const deleted = await h.request("/v1/snapshot-creations/by-key/cancel", { ...bob, "idempotency-key": "cloud-rule-off" }, { method: "POST", body: { expectedSnapshotId: id } });
    expect(deleted.status).toBe(200);
    expect(await deleted.json()).toMatchObject({ state: "cancelled", id });
    expect(h.upstream.snapshots.size).toBe(0);
  });
});


describe("Cloud VM creations", () => {
  const digest = async (value: unknown) =>
    Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(JSON.stringify(value)))), (b) => b.toString(16).padStart(2, "0")).join("");

  it("hides pending Cloud VM creations from teammates and team API keys and refuses reconcile and cancel", async () => {
    const amy = await as("user_amy");
    h.recordFault.before = 1;
    const unkeyed = await h.request("/v1/vms", amy, { method: "POST", body: { displayName: "amy-cloud-pending", labels: cloudOf("user_amy") } });
    expect(unkeyed.status).toBe(503);
    const { creationKey } = await unkeyed.json<{ creationKey: string }>();

    h.recordFault.before = 1;
    const keyed = await h.request("/v1/vms", { ...amy, "idempotency-key": "cloud-vm-pending" }, { method: "POST", body: { displayName: "amy-cloud-keyed", labels: cloudOf("user_amy") } });
    expect(keyed.status).toBe(503);

    const bob = await as("user_bob");
    const teamKey = bearer(await h.addKey(TEAM, ["vm:read", "vm:write"]));
    const before = h.upstreamRequests.length;
    const upstreamBefore = h.upstream.vms.size;
    for (const caller of [bob, teamKey]) {
      expect(await (await h.request("/v1/vm-creations", caller)).json()).toMatchObject({ items: [] });
      expect(await (await h.request("/v1/vm-creations?state=pending", caller)).json()).toMatchObject({ items: [] });
      for (const key of [creationKey, "cloud-vm-pending"]) {
        expect((await h.request("/v1/vm-creations/by-key", { ...caller, "idempotency-key": key })).status).toBe(404);
        expect((await h.request("/v1/vm-creations/by-key/reconcile", { ...caller, "idempotency-key": key }, { method: "POST" })).status).toBe(404);
        expect((await h.request("/v1/vm-creations/by-key/cancel", { ...caller, "idempotency-key": key }, { method: "POST" })).status).toBe(404);
      }
    }
    expect(h.upstreamRequests).toHaveLength(before);
    expect(h.upstream.vms.size).toBe(upstreamBefore);

    expect(await (await h.request("/v1/vm-creations?state=pending", amy)).json()).toMatchObject({ items: [{ creationKey, state: "pending" }] });
    expect((await h.request("/v1/vm-creations/by-key", { ...amy, "idempotency-key": "cloud-vm-pending" })).status).toBe(200);
  });

  it("hides committed, deleted, and cancelled Cloud VM creation receipts from teammates and team API keys", async () => {
    const amy = await as("user_amy");
    const created = await h.request("/v1/vms", { ...amy, "idempotency-key": "cloud-vm-committed" }, { method: "POST", body: { displayName: "amy-cloud-committed", labels: cloudOf("user_amy") } });
    expect(created.status).toBe(201);

    h.recordFault.before = 1;
    expect((await h.request("/v1/vms", { ...amy, "idempotency-key": "cloud-vm-cancelled" }, { method: "POST", body: { displayName: "amy-cloud-cancelled", labels: cloudOf("user_amy") } })).status).toBe(503);
    expect((await h.request("/v1/vm-creations/by-key/cancel", { ...amy, "idempotency-key": "cloud-vm-cancelled" }, { method: "POST" })).status).toBe(200);

    const bob = await as("user_bob");
    const teamKey = bearer(await h.addKey(TEAM, ["vm:read", "vm:write"]));
    const before = h.upstreamRequests.length;
    for (const caller of [bob, teamKey]) {
      for (const key of ["cloud-vm-committed", "cloud-vm-cancelled"]) {
        expect((await h.request("/v1/vm-creations/by-key", { ...caller, "idempotency-key": key })).status).toBe(404);
        expect((await h.request("/v1/vm-creations/by-key/reconcile", { ...caller, "idempotency-key": key }, { method: "POST" })).status).toBe(404);
        expect((await h.request("/v1/vm-creations/by-key/cancel", { ...caller, "idempotency-key": key }, { method: "POST" })).status).toBe(404);
      }
    }
    expect(h.upstreamRequests).toHaveLength(before);

    const committed = await (await h.request("/v1/vm-creations/by-key", { ...amy, "idempotency-key": "cloud-vm-committed" })).json<{ id: string; state: string }>();
    expect(committed).toMatchObject({ state: "committed" });
    expect(await (await h.request("/v1/vm-creations/by-key", { ...amy, "idempotency-key": "cloud-vm-cancelled" })).json()).toMatchObject({ state: "deleted", cancellation: "completed" });

    expect((await h.request(`/v1/vms/${committed.id}`, amy, { method: "DELETE" })).status).toBe(204);
    for (const caller of [bob, teamKey]) {
      expect((await h.request("/v1/vm-creations/by-key", { ...caller, "idempotency-key": "cloud-vm-committed" })).status).toBe(404);
    }
    expect(await (await h.request("/v1/vm-creations/by-key", { ...amy, "idempotency-key": "cloud-vm-committed" })).json()).toMatchObject({ state: "deleted", id: committed.id });
  });

  it("hides capturing and snapshotted Cloud fork creations from teammates and team API keys", async () => {
    const amy = await as("user_amy");
    const { vmId } = h.addVm(TEAM, "running", cloudOf("user_amy"));
    h.upstream.faults.lostSnapshotResponses = 1;
    expect((await h.request(`/v1/vms/${vmId}/fork`, { ...amy, "idempotency-key": "cloud-fork-capturing" }, { method: "POST", body: { displayName: "amy-cloud-fork", labels: cloudOf("user_amy") } })).status).toBe(503);

    const bob = await as("user_bob");
    const teamKey = bearer(await h.addKey(TEAM, ["vm:read", "vm:write"]));
    const before = h.upstreamRequests.length;
    for (const caller of [bob, teamKey]) {
      expect((await h.request("/v1/vm-creations/by-key", { ...caller, "idempotency-key": "cloud-fork-capturing" })).status).toBe(404);
      expect((await h.request("/v1/vm-creations/by-key/reconcile", { ...caller, "idempotency-key": "cloud-fork-capturing" }, { method: "POST" })).status).toBe(404);
      expect((await h.request("/v1/vm-creations/by-key/cancel", { ...caller, "idempotency-key": "cloud-fork-capturing" }, { method: "POST" })).status).toBe(404);
    }
    expect(h.upstreamRequests).toHaveLength(before);
    expect((await h.request("/v1/vm-creations/by-key", { ...amy, "idempotency-key": "cloud-fork-capturing" })).status).toBe(200);

    const storage = memoryLedgerStorage(), ledger = new TenantLedger(storage);
    const local = await makeHarness({ limits: memoryLimitsLayer(() => storage) });
    try {
      local.addMember(TEAM, "user_amy");
      local.addMember(TEAM, "user_bob");
      const { snapshotId } = local.s3a.addSnapshot(TEAM, { labels: cloudOf("user_amy") });
      const key = newVmCreationKey(), scoped = await digest(["key", key]);
      const generated = { key, cursor: "a".repeat(64), scope: "tenant", createdBy: "user:user_amy", createdAt: "2026-12-24T00:00:00.000Z", displayName: "amy-snapshotted", labels: cloudOf("user_amy"), operation: "fork" as const };
      await ledger.begin(scoped, "fork-fp", 0, undefined, generated);
      await ledger.advance(scoped, { phase: "snapshotted", snapshotId }, 1);

      const localAmy = { ...bearer(await local.sessionToken("user_amy")), "x-cmux-team-id": TEAM };
      const localBob = { ...bearer(await local.sessionToken("user_bob")), "x-cmux-team-id": TEAM };
      const localKey = bearer(await local.addKey(TEAM, ["vm:read", "vm:write"]));
      for (const caller of [localBob, localKey]) {
        expect(await (await local.request("/v1/vm-creations", caller)).json()).toMatchObject({ items: [] });
        expect((await local.request("/v1/vm-creations/by-key", { ...caller, "idempotency-key": key })).status).toBe(404);
      }
      expect((await local.request("/v1/vm-creations/by-key", { ...localAmy, "idempotency-key": key })).status).toBe(200);
    } finally {
      await local.dispose();
    }
  });

  it("restores team-wide VM creation access when CMUX_VM_CLOUD_CREATOR_RULE=off", async () => {
    await h.dispose();
    h = await makeHarness({ cloudCreatorRule: false });
    h.addMember(TEAM, "user_amy");
    h.addMember(TEAM, "user_bob");
    const amy = await as("user_amy");
    const created = await h.request("/v1/vms", { ...amy, "idempotency-key": "cloud-vm-rule-off" }, { method: "POST", body: { displayName: "amy-cloud", labels: cloudOf("user_amy") } });
    expect(created.status).toBe(201);

    const bob = await as("user_bob");
    const status = await h.request("/v1/vm-creations/by-key", { ...bob, "idempotency-key": "cloud-vm-rule-off" });
    expect(status.status).toBe(200);
    expect(await status.json()).toMatchObject({ state: "committed" });
  });
});
