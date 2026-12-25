import { describe, expect, test } from "bun:test";
import { catalogRows, featuredApps, filterApps, keepUnchangedApps, matches } from "../src/pages/apps/model";
import type { CatalogApp } from "../src/pages/apps/types";
import {
  agentOrder,
  agentPR,
  agentsOnHost,
  boardColumns,
  byMachine,
  keptAgents,
  keptReply,
  landingLanes,
  ownersByPR,
  sameRowProps,
  timeline,
} from "../src/pages/chief-views/model";
import type { ChiefAgent, FleetPR, LandingReply } from "../src/pages/chief-views/types";
import { sameForkHistory } from "../src/agent-session/acpmux/forkTail";
type EventRecord = Parameters<typeof sameForkHistory>[0][number];
import { cloudChatState } from "../src/agent-session/acpmux/cloudChatRecovery";

function makeApp(overrides: Partial<CatalogApp> = {}): CatalogApp {
  return {
    id: "ext/demo",
    name: "Demo Tool",
    description: "Helps with testing and builds",
    publisher: "cmux",
    tier: "third-party",
    shelf: "store",
    categories: ["tools"],
    keywords: ["ci", "test"],
    install_count: 10,
    installed: false,
    icon: { symbol: "wrench" },
    ...overrides,
  } as unknown as CatalogApp;
}

function makeAgent(overrides: Partial<ChiefAgent> = {}): ChiefAgent {
  return {
    id: "a-1",
    kind: "subagent",
    name: "worker-1",
    title: "Fix PR #420",
    state: "working",
    since: 1_000,
    createdAt: 1_000,
    machine: "local",
    ...overrides,
  } as unknown as ChiefAgent;
}

describe("Wave 43: pages/apps/model", () => {
  test("matches, filterApps, keepUnchangedApps, catalogRows, and featuredApps parity", () => {
    const cloud = makeApp({ id: "cmux/cloud", name: "Cloud", tier: "first-party", install_count: 0 });
    const router = makeApp({ id: "cmux/coderouter", name: "CodeRouter", tier: "first-party", install_count: 0 });
    const alpha = makeApp({
      id: "cmux/alpha",
      name: "Alpha",
      tier: "first-party",
      install_count: 50,
      categories: ["dev"],
    });
    const beta = makeApp({
      id: "cmux/beta",
      name: "Beta",
      tier: "first-party",
      install_count: 50,
      keywords: ["sync", "fast"],
    });
    const list = [beta, alpha, router, cloud];

    expect(matches(beta, "  SYNC   beta  ")).toBe(true);
    expect(matches(beta, "sync missing")).toBe(false);
    expect(filterApps(list, "alpha", "dev").map((a) => a.id)).toEqual(["cmux/alpha"]);
    expect(featuredApps(list, 4).map((a) => a.id)).toEqual([
      "cmux/cloud",
      "cmux/coderouter",
      "cmux/alpha",
      "cmux/beta",
    ]);

    // keepUnchangedApps preserves unchanged objects and replaces when icon or array changes
    const cloned = list.map((a) => ({
      ...a,
      categories: [...a.categories],
      keywords: [...(a.keywords ?? [])],
      icon: a.icon ? { ...a.icon } : undefined,
    }));
    const kept = keepUnchangedApps(list, cloned);
    for (let i = 0; i < list.length; i += 1) expect(kept[i]).toBe(list[i]);

    const changedIcon = cloned.map((a, i) => (i === 0 ? { ...a, icon: { symbol: "star" } } : a));
    const keptAfter = keepUnchangedApps(list, changedIcon);
    expect(keptAfter[0]).toBe(changedIcon[0]);
    expect(keptAfter[1]).toBe(list[1]);

    // catalogRows reuses identical row arrays across reloads without reallocating
    const r1 = catalogRows(list, 2);
    const r2 = catalogRows(kept, 2, r1);
    expect(r2.rows[0]).toBe(r1.rows[0]);
    expect(r2.rows[1]).toBe(r1.rows[1]);
    const r3 = catalogRows(keptAfter, 2, r1);
    expect(r3.rows[0]).not.toBe(r1.rows[0]);
    expect(r3.rows[1]).toBe(r1.rows[1]);
  });
});

describe("Wave 43: pages/chief-views/model", () => {
  test("byMachine, ownersByPR, landingLanes, boardColumns, timeline, agentsOnHost, keptAgents, keptReply, sameRowProps", () => {
    const day = Date.parse("2026-12-20T00:00:00Z");
    const a1 = makeAgent({
      id: "1",
      title: "B",
      state: "working",
      since: day + 100,
      machine: "m1.fleet.lan",
      branch: "feat/x",
    });
    const a2 = makeAgent({
      id: "2",
      title: "A",
      state: "waiting",
      since: day + 50,
      machine: "local",
      task: "pull/777",
    });
    const a3 = makeAgent({
      id: "3",
      title: "C",
      state: "idle",
      since: day + 200,
      machine: "m1.fleet.lan",
      branch: "feat/x",
    });
    const a4 = makeAgent({ id: "4", title: "A", state: "working", since: day + 100, machine: "m1.fleet.lan" });

    expect(agentOrder(a4, a1)).toBeLessThan(0);
    expect(agentPR(a2)).toBe(777);

    const fleetPRs: FleetPR[] = [{ number: 500, branch: "feat/x", status: "success" } as unknown as FleetPR];
    const owners = ownersByPR([a1, a2, a3], fleetPRs);
    expect(owners.get(500)?.map((a) => a.id)).toEqual(["1", "3"]);
    expect(owners.get(777)?.map((a) => a.id)).toEqual(["2"]);

    const groups = byMachine([a1, a2, a3, a4]);
    expect(groups.map((g) => g.id)).toEqual(["local", "m1.fleet.lan"]);
    expect(groups[1]!.agents.map((a) => a.id)).toEqual(["3", "4", "1"]);
    expect(byMachine([a1, a2, a3, a4], "pull/777").map((g) => g.id)).toEqual(["local"]);

    const landing: LandingReply = {
      open: [{ number: 500, title: "Open", labels: ["ready-to-land"], createdAt: new Date(day + 500).toISOString() }],
      merged: [
        { number: 601, title: "Older", labels: [], mergedAt: new Date(day + 100).toISOString() },
        { number: 602, title: "Newer", labels: [], mergedAt: new Date(day + 900).toISOString() },
        { number: 603, title: "Yesterday", labels: [], mergedAt: new Date(day - 1000).toISOString() },
      ],
    } as unknown as LandingReply;

    const lanes = landingLanes(landing, [a1, a2, a3], fleetPRs, day);
    expect(lanes.ready.map((p) => p.number)).toEqual([500]);
    expect(lanes.merged.map((p) => p.number)).toEqual([602, 601]);

    const board = boardColumns([a1, a2, a3, a4], lanes);
    expect(board.working.map((a) => a.id)).toEqual(["4", "1"]);
    expect(board.needsYou.map((a) => a.id)).toEqual(["2"]);

    const events = timeline([a1, a2, a3], landing, day);
    expect(events[0]!.id).toBe("merged:602");

    expect(agentsOnHost([a1, a2, a3, a4], "M1.other.domain")).toBe(3);
    expect(agentsOnHost([a1, a2, a3, a4], "local")).toBe(1);

    // keptAgents, sameRowProps, keptReply
    const a1Clone = { ...a1 };
    expect(keptAgents([a1], [a1Clone])[0]).toBe(a1);
    expect(sameRowProps({ agent: a1, n: 1 }, { agent: a1Clone, n: 1 })).toBe(true);
    expect(sameRowProps({ agent: a1, n: 1 }, { agent: a1Clone, n: 2 })).toBe(false);

    const landingCopy = structuredClone(landing);
    expect(keptReply(landing, landingCopy)).toBe(landing);
    (landingCopy.open[0] as { title: string }).title = "Renamed";
    const diffReply = keptReply(landing, landingCopy);
    expect(diffReply).not.toBe(landing);
    expect(diffReply.merged).toBe(landing.merged);
  });
});

describe("Wave 43: forkTail.sameForkHistory and cloudChatRecovery.cloudChatState", () => {
  test("sameForkHistory matches JSON.stringify parity including omitted props, arrays, and early divergence", () => {
    const mk = (seq: number, msg: unknown): EventRecord =>
      ({ seq, kind: "tool_call", at: 1000 + seq, dir: "in", msg }) as unknown as EventRecord;

    const page = [mk(1, { a: 1, opt: undefined, arr: [undefined, 2] }), mk(2, { ok: true })];
    const drawn = [mk(1, { a: 1, arr: [null, 2] }), mk(2, { ok: true })];
    expect(sameForkHistory(page, drawn, 2)).toBe(true);

    // Top-level undefined vs null in msg must NOT match (JSON.stringify(undefined) !== JSON.stringify(null))
    expect(sameForkHistory([mk(1, undefined)], [mk(1, null)], 1)).toBe(false);
    // Missing seq in drawn returns false
    expect(sameForkHistory([mk(1, {}), mk(2, {})], [mk(1, {})], 2)).toBe(false);
    // Diverged payload returns false
    expect(sameForkHistory([mk(1, { a: 1 })], [mk(1, { a: 2 })], 1)).toBe(false);
    // Empty range through returns true
    expect(sameForkHistory([mk(5, {})], [mk(1, {})], 3)).toBe(true);
  });

  test("cloudChatState matches account tuples including null/undefined coercion and rejects mismatches", () => {
    const identity = { id: "vm-1", account: ["u-1", null] as (string | null)[] };
    expect(
      cloudChatState(identity, {
        signedIn: true,
        loaded: true,
        complete: true,
        account: ["u-1", undefined],
        machines: [{ id: "vm-1", stage: "paused" }],
      }),
    ).toBe("paused");
    expect(
      cloudChatState(identity, {
        signedIn: true,
        loaded: true,
        complete: true,
        account: ["u-2", null],
        machines: [{ id: "vm-1", stage: "paused" }],
      }),
    ).toBeUndefined();
    expect(
      cloudChatState(identity, {
        signedIn: true,
        loaded: true,
        complete: true,
        account: "u-1",
        machines: [{ id: "vm-1", stage: "paused" }],
      }),
    ).toBeUndefined();
  });
});
