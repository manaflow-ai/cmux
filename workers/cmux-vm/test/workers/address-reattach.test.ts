/**
 * RFD 0250, paused-VM address release (cmux-platform#2854). Leo: "Ok well we can't be letting important rfds like that
 * take breaks unless I put in fleet wide pauses, esp when this is stuff that materially improves the app". The cron
 * detaches a long-paused mesh VM from its network; a resume or start puts it back before the provider's start, at its
 * recorded address when free, so it is reachable at the same address once it runs.
 */
import { afterEach, expect, it } from "vitest";
import { Schema } from "effect";
import { ALL_SCOPES, bearer } from "../support/endpoints.ts";
import { makeHarness } from "../support/harness.ts";

let h: Awaited<ReturnType<typeof makeHarness>> | undefined;
afterEach(async () => { await h?.dispose(); h = undefined; });

/** A paused mesh member VM whose address the cron released (no network on the provider, the member row kept). */
const released = async (reattachAddresses: boolean, ownershipFindWaits?: () => Promise<void>) => {
  h = await makeHarness({ mesh: { reattachAddresses }, ...(ownershipFindWaits === undefined ? {} : { ownershipFindWaits }) });
  const key = await h.addKey("team_alpha", ALL_SCOPES);
  const made = await h.request("/v1/meshes", bearer(key), { method: "POST", body: {} });
  expect(made.status).toBe(201);
  const mesh = Schema.decodeUnknownSync(Schema.Struct({ id: Schema.String }))(await made.json());
  const vm = h.addVm("team_alpha", "paused");
  expect((await h.request(`/v1/meshes/${mesh.id}/vms/${vm.vmId}`, bearer(key), { method: "PUT" })).status).toBe(200);
  const vpc = h.mesh.vmNetworks.get(vm.upstreamId)!;
  const recorded = h.mesh.store.members.find((m) => m.vmId === vm.vmId)!.ipv4!;
  const upstream = h.upstream.vms.get(vm.upstreamId)!;
  upstream.vpcs = [];
  h.mesh.vmNetworks.delete(vm.upstreamId);
  return { h, key, vm, vpc, recorded, upstream };
};

it.each(["resume", "start"])("%s puts a released VM back on its mesh at its recorded address", async (route) => {
  const f = await released(true);
  const before = f.h.upstreamRequests.length;
  const response = await f.h.request(`/v1/vms/${f.vm.vmId}/${route}`, bearer(f.key), { method: "POST" });
  expect(response.status).toBe(200);
  const calls = f.h.upstreamRequests.slice(before).map((c) => `${c.method} ${c.path}`);
  expect(calls).toContain(`PUT /v5/vms/${f.vm.upstreamId}/networks`);
  expect(calls.some((c) => c.startsWith(`POST /v5/vms/${f.vm.upstreamId}/start`))).toBe(true);
  expect(f.upstream.vpcs).toEqual([{ vpc: f.vpc, vpcId: f.vpc, ipv4: f.recorded }]);
  expect(f.h.mesh.store.members.find((m) => m.vmId === f.vm.vmId)?.ipv4).toBe(f.recorded);
});

it("takes a fresh address when the recorded one was taken meanwhile, and records it", async () => {
  const f = await released(true);
  const other = f.h.addVm("team_alpha", "running");
  f.h.upstream.vms.get(other.upstreamId)!.vpcs = [{ vpc: f.vpc, ipv4: f.recorded }];
  const response = await f.h.request(`/v1/vms/${f.vm.vmId}/resume`, bearer(f.key), { method: "POST" });
  expect(response.status).toBe(200);
  const fresh = f.upstream.vpcs?.[0]?.ipv4;
  expect(fresh).toBeTruthy();
  expect(fresh).not.toBe(f.recorded);
  expect(f.h.mesh.store.members.find((m) => m.vmId === f.vm.vmId)?.ipv4).toBe(fresh);
});

it("sends nothing to the network when the VM is still attached", async () => {
  const f = await released(true);
  f.upstream.vpcs = [{ vpc: f.vpc, ipv4: f.recorded }];
  const before = f.h.upstreamRequests.length;
  expect((await f.h.request(`/v1/vms/${f.vm.vmId}/resume`, bearer(f.key), { method: "POST" })).status).toBe(200);
  expect(f.h.upstreamRequests.slice(before).filter((c) => c.method === "PUT")).toEqual([]);
});

it("leaves start and resume as they were with the flag off", async () => {
  const f = await released(false);
  const before = f.h.upstreamRequests.length;
  expect((await f.h.request(`/v1/vms/${f.vm.vmId}/resume`, bearer(f.key), { method: "POST" })).status).toBe(200);
  expect(f.h.upstreamRequests.slice(before).filter((c) => c.path.endsWith("/networks"))).toEqual([]);
  expect(f.upstream.vpcs).toEqual([]);
});

it("reads the provider for the network once: a held VM's next start sends no read before its start", async () => {
  const f = await released(true);
  expect((await f.h.request(`/v1/vms/${f.vm.vmId}/start`, bearer(f.key), { method: "POST" })).status).toBe(200);
  expect(f.h.mesh.store.members.find((m) => m.vmId === f.vm.vmId)?.networkHeld).toBe(true);
  f.upstream.state = "paused";
  const before = f.h.upstreamRequests.length;
  expect((await f.h.request(`/v1/vms/${f.vm.vmId}/start`, bearer(f.key), { method: "POST" })).status).toBe(200);
  const calls = f.h.upstreamRequests.slice(before).map((c) => `${c.method} ${c.path}`);
  expect(calls.filter((c) => c === `GET /v5/vms/${f.vm.upstreamId}` || c.endsWith("/networks"))).toEqual([]);
  expect(calls.some((c) => c.startsWith(`POST /v5/vms/${f.vm.upstreamId}/start`))).toBe(true);
});

it("re-attaches again once the release sweep cleared the held mark", async () => {
  const f = await released(true);
  expect((await f.h.request(`/v1/vms/${f.vm.vmId}/start`, bearer(f.key), { method: "POST" })).status).toBe(200);
  const row = f.h.mesh.store.members.find((m) => m.vmId === f.vm.vmId)!;
  row.networkHeld = false;
  f.upstream.state = "paused";
  f.upstream.vpcs = [];
  f.h.mesh.vmNetworks.delete(f.vm.upstreamId);
  const before = f.h.upstreamRequests.length;
  expect((await f.h.request(`/v1/vms/${f.vm.vmId}/start`, bearer(f.key), { method: "POST" })).status).toBe(200);
  expect(f.h.upstreamRequests.slice(before).some((c) => c.method === "PUT" && c.path === `/v5/vms/${f.vm.upstreamId}/networks`)).toBe(true);
  expect(f.upstream.vpcs).toEqual([{ vpc: f.vpc, vpcId: f.vpc, ipv4: f.recorded }]);
});

it.each(["resume", "start"])("%s reads the member row beside the ownership read, once, and still re-attaches", async (route) => {
  let hold: Promise<void> | null = null;
  let release = () => {};
  const f = await released(true, () => hold ?? Promise.resolve());
  hold = new Promise<void>((resolve) => { release = resolve; });
  const reads = f.h.mesh.storeCallCountOf("memberForStart");
  const before = f.h.upstreamRequests.length;
  const answer = f.h.request(`/v1/vms/${f.vm.vmId}/${route}`, bearer(f.key), { method: "POST" });
  // The ownership read is held open: the member row is read meanwhile, and nothing is sent to the provider's network.
  await expect.poll(() => f.h.mesh.storeCallCountOf("memberForStart"), { timeout: 2000 }).toBe(reads + 1);
  expect(f.h.upstreamRequests.slice(before).filter((c) => c.path.endsWith("/networks") || c.path.includes("/start"))).toEqual([]);
  release();
  expect((await answer).status).toBe(200);
  expect(f.h.mesh.storeCallCountOf("memberForStart")).toBe(reads + 1);
  expect(f.upstream.vpcs).toEqual([{ vpc: f.vpc, vpcId: f.vpc, ipv4: f.recorded }]);
});

it("another team's start of a mesh VM is a 404 that sends nothing to its network", async () => {
  const f = await released(true);
  const other = await f.h.addKey("team_beta", ALL_SCOPES);
  const before = f.h.upstreamRequests.length;
  expect((await f.h.request(`/v1/vms/${f.vm.vmId}/start`, bearer(other), { method: "POST" })).status).toBe(404);
  expect(f.h.upstreamRequests.slice(before).filter((c) => c.path.includes(f.vm.upstreamId))).toEqual([]);
  expect(f.upstream.vpcs).toEqual([]);
});

const startSent = (f: Awaited<ReturnType<typeof released>>, before: number) =>
  f.h.upstreamRequests.slice(before).some((c) => c.method === "POST" && c.path.startsWith(`/v5/vms/${f.vm.upstreamId}/start`));

it.each(["resume", "start"])("%s sends the provider's start beside the re-attach, and answers only once the VM is back on its mesh", async (route) => {
  const f = await released(true);
  const held = f.h.mesh.holdVmAttaches();
  const before = f.h.upstreamRequests.length;
  let answered = false;
  const answer = f.h.request(`/v1/vms/${f.vm.vmId}/${route}`, bearer(f.key), { method: "POST" }).then((r) => { answered = true; return r; });
  await held.reached;
  // The attach is held open: the start is already sent (in series it waited for the attach), and nothing answers yet.
  await expect.poll(() => startSent(f, before), { timeout: 2000 }).toBe(true);
  expect(answered).toBe(false);
  held.release();
  expect((await answer).status).toBe(200);
  expect(f.upstream.vpcs).toEqual([{ vpc: f.vpc, vpcId: f.vpc, ipv4: f.recorded }]);
  expect(f.h.mesh.store.members.find((m) => m.vmId === f.vm.vmId)?.ipv4).toBe(f.recorded);
});

it("records a renumbered address before the start answers", async () => {
  const f = await released(true);
  const other = f.h.addVm("team_alpha", "running");
  f.h.upstream.vms.get(other.upstreamId)!.vpcs = [{ vpc: f.vpc, ipv4: f.recorded }];
  const held = f.h.mesh.holdVmAttaches();
  const answer = f.h.request(`/v1/vms/${f.vm.vmId}/resume`, bearer(f.key), { method: "POST" });
  await held.reached;
  held.release();
  expect((await answer).status).toBe(200);
  const fresh = f.upstream.vpcs?.[0]?.ipv4;
  expect(fresh).toBeTruthy();
  expect(fresh).not.toBe(f.recorded);
  expect(f.h.mesh.store.members.find((m) => m.vmId === f.vm.vmId)?.ipv4).toBe(fresh);
});

it("tries a re-attach that failed beside the start once more, against the running VM", async () => {
  const f = await released(true);
  f.h.mesh.failVmAttaches(503);
  const before = f.h.upstreamRequests.length;
  expect((await f.h.request(`/v1/vms/${f.vm.vmId}/start`, bearer(f.key), { method: "POST" })).status).toBe(200);
  const attaches = f.h.upstreamRequests.slice(before).filter((c) => c.method === "PUT" && c.path === `/v5/vms/${f.vm.upstreamId}/networks`);
  expect(attaches).toHaveLength(2);
  expect(f.upstream.state).toBe("running");
  expect(f.upstream.vpcs).toEqual([{ vpc: f.vpc, vpcId: f.vpc, ipv4: f.recorded }]);
});

it("fails the start when the re-attach fails twice: no answer claims a VM on its mesh that is not", async () => {
  const f = await released(true);
  f.h.mesh.failVmAttaches(503, 2);
  const response = await f.h.request(`/v1/vms/${f.vm.vmId}/start`, bearer(f.key), { method: "POST" });
  expect(response.status).toBeGreaterThanOrEqual(500);
  expect(f.upstream.vpcs).toEqual([]);
  expect(f.h.mesh.store.members.find((m) => m.vmId === f.vm.vmId)?.networkHeld).not.toBe(true);
});

it("answers a refused start as before, after letting the re-attach finish", async () => {
  const f = await released(true);
  f.h.upstream.fail("start", 409, 1);
  const response = await f.h.request(`/v1/vms/${f.vm.vmId}/start`, bearer(f.key), { method: "POST" });
  expect(response.status).toBe(409);
  expect(f.upstream.vpcs).toEqual([{ vpc: f.vpc, vpcId: f.vpc, ipv4: f.recorded }]);
});
