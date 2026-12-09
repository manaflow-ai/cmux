/**
 * A Cloud machine (role=cloud) is its creator's. The Cloud service key reaches every one of its team's (the platform
 * decides who shares a machine); a member's own session reaches only a machine labelled with them as its creator, or a
 * resource they made directly. Every other caller sees it as absent, on every VM operation and in every list.
 */
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { bearer, VM_ENDPOINTS, type VmEndpointCase } from "../support/endpoints.ts";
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
