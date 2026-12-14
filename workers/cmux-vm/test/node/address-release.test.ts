/**
 * RFD 0250, paused-VM address release (cmux-platform#2854). Leo: "Ok well we can't be letting important rfds like that
 * take breaks unless I put in fleet wide pauses, esp when this is stuff that materially improves the app". A mesh VM
 * paused past the threshold gives its private-network address back (it holds none in the census); a member VM awake
 * with no network is put back at its recorded address, or a fresh one when that address was taken.
 */
import { Effect, Redacted, Schema } from "effect";
import { expect, it } from "vitest";
import { parseAddressRelease, releasePausedAddresses, type MemberNetwork } from "../../src/upstream/address-release.ts";
import { orphanSlug } from "../../src/upstream/orphan-sweep.ts";

const NOW = Date.parse("2026-12-01T08:00:00Z");
const minutesAgo = (m: number) => new Date(NOW - m * 60_000).toISOString();
const id = (n: number) => `vm_${String(n).padStart(26, "0")}`;
const NET = "vpc-mesh-a";
const PutBody = Schema.Struct({ networks: Schema.Array(Schema.Struct({ vpc: Schema.String, ipv4: Schema.optional(Schema.String) })) });

interface Attachment { vpc: string; ipv4: string | null }
interface Listed {
  id: string;
  slug: string | null;
  state: string;
  createdAt: string;
  updatedAt: string;
  lastNetworkActivity: string | null;
  metadata: Record<string, string>;
  vpcs: Attachment[];
}
const ours = (n: number, over: Partial<Listed> = {}): Listed => ({
  id: `up-${n}`, slug: orphanSlug("staging", id(n)), state: "paused", createdAt: minutesAgo(600), updatedAt: minutesAgo(120), lastNetworkActivity: minutesAgo(120),
  metadata: { cmux_id: id(n), cmux_env: "staging", cmux_tenant: "team_alpha" }, vpcs: [{ vpc: NET, ipv4: `10.20.0.${n}` }],
  ...over,
});
const member = (n: number, ipv4: string | null = `10.20.0.${n}`): [string, MemberNetwork] => [id(n), { tenantId: "team_alpha", network: NET, ipv4 }];

const provider = (vms: Listed[]) => {
  const live = new Map(vms.map((vm) => [vm.id, vm]));
  const puts: Array<{ id: string; body: unknown }> = [];
  const reread = new Map<string, Partial<Listed>>();
  const fetch = async (request: Request) => {
    const url = new URL(request.url);
    if (request.method === "GET" && url.pathname === "/v5/vms") {
      const offset = Number(url.searchParams.get("offset") ?? 0), limit = Number(url.searchParams.get("limit") ?? 50);
      return Response.json({ vms: [...live.values()].slice(offset, offset + limit) });
    }
    const one = /^\/v5\/vms\/([^/]+)$/.exec(url.pathname);
    if (one && request.method === "GET") {
      const vm = live.get(decodeURIComponent(one[1]!));
      return vm ? Response.json({ ...vm, ...reread.get(vm.id) }) : Response.json({ code: "NOT_FOUND" }, { status: 404 });
    }
    const nets = /^\/v5\/vms\/([^/]+)\/networks$/.exec(url.pathname);
    if (nets && request.method === "PUT") {
      const vmId = decodeURIComponent(nets[1]!);
      const vm = live.get(vmId);
      if (!vm) return Response.json({ code: "NOT_FOUND" }, { status: 404 });
      const body = Schema.decodeUnknownSync(PutBody)(await request.json());
      puts.push({ id: vmId, body });
      const first = body.networks[0];
      if (first === undefined) {
        vm.vpcs = [];
        return Response.json({ id: vmId, vpcs: [] });
      }
      const taken = first.ipv4 !== undefined && [...live.values()].some((o) => o.id !== vmId && o.vpcs.some((a) => a.vpc === first.vpc && a.ipv4 === first.ipv4));
      if (taken) return Response.json({ message: "address in use" }, { status: 409 });
      vm.vpcs = [{ vpc: first.vpc, ipv4: first.ipv4 ?? "10.20.0.200" }];
      return Response.json({ id: vmId, vpcs: vm.vpcs });
    }
    return new Response(null, { status: 500 });
  };
  return { live, puts, reread, config: { baseUrl: "https://provider.test", apiKey: Redacted.make("key"), environment: "staging" as const, fetch } };
};

const run = (p: ReturnType<typeof provider>, members: Array<[string, MemberNetwork]>, mode = "60", dryRun = false) =>
  Effect.runPromise(releasePausedAddresses(p.config, { nowMs: NOW, mode: parseAddressRelease(mode), members: () => Effect.succeed(new Map(members)), dryRun }));

it("parses the flag: off by default, reattach only, or a release threshold of at least 5 minutes", () => {
  expect(parseAddressRelease(undefined)).toEqual({ reattach: false, releaseAfterPausedMinutes: null });
  expect(parseAddressRelease("off")).toEqual({ reattach: false, releaseAfterPausedMinutes: null });
  expect(parseAddressRelease("4")).toEqual({ reattach: false, releaseAfterPausedMinutes: null });
  expect(parseAddressRelease("reattach")).toEqual({ reattach: true, releaseAfterPausedMinutes: null });
  expect(parseAddressRelease("30")).toEqual({ reattach: true, releaseAfterPausedMinutes: 30 });
});

it("releases only mesh member VMs paused past the threshold; a paused VM then holds no address", async () => {
  const p = provider([
    ours(1), // paused 2 h, member: released
    ours(2, { updatedAt: minutesAgo(10), lastNetworkActivity: minutesAgo(10) }), // paused 10 min: kept
    ours(3), // not a member (no mesh row): never touched
    ours(4, { state: "running" }), // running: kept
    ours(5, { metadata: { cmux_id: id(5), cmux_env: "production" } }), // another environment
    ours(6, { vpcs: [{ vpc: "vpc-other", ipv4: "10.30.0.6" }] }), // on a network that is not its mesh: never touched
  ]);
  const report = await run(p, [member(1), member(2), member(4), member(5), member(6)]);
  expect(report.released).toEqual(["up-1"]);
  expect(report.candidates.map((c) => c.cmuxId)).toEqual([id(1)]);
  expect(p.puts).toEqual([{ id: "up-1", body: { networks: [] } }]);
  expect(p.live.get("up-1")!.vpcs).toEqual([]);
  expect(p.live.get("up-3")!.vpcs).toHaveLength(1);
});

it("keeps a VM the re-read finds resumed since the listing", async () => {
  const p = provider([ours(1)]);
  p.reread.set("up-1", { state: "running" });
  const report = await run(p, [member(1)]);
  expect(report).toMatchObject({ released: [], kept: ["up-1"] });
  expect(p.puts).toEqual([]);
});

it("does nothing with the flag off, and releases nothing in reattach mode", async () => {
  const off = provider([ours(1)]);
  expect(await run(off, [member(1)], "off")).toMatchObject({ listed: 0, released: [] });
  expect(off.puts).toEqual([]);
  const reattach = provider([ours(1)]);
  expect(await run(reattach, [member(1)], "reattach")).toMatchObject({ listed: 1, candidates: [], released: [] });
  expect(reattach.puts).toEqual([]);
});

it("puts a running member VM with no network back at its recorded address, a fresh one when it was taken", async () => {
  const p = provider([
    ours(1, { state: "running", vpcs: [] }), // address free: back at 10.20.0.1
    ours(2, { state: "running", vpcs: [] }), // its address 10.20.0.2 is now VM 3's: fresh address
    ours(3, { state: "running", vpcs: [{ vpc: NET, ipv4: "10.20.0.2" }] }),
  ]);
  const report = await run(p, [member(1), member(2), member(3, "10.20.0.2")], "reattach");
  expect(report.healed).toEqual(["up-1", "up-2"]);
  expect(p.live.get("up-1")!.vpcs).toEqual([{ vpc: NET, ipv4: "10.20.0.1" }]);
  expect(p.live.get("up-2")!.vpcs).toEqual([{ vpc: NET, ipv4: "10.20.0.200" }]);
});

it("lists and reports only on a dry run", async () => {
  const p = provider([ours(1)]);
  const report = await run(p, [member(1)], "60", true);
  expect(report.candidates).toHaveLength(1);
  expect(report.released).toEqual([]);
  expect(p.puts).toEqual([]);
});

it("clears the member's held mark before each release, and releases nothing when the clear fails", async () => {
  const order: string[] = [];
  const p = provider([ours(1), ours(2)]);
  const report = await Effect.runPromise(releasePausedAddresses(p.config, {
    nowMs: NOW, mode: parseAddressRelease("60"), members: () => Effect.succeed(new Map([member(1), member(2)])), dryRun: false,
    beforeRelease: (vm) => vm.cmuxId === id(2)
      ? Effect.fail("down")
      : Effect.sync(() => { order.push(`clear ${vm.cmuxId} ${p.puts.length}`); }),
  }));
  expect(order).toEqual([`clear ${id(1)} 0`]);
  expect(report).toMatchObject({ released: ["up-1"], failed: ["up-2"] });
  expect(p.puts).toEqual([{ id: "up-1", body: { networks: [] } }]);
});
