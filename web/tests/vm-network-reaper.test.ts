import { describe, expect, test } from "bun:test";
import * as Effect from "effect/Effect";
import * as Layer from "effect/Layer";

import { VmProviderOperationError } from "../services/vms/errors";
import {
  DEFAULT_VM_NETWORK_IDLE_AFTER_DAYS,
  reapIdleVmNetworks,
  vmNetworkIdleAfterMs,
  vmNetworkReapLimit,
  vmNetworkReapMode,
} from "../services/vms/privateNetwork";
import { VmProviderGateway, type VmProviderGatewayShape } from "../services/vms/providerGateway";
import { VmRepository, type CloudVmNetworkRow, type VmRepositoryShape } from "../services/vms/repository";

const DAY_MS = 24 * 60 * 60 * 1000;
const NOW = Date.parse("2026-11-29T00:00:00.000Z");

function networkRow(id: string, idleDays: number): CloudVmNetworkRow {
  const at = new Date(NOW - idleDays * DAY_MS);
  return {
    id,
    userId: `user-${id}`,
    provider: "freestyle",
    providerNetworkId: `vpc-${id}`,
    slug: `cmux-net-${id}`,
    cidr: "10.192.0.0/20",
    cidrV6: null,
    createdAt: at,
    updatedAt: at,
  };
}

type World = {
  rows: Map<string, CloudVmNetworkRow>;
  /** Rows the locked recheck finds busy (a machine or tunnel arrived). */
  busy: Set<string>;
  /** Provider network ids whose delete fails (members attached, outage). */
  providerRefuses: Set<string>;
  queries: Array<{ idleBefore: Date; limit: number }>;
  providerDeleted: string[];
  restored: string[];
};

function world(rows: CloudVmNetworkRow[]): World {
  return {
    rows: new Map(rows.map((row) => [row.id, row])),
    busy: new Set(),
    providerRefuses: new Set(),
    queries: [],
    providerDeleted: [],
    restored: [],
  };
}

function repo(state: World): VmRepositoryShape {
  const idle = (idleBefore: Date) => [...state.rows.values()]
    .filter((row) => row.updatedAt.getTime() < idleBefore.getTime())
    .sort((a, b) => a.updatedAt.getTime() - b.updatedAt.getTime());
  const shape: Partial<VmRepositoryShape> = {
    listIdleNetworkCandidates: (input) => Effect.sync(() => {
      state.queries.push(input);
      return idle(input.idleBefore).slice(0, input.limit);
    }),
    countIdleNetworkCandidates: (input) => Effect.sync(() => idle(input.idleBefore).length),
    deleteIdleNetwork: (input) => Effect.sync(() => {
      if (state.busy.has(input.id) || !state.rows.has(input.id)) return false;
      state.rows.delete(input.id);
      return true;
    }),
    upsertNetwork: (input) => Effect.sync(() => {
      const row = { ...networkRow(input.providerNetworkId.replace(/^vpc-/, ""), 0), ...input } as CloudVmNetworkRow;
      state.restored.push(row.id);
      state.rows.set(row.id, row);
      return row;
    }),
  };
  return shape as VmRepositoryShape;
}

function gateway(state: World): VmProviderGatewayShape {
  const shape: Partial<VmProviderGatewayShape> = {
    deleteNetwork: (provider, networkId) => state.providerRefuses.has(networkId)
      ? Effect.fail(new VmProviderOperationError({ provider, operation: "deleteNetwork", cause: new Error("network has members") }))
      : Effect.sync(() => { state.providerDeleted.push(networkId); }),
  };
  return shape as VmProviderGatewayShape;
}

function run<A, E>(state: World, program: Effect.Effect<A, E, VmRepository | VmProviderGateway>) {
  return Effect.runPromise(program.pipe(Effect.provide(Layer.mergeAll(
    Layer.succeed(VmRepository, repo(state)),
    Layer.succeed(VmProviderGateway, gateway(state)),
  ))));
}

// Every owner got a Freestyle network on their first machine and it was
// deleted only with the account: 9,659 VPCs on the team, 9,046 with no VM.
describe("idle network reaping", () => {
  test("a dry run counts idle networks and deletes nothing", async () => {
    const state = world([networkRow("a", 30), networkRow("b", 20), networkRow("fresh", 1)]);
    const result = await run(state, reapIdleVmNetworks({ now: () => NOW, mode: "dry-run" }));

    expect(state.queries).toEqual([{
      idleBefore: new Date(NOW - DEFAULT_VM_NETWORK_IDLE_AFTER_DAYS * DAY_MS),
      limit: 100,
    }]);
    expect(state.providerDeleted).toEqual([]);
    expect(state.rows.size).toBe(3);
    expect(result).toEqual({
      mode: "dry-run", idleTotal: 2, candidates: 2, deleted: 0, skipped: 0, failed: 0, budgetExhausted: false,
    });
  });

  test("on deletes the row and the provider network of each idle owner, oldest first", async () => {
    const state = world([networkRow("b", 20), networkRow("a", 30), networkRow("fresh", 1)]);
    const result = await run(state, reapIdleVmNetworks({ now: () => NOW, mode: "on" }));

    expect(state.providerDeleted).toEqual(["vpc-a", "vpc-b"]);
    expect([...state.rows.keys()]).toEqual(["fresh"]);
    expect(result).toMatchObject({ mode: "on", idleTotal: 2, candidates: 2, deleted: 2, skipped: 0, failed: 0 });
  });

  test("keeps a network whose owner made a machine or tunnel after the query", async () => {
    const state = world([networkRow("a", 30)]);
    state.busy.add("a");
    const result = await run(state, reapIdleVmNetworks({ now: () => NOW, mode: "on" }));

    expect(state.providerDeleted).toEqual([]);
    expect(state.rows.has("a")).toBe(true);
    expect(result).toMatchObject({ deleted: 0, skipped: 1 });
  });

  test("a provider refusal restores the row and does not stop the batch", async () => {
    const state = world([networkRow("a", 30), networkRow("b", 20)]);
    state.providerRefuses.add("vpc-a");
    const result = await run(state, reapIdleVmNetworks({ now: () => NOW, mode: "on" }));

    expect(state.restored).toEqual(["a"]);
    expect(state.rows.get("a")?.providerNetworkId).toBe("vpc-a");
    expect(state.providerDeleted).toEqual(["vpc-b"]);
    expect(result).toMatchObject({ candidates: 2, deleted: 1, failed: 1 });
  });

  test("caps each pass", async () => {
    const state = world([networkRow("a", 30), networkRow("b", 29), networkRow("c", 28)]);
    const result = await run(state, reapIdleVmNetworks({ now: () => NOW, mode: "on", limit: 2 }));

    expect(state.providerDeleted).toEqual(["vpc-a", "vpc-b"]);
    expect(result).toMatchObject({ idleTotal: 3, candidates: 2, deleted: 2 });
  });

  test("stops when the time budget is spent", async () => {
    const state = world([networkRow("a", 30), networkRow("b", 29), networkRow("c", 28)]);
    let clock = NOW;
    const now = () => {
      const value = clock;
      clock += 6_000;
      return value;
    };
    const result = await run(state, reapIdleVmNetworks({ now, mode: "on", budgetMs: 10_000, idleAfterMs: 14 * DAY_MS }));

    expect(result.budgetExhausted).toBe(true);
    expect(result.deleted).toBeLessThan(3);
  });

  test("off skips the pass entirely", async () => {
    const state = world([networkRow("a", 30)]);
    const result = await run(state, reapIdleVmNetworks({ now: () => NOW, mode: "off" }));

    expect(state.queries).toEqual([]);
    expect(result).toMatchObject({ mode: "off", candidates: 0, deleted: 0 });
  });

  test("defaults: dry run, 14 idle days, 100 per pass; valid overrides win", () => {
    expect(vmNetworkReapMode({})).toBe("dry-run");
    expect(vmNetworkReapMode({ CMUX_VM_NETWORK_REAP: "ON" })).toBe("on");
    expect(vmNetworkReapMode({ CMUX_VM_NETWORK_REAP: "off" })).toBe("off");
    expect(vmNetworkReapMode({ CMUX_VM_NETWORK_REAP: "yes" })).toBe("dry-run");
    expect(vmNetworkIdleAfterMs({})).toBe(14 * DAY_MS);
    expect(vmNetworkIdleAfterMs({ CMUX_VM_NETWORK_IDLE_AFTER_DAYS: "30" })).toBe(30 * DAY_MS);
    expect(vmNetworkIdleAfterMs({ CMUX_VM_NETWORK_IDLE_AFTER_DAYS: "-1" })).toBe(14 * DAY_MS);
    expect(vmNetworkReapLimit({})).toBe(100);
    expect(vmNetworkReapLimit({ CMUX_VM_NETWORK_REAP_LIMIT: "500" })).toBe(500);
    expect(vmNetworkReapLimit({ CMUX_VM_NETWORK_REAP_LIMIT: "2.5" })).toBe(100);
  });
});
