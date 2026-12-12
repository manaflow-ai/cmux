import { describe, expect, test } from "bun:test";
import * as Effect from "effect/Effect";
import * as Layer from "effect/Layer";
import { FreestyleApiError } from "freestyle";
import { VmBillingGateway, noOpVmBillingGateway } from "../services/vms/billingGateway";
import { ProviderCreateCleanupError } from "../services/vms/drivers/providerCreateCleanup";
import { ProviderError } from "../services/vms/drivers/types";
import { VmProviderOperationError } from "../services/vms/errors";
import { VmProviderGateway, type VmProviderGatewayShape } from "../services/vms/providerGateway";
import { VmRepository, type BeginBaseCreateResult, type CloudVmRow, type VmRepositoryShape } from "../services/vms/repository";
import { createVm, forkVm, openBaseVm } from "../services/vms/workflows";

// A create that Freestyle refuses (production 2026-11-26..12-01: 429
// INFRASTRUCTURE_OVERLOADED, "VM start capacity queue wait expired", after a
// ~120 s queue) used to be stored as "[freestyle] create(<image>) failed"
// with nothing else, so the failure read as a generic provider outage and
// the refusal was only recoverable from 12 h of request logs. The failure
// event now carries the provider's status and code. The row's message stays
// as it was: a same-key retry replays it to the client, and provider codes
// stay out of API error bodies.
// https://github.com/manaflow-ai/cmux/issues/69635

const ROW_ID = "00000000-0000-4000-8000-0000000c4a91";
type MarkCreateFailed = Parameters<VmRepositoryShape["markCreateFailed"]>[0];
type MarkBaseCreateFailed = Parameters<VmRepositoryShape["markBaseCreateFailed"]>[0];
type UsageEvent = Parameters<VmRepositoryShape["recordUsageEvent"]>[0];

function row(): CloudVmRow {
  const now = new Date();
  return {
    id: ROW_ID,
    userId: "user-capacity",
    billingTeamId: "team-capacity",
    billingPlanId: "team",
    provider: "freestyle",
    providerVmId: null,
    displayName: null,
    slug: null,
    imageId: "sh-lg",
    imageVersion: null,
    status: "provisioning",
    idempotencyKey: null,
    createdAt: now,
    updatedAt: now,
    destroyedAt: null,
    failureCode: null,
    failureMessage: null,
    providerMetadata: {},
    networkPolicy: null,
    networkPolicyStatus: null,
    agentUpdates: null,
    ownerTeamId: "team-capacity",
    coderouterPoolId: null,
  };
}

function baseCreate(vm: CloudVmRow): Extract<BeginBaseCreateResult, { kind: "create" }> {
  const now = vm.createdAt;
  return {
    kind: "create",
    vm,
    base: {
      id: "base-capacity", scopeType: "team", scopeId: "team-capacity", name: "base",
      activeGeneration: 1, activeVmId: null, activeProvider: null, activeProviderVmId: null,
      state: "provisioning", createdByUserId: vm.userId, lastOpenedByUserId: vm.userId,
      createdAt: now, updatedAt: now,
    },
    generation: {
      id: "generation-capacity", baseId: "base-capacity", generation: 1, vmId: vm.id,
      provider: "freestyle", providerVmId: null, state: "provisioning",
      createdByUserId: vm.userId, retainedAt: null, deletedAt: null, createdAt: now, updatedAt: now,
    },
    previousGeneration: null,
    previousVm: null,
  };
}

function fakeRepo(failures: (MarkCreateFailed | MarkBaseCreateFailed)[], events: UsageEvent[]): VmRepositoryShape {
  const vm = row();
  const now = new Date();
  const source = { ...vm, id: "00000000-0000-4000-8000-0000000f0a91", providerVmId: "vm-source", status: "running" as const, imageId: "sh-lg",
    providerMetadata: { cmuxResourceReservation: { vcpus: 2, memoryMb: 8192, diskMb: 32768 } } };
  return {
    findUserVm: () => Effect.succeed(source),
    findUserVmAnyStatus: () => Effect.succeed(source),
    markProviderObservedStatus: () => Effect.succeed(true),
    beginBaseOpen: () => Effect.succeed(baseCreate(vm)),
    markBaseCreateFailed: (input: MarkBaseCreateFailed) => Effect.sync(() => { failures.push(input); return true; }),
    beginCreate: () => Effect.succeed({ inserted: true, vm }),
    claimBillingGrant: () => Effect.succeed({ kind: "already_claimed" }),
    recordUsageEvent: (event: UsageEvent) => Effect.sync(() => { events.push(event); }),
    recordUsageEvents: (batch: readonly UsageEvent[]) => Effect.sync(() => { events.push(...batch); }),
    markCreateFailed: (input: MarkCreateFailed) => Effect.sync(() => { failures.push(input); return true; }),
    activeLimitCandidates: () => Effect.succeed([]),
    findNetwork: () => Effect.succeed({
      id: "00000000-0000-4000-8000-00000000c10d",
      userId: vm.userId,
      provider: "freestyle",
      providerNetworkId: "network-capacity",
      slug: "capacity",
      cidr: null,
      cidrV6: null,
      createdAt: now,
      updatedAt: now,
    }),
    upsertNetwork: () => Effect.die("the owner network already exists"),
  } as unknown as VmRepositoryShape;
}

function failingProviders(cause: unknown): VmProviderGatewayShape {
  return {
    capabilities: () => ({ snapshot: true, restore: true, fork: true, ports: false }),
    getStatus: () => Effect.succeed("running" as const),
    fork: () => Effect.fail(new VmProviderOperationError({ provider: "freestyle", operation: "fork", cause })),
    create: () => Effect.fail(new VmProviderOperationError({ provider: "freestyle", operation: "create", cause })),
    destroy: () => Effect.void,
    supportsPrivateNetworking: () => true,
    ensureNetwork: () => Effect.die("the owner network already exists"),
  } as unknown as VmProviderGatewayShape;
}

async function runFailingCreate(cause: unknown, operation: "create" | "base" | "fork" = "create") {
  const failures: (MarkCreateFailed | MarkBaseCreateFailed)[] = [];
  const events: UsageEvent[] = [];
  const layer = Layer.mergeAll(
    Layer.succeed(VmRepository, fakeRepo(failures, events)),
    Layer.succeed(VmProviderGateway, failingProviders(cause)),
    Layer.succeed(VmBillingGateway, noOpVmBillingGateway()),
  );
  const input = {
    userId: "user-capacity",
    billingCustomerType: "team" as const,
    billingTeamId: "team-capacity",
    billingPlanId: "team",
    maxActiveVms: null,
    provider: "freestyle" as const,
    image: "sh-lg",
  };
  const run = operation === "base"
    ? openBaseVm(input).pipe(Effect.asVoid)
    : operation === "fork"
      ? forkVm({ ...input, teamIds: [input.billingTeamId], providerVmId: "vm-source" }).pipe(Effect.asVoid)
      : createVm(input).pipe(Effect.asVoid);
  await Effect.runPromise(run.pipe(Effect.either, Effect.provide(layer)));
  return { failures, events };
}

describe("a failed provider create records the provider's answer on its failure event", () => {
  test("Freestyle's 429 INFRASTRUCTURE_OVERLOADED is kept on the failure event, not the replayed message", async () => {
    const overloaded = new FreestyleApiError(
      429,
      { code: "INFRASTRUCTURE_OVERLOADED", message: "infrastructure overloaded: VM start capacity queue wait expired" },
      "/v5/vms",
    );
    const { failures, events } = await runFailingCreate(new ProviderError("freestyle", "create(sh-lg) failed", overloaded));

    expect(failures).toHaveLength(1);
    expect(failures[0].code).toBe("provider_create_unavailable");
    expect(failures[0].message).toBe("[freestyle] create(sh-lg) failed");
    const failed = events.find((event) => event.eventType === "vm.create.failed");
    expect(failed?.metadata).toMatchObject({ providerStatus: 429, providerCode: "INFRASTRUCTURE_OVERLOADED" });
  });

  test("only the status and a well-formed code are kept, never the provider's text", async () => {
    const odd = Object.assign(new Error("secret-ish provider body"), { status: 503, code: "has spaces; not a code" });
    const { failures, events } = await runFailingCreate(new ProviderError("freestyle", "create(sh-lg) failed", odd));

    expect(failures[0].message).toBe("[freestyle] create(sh-lg) failed");
    const failed = events.find((event) => event.eventType === "vm.create.failed");
    expect(failed?.metadata).toMatchObject({ providerStatus: 503 });
    expect(failed?.metadata).not.toHaveProperty("providerCode");
    expect(JSON.stringify(failed?.metadata)).not.toContain("secret-ish");
  });

  test("a failure with no provider answer keeps its message unchanged", async () => {
    const { failures, events } = await runFailingCreate(new ProviderError("freestyle", "create(sh-lg) failed", new Error("socket hang up")));

    expect(failures[0].message).toBe("[freestyle] create(sh-lg) failed");
    const failed = events.find((event) => event.eventType === "vm.create.failed");
    expect(failed?.metadata).not.toHaveProperty("providerStatus");
  });

  test("a Base whose provider create is refused keeps the same answer", async () => {
    const overloaded = new FreestyleApiError(
      429,
      { code: "INFRASTRUCTURE_OVERLOADED", message: "infrastructure overloaded: VM start capacity queue wait expired" },
      "/v5/vms",
    );
    const { failures, events } = await runFailingCreate(new ProviderError("freestyle", "create(sh-lg) failed", overloaded), "base");

    expect(failures).toHaveLength(1);
    expect(failures[0].message).toBe("[freestyle] create(sh-lg) failed");
    const failed = events.find((event) => event.eventType === "vm.base.create.failed");
    expect(failed?.metadata).toMatchObject({ providerStatus: 429, providerCode: "INFRASTRUCTURE_OVERLOADED" });
  });

  test("a native fork the provider refuses keeps the same answer", async () => {
    const overloaded = new FreestyleApiError(429, { code: "INFRASTRUCTURE_OVERLOADED", message: "capacity" }, "/v5/vms/fork");
    const { failures, events } = await runFailingCreate(new ProviderError("freestyle", "fork(vm-source) failed", overloaded), "fork");

    expect(failures).toHaveLength(1);
    expect(failures[0].message).toBe("[freestyle] fork(vm-source) failed");
    const failed = events.find((event) => event.eventType === "vm.create.failed");
    expect(failed?.metadata).toMatchObject({ providerStatus: 429, providerCode: "INFRASTRUCTURE_OVERLOADED" });
  });

  test("an unconfirmed rollback keeps the refused create's answer on its event", async () => {
    const overloaded = new FreestyleApiError(429, { code: "INFRASTRUCTURE_OVERLOADED", message: "capacity" }, "/v5/vms");
    const created = new ProviderError("freestyle", "create(sh-lg) failed", overloaded);
    const { failures, events } = await runFailingCreate(new ProviderCreateCleanupError("vm-orphan", created, new Error("delete timed out")));

    expect(failures[0].code).toBe("provider_create_cleanup_pending");
    const failed = events.find((event) => event.eventType === "vm.create.failed");
    expect(failed?.metadata).toMatchObject({ providerStatus: 429, providerCode: "INFRASTRUCTURE_OVERLOADED" });
  });
});
