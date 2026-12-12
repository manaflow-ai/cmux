import { describe, expect, test } from "bun:test";
import * as Effect from "effect/Effect";
import * as Fiber from "effect/Fiber";
import * as Layer from "effect/Layer";
import * as TestClock from "effect/TestClock";
import * as TestContext from "effect/TestContext";
import type { Freestyle } from "freestyle";

import { FREESTYLE_NON_PRODUCTION_IDLE_TIMEOUT_SECONDS, FreestyleProvider } from "../services/vms/drivers/freestyle";
import type { CreateOptions, ResumeOptions, VMHandle, VMStatus } from "../services/vms/drivers/types";
import { VmProviderOperationError } from "../services/vms/errors";
import { enforceVmIdlePause } from "../services/vms/idlePauseJob";
import { VmProviderGateway, type VmProviderGatewayShape } from "../services/vms/providerGateway";
import { VmRepository, type CloudVmRow, type VmRepositoryShape } from "../services/vms/repository";
import { VmBillingGateway } from "../services/vms/billingGateway";
import * as teamOverride from "../services/vms/teamEntitlementOverride";
import { createVm, resumeVm } from "../services/vms/workflows";

const DEFAULT_NEVER_SLEEP_TEAM_ID = "93a7d4c3-ff5e-4616-a70c-a6621102c3f5";

function makeRow(overrides: Partial<CloudVmRow> = {}): CloudVmRow {
  // Created an hour ago: a fixed date ages past the 7-day free access window
  // (isVmFreeAccessExpired) and every wake here would fail as expired.
  const now = new Date(Date.now() - 60 * 60 * 1000);
  return {
    id: "row-1",
    userId: "user-1",
    ownerTeamId: "team-1",
    coderouterPoolId: null,
    billingTeamId: "team-1",
    billingPlanId: "team",
    provider: "freestyle",
    providerVmId: "vm-1",
    displayName: "dev-box",
    slug: "quick-pearl-salmon",
    imageId: "devbox",
    imageVersion: "v1",
    status: "paused",
    idempotencyKey: null,
    createdAt: now,
    updatedAt: now,
    destroyedAt: null,
    failureCode: null,
    failureMessage: null,
    providerMetadata: { networkIpv4: "10.174.113.21" },
    networkPolicy: null,
    networkPolicyStatus: null,
    agentUpdates: null,
    ...overrides,
  };
}

describe("team-level neverSleep setting", () => {
  test("TeamEntitlementOverride parses neverSleep and defaults on for the built-in team list", () => {
    const parsed = teamOverride.parseTeamEntitlementOverrideInput({ neverSleep: true } as unknown);
    expect(parsed).not.toBeNull();
    expect((parsed as Record<string, unknown>).neverSleep).toBe(true);
    expect(teamOverride.overrideChangesLimits(parsed)).toBe(true);

    expect(() =>
      teamOverride.parseTeamEntitlementOverrideInput({ neverSleep: "yes" } as unknown),
    ).toThrow(teamOverride.TeamEntitlementOverrideInvalidError);

    const isNeverSleep = (teamOverride as Record<string, unknown>).isTeamNeverSleep as
      | ((input: { override?: teamOverride.TeamEntitlementOverride | null; teamId?: string | null }) => boolean)
      | undefined;
    expect(typeof isNeverSleep).toBe("function");
    expect(isNeverSleep!({ teamId: DEFAULT_NEVER_SLEEP_TEAM_ID })).toBe(true);
    expect(isNeverSleep!({ teamId: DEFAULT_NEVER_SLEEP_TEAM_ID, override: { maxActiveVms: null, poolVcpus: null, poolMemoryMb: null, maxMemoryMb: null, planLabel: null, monthlyPriceCents: null, neverSleep: false } as teamOverride.TeamEntitlementOverride })).toBe(false);
    expect(isNeverSleep!({ teamId: "team-other" })).toBe(false);
    expect(isNeverSleep!({ teamId: "team-other", override: parsed })).toBe(true);
  });

  test("enforceVmIdlePause skips running VMs belonging to never-sleep teams without probing or pausing", async () => {
    const defaultTeamRow = makeRow({
      id: "row-default-team",
      providerVmId: "vm-default-team",
      ownerTeamId: DEFAULT_NEVER_SLEEP_TEAM_ID,
      billingTeamId: DEFAULT_NEVER_SLEEP_TEAM_ID,
      status: "running",
    });
    const customTeamRow = makeRow({
      id: "row-custom",
      providerVmId: "vm-custom",
      ownerTeamId: "team-custom-never-sleep",
      billingTeamId: "team-custom-never-sleep",
      status: "running",
    });

    const probed: string[] = [];
    const paused: string[] = [];
    const decisions: Array<{ id: string; outcome: string; reason: string }> = [];

    const repo = {
      idlePauseCandidates: () => Effect.succeed([defaultTeamRow, customTeamRow]),
      teamNeverSleepOverrides: () => Effect.succeed(new Map([["team-custom-never-sleep", true], ["team-opted-out", false]])),
      recordIdleDecision: (input: { id: string; decision: { outcome: string; reason: string } }) =>
        Effect.sync(() => {
          decisions.push({ id: input.id, outcome: input.decision.outcome, reason: input.decision.reason });
        }),
      recordIdleObservation: () => Effect.succeed(true),
      claimIdlePause: () => Effect.succeed(1),
      claimIdleResume: () => Effect.succeed(1),
    } as unknown as VmRepositoryShape;

    const providers = {
      exec: (_p: string, id: string) =>
        Effect.sync(() => {
          probed.push(id);
          return { exitCode: 0, stdout: "", stderr: "" };
        }),
      pause: (_p: string, id: string) =>
        Effect.sync(() => {
          paused.push(id);
        }),
    } as unknown as VmProviderGatewayShape;

    const layer = Layer.mergeAll(
      Layer.succeed(VmRepository, repo),
      Layer.succeed(VmProviderGateway, providers),
    );

    const summary = await Effect.runPromise(enforceVmIdlePause().pipe(Effect.provide(layer)));
    expect(probed).toEqual([]);
    expect(paused).toEqual([]);
    expect(summary.off).toBe(2);
    // Each check is recorded, then republished with the run totals.
    expect([...new Set(decisions.map((d) => d.id))].sort()).toEqual(["row-custom", "row-default-team"]);
    expect(decisions.every((d) => d.outcome === "off" && d.reason === "team_never_sleep")).toBe(true);
  });

  test("createVm defaults idlePauseMinutes to 0 and passes neverSleep to provider for never-sleep teams", async () => {
    const beginInputs: Array<Record<string, unknown>> = [];
    const createOpts: CreateOptions[] = [];
    const insertedRow = makeRow({
      id: "row-new",
      ownerTeamId: DEFAULT_NEVER_SLEEP_TEAM_ID,
      billingTeamId: DEFAULT_NEVER_SLEEP_TEAM_ID,
      status: "provisioning",
      providerVmId: null,
      providerMetadata: { cmuxIdlePauseMinutes: 0 },
    });

    const repo = {
      beginCreate: (input: Record<string, unknown>) =>
        Effect.sync(() => {
          beginInputs.push(input);
          return { inserted: true as const, vm: insertedRow };
        }),
      findNetwork: () =>
        Effect.succeed({
          id: "net-1",
          userId: "user-1",
          provider: "freestyle",
          providerNetworkId: "vpc-1",
          slug: "cmux-net-user-1",
          cidr: "10.174.113.0/24",
          createdAt: new Date(),
          updatedAt: new Date(),
        }),
      upsertNetwork: () => Effect.void,
      markCreateFailed: () => Effect.void,
      markCreateRunning: () => Effect.succeed(makeRow({ ...insertedRow, status: "running", providerVmId: "vm-new" })),
      recordUsageEvent: () => Effect.void,
      recordUsageEvents: () => Effect.void,
    } as unknown as VmRepositoryShape;

    const providers = {
      supportsPrivateNetworking: () => true,
      capabilities: () => ({ privateNetwork: true, pause: true, resume: true, restart: true }),
      create: (_p: string, opts: CreateOptions) =>
        Effect.sync(() => {
          createOpts.push(opts);
          return {
            provider: "freestyle",
            providerVmId: "vm-new",
            status: "running",
            image: "devbox",
            createdAt: Date.now(),
          } satisfies VMHandle;
        }),
      ensureNetwork: () => Effect.succeed({ providerNetworkId: "vpc-1", slug: "cmux-net-user-1", cidr: "10.174.113.0/24" }),
      enrollTunnel: () => Effect.void,
      revokeTunnel: () => Effect.void,
    } as unknown as VmProviderGatewayShape;

    const billing = {
      reserveCreate: () => Effect.succeed({ kind: "none" as const }),
      commitCreate: () => Effect.void,
      refundCreate: () => Effect.void,
    };

    const layer = Layer.mergeAll(
      Layer.succeed(VmRepository, repo),
      Layer.succeed(VmProviderGateway, providers),
      Layer.succeed(VmBillingGateway, billing as never),
    );

    await Effect.runPromise(
      createVm({
        userId: "user-1",
        billingCustomerType: "team",
        billingTeamId: DEFAULT_NEVER_SLEEP_TEAM_ID,
        billingPlanId: "team",
        provider: "freestyle",
        image: "devbox",
        maxActiveVms: 40,
      }).pipe(Effect.provide(layer)),
    );

    expect(beginInputs[0]?.idlePauseMinutes).toBe(0);
    expect((createOpts[0] as Record<string, unknown>)?.neverSleep).toBe(true);
  });

  test("FreestyleProvider applies never-sleep limits on create and resume", async () => {
    const createPayloads: Array<Record<string, unknown>> = [];
    const updatePayloads: Array<Record<string, unknown>> = [];
    const vmData = {
      id: "vm-fs-1",
      state: "running",
      idleTimeoutSeconds: null,
      maxRunSeconds: 3600,
      maxRunTotalSeconds: null,
      automaticRestart: false,
      vpcs: [{ ipv4: "10.0.0.2", ipv6: "fd00::2" }],
    };
    const vmRef = {
      start: async () => vmData,
      update: async (payload: Record<string, unknown>) => {
        updatePayloads.push(payload);
      },
      data: async () => vmData,
      exec: async () => ({ statusCode: 0, stdout: "", stderr: "" }),
      fs: { writeTextFile: async () => {}, remove: async () => {} },
      delete: async () => {},
      resize: async () => {},
    };
    const fakeClient = {
      vms: {
        create: async (payload: Record<string, unknown>) => {
          createPayloads.push(payload);
          return { vm: vmRef, vmId: "vm-fs-1", data: vmData };
        },
        get: async () => ({ resources: { cpu: 2, memory: 4096, storage: 16384 } }),
        ref: () => vmRef,
      },
    } as unknown as Freestyle;

    const driver = new FreestyleProvider({ client: () => fakeClient, environment: { VERCEL_ENV: "production" } });
    await driver.create({
      image: "sh-test",
      neverSleep: true,
    } as CreateOptions);

    expect(createPayloads[0]?.idleTimeoutSeconds).toBe(-1);
    expect(createPayloads[0]?.maxRunSeconds).toBe(-1);
    expect(createPayloads[0]?.maxRunTotalSeconds).toBe(-1);
    expect(createPayloads[0]?.automaticRestart).toBe(true);

    await driver.resume("vm-fs-1", { neverSleep: true } as ResumeOptions);
    expect(updatePayloads.some((p) =>
      p.idleTimeoutSeconds === -1 &&
      p.maxRunSeconds === -1 &&
      p.maxRunTotalSeconds === -1 &&
      p.automaticRestart === true,
    )).toBe(true);

    // Outside production the provider's finite idle timer stays the backstop
    // for leaked dev machines; the runtime caps are still removed.
    updatePayloads.length = 0;
    const devDriver = new FreestyleProvider({ client: () => fakeClient, environment: { VERCEL_ENV: "preview" } });
    await devDriver.resume("vm-fs-1", { neverSleep: true } as ResumeOptions);
    expect(updatePayloads).toContainEqual({
      idleTimeoutSeconds: FREESTYLE_NON_PRODUCTION_IDLE_TIMEOUT_SECONDS,
      maxRunSeconds: -1,
      maxRunTotalSeconds: -1,
      automaticRestart: true,
    });
  });
});

describe("wake path recovery instead of failing with 502 / 409", () => {
  function wakeHarness(input: {
    readonly row?: CloudVmRow;
    readonly statuses: VMStatus[];
    readonly resumeBehavior: (attempt: number) => Effect.Effect<VMHandle, VmProviderOperationError>;
    readonly overrides?: ReadonlyMap<string, boolean>;
    readonly overridesFail?: boolean;
    /** From this probe on (0-based), getStatus never answers. */
    readonly hangFromProbe?: number;
  }) {
    const row = input.row ?? makeRow({ status: "paused" });
    const overrideReads: Array<readonly string[] | undefined> = [];
    let statusIdx = 0;
    let resumeAttempts = 0;
    const paused: string[] = [];
    const resumeOptionsSeen: Array<ResumeOptions | undefined> = [];
    const idlePauseWrites: Array<{ id: string; minutes: number }> = [];
    const statusesRecorded: string[] = [];

    const repo = {
      findUserVm: () => Effect.succeed(row),
      // Mirrors the live account filter (repository.ts accountScopeWhere): ownerTeamId must equal the billing team.
      reservePausedResume: (input: { userId: string; billingTeamId?: string | null }) =>
        Effect.succeed(row.ownerTeamId === (input.billingTeamId?.trim() || input.userId) ? { ...row, status: "running" as const } : null),
      rollbackPausedResume: () => Effect.void,
      teamNeverSleepOverrides: (args?: { teamIds?: readonly string[] }) => Effect.suspend(() => {
        overrideReads.push(args?.teamIds);
        return input.overridesFail
          ? Effect.fail(new Error("db down"))
          : Effect.succeed(input.overrides ?? new Map<string, boolean>());
      }),
      markProviderObservedStatus: (args: { status: string }) =>
        Effect.sync(() => {
          statusesRecorded.push(args.status);
          return true;
        }),
      recordUsageEvent: () => Effect.void,
      setIdlePauseMinutes: (args: { id: string; minutes: number }) =>
        Effect.sync(() => {
          idlePauseWrites.push(args);
        }),
    } as unknown as VmRepositoryShape;

    const providers = {
      getStatus: () => Effect.suspend(() => {
        if (input.hangFromProbe !== undefined && statusIdx >= input.hangFromProbe) {
          statusIdx += 1;
          return Effect.never;
        }
        const next = input.statuses[Math.min(statusIdx, input.statuses.length - 1)]!;
        statusIdx += 1;
        return Effect.succeed(next);
      }),
      resume: (_p: string, _id: string, opts?: ResumeOptions) => {
        resumeAttempts += 1;
        resumeOptionsSeen.push(opts);
        return input.resumeBehavior(resumeAttempts);
      },
      pause: (_p: string, id: string) =>
        Effect.sync(() => {
          paused.push(id);
        }),
    } as unknown as VmProviderGatewayShape;

    const layer = Layer.mergeAll(
      Layer.succeed(VmRepository, repo),
      Layer.succeed(VmProviderGateway, providers),
    );
    return { layer, paused, resumeOptionsSeen, idlePauseWrites, statusesRecorded, overrideReads, getResumeAttempts: () => resumeAttempts, getProbes: () => statusIdx };
  }

  test("recovers without pausing when provider resume() errors but VM is already running", async () => {
    const h = wakeHarness({
      statuses: ["paused", "running"],
      resumeBehavior: () =>
        Effect.fail(new VmProviderOperationError({ provider: "freestyle", operation: "resume(vm-1)", cause: new Error("502 Bad Gateway") })),
    });

    const result = await Effect.runPromise(
      resumeVm({ userId: "user-1", billingTeamId: "team-1", teamIds: ["team-1"], providerVmId: "vm-1", maxActiveVms: 5 }).pipe(Effect.provide(h.layer)),
    );
    expect(result).toEqual({ id: "vm-1", status: "running" });
    expect(h.paused).toEqual([]);
    expect(h.statusesRecorded).toEqual(["running"]);
  });

  test("recovers without pausing when provider resume() errors transiently while VM stayed paused and retry succeeds", async () => {
    const h = wakeHarness({
      statuses: ["paused", "paused"],
      resumeBehavior: (attempt) =>
        attempt === 1
          ? Effect.fail(new VmProviderOperationError({ provider: "freestyle", operation: "resume(vm-1)", cause: new Error("503 Service Unavailable") }))
          : Effect.succeed({ provider: "freestyle", providerVmId: "vm-1", status: "running", image: "devbox", createdAt: Date.now() }),
    });

    const result = await Effect.runPromise(
      Effect.gen(function* () {
        const fiber = yield* Effect.fork(
          resumeVm({ userId: "user-1", billingTeamId: "team-1", teamIds: ["team-1"], providerVmId: "vm-1", maxActiveVms: 5 }).pipe(Effect.provide(h.layer)),
        );
        yield* TestClock.adjust("5 seconds");
        return yield* Fiber.join(fiber);
      }).pipe(Effect.provide(TestContext.TestContext)),
    );
    expect(result).toEqual({ id: "vm-1", status: "running" });
    expect(h.getResumeAttempts()).toBe(2);
    expect(h.paused).toEqual([]);
  });

  test("waits out a slow wake (>10s) instead of aborting and re-pausing", async () => {
    // 15 polls of "creating" (30s at 2s intervals) then "running"
    const statuses: VMStatus[] = ["paused", ...Array<VMStatus>(15).fill("creating"), "running"];
    const h = wakeHarness({
      statuses,
      resumeBehavior: () =>
        Effect.succeed({ provider: "freestyle", providerVmId: "vm-1", status: "creating", image: "devbox", createdAt: Date.now() }),
    });

    const result = await Effect.runPromise(
      Effect.gen(function* () {
        const fiber = yield* Effect.fork(
          resumeVm({ userId: "user-1", billingTeamId: "team-1", teamIds: ["team-1"], providerVmId: "vm-1", maxActiveVms: 5 }).pipe(Effect.provide(h.layer)),
        );
        yield* TestClock.adjust("60 seconds");
        return yield* Fiber.join(fiber);
      }).pipe(Effect.provide(TestContext.TestContext)),
    );
    expect(result).toEqual({ id: "vm-1", status: "running" });
    expect(h.paused).toEqual([]);
  });

  test("falls through to resume when a concurrent wake reverts from creating back to paused", async () => {
    const h = wakeHarness({
      statuses: ["creating", "creating", "paused"],
      resumeBehavior: () =>
        Effect.succeed({ provider: "freestyle", providerVmId: "vm-1", status: "running", image: "devbox", createdAt: Date.now() }),
    });

    const result = await Effect.runPromise(
      Effect.gen(function* () {
        const fiber = yield* Effect.fork(
          resumeVm({ userId: "user-1", billingTeamId: "team-1", teamIds: ["team-1"], providerVmId: "vm-1", maxActiveVms: 5 }).pipe(Effect.provide(h.layer)),
        );
        yield* TestClock.adjust("10 seconds");
        return yield* Fiber.join(fiber);
      }).pipe(Effect.provide(TestContext.TestContext)),
    );
    expect(result).toEqual({ id: "vm-1", status: "running" });
    expect(h.getResumeAttempts()).toBe(1);
    expect(h.paused).toEqual([]);
  });

  test("resumeVm passes neverSleep and persists idlePauseMinutes=0 for built-in never-sleep teams", async () => {
    const h = wakeHarness({
      row: makeRow({ ownerTeamId: DEFAULT_NEVER_SLEEP_TEAM_ID, billingTeamId: DEFAULT_NEVER_SLEEP_TEAM_ID, status: "paused" }),
      statuses: ["paused"],
      resumeBehavior: () =>
        Effect.succeed({ provider: "freestyle", providerVmId: "vm-1", status: "running", image: "devbox", createdAt: Date.now() }),
    });

    const result = await Effect.runPromise(
      resumeVm({ userId: "user-1", billingTeamId: DEFAULT_NEVER_SLEEP_TEAM_ID, teamIds: [DEFAULT_NEVER_SLEEP_TEAM_ID], providerVmId: "vm-1", maxActiveVms: 40 }).pipe(Effect.provide(h.layer)),
    );
    expect(result).toEqual({ id: "vm-1", status: "running" });
    expect((h.resumeOptionsSeen[0] as Record<string, unknown>)?.neverSleep).toBe(true);
    expect(h.idlePauseWrites).toEqual([{ id: "row-1", minutes: 0 }]);
  });

  test("a wake honors the team's explicit neverSleep:false over the built-in list", async () => {
    const h = wakeHarness({
      row: makeRow({ ownerTeamId: DEFAULT_NEVER_SLEEP_TEAM_ID, billingTeamId: DEFAULT_NEVER_SLEEP_TEAM_ID, status: "paused" }),
      statuses: ["paused"],
      overrides: new Map([[DEFAULT_NEVER_SLEEP_TEAM_ID, false]]),
      resumeBehavior: () =>
        Effect.succeed({ provider: "freestyle", providerVmId: "vm-1", status: "running", image: "devbox", createdAt: Date.now() }),
    });

    const result = await Effect.runPromise(
      resumeVm({ userId: "user-1", billingTeamId: DEFAULT_NEVER_SLEEP_TEAM_ID, teamIds: [DEFAULT_NEVER_SLEEP_TEAM_ID], providerVmId: "vm-1", maxActiveVms: 40 }).pipe(Effect.provide(h.layer)),
    );
    expect(result).toEqual({ id: "vm-1", status: "running" });
    expect(h.overrideReads).toEqual([[DEFAULT_NEVER_SLEEP_TEAM_ID]]);
    expect((h.resumeOptionsSeen[0] as Record<string, unknown>)?.neverSleep).toBeUndefined();
    expect(h.idlePauseWrites).toEqual([]);
  });

  test("a failed settings read at wake writes no never-sleep state, even for a built-in team", async () => {
    const h = wakeHarness({
      row: makeRow({ ownerTeamId: DEFAULT_NEVER_SLEEP_TEAM_ID, billingTeamId: DEFAULT_NEVER_SLEEP_TEAM_ID, status: "paused" }),
      statuses: ["paused"],
      overridesFail: true,
      resumeBehavior: () =>
        Effect.succeed({ provider: "freestyle", providerVmId: "vm-1", status: "running", image: "devbox", createdAt: Date.now() }),
    });

    const result = await Effect.runPromise(
      resumeVm({ userId: "user-1", billingTeamId: DEFAULT_NEVER_SLEEP_TEAM_ID, teamIds: [DEFAULT_NEVER_SLEEP_TEAM_ID], providerVmId: "vm-1", maxActiveVms: 40 }).pipe(Effect.provide(h.layer)),
    );
    expect(result).toEqual({ id: "vm-1", status: "running" });
    expect((h.resumeOptionsSeen[0] as Record<string, unknown>)?.neverSleep).toBeUndefined();
    expect(h.idlePauseWrites).toEqual([]);
  });

  test("a failed settings read at wake writes no never-sleep state when only the owner team names the machine", async () => {
    // Owner and billing differ the only way a paused machine can still be woken: no billing team, so the
    // owner team alone decides. It is on the built-in list but may have opted out, and its setting is unreadable.
    const h = wakeHarness({
      row: makeRow({ ownerTeamId: DEFAULT_NEVER_SLEEP_TEAM_ID, billingTeamId: null, status: "paused" }),
      statuses: ["paused"],
      overridesFail: true,
      resumeBehavior: () =>
        Effect.succeed({ provider: "freestyle", providerVmId: "vm-1", status: "running", image: "devbox", createdAt: Date.now() }),
    });

    const result = await Effect.runPromise(
      resumeVm({ userId: "user-1", billingTeamId: DEFAULT_NEVER_SLEEP_TEAM_ID, teamIds: [DEFAULT_NEVER_SLEEP_TEAM_ID], providerVmId: "vm-1", maxActiveVms: 40 }).pipe(Effect.provide(h.layer)),
    );
    expect(result).toEqual({ id: "vm-1", status: "running" });
    expect(h.overrideReads).toEqual([[DEFAULT_NEVER_SLEEP_TEAM_ID]]);
    expect((h.resumeOptionsSeen[0] as Record<string, unknown>)?.neverSleep).toBeUndefined();
    expect(h.idlePauseWrites).toEqual([]);
  });

  test("a resume that answers starting and then falls back to paused gets the single retry, not a rollback", async () => {
    const creating = { provider: "freestyle", providerVmId: "vm-1", status: "creating", image: "devbox", createdAt: 0 } as VMHandle;
    const running = { ...creating, status: "running" } as VMHandle;
    const h = wakeHarness({
      // preflight, then the settle wait after the starting handle.
      statuses: ["paused", "creating", "paused"],
      resumeBehavior: (attempt) => Effect.succeed(attempt === 1 ? creating : running),
    });

    const result = await Effect.runPromise(
      Effect.gen(function* () {
        const fiber = yield* Effect.fork(
          resumeVm({ userId: "user-1", billingTeamId: "team-1", teamIds: ["team-1"], providerVmId: "vm-1", maxActiveVms: 5 }).pipe(Effect.provide(h.layer)),
        );
        yield* TestClock.adjust("10 seconds");
        return yield* Fiber.join(fiber);
      }).pipe(Effect.provide(TestContext.TestContext)),
    );
    expect(result).toEqual({ id: "vm-1", status: "running" });
    expect(h.getResumeAttempts()).toBe(2);
    expect(h.paused).toEqual([]);
  });

  test("the settle wait ends at 90 seconds even when every status probe hangs", async () => {
    const creating = { provider: "freestyle", providerVmId: "vm-1", status: "creating", image: "devbox", createdAt: 0 } as VMHandle;
    const h = wakeHarness({
      statuses: ["paused"],
      // The preflight answers; every probe in the settle wait hangs.
      hangFromProbe: 1,
      resumeBehavior: () => Effect.succeed(creating),
    });

    const done = await Effect.runPromise(
      Effect.gen(function* () {
        const fiber = yield* Effect.fork(
          resumeVm({ userId: "user-1", billingTeamId: "team-1", teamIds: ["team-1"], providerVmId: "vm-1", maxActiveVms: 5 }).pipe(Effect.provide(h.layer)),
        );
        // Probe timeouts (5 s each) plus 2 s sleeps used to stretch 45 attempts to ~5 minutes.
        yield* TestClock.adjust("100 seconds");
        return yield* Fiber.poll(fiber);
      }).pipe(Effect.provide(TestContext.TestContext)),
    );
    expect(done._tag).toBe("Some");
    expect(h.paused).toEqual(["vm-1"]);
  });

  test("a start error whose machine goes from creating back to paused gets the single retry, not a rollback", async () => {
    const h = wakeHarness({
      // preflight, then the probe after the error, then the settle wait.
      statuses: ["paused", "creating", "paused"],
      resumeBehavior: (attempt) => attempt === 1
        ? Effect.fail(new VmProviderOperationError({ provider: "freestyle", operation: "resume(vm-1)", cause: new Error("503") }))
        : Effect.succeed({ provider: "freestyle", providerVmId: "vm-1", status: "running", image: "devbox", createdAt: Date.now() }),
    });

    const result = await Effect.runPromise(
      Effect.gen(function* () {
        const fiber = yield* Effect.fork(
          resumeVm({ userId: "user-1", billingTeamId: "team-1", teamIds: ["team-1"], providerVmId: "vm-1", maxActiveVms: 5 }).pipe(Effect.provide(h.layer)),
        );
        yield* TestClock.adjust("10 seconds");
        return yield* Fiber.join(fiber);
      }).pipe(Effect.provide(TestContext.TestContext)),
    );
    expect(result).toEqual({ id: "vm-1", status: "running" });
    expect(h.getResumeAttempts()).toBe(2);
    expect(h.paused).toEqual([]);
  });
});

describe("never-sleep explicit override", () => {
  test("an explicit neverSleep:false override turns the built-in default off for the idle cron", async () => {
    const row = makeRow({
      id: "row-default-team-opted-out",
      providerVmId: "vm-default-team-opted-out",
      ownerTeamId: DEFAULT_NEVER_SLEEP_TEAM_ID,
      billingTeamId: DEFAULT_NEVER_SLEEP_TEAM_ID,
      status: "running",
    });
    const probed: string[] = [];
    const decisions: Array<{ outcome: string; reason: string }> = [];
    const repo = {
      idlePauseCandidates: () => Effect.succeed([row]),
      teamNeverSleepOverrides: () => Effect.succeed(new Map([[DEFAULT_NEVER_SLEEP_TEAM_ID, false]])),
      recordIdleDecision: (input: { decision: { outcome: string; reason: string } }) =>
        Effect.sync(() => {
          decisions.push({ outcome: input.decision.outcome, reason: input.decision.reason });
        }),
      recordIdleObservation: () => Effect.succeed(true),
      claimIdlePause: () => Effect.succeed(1),
      claimIdleResume: () => Effect.succeed(1),
    } as unknown as VmRepositoryShape;
    const providers = {
      exec: (_p: string, id: string) =>
        Effect.sync(() => {
          probed.push(id);
          return { exitCode: 1, stdout: "", stderr: "" };
        }),
      pause: () => Effect.void,
    } as unknown as VmProviderGatewayShape;
    const layer = Layer.mergeAll(Layer.succeed(VmRepository, repo), Layer.succeed(VmProviderGateway, providers));

    await Effect.runPromise(enforceVmIdlePause().pipe(Effect.provide(layer)));
    expect(decisions.some((d) => d.reason === "team_never_sleep")).toBe(false);
    expect(probed).toEqual(["vm-default-team-opted-out"]);
  });
});

describe("never-sleep review follow-ups", () => {
  function cronHarness(input: {
    readonly row: CloudVmRow;
    readonly overrides?: (input?: { teamIds?: readonly string[] }) => Effect.Effect<ReadonlyMap<string, boolean>, unknown>;
    readonly applyFails?: boolean;
  }) {
    const applied: string[] = [];
    const applyAttempts: string[] = [];
    const paused: string[] = [];
    const decisions: Array<{ id: string; outcome: string; reason: string; policyAppliedAt?: number }> = [];
    const repo = {
      idlePauseCandidates: () => Effect.succeed([input.row]),
      teamNeverSleepOverrides: input.overrides ?? (() => Effect.succeed(new Map<string, boolean>())),
      recordIdleDecision: (args: { id: string; decision: { outcome: string; reason: string; policyAppliedAt?: number } }) =>
        Effect.sync(() => {
          decisions.push({ id: args.id, outcome: args.decision.outcome, reason: args.decision.reason, policyAppliedAt: args.decision.policyAppliedAt });
        }),
      recordIdleObservation: () => Effect.succeed(true),
      claimIdlePause: () => Effect.succeed(1),
      claimIdleResume: () => Effect.succeed(1),
    } as unknown as VmRepositoryShape;
    const providers = {
      exec: () => Effect.succeed({ exitCode: 1, stdout: "", stderr: "" }),
      pause: (_p: string, id: string) => Effect.sync(() => { paused.push(id); }),
      applyNeverSleepPolicy: (_p: string, id: string) => Effect.suspend(() => {
        applyAttempts.push(id);
        return input.applyFails
          ? Effect.fail(new VmProviderOperationError({ provider: "freestyle", operation: "applyNeverSleepPolicy", cause: new Error("503") }))
          : Effect.sync(() => { applied.push(id); });
      }),
    } as unknown as VmProviderGatewayShape;
    const layer = Layer.mergeAll(Layer.succeed(VmRepository, repo), Layer.succeed(VmProviderGateway, providers));
    return { layer, applied, applyAttempts, paused, decisions };
  }

  const runningDefaultTeamRow = (lastDecision?: Record<string, unknown>) => makeRow({
    id: "row-ns",
    providerVmId: "vm-ns",
    ownerTeamId: DEFAULT_NEVER_SLEEP_TEAM_ID,
    billingTeamId: DEFAULT_NEVER_SLEEP_TEAM_ID,
    status: "running",
    providerMetadata: { networkIpv4: "10.0.0.2", ...(lastDecision ? { cmuxIdleLastDecision: lastDecision } : {}) },
  });

  test("a failed never-sleep settings read fails the run instead of pausing exempt machines", async () => {
    const h = cronHarness({
      row: makeRow({ status: "running", ownerTeamId: "team-custom", billingTeamId: "team-custom" }),
      overrides: () => Effect.fail(new Error("db down")),
    });
    const exit = await Effect.runPromiseExit(enforceVmIdlePause().pipe(Effect.provide(h.layer)));
    expect(exit._tag).toBe("Failure");
    expect(h.paused).toEqual([]);
    expect(h.decisions).toEqual([]);
  });

  const NOW = Date.UTC(2026, 11, 3, 12, 0, 0);
  const runAt = (layer: Layer.Layer<VmRepository | VmProviderGateway>, at = NOW) =>
    Effect.runPromise(enforceVmIdlePause({ now: () => at }).pipe(Effect.provide(layer)));
  const priorDecision = (reason: string, policyAppliedAt?: number) => ({
    at: NOW - 5 * 60_000,
    outcome: "off",
    reason,
    run: { checked: 1, elapsedMs: 1 },
    ...(policyAppliedAt !== undefined ? { policyAppliedAt } : {}),
  });

  test("the cron reads never-sleep settings only for its batch's owner and billing teams", async () => {
    const reads: Array<readonly string[] | undefined> = [];
    const h = cronHarness({
      row: makeRow({ status: "running", ownerTeamId: "team-owner", billingTeamId: "team-billing" }),
      overrides: (input) => Effect.sync(() => {
        reads.push(input?.teamIds);
        return new Map<string, boolean>();
      }),
    });
    await runAt(h.layer);
    expect(reads.map((ids) => [...(ids ?? [])].sort())).toEqual([["team-billing", "team-owner"]]);
  });

  test("the cron applies the provider policy the first time it sees a never-sleep machine", async () => {
    const h = cronHarness({ row: runningDefaultTeamRow() });
    await runAt(h.layer);
    expect(h.applied).toEqual(["vm-ns"]);
    // Each check is recorded, then republished with the run totals.
    expect(h.decisions.map((d) => d.id)).toContain("row-ns");
    expect(h.decisions.every((d) => d.outcome === "off" && d.reason === "team_never_sleep" && d.policyAppliedAt === NOW)).toBe(true);
  });

  test("the cron skips the provider call while the last successful apply is fresh, and keeps its time", async () => {
    const appliedAt = NOW - 30 * 60_000;
    const h = cronHarness({ row: runningDefaultTeamRow(priorDecision("team_never_sleep", appliedAt)) });
    await runAt(h.layer);
    expect(h.applyAttempts).toEqual([]);
    expect(h.decisions.map((d) => d.id)).toContain("row-ns");
    expect(h.decisions.every((d) => d.reason === "team_never_sleep" && d.policyAppliedAt === appliedAt)).toBe(true);
  });

  test("the hourly reapply counts from the last successful apply, not from the last check", async () => {
    // The previous check was five minutes ago (the cron's cadence), but the
    // last apply was over an hour ago: the policy is reapplied.
    const h = cronHarness({ row: runningDefaultTeamRow(priorDecision("team_never_sleep", NOW - 61 * 60_000)) });
    await runAt(h.layer);
    expect(h.applied).toEqual(["vm-ns"]);
    expect(h.decisions.every((d) => d.policyAppliedAt === NOW)).toBe(true);

    // A decision written before policyAppliedAt existed is treated as never applied.
    const legacy = cronHarness({ row: runningDefaultTeamRow(priorDecision("team_never_sleep")) });
    await runAt(legacy.layer);
    expect(legacy.applied).toEqual(["vm-ns"]);
  });

  test("a failed apply is recorded pending, so the next run retries it, and never pauses", async () => {
    const failing = cronHarness({
      row: runningDefaultTeamRow(priorDecision("team_never_sleep_policy_pending")),
      applyFails: true,
    });
    await runAt(failing.layer);
    expect(failing.applyAttempts).toEqual(["vm-ns"]);
    expect(failing.paused).toEqual([]);
    expect(failing.decisions.map((d) => d.id)).toContain("row-ns");
    expect(failing.decisions.every((d) => d.outcome === "off" && d.reason === "team_never_sleep_policy_pending" && d.policyAppliedAt === undefined)).toBe(true);

    // The next run, five minutes later, calls the provider again; a success records the apply.
    const next = NOW + 5 * 60_000;
    const retry = cronHarness({ row: runningDefaultTeamRow({ ...priorDecision("team_never_sleep_policy_pending"), at: NOW }) });
    await runAt(retry.layer, next);
    expect(retry.applyAttempts).toEqual(["vm-ns"]);
    expect(retry.paused).toEqual([]);
    expect(retry.decisions).toContainEqual(
      expect.objectContaining({ id: "row-ns", outcome: "off", reason: "team_never_sleep", policyAppliedAt: next }),
    );
    expect(retry.decisions.every((d) => d.reason === "team_never_sleep" && d.policyAppliedAt === next)).toBe(true);
  });

  test("isVmNeverSleep uses owner or billing team, and an explicit override wins", () => {
    expect(teamOverride.isVmNeverSleep({ ownerTeamId: "team-other", billingTeamId: DEFAULT_NEVER_SLEEP_TEAM_ID })).toBe(true);
    expect(teamOverride.isVmNeverSleep({ ownerTeamId: DEFAULT_NEVER_SLEEP_TEAM_ID, billingTeamId: null })).toBe(true);
    expect(teamOverride.isVmNeverSleep({ ownerTeamId: "a", billingTeamId: "b" })).toBe(false);
    expect(teamOverride.isVmNeverSleep({
      ownerTeamId: DEFAULT_NEVER_SLEEP_TEAM_ID,
      billingTeamId: DEFAULT_NEVER_SLEEP_TEAM_ID,
      overrides: new Map([[DEFAULT_NEVER_SLEEP_TEAM_ID, false]]),
    })).toBe(false);
  });

  test("a wake recovered after a start error applies the provider policy", async () => {
    // The live reservation looks the row up by owner team = billing team.
    const row = makeRow({ ownerTeamId: DEFAULT_NEVER_SLEEP_TEAM_ID, billingTeamId: DEFAULT_NEVER_SLEEP_TEAM_ID, status: "paused" });
    let statusIdx = 0;
    const statuses: VMStatus[] = ["paused", "running"];
    const applied: string[] = [];
    const resumeOpts: Array<ResumeOptions | undefined> = [];
    const repo = {
      findUserVm: () => Effect.succeed(row),
      reservePausedResume: () => Effect.succeed({ ...row, status: "running" as const }),
      rollbackPausedResume: () => Effect.void,
      markProviderObservedStatus: () => Effect.succeed(true),
      recordUsageEvent: () => Effect.void,
      setIdlePauseMinutes: () => Effect.void,
    } as unknown as VmRepositoryShape;
    const providers = {
      getStatus: () => Effect.sync(() => statuses[Math.min(statusIdx++, statuses.length - 1)]!),
      resume: (_p: string, _id: string, opts?: ResumeOptions) => {
        resumeOpts.push(opts);
        return Effect.fail(new VmProviderOperationError({ provider: "freestyle", operation: "resume(vm-1)", cause: new Error("502") }));
      },
      pause: () => Effect.void,
      applyNeverSleepPolicy: (_p: string, id: string) => Effect.sync(() => { applied.push(id); }),
    } as unknown as VmProviderGatewayShape;
    const layer = Layer.mergeAll(Layer.succeed(VmRepository, repo), Layer.succeed(VmProviderGateway, providers));
    const result = await Effect.runPromise(
      resumeVm({ userId: "user-1", billingTeamId: DEFAULT_NEVER_SLEEP_TEAM_ID, teamIds: [DEFAULT_NEVER_SLEEP_TEAM_ID], providerVmId: "vm-1", maxActiveVms: 40 }).pipe(Effect.provide(layer)),
    );
    expect(result).toEqual({ id: "vm-1", status: "running" });
    expect((resumeOpts[0] as Record<string, unknown>)?.neverSleep).toBe(true);
    expect(applied).toEqual(["vm-1"]);
  });
});
