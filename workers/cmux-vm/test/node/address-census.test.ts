/**
 * Lane cloud-control-plane-users, gap 1: on 2026-11-28 a /24 private network on the provider account (the Slack bot's)
 * was 254/254, 245 of them paused VMs, and nothing counted it. Leo: "We should ensure new users can start Cloud chats reliably even when we're
 * running hundreds of agents ourselves." The census counts every address the account holds, ours vs customers', per
 * network, and alerts at 80%.
 */
import { Effect, Redacted } from "effect";
import { expect, it } from "vitest";
import { addressCensus, ALERT_RATIO, censusLogLines, ipv4Held, ownerOf, parseDefaultNetworkAddresses, usableAddresses } from "../../src/upstream/address-census.ts";

const NOW = Date.parse("2026-11-29T01:00:00Z");
const OURS = "d13acd51-0000-0000-0000-000000000000";

interface Vm { id: string; state: string; metadata: Record<string, string> }
const vm = (n: number, state: string, metadata: Record<string, string>): Vm => ({ id: `up-${n}`, state, metadata });

const provider = (vms: Vm[], vpcs: Array<{ id: string; cidr: string | null; reserved: number }>, failing: ReadonlySet<string> = new Set()) => {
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
    if (url.pathname === "/v5/vpcs") {
      const offset = Number(url.searchParams.get("offset") ?? 0), limit = Number(url.searchParams.get("limit") ?? 50);
      const page = vpcs.slice(offset, offset + limit).map(({ id, cidr }) => ({ id, slug: `slug-${id}`, cidr, cidrV6: "fd00::/64", createdAt: "2026-11-01T00:00:00Z" }));
      return Response.json({ vpcs: page, totalCount: vpcs.length });
    }
    const ips = /^\/v5\/vpcs\/([^/]+)\/ips$/u.exec(url.pathname);
    if (ips) {
      // As the provider answers (read 2026-12-01): every row at once whatever limit/offset say, each IPv4 holder twice
      // (its IPv4 row and its IPv6 row, both in the `ipv4` field), and totalCount counting both.
      const reserved = vpcs.find((x) => x.id === decodeURIComponent(ips[1]!))?.reserved ?? 0;
      const rows = Array.from({ length: reserved }, (_, n) => [
        { ipv4: `10.0.${Math.floor(n / 250)}.${(n % 250) + 1}`, owner: `vm-${n}` },
        { ipv4: `fd75:7a05:8be2::${n.toString(16)}`, owner: `vm-${n}` },
      ]).flat();
      return Response.json({ ips: rows, totalCount: rows.length });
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
  const census = await Effect.runPromise(addressCensus(provider(fullDefault(), []), { nowMs: NOW, internalTenants: [OURS], defaultNetworkAddresses: 254 }));
  expect(census.account).toMatchObject({ total: 258, running: 9, paused: 245, stopped: 4, holding: 254 });
  expect(census.owners).toEqual({ internal: 203, customer: 51, internalPaused: 200, customerPaused: 45, listed: 258, complete: true });
  expect(census.networks).toEqual([{ id: "default", slug: null, cidr: null, capacity: 254, held: 254, ratio: 1 }]);
  expect(census.alerts.map((x) => x.id)).toEqual(["default"]);
  const lines = censusLogLines(census, "production");
  expect(lines.map((x) => [x.level, JSON.parse(x.line).event])).toEqual([["log", "cmux_vm_address_census"], ["error", "cmux_vm_address_alert"]]);
  expect(JSON.parse(lines[1]!.line)).toMatchObject({ network: "default", held: 254, capacity: 254, internal_paused: 200, customer_paused: 45 });
});

it("counts every private network on the account, a full /24 among /20 meshes, and assumes no default network", async () => {
  const census = await Effect.runPromise(addressCensus(
    provider(fullDefault(), [
      { id: "vpc_bot", cidr: "10.166.100.0/24", reserved: 254 },
      { id: "vpc_mesh", cidr: "10.40.0.0/20", reserved: 30 },
      { id: "vpc_v6", cidr: null, reserved: 9 },
    ]),
    { nowMs: NOW, internalTenants: [OURS] },
  ));
  expect(census.networks).toEqual([
    { id: "vpc_bot", slug: "slug-vpc_bot", cidr: "10.166.100.0/24", capacity: 254, held: 254, ratio: 1 },
    { id: "vpc_mesh", slug: "slug-vpc_mesh", cidr: "10.40.0.0/20", capacity: 4094, held: 30, ratio: 0.007 },
  ]);
  expect(census.networksComplete).toBe(true);
  expect(census.alerts.map((x) => x.id)).toEqual(["vpc_bot"]);
  expect(JSON.parse(censusLogLines(census, "production")[1]!.line)).toMatchObject({ network: "vpc_bot", slug: "slug-vpc_bot", cidr: "10.166.100.0/24", held: 254 });
});

it("pages past the first 50 networks", async () => {
  const vpcs = Array.from({ length: 120 }, (_, n) => ({ id: `vpc_${n}`, cidr: "10.0.0.0/24", reserved: n === 119 ? 250 : 1 }));
  const census = await Effect.runPromise(addressCensus(provider([], vpcs), { nowMs: NOW, internalTenants: [] }));
  expect(census.networks).toHaveLength(120);
  expect(census.alerts.map((x) => x.id)).toEqual(["vpc_119"]);
});

it("alerts at the threshold, not below it", async () => {
  const at = Math.ceil(254 * ALERT_RATIO);
  const make = (count: number) => Array.from({ length: count }, (_, n) => vm(n, "running", { cmux_env: "production", cmux_tenant: "team_x" }));
  const below = await Effect.runPromise(addressCensus(provider(make(at - 1), []), { nowMs: NOW, internalTenants: [], defaultNetworkAddresses: 254 }));
  const over = await Effect.runPromise(addressCensus(provider(make(at), []), { nowMs: NOW, internalTenants: [], defaultNetworkAddresses: 254 }));
  expect(below.alerts).toEqual([]);
  expect(over.alerts.map((x) => x.held)).toEqual([at]);
});

it("reports a failed read as unknown, never as an empty account", async () => {
  const census = await Effect.runPromise(addressCensus(provider(fullDefault(), [], new Set(["/v5/vms", "/v5/vpcs"])), { nowMs: NOW, internalTenants: [OURS], defaultNetworkAddresses: 254 }));
  expect(census).toMatchObject({ account: null, owners: null, networks: null, alerts: [] });
  const noNetworks = await Effect.runPromise(addressCensus(provider(fullDefault(), [], new Set(["/v5/vpcs"])), { nowMs: NOW, internalTenants: [OURS], defaultNetworkAddresses: 254 }));
  expect((await Effect.runPromise(addressCensus(provider(fullDefault(), [], new Set(["/v5/vpcs"])), { nowMs: NOW, internalTenants: [OURS] }))).networks).toBeNull();
  expect(noNetworks.networks).toEqual([{ id: "default", slug: null, cidr: null, capacity: 254, held: 254, ratio: 1 }]);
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

it("counts a network's IPv4 holders, not the IPv6 rows the address list mixes in", async () => {
  // 2026-12-01, the Slack bot's network: totalCount 526 = 263 IPv4 + 263 IPv6 rows. A /24 at 130 holders is 51%, not full.
  const census = await Effect.runPromise(addressCensus(provider([], [{ id: "vpc_half", cidr: "10.166.100.0/24", reserved: 130 }]), { nowMs: NOW, internalTenants: [] }));
  expect(census.networks).toEqual([{ id: "vpc_half", slug: "slug-vpc_half", cidr: "10.166.100.0/24", capacity: 254, held: 130, ratio: 0.512 }]);
  expect(census.alerts).toEqual([]);
  expect(ipv4Held([{ ipv4: "10.0.0.1" }, { ipv4: "10.0.0.1" }, { ipv4: "fd75::1" }, { ipv4: null }, {}])).toBe(1);
});
