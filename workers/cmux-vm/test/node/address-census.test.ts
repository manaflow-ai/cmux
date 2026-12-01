/**
 * Lane cloud-control-plane-users, gap 1: on 2026-11-28 a /24 private network on the provider account (the Slack bot's)
 * was 254/254, 245 of them paused VMs, and nothing counted it. Leo: "We should ensure new users can start Cloud chats reliably even when we're
 * running hundreds of agents ourselves." The census counts every address the account holds, ours vs customers', per
 * network, and alerts at 80%.
 */
import { Effect, Redacted } from "effect";
import { expect, it } from "vitest";
import { addressCensus, ALERT_RATIO, censusLogLines, ownerOf, parseDefaultNetworkAddresses, usableAddresses } from "../../src/upstream/address-census.ts";

const NOW = Date.parse("2026-11-29T01:00:00Z");
const OURS = "d13acd51-0000-0000-0000-000000000000";

interface Net { vpcId: string; vpcSlug: string; cidr: string; ipv4: string }
interface Vm { id: string; state: string; metadata: Record<string, string>; networks?: Net[] }
const vm = (n: number, state: string, metadata: Record<string, string>, networks?: Net[]): Vm => ({ id: `up-${n}`, state, metadata, ...(networks ? { networks } : {}) });
/** `count` VMs in one network, addresses from `base` (a /24's first three octets) on, spilling into the next /24 at 254. */
const members = (from: number, count: number, net: Omit<Net, "ipv4">, base: [number, number, number], state = "paused"): Vm[] =>
  Array.from({ length: count }, (_, i) => {
    const third = base[2] + Math.floor(i / 254), host = (i % 254) + 1;
    return vm(from + i, state, { cmux_env: "production", cmux_tenant: "team_n" }, [{ ...net, ipv4: `${base[0]}.${base[1]}.${third}.${host}` }]);
  });

const provider = (vms: Vm[], failing: ReadonlySet<string> = new Set()) => {
  const fetch = async (request: Request) => {
    const url = new URL(request.url);
    if (failing.has(url.pathname)) return new Response(null, { status: 500 });
    if (url.pathname === "/v5/vms") {
      const offset = Number(url.searchParams.get("offset") ?? 0), limit = Number(url.searchParams.get("limit") ?? 50);
      const count = (state: string) => vms.filter((x) => x.state === state).length;
      return Response.json({
        vms: vms.slice(offset, offset + limit), totalCount: vms.length, runningCount: count("running"), startingCount: count("starting"),
        pausedCount: count("paused"), pausingCount: count("pausing"), stoppedCount: count("stopped"),
      });
    }
    return new Response(null, { status: 404 });
  };
  return { baseUrl: "https://provider.test", apiKey: Redacted.make("key"), environment: "production" as const, fetch };
};

/** The 2026-11-28 production shape: 245 paused + 9 running = 254 on the default /24, plus stopped VMs that hold none. */
const fullDefault = (): Vm[] => {
  const vms: Vm[] = [];
  let n = 0;
  for (let i = 0; i < 200; i += 1) vms.push(vm(n++, "paused", { cmux_env: "production", cmux_tenant: OURS }));
  for (let i = 0; i < 45; i += 1) vms.push(vm(n++, "paused", { cmux_env: "production", cmux_tenant: `team_${i}` }));
  for (let i = 0; i < 6; i += 1) vms.push(vm(n++, "running", { cmux_env: "production", cmux_tenant: `team_${i}` }));
  for (let i = 0; i < 3; i += 1) vms.push(vm(n++, "running", { agent: "slack-bot" }));
  for (let i = 0; i < 4; i += 1) vms.push(vm(n++, "stopped", { cmux_env: "production", cmux_tenant: "team_0" }));
  return vms;
};

it("counts a full shared network, splits ours from customers', and alerts", async () => {
  const census = await Effect.runPromise(addressCensus(provider(fullDefault()), { nowMs: NOW, internalTenants: [OURS], defaultNetworkAddresses: 254 }));
  expect(census.account).toMatchObject({ total: 258, running: 9, paused: 245, stopped: 4, holding: 254 });
  expect(census.owners).toEqual({ internal: 203, customer: 51, internalPaused: 200, customerPaused: 45, listed: 258, complete: true });
  expect(census.networks).toEqual([{ id: "default", slug: null, cidr: null, capacity: 254, held: 254, ratio: 1 }]);
  expect(census.alerts.map((x) => x.id)).toEqual(["default"]);
  const lines = censusLogLines(census, "production");
  expect(lines.map((x) => [x.level, JSON.parse(x.line).event])).toEqual([["log", "cmux_vm_address_census"], ["error", "cmux_vm_address_alert"]]);
  expect(JSON.parse(lines[1]!.line)).toMatchObject({ network: "default", held: 254, capacity: 254, internal_paused: 200, customer_paused: 45 });
});

// Production 2026-12-01 09:2xZ: the provider listed 355 members in the company mesh (10.135.208.0/20, 227 in its first
// /24, 128 in the next) while the old census read 6 from `ips?limit=1` `totalCount`; and the Slack bot's /16 held 253
// of the 254 its provider fills, all in one /24.
it("counts members per network from the VM listing: a /20 mesh by its whole range, another network by its full /24", async () => {
  const mesh = { vpcId: "vpc_mesh", vpcSlug: "cmux-mesh-production-mesh-x", cidr: "10.135.208.0/20" };
  const bot = { vpcId: "vpc_bot", vpcSlug: "rcs-bot", cidr: "10.166.0.0/16" };
  const vms = [...members(0, 355, mesh, [10, 135, 208]), ...members(1000, 254, bot, [10, 166, 100], "stopped"), vm(2000, "running", {})];
  const census = await Effect.runPromise(addressCensus(provider(vms), { nowMs: NOW, internalTenants: [OURS] }));
  expect(census.networks).toEqual([
    { id: "vpc_mesh", slug: "cmux-mesh-production-mesh-x", cidr: "10.135.208.0/20", capacity: 4094, held: 355, ratio: 0.087 },
    { id: "vpc_bot", slug: "rcs-bot", cidr: "10.166.100.0/24", capacity: 254, held: 254, ratio: 1 },
  ]);
  expect(census.networksComplete).toBe(true);
  expect(census.alerts.map((x) => x.id)).toEqual(["vpc_bot"]);
  expect(JSON.parse(censusLogLines(census, "production")[1]!.line)).toMatchObject({ network: "vpc_bot", slug: "rcs-bot", cidr: "10.166.100.0/24", held: 254 });
});

it("reads past 2,000 VMs (the account held 3,597)", async () => {
  const mesh = { vpcId: "vpc_m", vpcSlug: "cmux-mesh-m", cidr: "10.40.0.0/20" };
  const census = await Effect.runPromise(addressCensus(provider([...fullDefault(), ...members(5000, 3400, mesh, [10, 40, 0])]), { nowMs: NOW, internalTenants: [] }));
  expect(census.owners?.complete).toBe(true);
  expect(census.networks?.find((x) => x.id === "vpc_m")?.held).toBe(3400);
});

it("alerts at the threshold, not below it", async () => {
  const at = Math.ceil(254 * ALERT_RATIO);
  const make = (count: number) => Array.from({ length: count }, (_, n) => vm(n, "running", { cmux_env: "production", cmux_tenant: "team_x" }));
  const below = await Effect.runPromise(addressCensus(provider(make(at - 1)), { nowMs: NOW, internalTenants: [], defaultNetworkAddresses: 254 }));
  const over = await Effect.runPromise(addressCensus(provider(make(at)), { nowMs: NOW, internalTenants: [], defaultNetworkAddresses: 254 }));
  expect(below.alerts).toEqual([]);
  expect(over.alerts.map((x) => x.held)).toEqual([at]);
});

it("reports a failed read as unknown, never as an empty account", async () => {
  const census = await Effect.runPromise(addressCensus(provider(fullDefault(), new Set(["/v5/vms"])), { nowMs: NOW, internalTenants: [OURS] }));
  expect(census).toMatchObject({ account: null, owners: null, networks: null, networksComplete: false, alerts: [] });
});

it("reads usable addresses and owners", () => {
  expect(usableAddresses("10.0.0.0/24")).toBe(254);
  expect(usableAddresses("10.0.0.0/20")).toBe(4094);
  expect(usableAddresses("fd00::/64")).toBeNull();
  expect([parseDefaultNetworkAddresses(undefined), parseDefaultNetworkAddresses("254"), parseDefaultNetworkAddresses("0"), parseDefaultNetworkAddresses("x")]).toEqual([undefined, 254, undefined, undefined]);
  const internal = new Set([OURS]);
  expect(ownerOf({ cmux_env: "production", cmux_tenant: OURS }, "production", internal)).toBe("internal");
  expect(ownerOf({ cmux_env: "production", cmux_tenant: "team_a" }, "production", internal)).toBe("customer");
  expect(ownerOf({ cmux_env: "staging", cmux_tenant: "team_a" }, "production", internal)).toBe("internal");
  expect(ownerOf({}, "production", internal)).toBe("internal");
});
