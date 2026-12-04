/**
 * Leo, 2026-11-27 00:45Z: "why do we have so many staging ones?" The idle sweep deletes this environment's VMs that are
 * paused or stopped and have not run for 24 h, in every tenant, and nothing else (src/upstream/idle-sweep.ts).
 */
import { Effect, Redacted } from "effect";
import { expect, it } from "vitest";
import { IDLE_DELETE_MS, MAX_AGE_MS, sweepIdleVms } from "../../src/upstream/idle-sweep.ts";
import { orphanSlug } from "../../src/upstream/orphan-sweep.ts";

const NOW = Date.parse("2026-11-27T02:00:00Z");
const old = new Date(NOW - IDLE_DELETE_MS - 60_000).toISOString();
const recent = new Date(NOW - IDLE_DELETE_MS + 60_000).toISOString();
/** Made inside the maximum lifetime: only the idle rule could take it (and never does, being younger than 24 h). */
const young = new Date(NOW - MAX_AGE_MS + 60_000).toISOString();
const aged = new Date(NOW - MAX_AGE_MS - 60_000).toISOString();
const id = (n: number) => `vm_${String(n).padStart(26, "0")}`;

interface Listed {
  id: string;
  slug: string | null;
  state: string;
  createdAt: string;
  updatedAt: string;
  lastNetworkActivity: string | null;
  metadata: Record<string, string>;
}
const ours = (n: number, over: Partial<Listed> = {}, environment = "staging"): Listed => ({
  id: `up-${n}`, slug: orphanSlug(environment, id(n)), state: "paused", createdAt: old, updatedAt: old, lastNetworkActivity: old,
  metadata: { cmux_id: id(n), cmux_env: environment, cmux_tenant: `tenant-${n % 3}` },
  ...over,
});

const provider = (vms: Listed[], environment: "staging" | "production" = "staging") => {
  const live = new Map(vms.map((vm) => [vm.id, vm]));
  const deletes: string[] = [];
  /** A VM's state as the re-read right before a delete answers it (a start since the listing). */
  const reread = new Map<string, Partial<Listed>>();
  const fetch = async (request: Request) => {
    const url = new URL(request.url);
    if (request.method === "GET" && url.pathname === "/v5/vms") {
      const offset = Number(url.searchParams.get("offset") ?? 0), limit = Number(url.searchParams.get("limit") ?? 50);
      // The provider's metadata filter is ignored here on purpose: the sweep must not trust it.
      const page = [...live.values()].slice(offset, offset + limit).map((vm) => ({ ...vm, resources: { cpu: 2, memory: 4096, storage: 8192 } }));
      return Response.json({ vms: page });
    }
    const match = /^\/v5\/vms\/([^/]+)$/.exec(url.pathname);
    if (match) {
      const upstreamId = decodeURIComponent(match[1]!);
      const vm = live.get(upstreamId);
      if (request.method === "GET") return vm ? Response.json({ ...vm, ...reread.get(upstreamId) }) : Response.json({ code: "NOT_FOUND" }, { status: 404 });
      if (request.method === "DELETE") {
        deletes.push(upstreamId);
        return live.delete(upstreamId) ? Response.json({}) : Response.json({ code: "NOT_FOUND" }, { status: 404 });
      }
    }
    return new Response(null, { status: 500 });
  };
  return { live, deletes, reread, config: { baseUrl: "https://provider.test", apiKey: Redacted.make("key"), environment, fetch } };
};

it("deletes our paused or stopped VMs unused for 24 h, and any settled VM of ours past its 6 h lifetime, in every tenant", async () => {
  const p = provider([
    ours(1), // paused a day ago: deleted (idle)
    ours(2, { state: "stopped" }), // stopped a day ago: deleted (idle, another tenant)
    ours(3, { state: "running" }), // running for days: deleted (age; Leo 2026-12-03 "get freestyle to 0 used")
    ours(4, { updatedAt: recent }), // paused within the day but made days ago: deleted (age)
    ours(5, { state: "running", createdAt: aged, updatedAt: young, lastNetworkActivity: young }), // in use, 6 h old: deleted (age)
    ours(6, { createdAt: young, updatedAt: young, lastNetworkActivity: null }), // made within 6 h: kept
    ours(7, { state: "running", createdAt: young, updatedAt: young, lastNetworkActivity: young }), // running, young: kept
    ours(8, { state: "pausing" }), // mid-change: waits for a later run
    ours(9, { state: "starting" }),
    ours(10, {}, "production"), // another environment
    ours(11, { slug: "someone-else" }), // not our slug
    ours(12, { metadata: { cmux_env: "staging", cmux_id: "not-an-id" } }),
    ours(13, { lastNetworkActivity: "garbage" }), // an unreadable time is never old
    { id: "up-14", slug: "unrelated", state: "running", createdAt: old, updatedAt: old, lastNetworkActivity: old, metadata: {} },
  ]);
  const report = await Effect.runPromise(sweepIdleVms(p.config, { nowMs: NOW, dryRun: false }));
  expect(report.idle.map((vm) => vm.upstreamId)).toEqual(["up-1", "up-2", "up-3", "up-4", "up-5"]);
  expect(report.idle.map((vm) => vm.reason)).toEqual(["idle", "idle", "age", "age", "age"]);
  expect(report.idle.map((vm) => vm.tenant)).toEqual(["tenant-1", "tenant-2", "tenant-0", "tenant-1", "tenant-2"]);
  expect(report.deleted).toEqual(["up-1", "up-2", "up-3", "up-4", "up-5"]);
  expect(p.deletes).toEqual(["up-1", "up-2", "up-3", "up-4", "up-5"]);
  expect(report).toMatchObject({ complete: true, kept: [], failed: [] });
});

it("a dry run lists the same VMs and deletes nothing", async () => {
  const p = provider([ours(1), ours(2)]);
  const report = await Effect.runPromise(sweepIdleVms(p.config, { nowMs: NOW, dryRun: true }));
  expect(report.idle.map((vm) => vm.upstreamId)).toEqual(["up-1", "up-2"]);
  expect(report.deleted).toEqual([]);
  expect(p.deletes).toEqual([]);
});

it("keeps a VM mid-change at the re-read right before its delete", async () => {
  const p = provider([ours(1), ours(2)]);
  p.reread.set("up-1", { state: "starting" });
  p.reread.set("up-2", { state: "pausing" });
  const report = await Effect.runPromise(sweepIdleVms(p.config, { nowMs: NOW, dryRun: false }));
  expect(report.kept).toEqual(["up-1", "up-2"]);
  expect(p.deletes).toEqual([]);
});

it("a VM past its lifetime goes even when used since the listing", async () => {
  // Idle by the listing, then reached: the idle rule no longer holds.
  const p = provider([ours(1, { createdAt: aged, updatedAt: aged, lastNetworkActivity: aged })]);
  const now = NOW + IDLE_DELETE_MS; // the listing sees it idle for 24 h ...
  p.reread.set("up-1", { lastNetworkActivity: new Date(now).toISOString() });
  const report = await Effect.runPromise(sweepIdleVms(p.config, { nowMs: now, dryRun: false }));
  // ... but it is past 6 h of life too, so the lifetime rule still deletes it.
  expect(report.deleted).toEqual(["up-1"]);
});

it("never sweeps outside staging, whatever the VMs say", async () => {
  const p = provider([ours(1, {}, "production")], "production");
  const report = await Effect.runPromise(sweepIdleVms(p.config, { nowMs: NOW, dryRun: false }));
  expect(report).toMatchObject({ listed: 0, idle: [], deleted: [] });
  expect(p.deletes).toEqual([]);
});

it("lists every page before deleting and honours the delete cap", async () => {
  const p = provider(Array.from({ length: 120 }, (_, n) => ours(n + 1)));
  const report = await Effect.runPromise(sweepIdleVms(p.config, { nowMs: NOW, dryRun: false, maxDeletes: 100 }));
  expect(report.listed).toBe(120);
  expect(report.idle).toHaveLength(120);
  expect(report.deleted).toHaveLength(100);
  expect(p.live.size).toBe(20);
});
