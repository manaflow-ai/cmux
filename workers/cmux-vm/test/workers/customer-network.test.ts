/**
 * RFD 0250, the /20 customer network (cmux-platform#2855). Leo: "Ok well we can't be letting important rfds like that
 * take breaks unless I put in fleet wide pauses, esp when this is stuff that materially improves the app". With
 * CMUX_VM_CUSTOMER_NETWORK set, a customer's create joins that /20 at the provider's create; an internal tenant's
 * joins none, a mesh create keeps its mesh's network, and unset (the default) no create names a network.
 */
import { afterEach, expect, it } from "vitest";
import { ALL_SCOPES, bearer } from "../support/endpoints.ts";
import { makeHarness, type HarnessOptions } from "../support/harness.ts";
import { parseCustomerNetwork } from "../../src/upstream/live-create.ts";

type Harness = Awaited<ReturnType<typeof makeHarness>>;
const CUSTOMER = "team_alpha";
const INTERNAL = "team_bravo";
const NET = "vpc-customer-20";

let h: Harness | undefined;
afterEach(async () => { await h?.dispose(); h = undefined; });

const record = (v: unknown): Record<string, unknown> => (typeof v === "object" && v !== null ? Object.fromEntries(Object.entries(v)) : {});
const harness = async (options: HarnessOptions = {}) => {
  h = await makeHarness(options);
  h.mesh.vpcs.set(NET, { id: NET, cidr: "10.128.0.0/20" });
  return h;
};
const on = { customerNetwork: { id: NET, internalTenants: new Set([INTERNAL]) } };
const createAs = async (t: Harness, tenant: string, body: unknown = {}) => {
  const key = await t.addKey(tenant, ALL_SCOPES);
  const made = await t.request("/v1/vms", bearer(key), { method: "POST", body });
  expect(made.status).toBe(201);
  return { key, vmId: String(record(await made.json())["id"]) };
};
const sentNetworks = (t: Harness) => t.upstream.callsTo("POST", /^\/v5\/vms$/).map((call) => record(call.json)["networks"]);
const upstreamIdOf = (t: Harness, cmuxId: string) => String(t.resources.find((row) => row.cmuxId === cmuxId)?.upstreamId);

it("parses CMUX_VM_CUSTOMER_NETWORK: unset, empty or malformed is off", () => {
  expect(parseCustomerNetwork(undefined)).toBeNull();
  expect(parseCustomerNetwork("  ")).toBeNull();
  expect(parseCustomerNetwork("vpc a/20")).toBeNull();
  expect(parseCustomerNetwork(" vpc-customer-20 ")).toBe("vpc-customer-20");
});

it("puts a customer's create on the customer network in the provider create", async () => {
  const t = await harness(on);
  const { vmId } = await createAs(t, CUSTOMER);
  expect(sentNetworks(t)).toEqual([[{ vpc: NET }]]);
  expect(t.mesh.vmNetworks.get(upstreamIdOf(t, vmId))).toBe(NET);
  // A plain create on the customer network is not a mesh member.
  expect(t.mesh.store.members).toEqual([]);
});

it("keeps an internal tenant's create off the customer network", async () => {
  const t = await harness(on);
  await createAs(t, INTERNAL);
  expect(sentNetworks(t)).toEqual([undefined]);
});

it("names no network with the flag off", async () => {
  const t = await harness();
  await createAs(t, CUSTOMER);
  expect(sentNetworks(t)).toEqual([undefined]);
  expect(t.mesh.vmNetworks.size).toBe(0);
});

it("keeps a mesh create on its mesh's network", async () => {
  const t = await harness(on);
  const key = await t.addKey(CUSTOMER, ALL_SCOPES);
  const made = await t.request("/v1/meshes", bearer(key), { method: "POST", body: {} });
  expect(made.status).toBe(201);
  const meshId = String(record(await made.json())["id"]);
  const meshNetwork = upstreamIdOf(t, meshId);
  const vm = await t.request("/v1/vms", bearer(key), { method: "POST", body: { meshId } });
  expect(vm.status).toBe(201);
  expect(sentNetworks(t)).toEqual([[{ vpc: meshNetwork }]]);
  expect(meshNetwork).not.toBe(NET);
});
