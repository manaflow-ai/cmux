import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import { randomUUID } from "node:crypto";
import * as Deferred from "effect/Deferred";
import * as Effect from "effect/Effect";
import * as Fiber from "effect/Fiber";
import * as Layer from "effect/Layer";
import postgres, { type Sql } from "postgres";
import { closeCloudDbForTests } from "../db/client";
import {
  hasOutstandingPauseIntent,
  vmIdleObservationFromRow,
  vmIdlePauseMinutesFromRow,
  vmLastApiActivityFromRow,
  vmPauseReasonFromRow,
  VM_IDLE_PAUSE_CHOICES,
  VM_IDLE_PAUSE_DEFAULT_MINUTES,
  type VmIdleDecision,
  type VmIdleObservation,
} from "../services/vms/idlePause";
import { VmBillingGateway, noOpVmBillingGateway } from "../services/vms/billingGateway";
import { VmDatabaseError } from "../services/vms/errors";
import { pauseBudgetVm, pauseGoVm } from "../services/vms/goPause";
import { enforceVmIdlePause } from "../services/vms/idlePauseJob";
import { parseCreateIdlePause, parseIdlePauseBody } from "../services/vms/idlePauseRoute";
import { VmProviderGateway, type VmProviderGatewayShape } from "../services/vms/providerGateway";
import { VmRepository, vmRepositoryLiveShape, type CloudVmRow, type VmRepositoryShape } from "../services/vms/repository";
import { execVm, getVm, pauseVm, resizeVm, setVmIdlePause } from "../services/vms/workflows";
import type { VmIdleDecideInput, VmIdlePolicy } from "../services/vms/idlePolicyClient";

// Idle auto-pause (pilot blocker 1a): the cron's claim, fences and pause. The
// policy itself (the guest probe script, the activity rules and their
// thresholds) lives in the Cloud platform and is tested there; the cron here
// runs against a stand-in policy and fake repository and provider layers, and
// the SQL runs against Postgres when CMUX_DB_TEST=1.

setDefaultTimeout(30_000);

const MIN = 60_000;
const T0 = Date.parse("2026-10-21T12:00:00Z");
const VM = "fs-1";
/** A busy-CPU counter that does not move: an idle machine's CPU sample. */
const CPU0 = 4_000_000;

/**
 * A stand-in for the platform's policy, enough to drive the cron: any reported
 * activity is active, a CPU counter that moved is active, and otherwise the
 * stretch runs from the stored observation until the timeout.
 */
function stubDecide(input: VmIdleDecideInput): VmIdleDecision {
  if (!(input.minutes > 0)) return { pause: false, reason: "off", observation: null };
  if (!input.privateAddressKnown) return { pause: false, reason: "unknown:address", observation: null };
  let probe: Record<string, unknown> | null = null;
  try {
    const parsed: unknown = input.probeStdout === null ? null : JSON.parse(input.probeStdout.trim().split("\n").pop() ?? "");
    probe = parsed && typeof parsed === "object" ? (parsed as Record<string, unknown>) : null;
  } catch {
    probe = null;
  }
  if (!probe || probe.v !== 1) return { pause: false, reason: "unknown:probe", observation: null };
  const daemon = (probe.daemon ?? {}) as Record<string, unknown>;
  const acpmux = (probe.acpmux ?? {}) as Record<string, unknown>;
  const counts: Record<string, unknown> = {
    attached_clients: daemon.attached_clients,
    live_agents: daemon.live_agents,
    busy_sessions: acpmux.busy_sessions,
    busy_terminals: probe.busy_terminals,
    ssh_sessions: probe.ssh_sessions,
    inbound_connections: probe.inbound_connections,
  };
  const active = Object.keys(counts).filter((key) => typeof counts[key] === "number" && (counts[key] as number) > 0);
  if (active.length > 0) return { pause: false, reason: `active:${active.join(",")}`, observation: null };
  const cpuBusyMs = typeof probe.cpu_busy_ms === "number" ? probe.cpu_busy_ms : undefined;
  const previous = input.previous;
  if (previous?.cpuBusyMs !== undefined && cpuBusyMs !== undefined && cpuBusyMs !== previous.cpuBusyMs) {
    return { pause: false, reason: "active:cpu", observation: null };
  }
  const idleSince = previous?.idleSince ?? input.now;
  const observation: VmIdleObservation = { providerVmId: input.providerVmId, idleSince, observedAt: input.now, ...(cpuBusyMs !== undefined ? { cpuBusyMs } : {}) };
  const lastActivity = Math.max(idleSince, input.lastApiActivityAt ?? idleSince);
  if (input.now - lastActivity >= input.minutes * MIN) return { pause: true, reason: "idle_timeout", observation };
  return { pause: false, reason: "idle", observation };
}

const stubPolicy: VmIdlePolicy = {
  probeScript: async () => ({ script: "print('{}')", timeoutMs: 30_000 }),
  decide: async (input) => stubDecide(input),
};



describe("idle auto-pause default", () => {
  test("is on at 30 minutes, with the choices Off, 15, 30, 60 and 120", () => {
    expect(VM_IDLE_PAUSE_DEFAULT_MINUTES).toBe(30);
    expect([...VM_IDLE_PAUSE_CHOICES]).toEqual([0, 15, 30, 60, 120]);
  });

  test("a machine without its own setting gets the default; its own setting wins; junk is ignored", () => {
    expect(vmIdlePauseMinutesFromRow({ providerMetadata: {} })).toBe(30);
    expect(vmIdlePauseMinutesFromRow({ providerMetadata: null })).toBe(30);
    expect(vmIdlePauseMinutesFromRow({ providerMetadata: { cmuxIdlePauseMinutes: 0 } })).toBe(0);
    expect(vmIdlePauseMinutesFromRow({ providerMetadata: { cmuxIdlePauseMinutes: 120 } })).toBe(120);
    expect(vmIdlePauseMinutesFromRow({ providerMetadata: { cmuxIdlePauseMinutes: 45 } })).toBe(30);
    expect(vmIdlePauseMinutesFromRow({ providerMetadata: { cmuxIdlePauseMinutes: "15" } })).toBe(30);
  });
});




function machineRow(overrides: Partial<CloudVmRow> = {}): CloudVmRow {
  return {
    id: "row-1",
    userId: "user-1",
    billingTeamId: "team-1",
    ownerTeamId: "team-1",
    coderouterPoolId: null,
    billingPlanId: "pro",
    provider: "freestyle",
    providerVmId: VM,
    displayName: null,
    slug: "brave-otter",
    imageId: "sh-devbox",
    imageVersion: null,
    status: "running",
    idempotencyKey: null,
    createdAt: new Date("2026-09-01T00:00:00Z"),
    updatedAt: new Date("2026-09-01T00:00:00Z"),
    destroyedAt: null,
    failureCode: null,
    failureMessage: null,
    providerMetadata: { networkIpv4: "10.192.0.5" },
    networkPolicy: null,
    networkPolicyStatus: null,
    agentUpdates: null,
    ...overrides,
  };
}

type ObservedStatusInput = Parameters<VmRepositoryShape["markProviderObservedStatus"]>[0];

function omit(metadata: Record<string, unknown>, key: string): Record<string, unknown> {
  return Object.fromEntries(Object.entries(metadata).filter(([k]) => k !== key));
}

function withoutObservation(metadata: Record<string, unknown>): Record<string, unknown> {
  return omit(metadata, "cmuxIdleObservation");
}

/** The row's idle fence (repository.ts cmuxIdleEpoch); 0 when never written. */
function epochOf(row: CloudVmRow): number {
  const stored = row.providerMetadata?.cmuxIdleEpoch;
  return typeof stored === "number" ? stored : 0;
}

/** Metadata with the fence moved on, as every write that can change the idle verdict does. */
function bumped(row: CloudVmRow, metadata: Record<string, unknown> = row.providerMetadata ?? {}): Record<string, unknown> {
  return { ...metadata, cmuxIdleEpoch: epochOf(row) + 1 };
}

/** What the live markProviderObservedStatus leaves in providerMetadata (repository.ts observedStatusMetadata). */
function observedStatusMetadata(metadata: Record<string, unknown>, input: ObservedStatusInput, nextEpoch: number): Record<string, unknown> {
  // A claim is settled only by a decision (a stated pause), the cron's own fenced write, or a destroy;
  // the status reconciler's write keeps it for the cron to resolve.
  const settles = input.pauseReason !== undefined || input.expectIdleEpoch !== undefined || input.status === "destroyed";
  const base = settles ? omit(withoutObservation(metadata), "cmuxIdlePauseClaim") : withoutObservation(metadata);
  if (input.status !== "paused") return omit(omit(base, "cmuxPauseReason"), "cmuxPauseIntentEpoch");
  // A pause that says why is someone's decision, stamped with the fence it set; the status reconciler's write says nothing.
  return input.pauseReason ? { ...omit(base, "cmuxPendingPause"), cmuxPauseReason: input.pauseReason, cmuxPauseIntentEpoch: nextEpoch } : base;
}

/**
 * Fake repository and provider layers. The repository mirrors the live writes
 * on `rows`: a status write drops the idle observation, the cron's write
 * stores the observation and the check time, and `resume` does what
 * reservePausedResume does. Every write that can change the idle verdict moves
 * the row's fence (cmuxIdleEpoch), and the cron's fenced writes lose when it
 * moved, like the live SQL. `reread` changes what the pre-pause re-read sees;
 * `duringProbe` and `duringPause` run other writers while the probe or the
 * provider pause is under way.
 */
/** What a hook can do to the world mid-run. A hook may return an Effect, which runs in place. */
type FakeContext = {
  /** A person's Pause Machine, through the real pause path (pauseVm). */
  readonly userPause: (id: string) => Effect.Effect<void>;
  readonly reconcilerSees: (id: string, status: "paused" | "running") => void;
  readonly providerState: Map<string, "running" | "paused">;
};

type FakeHook = (repo: VmRepositoryShape, ctx: FakeContext) => unknown;

function cronFakes(
  rows: CloudVmRow[],
  probeOut: (vmId: string, call: number) => { exitCode: number; stdout: string } | "fails",
  fakeOptions: {
    readonly reread?: (row: CloudVmRow) => CloudVmRow | null;
    readonly duringProbe?: (repo: VmRepositoryShape, ctx: FakeContext) => void;
    readonly duringPause?: FakeHook;
    /** Runs inside the compensating resume's fence claim, before it checks the fence. */
    readonly beforeResumeClaim?: FakeHook;
    /** Runs inside each provider status read, before it answers. */
    readonly duringStatus?: FakeHook;
    /** Runs inside each provider status read, after it has its answer (the caller acts on a stale read). */
    readonly afterStatus?: FakeHook;
    /** Runs inside a later (plain) provider pause before it lands: an Effect here holds that pause in flight. */
    readonly holdPause?: () => Effect.Effect<void> | undefined;
    /** Runs right after the provider resumes, before the caller records it. */
    readonly afterResume?: FakeHook;
    /** Runs right after a compensating resume's fence claim succeeds. */
    readonly afterResumeClaim?: FakeHook;
    /** Every runtime cap write but the pause's own zero fails. */
    readonly budgetFails?: boolean;
    /** "accepted": the provider pauses, then the call errors (a lost answer); "refused": it errors without pausing. */
    readonly pauseFails?: "accepted" | "refused";
    /** How many provider status reads fail before they answer. */
    readonly statusFailures?: number;
  } = {},
) {
  const recorded = {
    execs: [] as Array<{ vmId: string; asRoot: boolean | undefined; command: string; cancelOnInterrupt?: boolean }>,
    paused: [] as string[],
    statuses: [] as Array<{ id: string; status: string; pauseReason?: string }>,
    observations: [] as Array<{ id: string; observation: VmIdleObservation | null }>,
    probedAt: [] as Array<{ id: string; probedAt: number }>,
    apiActivity: [] as Array<{ id: string; at: number }>,
    events: [] as Array<Record<string, unknown>>,
    minutes: [] as Array<{ id: string; minutes: number }>,
    resumed: [] as string[],
    /** Provider runtime budgets set, in order (a Go machine's pause zeroes it). */
    budgets: [] as Array<number | null>,
    /** Provider calls and recorded writes, in order: budget:N, resume, status:S, observation. */
    log: [] as string[],
  };
  const providerState = new Map<string, "running" | "paused">();
  const probeCalls = new Map<string, number>();
  let statusFailures = fakeOptions.statusFailures ?? 0;
  const ctx = { providerState } as { -readonly [K in keyof FakeContext]: FakeContext[K] };
  const runHook = (hook: FakeHook | undefined): Effect.Effect<void> => Effect.suspend(() => {
    const out = hook?.(repo, ctx);
    return Effect.isEffect(out) ? Effect.asVoid(out as Effect.Effect<unknown>) : Effect.void;
  });
  const fenced = (row: CloudVmRow, epoch: number | undefined) => epoch === undefined || epochOf(row) === epoch;
  const update = (id: string, change: (row: CloudVmRow) => CloudVmRow) => {
    const index = rows.findIndex((r) => r.id === id);
    if (index >= 0) rows[index] = change(rows[index]);
  };
  const repo = {
    // Like the live query: running machines only.
    // Like the live query: running machines, and any live row still holding an idle pause claim.
    idlePauseCandidates: () => Effect.sync(() => rows.filter((r) => r.status === "running" || (r.status !== "destroyed" && r.providerMetadata?.cmuxIdlePauseClaim !== undefined))),
    recordIdleDecision: (input: { id: string; providerVmId: string; checkId: string; decision: { at: number; outcome: string; reason: string; run: { checked: number; elapsedMs: number } } }) => Effect.sync(() => {
      update(input.id, (row) => {
        if (row.providerVmId !== input.providerVmId) return row;
        const previous = row.providerMetadata?.cmuxIdleLastDecision as { at: number; checkId: string } | undefined;
        if (previous && previous.at > input.decision.at) return row;
        if (previous && previous.at === input.decision.at && previous.checkId !== input.checkId) return row;
        return { ...row, providerMetadata: { ...row.providerMetadata, cmuxIdleLastDecision: { ...input.decision, checkId: input.checkId },
          cmuxIdleProbedAt: Math.max(Number(row.providerMetadata?.cmuxIdleProbedAt) || 0, input.decision.at) } };
      });
    }),
    recordIdleObservation: (input: { id: string; providerVmId: string; observation: VmIdleObservation | null; probedAt: number; epoch?: number }) => Effect.sync(() => {
      recorded.observations.push({ id: input.id, observation: input.observation });
      recorded.probedAt.push({ id: input.id, probedAt: input.probedAt });
      let won = false;
      update(input.id, (row) => {
        if (row.status !== "running" || row.providerVmId !== input.providerVmId || !fenced(row, input.epoch)) return row;
        won = true;
        recorded.log.push("observation");
        return {
          ...row,
          providerMetadata: bumped(row, {
            ...omit(withoutObservation(row.providerMetadata ?? {}), "cmuxIdlePauseClaim"),
            ...(input.observation ? { cmuxIdleObservation: input.observation } : {}),
            cmuxIdleProbedAt: input.probedAt,
          }),
        };
      });
      return won;
    }),
    claimIdlePause: (input: { id: string; providerVmId: string; epoch: number }) => Effect.sync(() => {
      let claimed: number | null = null;
      update(input.id, (row) => {
        if (row.status !== "running" || row.providerVmId !== input.providerVmId || epochOf(row) !== input.epoch) return row;
        if (hasOutstandingPauseIntent(row, Date.now())) return row;
        claimed = input.epoch + 1;
        return { ...row, providerMetadata: bumped(row, { ...(row.providerMetadata ?? {}), cmuxIdlePauseClaim: input.epoch + 1 }) };
      });
      return claimed;
    }),
    claimIdleResume: (input: { id: string; providerVmId: string; epoch: number }) => runHook(fakeOptions.beforeResumeClaim).pipe(Effect.andThen(Effect.sync(() => {
      let claimed: number | null = null;
      update(input.id, (row) => {
        if (row.status === "destroyed" || row.providerVmId !== input.providerVmId || epochOf(row) !== input.epoch) return row;
        if (hasOutstandingPauseIntent(row, Date.now())) return row;
        claimed = input.epoch + 1;
        return { ...row, providerMetadata: bumped(row) };
      });
      return claimed;
    })), Effect.tap((claimed) => (claimed === null ? Effect.void : runHook(fakeOptions.afterResumeClaim)))),
    recordVmApiActivity: (input: { id: string; providerVmId: string; at: number }) => Effect.sync(() => {
      recorded.apiActivity.push({ id: input.id, at: input.at });
      update(input.id, (row) => ({ ...row, providerMetadata: bumped(row, { ...(row.providerMetadata ?? {}), cmuxLastApiActivityAt: input.at }) }));
      return true;
    }),
    reservePausedResume: (input: { id: string }) => Effect.sync(() => {
      update(input.id, (row) => row.status !== "paused" ? row : {
        ...row,
        status: "running",
        updatedAt: new Date(row.updatedAt.getTime() + 1),
        providerMetadata: bumped(row, observedStatusMetadata(row.providerMetadata ?? {}, { id: row.id, providerVmId: row.providerVmId ?? "", status: "running" }, 0)),
      });
      return rows.find((r) => r.id === input.id) ?? null;
    }),
    findUserVm: (input: { providerVmId: string }) => Effect.sync(() => {
      const row = rows.find((r) => r.providerVmId === input.providerVmId && r.status !== "destroyed") ?? null;
      return row && fakeOptions.reread ? fakeOptions.reread(row) : row;
    }),
    markProviderObservedStatus: (input: ObservedStatusInput & { expectIdleEpoch?: number }) => Effect.sync(() => {
      const row = rows.find((r) => r.id === input.id);
      if (!row || row.providerVmId !== input.providerVmId || row.status === "destroyed") return false;
      if (input.expectIdleEpoch !== undefined && epochOf(row) !== input.expectIdleEpoch) return false;
      recorded.statuses.push({ id: input.id, status: input.status, ...(input.pauseReason ? { pauseReason: input.pauseReason } : {}) });
      recorded.log.push(`status:${input.status}`);
      update(input.id, (current) => ({
        ...current,
        status: input.status,
        updatedAt: new Date(current.updatedAt.getTime() + 1),
        providerMetadata: bumped(current, observedStatusMetadata(current.providerMetadata ?? {}, input, epochOf(current) + 1)),
      }));
      return true;
    }),
    recordUsageEvent: (input: { metadata?: Record<string, unknown> }) => {
      recorded.events.push(input.metadata ?? {});
      return Effect.void;
    },
    recordPauseIntent: (input: { id: string; providerVmId: string; cause: string }) => Effect.sync(() => {
      const row = rows.find((r) => r.id === input.id);
      if (!row || row.providerVmId !== input.providerVmId || row.status === "destroyed") return null;
      const epoch = epochOf(row) + 1;
      update(input.id, (current) => ({
        ...current,
        providerMetadata: bumped(current, { ...(current.providerMetadata ?? {}), cmuxPendingPause: { cause: input.cause, epoch, requestedAt: Date.now() } }),
      }));
      return epoch;
    }),
    clearPauseIntent: (input: { id: string; epoch: number }) => Effect.sync(() => {
      update(input.id, (row) => {
        const pending = row.providerMetadata?.cmuxPendingPause as { epoch?: number } | undefined;
        return pending?.epoch === input.epoch ? { ...row, providerMetadata: omit(row.providerMetadata ?? {}, "cmuxPendingPause") } : row;
      });
    }),
    mergeProviderMetadata: (input: { id: string; patch: Record<string, unknown> }) => Effect.sync(() => {
      update(input.id, (row) => ({ ...row, providerMetadata: { ...(row.providerMetadata ?? {}), ...input.patch } }));
    }),
    setIdlePauseMinutes: (input: { id: string; minutes: number }) => Effect.sync(() => {
      recorded.minutes.push(input);
      update(input.id, (row) => ({ ...row, providerMetadata: bumped(row, { ...(row.providerMetadata ?? {}), cmuxIdlePauseMinutes: input.minutes }) }));
    }),
  } as unknown as VmRepositoryShape;
  const provider = {
    exec: (_provider: string, vmId: string, command: string, options?: { asRoot?: boolean; cancelOnInterrupt?: boolean }) => {
      recorded.execs.push({ vmId, asRoot: options?.asRoot, command, cancelOnInterrupt: options?.cancelOnInterrupt });
      const call = probeCalls.get(vmId) ?? 0;
      probeCalls.set(vmId, call + 1);
      if (call === 0) fakeOptions.duringProbe?.(repo, ctx);
      const out = probeOut(vmId, call);
      return out === "fails" ? Effect.fail(new Error("exec failed")) : Effect.succeed({ ...out, stderr: "" });
    },
    pause: (_provider: string, vmId: string) => Effect.suspend(() => {
      const paused = recorded.paused.length;
      recorded.paused.push(vmId);
      // Only the cron's first provider pause fails or runs the hook; a later re-pause is plain.
      if (paused > 0) return (fakeOptions.holdPause?.() ?? Effect.void).pipe(Effect.andThen(Effect.sync(() => providerState.set(vmId, "paused"))));
      if (fakeOptions.pauseFails !== "refused") providerState.set(vmId, "paused");
      return runHook(fakeOptions.duringPause).pipe(
        Effect.andThen(fakeOptions.pauseFails ? Effect.fail(new Error("pause: connection reset")) : Effect.void),
      );
    }),
    getStatus: (_provider: string, vmId: string) => runHook(fakeOptions.duringStatus).pipe(Effect.andThen(Effect.suspend(() => {
      if (statusFailures > 0) {
        statusFailures -= 1;
        return Effect.fail(new Error("status: timed out"));
      }
      const answer = providerState.get(vmId) ?? "running";
      return runHook(fakeOptions.afterStatus).pipe(Effect.as(answer));
    }))),
    setRuntimeBudget: (_provider: string, _vmId: string, seconds: number | null) => Effect.suspend(() => {
      if (fakeOptions.budgetFails && seconds !== 0) return Effect.fail(new Error("runtime limit: connection reset"));
      recorded.budgets.push(seconds);
      recorded.log.push(`budget:${seconds}`);
      return Effect.void;
    }),
    resume: (_provider: string, vmId: string) => Effect.sync(() => {
      recorded.resumed.push(vmId);
      recorded.log.push("resume");
      providerState.set(vmId, "running");
    }).pipe(Effect.andThen(runHook(fakeOptions.afterResume)), Effect.as({ id: vmId, status: "running" })),
  } as unknown as VmProviderGatewayShape;
  // main's access check (requireAccessibleUserVm) also reads the billing gateway.
  const layer = Layer.mergeAll(
    Layer.succeed(VmRepository, repo),
    Layer.succeed(VmProviderGateway, provider),
    Layer.succeed(VmBillingGateway, noOpVmBillingGateway()),
  );
  /** A person's Pause Machine landing now, through pauseVm: whatever that path records is what the cron sees. */
  const userPause = (id: string): Effect.Effect<void> => Effect.suspend(() => {
    const row = rows.find((r) => r.id === id);
    if (!row?.providerVmId) return Effect.void;
    return pauseVm({ userId: row.userId, billingTeamId: row.billingTeamId, teamIds: [row.billingTeamId ?? ""], providerVmId: row.providerVmId }).pipe(
      Effect.provide(layer),
      Effect.asVoid,
      Effect.orDie,
    );
  });
  /** The status reconciler recording the provider's state: no reason, no intent. */
  const reconcilerSees = (id: string, status: "paused" | "running") => {
    const row = rows.find((r) => r.id === id);
    if (!row?.providerVmId) return;
    Effect.runSync(repo.markProviderObservedStatus({ id, providerVmId: row.providerVmId, status }));
  };
  /** A resume as reservePausedResume writes it: running again, observation dropped, fence and updatedAt moved. */
  const resume = (id: string, at: number) => update(id, (row) => ({
    ...row,
    status: "running",
    updatedAt: new Date(at),
    providerMetadata: bumped(row, withoutObservation(row.providerMetadata ?? {})),
  }));
  ctx.userPause = userPause;
  ctx.reconcilerSees = reconcilerSees;
  return { recorded, layer, resume, repo, provider, providerState, userPause, reconcilerSees };
}

function byId<T extends { readonly id: string }>(items: readonly T[]): T[] {
  return [...items].sort((a, b) => a.id.localeCompare(b.id));
}

const probeLine = (overrides: Record<string, unknown> = {}) => JSON.stringify({
  v: 1,
  daemon: { attached_clients: 0, live_agents: 0, last_user_input_at_ms: null, last_agent_action_at_ms: null },
  acpmux: { busy_sessions: 0, last_updated_at_ms: null },
  busy_terminals: 0,
  ssh_sessions: 0,
  inbound_connections: 0,
  cpu_busy_ms: CPU0,
  ...overrides,
});

describe("idle pause cron", () => {
  test("pauses an idle machine past its timeout through the pause path, with reason idle", async () => {
    const idle = machineRow({
      providerMetadata: { networkIpv4: "10.192.0.5", cmuxIdleObservation: { providerVmId: VM, idleSince: T0 - 31 * MIN, observedAt: T0 - 5 * MIN, cpuBusyMs: CPU0 } },
    });
    const { recorded, layer } = cronFakes([idle], () => ({ exitCode: 0, stdout: probeLine() }));
    const summary = await Effect.runPromise(enforceVmIdlePause({ now: () => T0, policy: stubPolicy }).pipe(Effect.provide(layer)));
    expect(summary).toMatchObject({ checked: 1, paused: 1, errors: 0 });
    // The probe, then the re-probe inside the claim just before the provider pause.
    expect(recorded.execs).toHaveLength(2);
    expect(recorded.execs[0]).toMatchObject({ vmId: VM, asRoot: true });
    expect(recorded.execs[0].command).toContain("10.192.0.5");
    expect(recorded.paused).toEqual([VM]);
    expect(recorded.statuses).toEqual([{ id: "row-1", status: "paused", pauseReason: "idle" }]);
    expect(recorded.events).toEqual([{ source: "idle", automated: true }]);
  });

  test("the probe's exec is cancelled at the provider when its budget runs out", async () => {
    // Effect.timeout only interrupts the fiber; the gateway aborts the provider request only with cancelOnInterrupt.
    const { recorded, layer } = cronFakes([machineRow()], () => ({ exitCode: 0, stdout: probeLine() }));
    await Effect.runPromise(enforceVmIdlePause({ now: () => T0, policy: stubPolicy }).pipe(Effect.provide(layer)));
    expect(recorded.execs.length).toBeGreaterThan(0);
    expect(recorded.execs.map((e) => e.cancelOnInterrupt)).toEqual(recorded.execs.map(() => true));
  });

  test("a machine running an agent turn is not paused and its stretch is cleared", async () => {
    const busy = machineRow({
      providerMetadata: { networkIpv4: "10.192.0.5", cmuxIdleObservation: { providerVmId: VM, idleSince: T0 - 90 * MIN, observedAt: T0 - 5 * MIN, cpuBusyMs: CPU0 } },
    });
    const { recorded, layer } = cronFakes([busy], () => ({ exitCode: 0, stdout: probeLine({ acpmux: { busy_sessions: 1, last_updated_at_ms: null } }) }));
    const summary = await Effect.runPromise(enforceVmIdlePause({ now: () => T0, policy: stubPolicy }).pipe(Effect.provide(layer)));
    expect(summary).toMatchObject({ checked: 1, paused: 0, active: 1 });
    expect(recorded.paused).toEqual([]);
    expect(recorded.observations).toEqual([{ id: "row-1", observation: null }]);
  });

  test("a failed or garbled probe is unknown and never pauses", async () => {
    const previous = { providerVmId: VM, idleSince: T0 - 90 * MIN, observedAt: T0 - 5 * MIN, cpuBusyMs: CPU0 };
    for (const out of ["fails", { exitCode: 1, stdout: probeLine() }, { exitCode: 0, stdout: "python3: not found" }] as const) {
      const { recorded, layer } = cronFakes([machineRow({ providerMetadata: { networkIpv4: "10.192.0.5", cmuxIdleObservation: previous } })], () => out);
      const summary = await Effect.runPromise(enforceVmIdlePause({ now: () => T0, policy: stubPolicy }).pipe(Effect.provide(layer)));
      expect(summary).toMatchObject({ checked: 1, paused: 0, unknown: 1, errors: 0 });
      expect(recorded.paused).toEqual([]);
    }
  });

  test("a machine set to Off is not probed and not paused; a first idle probe only starts the stretch", async () => {
    const off = machineRow({ id: "row-off", providerVmId: "fs-off", providerMetadata: { networkIpv4: "10.192.0.6", cmuxIdlePauseMinutes: 0 } });
    const fresh = machineRow({ id: "row-new", providerVmId: "fs-new", providerMetadata: { networkIpv4: "10.192.0.7" } });
    const { recorded, layer } = cronFakes([off, fresh], () => ({ exitCode: 0, stdout: probeLine() }));
    const summary = await Effect.runPromise(enforceVmIdlePause({ now: () => T0, policy: stubPolicy }).pipe(Effect.provide(layer)));
    expect(summary).toMatchObject({ checked: 2, paused: 0, off: 1, idle: 1 });
    expect(recorded.execs.map((e) => e.vmId)).toEqual(["fs-new"]);
    expect(byId(recorded.observations)).toEqual([
      { id: "row-new", observation: { providerVmId: "fs-new", idleSince: T0, observedAt: T0, cpuBusyMs: CPU0 } },
      { id: "row-off", observation: null },
    ]);
  });
});

describe("pause reason and the per-machine setting", () => {
  test("a person's pause records reason user", async () => {
    const { recorded, layer } = cronFakes([machineRow()], () => "fails");
    await Effect.runPromise(pauseVm({ userId: "user-1", billingTeamId: "team-1", teamIds: ["team-1"], providerVmId: VM }).pipe(Effect.provide(layer)));
    expect(recorded.statuses).toEqual([{ id: "row-1", status: "paused", pauseReason: "user" }]);
    expect(recorded.events).toEqual([{ source: "user" }]);
  });

  test("the reason shows only while paused; a stored observation belongs to its machine", () => {
    expect(vmPauseReasonFromRow({ status: "paused", providerMetadata: { cmuxPauseReason: "idle" } })).toBe("idle");
    expect(vmPauseReasonFromRow({ status: "paused", providerMetadata: { cmuxPauseReason: "user" } })).toBe("user");
    expect(vmPauseReasonFromRow({ status: "running", providerMetadata: { cmuxPauseReason: "idle" } })).toBeNull();
    expect(vmPauseReasonFromRow({ status: "paused", providerMetadata: {} })).toBeNull();
    const observation = { providerVmId: VM, idleSince: T0, observedAt: T0 + MIN, cpuBusyMs: CPU0 };
    expect(vmIdleObservationFromRow({ providerVmId: VM, providerMetadata: { cmuxIdleObservation: observation } })).toEqual(observation);
    expect(vmIdleObservationFromRow({ providerVmId: "fs-2", providerMetadata: { cmuxIdleObservation: observation } })).toBeNull();
  });

  test("setting the idle pause stores the choice and answers the machine with it", async () => {
    // Inside the free access window, so the access check needs no plan.
    const { recorded, layer } = cronFakes([machineRow({ createdAt: new Date() })], () => "fails");
    const entry = await Effect.runPromise(setVmIdlePause({ userId: "user-1", billingTeamId: "team-1", teamIds: ["team-1"], providerVmId: VM, minutes: 120 }).pipe(Effect.provide(layer)));
    expect(recorded.minutes).toEqual([{ id: "row-1", minutes: 120 }]);
    expect(entry.idlePauseMinutes).toBe(120);
    expect(entry.pauseReason).toBeNull();
  });

  test("the route body takes off, 0, 15, 30, 60 or 120 and nothing else", async () => {
    expect(parseIdlePauseBody({ minutes: "off" })).toEqual({ ok: true, minutes: 0 });
    for (const minutes of [0, 15, 30, 60, 120]) expect(parseIdlePauseBody({ minutes })).toEqual({ ok: true, minutes });
    for (const body of [{ minutes: 45 }, { minutes: "30" }, {}, null, [30]]) {
      const parsed = parseIdlePauseBody(body);
      expect(parsed.ok).toBe(false);
      if (!parsed.ok) {
        expect(parsed.response.status).toBe(400);
        expect(await parsed.response.json()).toMatchObject({ error: "invalid_idle_pause" });
      }
    }
  });

  test("a create takes the same choices as idlePauseMinutes, and none keeps the default", async () => {
    expect(parseCreateIdlePause({})).toEqual({ ok: true, minutes: undefined });
    expect(parseCreateIdlePause({ idlePauseMinutes: "off" })).toEqual({ ok: true, minutes: 0 });
    for (const minutes of [0, 15, 30, 60, 120]) expect(parseCreateIdlePause({ idlePauseMinutes: minutes })).toEqual({ ok: true, minutes });
    for (const idlePauseMinutes of [45, "30", null, true, [0]]) {
      const parsed = parseCreateIdlePause({ idlePauseMinutes });
      expect(parsed.ok).toBe(false);
      if (!parsed.ok) {
        expect(parsed.response.status).toBe(400);
        expect(await parsed.response.json()).toMatchObject({ error: "invalid_idle_pause", details: { field: "idlePauseMinutes" } });
      }
    }
  });
});


describe("API activity", () => {
  test("the stored API activity time reads back; junk is ignored", () => {
    expect(vmLastApiActivityFromRow({ providerMetadata: { cmuxLastApiActivityAt: T0 } })).toBe(T0);
    expect(vmLastApiActivityFromRow({ providerMetadata: { cmuxLastApiActivityAt: "soon" } })).toBeNull();
  });

  test("the cron counts the stored API activity time", async () => {
    const observation = { providerVmId: VM, idleSince: T0 - 31 * MIN, observedAt: T0 - 5 * MIN, cpuBusyMs: CPU0 };
    const row = machineRow({ providerMetadata: { networkIpv4: "10.192.0.5", cmuxIdleObservation: observation, cmuxLastApiActivityAt: T0 - 3 * MIN } });
    const { recorded, layer } = cronFakes([row], () => ({ exitCode: 0, stdout: probeLine() }));
    const summary = await Effect.runPromise(enforceVmIdlePause({ now: () => T0, policy: stubPolicy }).pipe(Effect.provide(layer)));
    expect(summary).toMatchObject({ checked: 1, paused: 0, idle: 1 });
    expect(recorded.paused).toEqual([]);
  });

  test("a person's exec records the time, once a minute; the idle cron's own probe does not", async () => {
    // Inside the free access window, so the access check needs no plan.
    const rows = [machineRow({ createdAt: new Date() })];
    const { recorded, layer } = cronFakes(rows, () => ({ exitCode: 0, stdout: "ok" }));
    const exec = () => Effect.runPromise(execVm({
      userId: "user-1", billingTeamId: "team-1", teamIds: ["team-1"], providerVmId: VM, command: "make", timeoutMs: 30_000,
    }).pipe(Effect.provide(layer)));
    const before = Date.now();
    expect((await exec()).exitCode).toBe(0);
    expect(recorded.apiActivity).toHaveLength(1);
    expect(recorded.apiActivity[0].at).toBeGreaterThanOrEqual(before);
    expect(vmLastApiActivityFromRow(rows[0])).toBe(recorded.apiActivity[0].at);
    // A second exec within the minute writes nothing.
    await exec();
    expect(recorded.apiActivity).toHaveLength(1);
    // The cron probes through the provider's exec as root and records no API activity.
    await Effect.runPromise(enforceVmIdlePause({ policy: stubPolicy }).pipe(Effect.provide(layer)));
    expect(recorded.execs.at(-1)).toMatchObject({ vmId: VM, asRoot: true });
    expect(recorded.apiActivity).toHaveLength(1);
  });
});

describe("resize activity fences", () => {
  test("a resize fences an overdue cron candidate before provider preflight", async () => {
    const now = Date.now();
    const candidate = machineRow({ createdAt: new Date(now), providerMetadata: {
      networkIpv4: "10.192.0.5",
      cmuxIdleObservation: { providerVmId: VM, idleSince: now - 31 * MIN, observedAt: now - 5 * MIN, cpuBusyMs: CPU0 },
    } });
    const rows = [candidate];
    const { repo, provider, recorded } = cronFakes(rows, () => ({ exitCode: 0, stdout: probeLine() }));
    // The cron selected this row before the resize began; its re-read sees live state.
    const cronLayer = Layer.mergeAll(
      Layer.succeed(VmRepository, { ...repo, idlePauseCandidates: () => Effect.succeed([candidate]) }),
      Layer.succeed(VmProviderGateway, provider),
    );
    let preflightChecks = 0;
    const resizeLayer = Layer.mergeAll(
      Layer.succeed(VmRepository, repo),
      Layer.succeed(VmBillingGateway, noOpVmBillingGateway()),
      Layer.succeed(VmProviderGateway, {
        ...provider,
        getStatus: () => enforceVmIdlePause({ now: () => now, policy: stubPolicy }).pipe(
          Effect.provide(cronLayer),
          Effect.orDie,
          Effect.tap((summary) => Effect.sync(() => {
            preflightChecks += 1;
            expect(summary).toMatchObject({ paused: 0, claim_refused: 1 });
          })),
          Effect.as("running" as const),
        ),
        getStats: () => Effect.succeed({ state: "awake" as const, sampledAt: Date.now(), cpus: 2, memoryTotalMb: 4096, diskTotalMb: 32768 }),
        resize: () => Effect.void,
      }),
    );
    await Effect.runPromise(resizeVm({ userId: "user-1", billingTeamId: "team-1", teamIds: ["team-1"],
      providerVmId: VM, cpu: 2 }).pipe(Effect.provide(resizeLayer)));
    expect(preflightChecks).toBe(1);
    expect(recorded.paused).toEqual([]);
    expect(recorded.apiActivity).toHaveLength(1);
    expect(vmLastApiActivityFromRow(rows[0])).toBeGreaterThanOrEqual(now);
  });

  test("a resize stops before provider work when its activity write fails", async () => {
    const { repo, provider } = cronFakes([machineRow({ createdAt: new Date() })], () => "fails");
    let providerCalls = 0;
    const failure = new VmDatabaseError({ operation: "recordVmApiActivity", cause: new Error("unavailable") });
    const layer = Layer.mergeAll(
      Layer.succeed(VmRepository, { ...repo, recordVmApiActivity: () => Effect.fail(failure) }),
      Layer.succeed(VmBillingGateway, noOpVmBillingGateway()),
      Layer.succeed(VmProviderGateway, {
        ...provider,
        getStatus: () => Effect.sync(() => { providerCalls += 1; return "running" as const; }),
        getStats: () => Effect.sync(() => { providerCalls += 1; return { state: "awake" as const, sampledAt: Date.now(), cpus: 2, memoryTotalMb: 4096 }; }),
        resize: () => Effect.sync(() => { providerCalls += 1; }),
      }),
    );
    const result = await Effect.runPromise(resizeVm({ userId: "user-1", billingTeamId: "team-1", teamIds: ["team-1"],
      providerVmId: VM, cpu: 2 }).pipe(Effect.provide(layer), Effect.either));
    expect(result).toMatchObject({ _tag: "Left", left: failure });
    expect(providerCalls).toBe(0);
  });
});

describe("no private address", () => {
  test("a row without a private address is unknown: not probed, never paused, observation cleared", async () => {
    const fresh = { providerVmId: VM, idleSince: T0 - 60 * MIN, observedAt: T0 - 5 * MIN, cpuBusyMs: CPU0 };
    const row = machineRow({ providerMetadata: { networkIpv4: "", cmuxIdleObservation: fresh } });
    const { recorded, layer } = cronFakes([row], () => ({ exitCode: 0, stdout: probeLine() }));
    const summary = await Effect.runPromise(enforceVmIdlePause({ now: () => T0, policy: stubPolicy }).pipe(Effect.provide(layer)));
    expect(summary).toMatchObject({ checked: 1, paused: 0, unknown: 1 });
    expect(recorded.execs).toEqual([]);
    expect(recorded.paused).toEqual([]);
    expect(recorded.observations).toEqual([{ id: "row-1", observation: null }]);
  });
});

describe("pause, resume and the idle stretch", () => {
  test("pause, resume, then an idle probe: not paused again until a full timeout after the resume", async () => {
    const observation = { providerVmId: VM, idleSince: T0 - 31 * MIN, observedAt: T0 - 5 * MIN, cpuBusyMs: CPU0 };
    const rows = [machineRow({ providerMetadata: { networkIpv4: "10.192.0.5", cmuxIdleObservation: observation } })];
    const { recorded, layer, resume } = cronFakes(rows, () => ({ exitCode: 0, stdout: probeLine() }));
    const runAt = (now: number) => Effect.runPromise(enforceVmIdlePause({ now: () => now, policy: stubPolicy }).pipe(Effect.provide(layer)));
    expect(await runAt(T0)).toMatchObject({ paused: 1 });
    expect(rows[0].status).toBe("paused");
    expect(omit(omit(omit(omit(rows[0].providerMetadata, "cmuxIdleEpoch"), "cmuxPauseIntentEpoch"), "cmuxIdleLastDecision"), "cmuxIdleProbedAt")).toEqual({ networkIpv4: "10.192.0.5", cmuxPauseReason: "idle" });
    // Opened a minute later; the next runs see an idle machine.
    resume("row-1", T0 + MIN);
    expect(await runAt(T0 + 5 * MIN)).toMatchObject({ paused: 0, idle: 1 });
    expect(rows[0].providerMetadata.cmuxIdleObservation).toEqual({ providerVmId: VM, idleSince: T0 + 5 * MIN, observedAt: T0 + 5 * MIN, cpuBusyMs: CPU0 });
    for (let t = 10; t < 35; t += 5) expect(await runAt(T0 + t * MIN)).toMatchObject({ paused: 0, idle: 1 });
    expect(await runAt(T0 + 35 * MIN)).toMatchObject({ paused: 1 });
    expect(recorded.paused).toEqual([VM, VM]);
  });

  test("every checked machine records when it was checked, so capped runs rotate", async () => {
    const off = machineRow({ id: "row-off", providerVmId: "fs-off", providerMetadata: { networkIpv4: "10.192.0.6", cmuxIdlePauseMinutes: 0 } });
    const unknown = machineRow({ id: "row-unknown", providerVmId: "fs-unknown", providerMetadata: {} });
    const idle = machineRow({ id: "row-idle", providerVmId: "fs-idle" });
    const rows = [off, unknown, idle];
    const { recorded, layer } = cronFakes(rows, () => ({ exitCode: 0, stdout: probeLine() }));
    await Effect.runPromise(enforceVmIdlePause({ now: () => T0, policy: stubPolicy }).pipe(Effect.provide(layer)));
    expect(byId(recorded.probedAt)).toEqual([
      { id: "row-idle", probedAt: T0 },
      { id: "row-off", probedAt: T0 },
      { id: "row-unknown", probedAt: T0 },
    ]);
    for (const row of rows) expect(row.providerMetadata.cmuxIdleProbedAt).toBe(T0);
  });

  test("a pause is skipped when the row moved since the candidate read", async () => {
    const observation = { providerVmId: VM, idleSince: T0 - 31 * MIN, observedAt: T0 - 5 * MIN, cpuBusyMs: CPU0 };
    const rereads: Array<(row: CloudVmRow) => CloudVmRow | null> = [
      // An exec landed.
      (row) => ({ ...row, providerMetadata: { ...row.providerMetadata, cmuxLastApiActivityAt: T0 } }),
      // Paused or replaced meanwhile.
      (row) => ({ ...row, status: "paused" }),
      (row) => ({ ...row, providerVmId: "fs-replaced" }),
      () => null,
    ];
    for (const reread of rereads) {
      const row = machineRow({ providerMetadata: { networkIpv4: "10.192.0.5", cmuxIdleObservation: observation } });
      const { recorded, layer } = cronFakes([row], () => ({ exitCode: 0, stdout: probeLine() }), { reread });
      const summary = await Effect.runPromise(enforceVmIdlePause({ now: () => T0, policy: stubPolicy }).pipe(Effect.provide(layer)));
      expect(summary).toMatchObject({ checked: 1, paused: 0, claim_refused: 1, errors: 0 });
      expect(recorded.paused).toEqual([]);
      expect(recorded.observations).toEqual([]);
    }
  });

  test("an updatedAt-only write does not block an otherwise fenced idle pause", async () => {
    const observation = { providerVmId: VM, idleSince: T0 - 31 * MIN, observedAt: T0 - 5 * MIN, cpuBusyMs: CPU0 };
    const row = machineRow({ providerMetadata: { networkIpv4: "10.192.0.5", cmuxIdleObservation: observation } });
    const rows = [row];
    const { recorded, layer } = cronFakes(rows, () => ({ exitCode: 0, stdout: probeLine() }), {
      // A display rename, resource retry, or provider metadata merge can move
      // updatedAt without changing the idle fence or the probe's address.
      reread: (current) => ({ ...current, updatedAt: new Date(current.updatedAt.getTime() + 1) }),
    });
    const summary = await Effect.runPromise(enforceVmIdlePause({ now: () => T0, policy: stubPolicy }).pipe(Effect.provide(layer)));
    expect(summary).toMatchObject({ checked: 1, paused: 1, active: 0 });
    expect(recorded.paused).toEqual([VM]);
  });

  test("a changed probe address refuses the claim without clearing the idle stretch", async () => {
    const observation = { providerVmId: VM, idleSince: T0 - 31 * MIN, observedAt: T0 - 5 * MIN, cpuBusyMs: CPU0 };
    const row = machineRow({ providerMetadata: { networkIpv4: "10.192.0.5", cmuxIdleObservation: observation } });
    const rows = [row];
    const { recorded, layer } = cronFakes(rows, () => ({ exitCode: 0, stdout: probeLine() }), {
      reread: (current) => ({
        ...current,
        updatedAt: new Date(current.updatedAt.getTime() + 1),
        providerMetadata: { ...current.providerMetadata, networkIpv4: "10.192.0.6" },
      }),
    });
    const summary = await Effect.runPromise(enforceVmIdlePause({ now: () => T0, policy: stubPolicy }).pipe(Effect.provide(layer)));
    expect(summary).toMatchObject({ checked: 1, paused: 0, claim_refused: 1 });
    expect(recorded.paused).toEqual([]);
    expect(rows[0].providerMetadata?.cmuxIdleObservation).toEqual(observation);
    expect(epochOf(rows[0])).toBe(epochOf(row));
    expect(recorded.observations).toEqual([]);
    expect(rows[0].providerMetadata?.cmuxIdleLastDecision).toMatchObject({ outcome: "claim_refused", reason: "private_address_changed" });
  });
});

describe("overlapping probes", () => {
  // Run A reads the row, then probes for up to a minute. Anything that lands
  // meanwhile moved the row's fence, so A's observation is stale and must not
  // be stored: it would bring back an idle stretch the newer write ended.
  const carried = { providerVmId: VM, idleSince: T0 - 20 * MIN, observedAt: T0 - 5 * MIN, cpuBusyMs: CPU0 };
  const stale = () => machineRow({ providerMetadata: { networkIpv4: "10.192.0.5", cmuxIdleObservation: carried } });

  test("another run's newer write wins over this run's stale observation", async () => {
    const rows = [stale()];
    const { layer } = cronFakes(rows, () => ({ exitCode: 0, stdout: probeLine() }), {
      // Run B saw the machine busy and cleared the stretch while A was probing.
      duringProbe: (repo) => Effect.runSync(repo.recordIdleObservation!({
        id: "row-1", providerVmId: VM, observation: null, probedAt: T0, epoch: epochOf(rows[0]),
      } as Parameters<NonNullable<VmRepositoryShape["recordIdleObservation"]>>[0])),
    });
    await Effect.runPromise(enforceVmIdlePause({ now: () => T0, policy: stubPolicy }).pipe(Effect.provide(layer)));
    expect(rows[0].providerMetadata.cmuxIdleObservation).toBeUndefined();
  });

  test("a probe that straddles a pause and a resume cannot restore the old idleSince", async () => {
    const rows = [stale()];
    const { layer, resume } = cronFakes(rows, () => ({ exitCode: 0, stdout: probeLine() }), {
      duringProbe: (repo) => {
        Effect.runSync(repo.markProviderObservedStatus({ id: "row-1", providerVmId: VM, status: "paused", pauseReason: "user" }));
        resume("row-1", T0);
      },
    });
    await Effect.runPromise(enforceVmIdlePause({ now: () => T0, policy: stubPolicy }).pipe(Effect.provide(layer)));
    expect(rows[0].status).toBe("running");
    expect(rows[0].providerMetadata.cmuxIdleObservation).toBeUndefined();
  });

  test("API activity during the probe also fences the observation out", async () => {
    const rows = [stale()];
    const { layer } = cronFakes(rows, () => ({ exitCode: 0, stdout: probeLine() }), {
      // At the throttle's edge the activity write lands but is older than the timeout window cares about.
      duringProbe: (repo) => Effect.runSync(repo.recordVmApiActivity!({ id: "row-1", providerVmId: VM, at: T0 - 40 * MIN })),
    });
    await Effect.runPromise(enforceVmIdlePause({ now: () => T0, policy: stubPolicy }).pipe(Effect.provide(layer)));
    // A's write lost: the row keeps what it had, not A's re-stamped stretch.
    expect(rows[0].providerMetadata.cmuxIdleObservation).toEqual(carried);
    expect(rows[0].providerMetadata.cmuxIdleProbedAt).toBe(T0); // Diagnostics advance scheduling, not the idle observation.
  });
});

describe("writes that land while the provider pauses", () => {
  // The provider pause takes seconds. A person's exec, a switch to Off, or a
  // person's own pause can land in between; the cron's pause record is fenced
  // on the epoch it claimed, so it loses and the cron undoes or keeps what the
  // newer write meant. No budget plan, so the resume needs no billing read.
  const overdue = () => machineRow({
    billingPlanId: null,
    providerMetadata: { networkIpv4: "10.192.0.5", cmuxIdleObservation: { providerVmId: VM, idleSince: T0 - 31 * MIN, observedAt: T0 - 5 * MIN, cpuBusyMs: CPU0 } },
  });
  const runWith = async (duringPause: (repo: VmRepositoryShape) => void) => {
    const rows = [overdue()];
    const fakes = cronFakes(rows, () => ({ exitCode: 0, stdout: probeLine() }), { duringPause });
    const summary = await Effect.runPromise(enforceVmIdlePause({ now: () => T0, policy: stubPolicy }).pipe(Effect.provide(fakes.layer)));
    return { rows, summary, ...fakes };
  };

  test("an exec during the pause: no idle pause is recorded and the machine is resumed", async () => {
    const { rows, summary, recorded } = await runWith((repo) => Effect.runSync(repo.recordVmApiActivity!({ id: "row-1", providerVmId: VM, at: T0 })));
    expect(summary).toMatchObject({ checked: 1, paused: 0, aborted: 1, errors: 0 });
    expect(recorded.paused).toEqual([VM]);
    expect(recorded.statuses.filter((s) => s.status === "paused")).toEqual([]);
    expect(recorded.events).not.toContainEqual({ source: "idle", automated: true });
    expect(recorded.resumed).toEqual([VM]);
    expect(rows[0].status).toBe("running");
    expect(rows[0].providerMetadata.cmuxPauseReason).toBeUndefined();
  });

  test("Off chosen during the pause: no idle pause is recorded and the machine is resumed", async () => {
    const { rows, summary, recorded } = await runWith((repo) => Effect.runSync(repo.setIdlePauseMinutes!({ id: "row-1", minutes: 0 })));
    expect(summary).toMatchObject({ checked: 1, paused: 0, aborted: 1, errors: 0 });
    expect(recorded.statuses.filter((s) => s.status === "paused")).toEqual([]);
    expect(recorded.resumed).toEqual([VM]);
    expect(rows[0].status).toBe("running");
    expect(rows[0].providerMetadata.cmuxIdlePauseMinutes).toBe(0);
  });

  test("a person's pause that recorded first is kept as theirs, not resumed", async () => {
    const { rows, summary, recorded } = await runWith((repo) => Effect.runSync(repo.markProviderObservedStatus({ id: "row-1", providerVmId: VM, status: "paused", pauseReason: "user" })));
    expect(summary).toMatchObject({ checked: 1, paused: 0, aborted: 1, errors: 0 });
    expect(recorded.statuses).toEqual([{ id: "row-1", status: "paused", pauseReason: "user" }]);
    expect(recorded.resumed).toEqual([]);
    expect(rows[0].status).toBe("paused");
    expect(rows[0].providerMetadata.cmuxPauseReason).toBe("user");
  });

  test("nothing lands: the pause records as before", async () => {
    const { rows, summary, recorded } = await runWith(() => {});
    expect(summary).toMatchObject({ checked: 1, paused: 1, aborted: 0, errors: 0 });
    expect(recorded.statuses).toEqual([{ id: "row-1", status: "paused", pauseReason: "idle" }]);
    expect(recorded.resumed).toEqual([]);
    expect(rows[0].status).toBe("paused");
  });
});

describe("the pause's other races", () => {
  const overdue = () => machineRow({
    billingPlanId: null,
    providerMetadata: { networkIpv4: "10.192.0.5", cmuxIdleObservation: { providerVmId: VM, idleSince: T0 - 31 * MIN, observedAt: T0 - 5 * MIN, cpuBusyMs: CPU0 } },
  });
  type Options = NonNullable<Parameters<typeof cronFakes>[2]>;
  const setup = (options: Options, probeOut: Parameters<typeof cronFakes>[1] = () => ({ exitCode: 0, stdout: probeLine() })) => {
    const rows = [overdue()];
    const fakes = cronFakes(rows, probeOut, options);
    const runAt = (now: number) => Effect.runPromise(enforceVmIdlePause({ now: () => now, policy: stubPolicy }).pipe(Effect.provide(fakes.layer)));
    return { rows, runAt, ...fakes };
  };

  test("activity lands, then the status reconciler records the provider's pause: still resumed", async () => {
    // The reconciler's paused write carries no intent, so it is not a person's pause.
    const { rows, runAt, recorded, providerState } = setup({
      duringPause: (repo, ctx) => {
        Effect.runSync(repo.recordVmApiActivity!({ id: "row-1", providerVmId: VM, at: T0 }));
        ctx.reconcilerSees("row-1", "paused");
      },
    });
    expect(await runAt(T0)).toMatchObject({ paused: 0, aborted: 1, errors: 0 });
    expect(recorded.resumed).toEqual([VM]);
    expect(providerState.get(VM)).toBe("running");
    expect(rows[0].status).toBe("running");
  });

  test("a person's pause recorded before the claim is not theirs to keep after Off moved past it", async () => {
    // Only a person's pause newer than the cron's claim wins; this one is older (a stale reason on a row the cron claimed).
    const { rows, runAt, recorded } = setup({
      duringPause: (repo, ctx) => {
        Effect.runSync(repo.setIdlePauseMinutes!({ id: "row-1", minutes: 0 }));
        ctx.reconcilerSees("row-1", "paused");
      },
    });
    rows[0] = { ...rows[0], providerMetadata: { ...rows[0].providerMetadata, cmuxPauseReason: "user", cmuxPauseIntentEpoch: 0 } };
    expect(await runAt(T0)).toMatchObject({ paused: 0, aborted: 1 });
    expect(recorded.resumed).toEqual([VM]);
    expect(rows[0].status).toBe("running");
  });

  test("the provider accepts the pause but its answer is lost, and Off landed: read back, resumed", async () => {
    const { rows, runAt, recorded, providerState } = setup({
      pauseFails: "accepted",
      duringPause: (repo) => Effect.runSync(repo.setIdlePauseMinutes!({ id: "row-1", minutes: 0 })),
    });
    expect(await runAt(T0)).toMatchObject({ paused: 0, aborted: 1 });
    expect(recorded.resumed).toEqual([VM]);
    expect(providerState.get(VM)).toBe("running");
    expect(rows[0].status).toBe("running");
  });

  test("the provider accepts the pause but its answer is lost, nothing landed: the pause is recorded", async () => {
    const { rows, runAt, recorded } = setup({ pauseFails: "accepted" });
    expect(await runAt(T0)).toMatchObject({ paused: 1, errors: 0 });
    expect(rows[0]).toMatchObject({ status: "paused" });
    expect(rows[0].providerMetadata.cmuxPauseReason).toBe("idle");
    expect(recorded.events).toEqual([{ source: "idle", automated: true }]);
  });

  test("a lost answer the cron cannot read back leaves its claim; the next run reconciles it", async () => {
    // The pause went through, then the read-back failed too.
    const { rows, runAt, recorded, providerState } = setup({ pauseFails: "accepted", statusFailures: 1 });
    expect(await runAt(T0)).toMatchObject({ paused: 0, errors: 1 });
    expect(providerState.get(VM)).toBe("paused");
    expect(rows[0].status).toBe("running");
    expect(rows[0].providerMetadata.cmuxIdlePauseClaim).toBe(epochOf(rows[0]));
    // Next run: nothing moved the fence since the claim, so the provider's pause is recorded as the idle pause.
    expect(await runAt(T0 + 5 * MIN)).toMatchObject({ paused: 1, errors: 0 });
    expect(rows[0].status).toBe("paused");
    expect(rows[0].providerMetadata.cmuxPauseReason).toBe("idle");
    expect(rows[0].providerMetadata.cmuxIdlePauseClaim).toBeUndefined();
    expect(recorded.resumed).toEqual([]);
  });

  test("a left claim whose fence moved since (an exec): the next run resumes the machine", async () => {
    const { rows, runAt, recorded, repo } = setup({ pauseFails: "accepted", statusFailures: 1 });
    expect(await runAt(T0)).toMatchObject({ errors: 1 });
    Effect.runSync(repo.recordVmApiActivity!({ id: "row-1", providerVmId: VM, at: T0 + MIN }));
    expect(await runAt(T0 + 5 * MIN)).toMatchObject({ paused: 0, aborted: 1 });
    expect(recorded.resumed).toEqual([VM]);
    expect(rows[0].status).toBe("running");
    expect(rows[0].providerMetadata.cmuxIdlePauseClaim).toBeUndefined();
  });

  test("a refused pause leaves the machine running; the next run finds it running and clears the claim", async () => {
    const { rows, runAt, recorded, providerState } = setup({ pauseFails: "refused" });
    expect(await runAt(T0)).toMatchObject({ paused: 0, errors: 1 });
    expect(providerState.get(VM) ?? "running").toBe("running");
    expect(rows[0].status).toBe("running");
    await runAt(T0 + 5 * MIN);
    expect(rows[0].providerMetadata.cmuxIdlePauseClaim).toBeUndefined();
    expect(recorded.resumed).toEqual([]);
  });

  test("guest activity between the probe and the pause: the re-probe sees it and nothing pauses", async () => {
    const busy = probeLine({ busy_terminals: 1 });
    const { rows, runAt, recorded } = setup({}, (_vmId, call) => ({ exitCode: 0, stdout: call === 0 ? probeLine() : busy }));
    expect(await runAt(T0)).toMatchObject({ paused: 0, active: 1, errors: 0 });
    expect(recorded.execs).toHaveLength(2);
    expect(recorded.paused).toEqual([]);
    expect(rows[0].status).toBe("running");
    expect(rows[0].providerMetadata.cmuxIdleObservation).toBeUndefined();
    expect(rows[0].providerMetadata.cmuxIdlePauseClaim).toBeUndefined();
  });

  test("a re-probe that fails is unknown and nothing pauses", async () => {
    const { runAt, recorded } = setup({}, (_vmId, call) => (call === 0 ? { exitCode: 0, stdout: probeLine() } : "fails"));
    expect(await runAt(T0)).toMatchObject({ paused: 0, unknown: 1, errors: 0 });
    expect(recorded.paused).toEqual([]);
  });

  test("a person's pause after the compensation read, before its claim: theirs wins, no resume", async () => {
    let paused = false;
    const { rows, runAt, recorded, providerState } = setup({
      duringPause: (repo) => Effect.runSync(repo.recordVmApiActivity!({ id: "row-1", providerVmId: VM, at: T0 })),
      beforeResumeClaim: (_repo, ctx) => {
        if (paused) return;
        paused = true;
        return ctx.userPause("row-1");
      },
    });
    expect(await runAt(T0)).toMatchObject({ paused: 0, aborted: 1 });
    expect(recorded.resumed).toEqual([]);
    expect(providerState.get(VM)).toBe("paused");
    expect(rows[0]).toMatchObject({ status: "paused" });
    expect(rows[0].providerMetadata.cmuxPauseReason).toBe("user");
  });

  test("a person's pause after the compensation claim, before the provider resume: re-paused, theirs wins", async () => {
    let compensating = false;
    let paused = false;
    const { rows, runAt, providerState } = setup({
      duringPause: (repo) => Effect.runSync(repo.recordVmApiActivity!({ id: "row-1", providerVmId: VM, at: T0 })),
      beforeResumeClaim: () => { compensating = true; },
      duringStatus: (_repo, ctx) => {
        if (!compensating || paused) return;
        paused = true;
        return ctx.userPause("row-1");
      },
    });
    expect(await runAt(T0)).toMatchObject({ paused: 0, aborted: 1 });
    expect(providerState.get(VM)).toBe("paused");
    expect(rows[0]).toMatchObject({ status: "paused" });
    expect(rows[0].providerMetadata.cmuxPauseReason).toBe("user");
  });

  test("accepted, fence moved, answer and read-back lost, then the reconciler records paused: the next run still resumes", async () => {
    const { rows, runAt, recorded, providerState, reconcilerSees } = setup({
      pauseFails: "accepted",
      statusFailures: 1,
      duringPause: (repo) => Effect.runSync(repo.setIdlePauseMinutes!({ id: "row-1", minutes: 0 })),
    });
    expect(await runAt(T0)).toMatchObject({ paused: 0, errors: 1 });
    // The status reconciler sees the provider's pause; its write states no intent, so the claim stays.
    reconcilerSees("row-1", "paused");
    expect(rows[0].status).toBe("paused");
    expect(rows[0].providerMetadata.cmuxIdlePauseClaim).toBeDefined();
    // The next run picks the paused row up by its claim and undoes the pause Off overtook.
    expect(await runAt(T0 + 5 * MIN)).toMatchObject({ checked: 1, aborted: 1 });
    expect(recorded.resumed).toEqual([VM]);
    expect(providerState.get(VM)).toBe("running");
    expect(rows[0].status).toBe("running");
    expect(rows[0].providerMetadata.cmuxIdlePauseClaim).toBeUndefined();
  });

  test("the compensating resume loses its claim to Off and the reconciler: it keeps the pause claim and the next run resumes", async () => {
    let once = false;
    const { rows, runAt, recorded } = setup({
      duringPause: (repo) => Effect.runSync(repo.recordVmApiActivity!({ id: "row-1", providerVmId: VM, at: T0 })),
      beforeResumeClaim: (repo, ctx) => {
        if (once) return;
        once = true;
        Effect.runSync(repo.setIdlePauseMinutes!({ id: "row-1", minutes: 0 }));
        ctx.reconcilerSees("row-1", "paused");
      },
    });
    await runAt(T0);
    expect(recorded.resumed).toEqual([]);
    expect(rows[0].status).toBe("paused");
    expect(rows[0].providerMetadata.cmuxIdlePauseClaim).toBeDefined();
    expect(await runAt(T0 + 5 * MIN)).toMatchObject({ aborted: 1 });
    expect(recorded.resumed).toEqual([VM]);
    expect(rows[0].status).toBe("running");
  });

  test("the compensating resume wakes the machine but its running write loses to Off: the next run repairs the row", async () => {
    let once = false;
    const { rows, runAt, recorded, providerState } = setup({
      // Activity moves the fence and the reconciler records the provider's pause, so the row is paused.
      duringPause: (repo, ctx) => {
        Effect.runSync(repo.recordVmApiActivity!({ id: "row-1", providerVmId: VM, at: T0 }));
        ctx.reconcilerSees("row-1", "paused");
      },
      afterResume: (repo) => {
        if (once) return;
        once = true;
        Effect.runSync(repo.setIdlePauseMinutes!({ id: "row-1", minutes: 0 }));
      },
    });
    await runAt(T0);
    expect(recorded.resumed).toEqual([VM]);
    expect(providerState.get(VM)).toBe("running");
    // The row still says paused and holds the claim: the fenced running write lost to Off.
    expect(rows[0].status).toBe("paused");
    expect(rows[0].providerMetadata.cmuxIdlePauseClaim).toBeDefined();
    // The next run finds the provider running and repairs the row through a fenced running write.
    await runAt(T0 + 5 * MIN);
    expect(rows[0].status).toBe("running");
    expect(rows[0].providerMetadata.cmuxIdlePauseClaim).toBeUndefined();
    expect(recorded.resumed).toEqual([VM]);
  });

  test("a person's Pause after the repair's claim, before its running write: the provider is paused again", async () => {
    const claimed = machineRow({ billingPlanId: null, status: "paused", providerMetadata: { networkIpv4: "10.192.0.5", cmuxIdleEpoch: 4, cmuxIdlePauseClaim: 3 } });
    const rows = [claimed];
    const fakes = cronFakes(rows, () => ({ exitCode: 0, stdout: probeLine() }), {
      afterResumeClaim: (_repo, ctx) => ctx.userPause("row-1"),
    });
    fakes.providerState.set(VM, "running");
    const summary = await Effect.runPromise(enforceVmIdlePause({ now: () => T0, policy: stubPolicy }).pipe(Effect.provide(fakes.layer)));
    expect(summary).toMatchObject({ paused: 0, errors: 0 });
    expect(rows[0].status).toBe("paused");
    expect(rows[0].providerMetadata.cmuxPauseReason).toBe("user");
    expect(rows[0].providerMetadata.cmuxIdlePauseClaim).toBeUndefined();
    expect(fakes.recorded.paused).toEqual([VM]);
    expect(fakes.providerState.get(VM)).toBe("paused");
  });

  /** The allowance enforcer's pause (goPause.ts): Plus through pauseGoVm, Pro and Max through pauseBudgetVm. */
  const allowancePause = (plan: "go" | "pro") => (repo: VmRepositoryShape) => Effect.gen(function* () {
    const providers = yield* VmProviderGateway;
    const row = (yield* repo.findUserVm({ userId: "user-1", billingTeamId: "team-1", providerVmId: VM, provider: "freestyle" }))!;
    yield* plan === "go" ? pauseGoVm(repo, providers, row, VM, 0) : pauseBudgetVm(repo, providers, row, VM, 0);
  });

  for (const plan of ["go", "pro"] as const) {
    test(`an allowance pause (${plan}) after a claim the cron left: a later run does not resume it`, async () => {
      const rows = [machineRow({ billingPlanId: plan, providerMetadata: overdue().providerMetadata })];
      const fakes = cronFakes(rows, () => ({ exitCode: 0, stdout: probeLine() }), { pauseFails: "refused" });
      const runAt = (now: number) => Effect.runPromise(enforceVmIdlePause({ now: () => now, policy: stubPolicy }).pipe(Effect.provide(fakes.layer)));
      await runAt(T0);
      expect(rows[0].providerMetadata.cmuxIdlePauseClaim).toBeDefined();
      // The allowance runs out before the next cron run.
      await Effect.runPromise(allowancePause(plan)(fakes.repo).pipe(Effect.provide(fakes.layer)));
      expect(rows[0].status).toBe("paused");
      await runAt(T0 + 5 * MIN);
      expect(fakes.recorded.resumed).toEqual([]);
      expect(fakes.providerState.get(VM)).toBe("paused");
      expect(rows[0].status).toBe("paused");
      expect(rows[0].providerMetadata.cmuxIdlePauseClaim).toBeUndefined();
    });

    test(`an allowance pause (${plan}) while the cron's provider pause is under way: kept, not resumed`, async () => {
      const rows = [machineRow({ billingPlanId: plan, providerMetadata: overdue().providerMetadata })];
      const fakes = cronFakes(rows, () => ({ exitCode: 0, stdout: probeLine() }), { duringPause: allowancePause(plan) });
      const summary = await Effect.runPromise(enforceVmIdlePause({ now: () => T0, policy: stubPolicy }).pipe(Effect.provide(fakes.layer)));
      expect(summary).toMatchObject({ paused: 0, aborted: 1, errors: 0 });
      expect(fakes.recorded.resumed).toEqual([]);
      expect(rows[0].status).toBe("paused");
      expect(rows[0].providerMetadata.cmuxIdlePauseClaim).toBeUndefined();
    });
  }

  test("a person's Pause on a row the reconciler already marked paused is still theirs: not undone", async () => {
    // Off moves the fence, the reconciler records the provider's pause, then the person presses Pause:
    // pauseVm's already-paused path must still record their decision.
    const { rows, runAt, recorded } = setup({
      duringPause: (repo, ctx) => {
        Effect.runSync(repo.setIdlePauseMinutes!({ id: "row-1", minutes: 0 }));
        ctx.reconcilerSees("row-1", "paused");
        return ctx.userPause("row-1");
      },
    });
    expect(await runAt(T0)).toMatchObject({ paused: 0, aborted: 1 });
    expect(recorded.resumed).toEqual([]);
    expect(rows[0]).toMatchObject({ status: "paused" });
    expect(rows[0].providerMetadata.cmuxPauseReason).toBe("user");
  });
});

describe("a Go machine's runtime budget after an idle pause recovery", () => {
  // The idle pause caps a Plus (go) machine's provider runtime at zero before pausing. Freestyle keeps an
  // exhausted limit and disables automatic restart, and Plus has no hour cap, so any recovery that leaves
  // the machine running clears the cap (null) before it settles the claim.
  const goRow = (overrides: Partial<CloudVmRow> = {}) => machineRow({
    billingPlanId: "go",
    providerMetadata: { networkIpv4: "10.192.0.5", cmuxIdleObservation: { providerVmId: VM, idleSince: T0 - 31 * MIN, observedAt: T0 - 5 * MIN, cpuBusyMs: CPU0 } },
    ...overrides,
  });
  type Options = NonNullable<Parameters<typeof cronFakes>[2]>;
  const setup = (options: Options, row: CloudVmRow = goRow()) => {
    const rows = [row];
    const fakes = cronFakes(rows, () => ({ exitCode: 0, stdout: probeLine() }), options);
    const runAt = (now: number) => Effect.runPromise(enforceVmIdlePause({ now: () => now, policy: stubPolicy }).pipe(Effect.provide(fakes.layer)));
    return { rows, runAt, ...fakes };
  };
  const restoredBefore = (log: readonly string[], write: string) => {
    const restored = log.lastIndexOf("budget:null");
    return restored >= 0 && restored < log.lastIndexOf(write);
  };

  test("a lost pause the compensation resumes gets its budget back before the resume", async () => {
    const { rows, runAt, recorded } = setup({
      duringPause: (repo) => Effect.runSync(repo.recordVmApiActivity!({ id: "row-1", providerVmId: VM, at: T0 })),
    });
    expect(await runAt(T0)).toMatchObject({ paused: 0, aborted: 1 });
    expect(recorded.log).toEqual(["budget:0", "budget:null", "resume", "status:running"]);
    expect(rows[0].status).toBe("running");
  });

  test("the compensation finds the machine already running: the budget comes back before the running write", async () => {
    const { rows, runAt, recorded } = setup({
      duringPause: (repo) => Effect.runSync(repo.recordVmApiActivity!({ id: "row-1", providerVmId: VM, at: T0 })),
      // Something woke the machine after the pause and before the compensation reads it.
      beforeResumeClaim: (_repo, ctx) => {
        ctx.providerState.set(VM, "running");
      },
    });
    expect(await runAt(T0)).toMatchObject({ paused: 0, aborted: 1 });
    expect(recorded.resumed).toEqual([]);
    expect(recorded.budgets).toEqual([0, null]);
    expect(restoredBefore(recorded.log, "status:running")).toBe(true);
    expect(rows[0].status).toBe("running");
  });

  /** A person's Pause started now and held at its provider pause (intent written, cap zero set); release() lets it finish. */
  const heldUserPause = (ctx: { userPause: (id: string) => Effect.Effect<void> }, hold: { armed: boolean; reached: Deferred.Deferred<void>; release: Deferred.Deferred<void> }) =>
    Effect.gen(function* () {
      hold.armed = true;
      const fiber = yield* Effect.forkDaemon(ctx.userPause("row-1"));
      yield* Deferred.await(hold.reached);
      return fiber;
    });
  const newHold = () => ({ armed: false, reached: Effect.runSync(Deferred.make<void>()), release: Effect.runSync(Deferred.make<void>()) });
  const holdOnce = (hold: ReturnType<typeof newHold>) => () => {
    if (!hold.armed) return undefined;
    hold.armed = false;
    return Deferred.succeed(hold.reached, undefined).pipe(Effect.andThen(Deferred.await(hold.release)));
  };

  test("a person's Pause in flight before the next run reads its candidates: the left claim waits, the zero cap stays", async () => {
    const hold = newHold();
    const fakes = setup({ pauseFails: "refused", holdPause: holdOnce(hold) });
    const { rows, runAt, recorded, providerState } = fakes;
    await runAt(T0);
    expect(rows[0].providerMetadata.cmuxIdlePauseClaim).toBeDefined();
    const fiber = await Effect.runPromise(heldUserPause(fakes, hold));
    expect(rows[0].providerMetadata.cmuxPendingPause).toBeDefined();
    await runAt(T0 + 5 * MIN);
    await Effect.runPromise(Deferred.succeed(hold.release, undefined).pipe(Effect.andThen(Fiber.join(fiber))));
    expect(rows[0]).toMatchObject({ status: "paused" });
    expect(rows[0].providerMetadata.cmuxPauseReason).toBe("user");
    expect(providerState.get(VM)).toBe("paused");
    expect(recorded.budgets.at(-1)).toBe(0);
    expect(recorded.resumed).toEqual([]);
  });

  test("an idle claim is never taken over a person's Pause in flight", async () => {
    const hold = newHold();
    // The person's provider pause is the first one, so the first-pause hook holds it.
    const fakes = setup({ duringPause: holdOnce(hold) });
    const { rows, runAt, recorded } = fakes;
    const fiber = await Effect.runPromise(heldUserPause(fakes, hold));
    expect(await runAt(T0)).toMatchObject({ paused: 0 });
    expect(rows[0].providerMetadata.cmuxIdlePauseClaim).toBeUndefined();
    expect(recorded.paused).toEqual([VM]);
    await Effect.runPromise(Deferred.succeed(hold.release, undefined).pipe(Effect.andThen(Fiber.join(fiber))));
    expect(rows[0].providerMetadata.cmuxPauseReason).toBe("user");
    expect(recorded.budgets.at(-1)).toBe(0);
    expect(recorded.resumed).toEqual([]);
  });

  test("a left claim newer than a pending pause, fence moved (Off): the compensation leaves the pause and its cap alone", async () => {
    const pending = { cause: "user", epoch: 2, requestedAt: Date.now() - MIN };
    const row = goRow({ status: "paused", providerMetadata: { networkIpv4: "10.192.0.5", cmuxIdleEpoch: 5, cmuxIdlePauseClaim: 3, cmuxPendingPause: pending } });
    const { rows, runAt, recorded, providerState } = setup({}, row);
    providerState.set(VM, "paused");
    await runAt(T0);
    expect(recorded.resumed).toEqual([]);
    expect(recorded.budgets).toEqual([]);
    expect(providerState.get(VM)).toBe("paused");
    expect(rows[0].status).toBe("paused");
  });

  test("an abandoned pending pause (older than the intent's lifetime) no longer holds the recovery back", async () => {
    const pending = { cause: "user", epoch: 2, requestedAt: Date.now() - 2 * 60 * MIN };
    const row = goRow({ status: "paused", providerMetadata: { networkIpv4: "10.192.0.5", cmuxIdleEpoch: 5, cmuxIdlePauseClaim: 3, cmuxPendingPause: pending } });
    const { rows, runAt, recorded, providerState } = setup({}, row);
    providerState.set(VM, "paused");
    await runAt(T0);
    expect(recorded.resumed).toEqual([VM]);
    expect(rows[0].status).toBe("running");
  });

  test("a person's Pause in flight (cap zero, provider pause not back) during the left-claim recovery keeps its zero cap", async () => {
    let armed = false;
    let inFlight: Fiber.RuntimeFiber<void> | null = null;
    const reached = Effect.runSync(Deferred.make<void>());
    const release = Effect.runSync(Deferred.make<void>());
    const { rows, runAt, recorded, providerState } = setup({
      pauseFails: "refused",
      // The person's provider pause signals it got there, then waits until the cron run is over.
      holdPause: () => (armed || inFlight ? Deferred.succeed(reached, undefined).pipe(Effect.andThen(Deferred.await(release))) : undefined),
      // Next run: after the recovery reads the provider as running, the person's Pause starts and
      // gets as far as its provider pause (cap zero set) before the recovery goes on.
      afterStatus: (_repo, ctx) => {
        if (!armed) return;
        armed = false;
        return Effect.gen(function* () {
          inFlight = yield* Effect.forkDaemon(ctx.userPause("row-1"));
          yield* Deferred.await(reached);
        });
      },
    });
    await runAt(T0);
    expect(rows[0].providerMetadata.cmuxIdlePauseClaim).toBeDefined();
    armed = true;
    await runAt(T0 + 5 * MIN);
    expect(inFlight).not.toBeNull();
    await Effect.runPromise(Deferred.succeed(release, undefined).pipe(Effect.andThen(Fiber.join(inFlight!))));
    expect(rows[0].status).toBe("paused");
    expect(rows[0].providerMetadata.cmuxPauseReason).toBe("user");
    expect(providerState.get(VM)).toBe("paused");
    // The person's zero cap is the last cap write: the recovery never cleared it under their pause.
    expect(recorded.budgets.at(-1)).toBe(0);
    expect(recorded.resumed).toEqual([]);
  });

  test("a person's Pause after the left claim's provider read: their zero cap stays and the machine stays paused", async () => {
    let armed = false;
    const { rows, runAt, recorded, providerState } = setup({
      pauseFails: "refused",
      // Next run: the recovery reads the provider as running, then the person's Pause lands
      // (cap zero, provider paused, claim settled) before it acts on that read.
      afterStatus: (_repo, ctx) => {
        if (!armed) return;
        armed = false;
        return ctx.userPause("row-1");
      },
    });
    await runAt(T0);
    expect(rows[0].providerMetadata.cmuxIdlePauseClaim).toBeDefined();
    armed = true;
    await runAt(T0 + 5 * MIN);
    expect(rows[0].status).toBe("paused");
    expect(rows[0].providerMetadata.cmuxPauseReason).toBe("user");
    expect(providerState.get(VM)).toBe("paused");
    // The person's pause set the cap to zero last; nothing cleared it after.
    expect(recorded.budgets.at(-1)).toBe(0);
    expect(recorded.resumed).toEqual([]);
  });

  test("a person's Pause after the left claim's fence and cap clear: their pause and zero cap are put back", async () => {
    let armed = false;
    const { rows, runAt, recorded, providerState } = setup({
      pauseFails: "refused",
      afterResumeClaim: (_repo, ctx) => {
        if (!armed) return;
        armed = false;
        return ctx.userPause("row-1");
      },
    });
    await runAt(T0);
    armed = true;
    await runAt(T0 + 5 * MIN);
    expect(rows[0].status).toBe("paused");
    expect(rows[0].providerMetadata.cmuxPauseReason).toBe("user");
    expect(providerState.get(VM)).toBe("paused");
    expect(recorded.budgets.at(-1)).toBe(0);
    expect(recorded.resumed).toEqual([]);
  });

  test("a refused pause zeroed the budget: the next run gives it back before clearing the claim", async () => {
    const { rows, runAt, recorded } = setup({ pauseFails: "refused" });
    expect(await runAt(T0)).toMatchObject({ paused: 0, errors: 1 });
    expect(recorded.budgets).toEqual([0]);
    expect(rows[0].providerMetadata.cmuxIdlePauseClaim).toBeDefined();
    await runAt(T0 + 5 * MIN);
    expect(rows[0].providerMetadata.cmuxIdlePauseClaim).toBeUndefined();
    expect(recorded.budgets).toEqual([0, null]);
    expect(restoredBefore(recorded.log, "observation")).toBe(true);
  });

  test("a claimed paused row on a running machine: the repair gives the budget back before the running write", async () => {
    const claimed = goRow({ status: "paused", providerMetadata: { networkIpv4: "10.192.0.5", cmuxIdleEpoch: 4, cmuxIdlePauseClaim: 3 } });
    const { rows, runAt, recorded } = setup({}, claimed);
    expect(await runAt(T0)).toMatchObject({ paused: 0, errors: 0 });
    expect(rows[0].status).toBe("running");
    expect(rows[0].providerMetadata.cmuxIdlePauseClaim).toBeUndefined();
    expect(recorded.resumed).toEqual([]);
    expect(recorded.budgets).toEqual([null]);
    expect(restoredBefore(recorded.log, "status:running")).toBe(true);
  });

  const activityDuringPause: Options = {
    duringPause: (repo) => Effect.runSync(repo.recordVmApiActivity!({ id: "row-1", providerVmId: VM, at: T0 })),
  };

  test("the cap write fails: the compensation still resumes and settles, and logs it", async () => {
    const { rows, runAt, recorded } = setup({ ...activityDuringPause, budgetFails: true });
    expect(await runAt(T0)).toMatchObject({ paused: 0, aborted: 1, errors: 0 });
    expect(recorded.resumed).toEqual([VM]);
    expect(rows[0].status).toBe("running");
    expect(rows[0].providerMetadata.cmuxIdlePauseClaim).toBeUndefined();
  });
});

const dbEnabled = process.env.CMUX_DB_TEST === "1";
const dbTest = dbEnabled ? test : test.skip;

describe("idle pause SQL", () => {
  const owner = `idle-test-${randomUUID()}`;
  const rowId = randomUUID();
  const otherId = randomUUID();
  const fenceId = randomUUID();
  const intentId = randomUUID();
  const keptId = randomUUID();
  const providerVmId = `fs-idle-${rowId}`;
  const fenceVmId = `fs-idle-${fenceId}`;
  let sql: Sql;

  beforeAll(async () => {
    if (!dbEnabled) return;
    sql = postgres(process.env.DIRECT_DATABASE_URL ?? process.env.DATABASE_URL!, { max: 2 });
    await sql`insert into cloud_vms (id, user_id, billing_team_id, provider, provider_vm_id, image_id, status, provider_metadata)
      values (${rowId}, ${owner}, ${owner}, 'freestyle', ${providerVmId}, 'sh-test', 'running', '{"networkIpv4":"10.192.0.5"}'::jsonb),
             (${otherId}, ${owner}, ${owner}, 'freestyle', ${`fs-idle-${otherId}`}, 'sh-test', 'running', '{"cmuxIdleProbedAt":"junk"}'::jsonb),
             (${fenceId}, ${owner}, ${owner}, 'freestyle', ${fenceVmId}, 'sh-test', 'running', '{"networkIpv4":"10.192.0.9"}'::jsonb),
             (${intentId}, ${owner}, ${owner}, 'freestyle', ${`fs-idle-${intentId}`}, 'sh-test', 'running', '{}'::jsonb),
             (${keptId}, ${owner}, ${owner}, 'freestyle', ${`fs-idle-${keptId}`}, 'sh-test', 'running', '{}'::jsonb)`;
  });

  afterAll(async () => {
    if (!dbEnabled) return;
    await sql`delete from cloud_vms where user_id = ${owner}`;
    await closeCloudDbForTests();
    await sql.end();
  });

  const read = async () => {
    const [row] = await sql<{ metadata: Record<string, unknown>; updatedAt: Date; status: string }[]>`
      select provider_metadata as metadata, updated_at as "updatedAt", status from cloud_vms where id = ${rowId}`;
    return row;
  };
  const run = <A, E>(effect: Effect.Effect<A, E>) => Effect.runPromise(effect);
  const repo = vmRepositoryLiveShape;

  for (const operation of ["setting", "observation", "cleared observation", "activity", "decision"] as const) {
    dbTest(`idle metadata stays an object after repeated ${operation} writes`, async () => {
      const id = randomUUID();
      const vmId = `fs-json-${id}`;
      const initial = { networkIpv4: "10.192.0.5", cmuxIdleEpoch: 0, preserved: { value: "keep" } };
      // Bind the serialized JSON as text so the driver cannot serialize it a second time.
      await sql`insert into cloud_vms (id, user_id, billing_team_id, provider, provider_vm_id, image_id, status, provider_metadata)
        values (${id}, ${owner}, ${owner}, 'freestyle', ${vmId}, 'sh-test', 'running', ${JSON.stringify(initial)}::text::jsonb)`;
      try {
        for (const index of [0, 1]) {
          const at = T0 + index * MIN;
          const common = { id, providerVmId: vmId };
          if (operation === "setting") await run(repo.setIdlePauseMinutes!({ ...common, minutes: 30 }));
          else if (operation === "activity") expect(await run(repo.recordVmApiActivity!({ ...common, at }))).toBe(true);
          else if (operation === "decision") await run(repo.recordIdleDecision!({ ...common, checkId: `json-${index}`,
            decision: { at, outcome: "idle", reason: "idle", run: { checked: 1, elapsedMs: 1 } } }));
          else expect(await run(repo.recordIdleObservation!({ ...common, epoch: index, probedAt: at,
            observation: operation === "cleared observation" ? null : { providerVmId: vmId, idleSince: T0, observedAt: at, cpuBusyMs: CPU0 },
          }))).toBe(true);
          const [stored] = await sql<{ kind: string; metadata: Record<string, unknown> }[]>`
            select jsonb_typeof(provider_metadata) as kind, provider_metadata as metadata from cloud_vms where id = ${id}`;
          expect(stored.kind).toBe("object");
          expect(stored.metadata).toMatchObject({ networkIpv4: initial.networkIpv4, preserved: initial.preserved });
          expect(stored.metadata.cmuxIdleEpoch).toBe(operation === "decision" ? 0 : index + 1);
          if (operation === "activity") {
            expect(stored.metadata.cmuxLastApiActivityAt).toBe(at);
            expect(await run(repo.recordVmApiActivity!({ ...common, at: at + 30_000 }))).toBe(false);
          }
        }
      } finally {
        await sql`delete from cloud_vms where id = ${id}`;
      }
    });
  }

  dbTest("resize reservations invalidate an overdue candidate before the cron claims it", async () => {
    for (const kind of ["compute", "disk"] as const) {
      const id = randomUUID();
      const vmId = `fs-resize-${id}`;
      const scope = `resize-idle-${id}`;
      const now = Date.now();
      const metadata = { networkIpv4: "10.192.0.5", cmuxIdleEpoch: 2,
        cmuxResourceReservation: { vcpus: 2, memoryMb: 4096, diskMb: 32768 },
        cmuxIdleObservation: { providerVmId: vmId, idleSince: now - 31 * MIN, observedAt: now - 5 * MIN, cpuBusyMs: CPU0 } };
      await sql`insert into cloud_vms (id, user_id, billing_team_id, provider, provider_vm_id, image_id, status, provider_metadata)
        values (${id}, ${scope}, ${scope}, 'freestyle', ${vmId}, 'sh-test', 'running', ${JSON.stringify(metadata)}::text::jsonb)`;
      try {
        const lookup = { userId: scope, billingTeamId: scope, providerVmId: vmId, provider: "freestyle" as const };
        const candidate = await run(repo.findUserVm(lookup));
        expect(candidate).not.toBeNull();
        const common = { id, userId: scope, billingTeamId: scope, providerVmId: vmId };
        const reserved = kind === "compute"
          ? await run(repo.reserveVmComputeResize!({ ...common, current: metadata.cmuxResourceReservation,
            requested: { vcpus: 4, memoryMb: 4096 },
            resourcePool: { capacity: { vcpus: 20, memoryMb: 40960 }, legacyReservation: { vcpus: 32, memoryMb: 65536 }, planId: "pro" } }))
          : await run(repo.reserveVmResize!({ ...common, currentDiskMb: 32768, storageMb: 65536 }));
        expect(reserved).not.toBeNull();
        const { provider, recorded } = cronFakes([], () => ({ exitCode: 0, stdout: probeLine() }));
        const layer = Layer.mergeAll(
          Layer.succeed(VmRepository, { ...repo, idlePauseCandidates: () => Effect.succeed([candidate!]) }),
          Layer.succeed(VmProviderGateway, provider),
        );
        const summary = await run(enforceVmIdlePause({ now: () => now, policy: stubPolicy }).pipe(Effect.provide(layer)));
        expect(summary).toMatchObject({ paused: 0, claim_refused: 1 });
        expect(recorded.paused).toEqual([]);
        const current = (await run(repo.findUserVm(lookup)))!;
        expect(epochOf(current)).toBeGreaterThan(epochOf(candidate!));
        expect(vmLastApiActivityFromRow(current)).toBeGreaterThanOrEqual(now);
        expect(current.providerMetadata?.cmuxIdleObservation).toEqual(metadata.cmuxIdleObservation);
      } finally {
        await sql`delete from cloud_vms where id = ${id}`;
      }
    }
  });

  dbTest("diagnostics preserve populated lifecycle state and newer decisions, including tied timestamps", async () => {
    const original = await read();
    try {
      const observation = { providerVmId, idleSince: T0 - MIN, observedAt: T0, cpuBusyMs: CPU0 };
      const preserved = { ...original.metadata, cmuxIdleEpoch: 7, cmuxIdlePauseClaim: 7,
        cmuxIdleObservation: observation, cmuxLastApiActivityAt: T0 - 2 * MIN };
      await sql`update cloud_vms set provider_metadata = ${JSON.stringify(preserved)}::text::jsonb where id = ${rowId}`;
      const before = await read();
      const decision = { at: T0, outcome: "idle" as const, reason: "idle", run: { checked: 2, elapsedMs: 100 } };
      const write = (checkId: string, value = decision) => run(repo.recordIdleDecision!({
        id: rowId, providerVmId, decision: value, checkId,
      }));
      await write("check-a");
      let row = await read();
      expect(row.updatedAt).toEqual(before.updatedAt);
      expect(row.metadata).toMatchObject(preserved);
      expect(row.metadata.cmuxIdleLastDecision).toEqual({ ...decision, checkId: "check-a" });
      expect(row.metadata.cmuxIdleProbedAt).toBe(T0);
      await write("older", { ...decision, at: T0 - 1 });
      await write("check-a", { ...decision, at: T0 - 1 });
      expect((await read()).metadata.cmuxIdleLastDecision).toEqual({ ...decision, checkId: "check-a" });
      await run(repo.recordIdleDecision!({ id: rowId, providerVmId: "replaced", decision, checkId: "replacement" }));
      expect((await read()).metadata.cmuxIdleLastDecision).toEqual({ ...decision, checkId: "check-a" });
      // A and B have indistinguishable check times: the first stored check (A) wins.
      const competing = { ...decision, reason: "other", run: { checked: 1, elapsedMs: 20 } };
      await write("check-b", competing);
      await write("check-a", { ...decision, run: { checked: 99, elapsedMs: 500 } });
      await write("check-b", { ...competing, run: { checked: 3, elapsedMs: 50 } });
      expect((await read()).metadata.cmuxIdleLastDecision).toEqual({ ...decision, checkId: "check-a", run: { checked: 99, elapsedMs: 500 } });
      // A later check wins, then finalizes. A delayed initial write tied with it cannot replace it either.
      const later = { ...decision, at: T0 + 1 };
      await write("check-later", later);
      await write("check-later", { ...later, run: { checked: 3, elapsedMs: 50 } });
      await write("check-delayed", { ...later, reason: "delayed_initial" });
      expect((await read()).metadata.cmuxIdleLastDecision).toEqual({ ...later, checkId: "check-later", run: { checked: 3, elapsedMs: 50 } });
      // Run totals can also retry an initial write that failed while its timestamp is still newer.
      await write("check-retry", { ...decision, at: T0 + 2 });
      expect((await read()).metadata.cmuxIdleLastDecision).toMatchObject({ at: T0 + 2, checkId: "check-retry" });
      // A paused row still records diagnostics without restoring its idle observation.
      await sql`update cloud_vms set status = 'paused', provider_metadata = provider_metadata - 'cmuxIdleObservation' where id = ${rowId}`;
      await run(repo.recordIdleDecision!({ id: rowId, providerVmId, decision: { ...decision, at: T0 + 3, outcome: "paused" }, checkId: "paused" }));
      row = await read();
      expect(row.status).toBe("paused");
      expect(row.metadata.cmuxIdleObservation).toBeUndefined();
      expect(row.metadata.cmuxIdleEpoch).toBe(7);
      expect(row.metadata.cmuxIdlePauseClaim).toBe(7);
      expect(row.updatedAt).toEqual(before.updatedAt);
      expect(row.metadata.cmuxIdleLastDecision).toMatchObject({ outcome: "paused" });
    } finally {
      await sql`update cloud_vms set status = ${original.status}, provider_metadata = ${JSON.stringify(original.metadata)}::text::jsonb where id = ${rowId}`;
    }
  });

  dbTest("a create stores its idle pause with the row, and a same-key retry keeps the first one", async () => {
    const create = (idlePauseMinutes: 0 | 120 | undefined) => run(repo.beginCreate({
      userId: owner, billingTeamId: owner, billingPlanId: "pro", provider: "freestyle", image: "sh-test",
      maxActiveVms: null, idempotencyKey: `idle-create-${rowId}`, ...(idlePauseMinutes === undefined ? {} : { idlePauseMinutes }),
    }));
    const first = await create(0);
    expect(first.inserted).toBe(true);
    expect(first.vm.providerMetadata?.cmuxIdlePauseMinutes).toBe(0);
    const retry = await create(120);
    expect(retry.inserted).toBe(false);
    expect(retry.vm.id).toBe(first.vm.id);
    expect(retry.vm.providerMetadata?.cmuxIdlePauseMinutes).toBe(0);
    const thirty = await run(repo.beginCreate({
      userId: owner, billingTeamId: owner, billingPlanId: "pro", provider: "freestyle", image: "sh-test",
      maxActiveVms: null, idempotencyKey: `idle-thirty-${rowId}`, idlePauseMinutes: 30,
    }));
    expect(thirty.vm.providerMetadata?.cmuxIdlePauseMinutes).toBe(30);
    const plain = await run(repo.beginCreate({
      userId: owner, billingTeamId: owner, billingPlanId: "pro", provider: "freestyle", image: "sh-test",
      maxActiveVms: null, idempotencyKey: `idle-plain-${rowId}`,
    }));
    expect(plain.vm.providerMetadata?.cmuxIdlePauseMinutes).toBeUndefined();
  });

  dbTest("the cron's writes skip updated_at; a pause and a resume drop the observation; candidates rotate", async () => {
    const start = await read();
    const observation = { providerVmId, idleSince: T0, observedAt: T0, cpuBusyMs: 1_000 };
    expect(await run(repo.recordIdleObservation!({ id: rowId, providerVmId, observation, probedAt: T0, epoch: 0 }))).toBe(true);
    expect(await run(repo.recordVmApiActivity!({ id: rowId, providerVmId, at: T0 }))).toBe(true);
    // Within a minute of the stored time: skipped.
    expect(await run(repo.recordVmApiActivity!({ id: rowId, providerVmId, at: T0 + 30_000 }))).toBe(false);
    let row = await read();
    expect(row.metadata).toEqual({ networkIpv4: "10.192.0.5", cmuxIdleObservation: observation, cmuxIdleProbedAt: T0, cmuxLastApiActivityAt: T0, cmuxIdleEpoch: 2 });
    expect(row.updatedAt.getTime()).toBe(start.updatedAt.getTime());

    // Never checked (a malformed time reads as never) comes before checked.
    const candidates = await run(repo.idlePauseCandidates!({ limit: 10_000 }));
    const ids = candidates.map((c) => c.id);
    expect(ids.indexOf(otherId)).toBeGreaterThanOrEqual(0);
    expect(ids.indexOf(otherId)).toBeLessThan(ids.indexOf(rowId));

    expect(await run(repo.markProviderObservedStatus({ id: rowId, providerVmId, status: "paused", pauseReason: "idle" }))).toBe(true);
    row = await read();
    expect(row.status).toBe("paused");
    expect(row.metadata.cmuxIdleObservation).toBeUndefined();
    expect(row.metadata.cmuxPauseReason).toBe("idle");

    // An observation written behind the pause's back is dropped by the resume.
    await sql`update cloud_vms set provider_metadata = provider_metadata || ${JSON.stringify({ cmuxIdleObservation: observation })}::text::jsonb where id = ${rowId}`;
    const resumed = await run(repo.reservePausedResume({ id: rowId, userId: owner, billingTeamId: owner, providerVmId, maxActiveVms: null }));
    expect(resumed?.status).toBe("running");
    row = await read();
    expect(row.metadata.cmuxIdleObservation).toBeUndefined();

    // Any other status write drops it too, and the reason with it.
    expect(await run(repo.recordIdleObservation!({ id: rowId, providerVmId, observation, probedAt: T0 + MIN, epoch: 4 }))).toBe(true);
    expect(await run(repo.markProviderObservedStatus({ id: rowId, providerVmId, status: "running" }))).toBe(true);
    row = await read();
    expect(row.metadata.cmuxIdleObservation).toBeUndefined();
    expect(row.metadata.cmuxPauseReason).toBeUndefined();
    expect(row.metadata).toMatchObject({ networkIpv4: "10.192.0.5", cmuxIdleProbedAt: T0 + MIN, cmuxLastApiActivityAt: T0 });
  });

  dbTest("the idle fence: stale observations and claims lose; activity, settings, pause and resume move it", async () => {
    const epoch = async () => {
      const [row] = await sql<{ metadata: Record<string, unknown>; status: string }[]>`
        select provider_metadata as metadata, status from cloud_vms where id = ${fenceId}`;
      return { epoch: row.metadata.cmuxIdleEpoch ?? 0, status: row.status, observation: row.metadata.cmuxIdleObservation };
    };
    const at = (idleSince: number) => ({ providerVmId: fenceVmId, idleSince, observedAt: idleSince, cpuBusyMs: 1_000 });
    const observe = (observation: VmIdleObservation | null, fence: number) =>
      run(repo.recordIdleObservation!({ id: fenceId, providerVmId: fenceVmId, observation, probedAt: T0, epoch: fence }));
    expect(await epoch()).toMatchObject({ epoch: 0 });
    expect(await observe(at(T0), 0)).toBe(true);
    expect(await epoch()).toMatchObject({ epoch: 1, observation: at(T0) });
    // Two runs read epoch 0; the second write is stale and changes nothing.
    expect(await observe(at(T0 - 60 * MIN), 0)).toBe(false);
    expect(await epoch()).toMatchObject({ epoch: 1, observation: at(T0) });

    expect(await run(repo.recordVmApiActivity!({ id: fenceId, providerVmId: fenceVmId, at: T0 }))).toBe(true);
    expect(await epoch()).toMatchObject({ epoch: 2 });
    await run(repo.setIdlePauseMinutes!({ id: fenceId, minutes: 60 }));
    expect(await epoch()).toMatchObject({ epoch: 3 });

    // The claim is the cron's last check before the provider pause.
    expect(await run(repo.claimIdlePause!({ id: fenceId, providerVmId: fenceVmId, epoch: 2 }))).toBeNull();
    expect(await run(repo.claimIdlePause!({ id: fenceId, providerVmId: fenceVmId, epoch: 3 }))).toBe(4);
    // The pause records only if nothing moved the fence after the claim.
    expect(await run(repo.markProviderObservedStatus({ id: fenceId, providerVmId: fenceVmId, status: "paused", pauseReason: "idle", expectIdleEpoch: 3 }))).toBe(false);
    expect(await epoch()).toMatchObject({ epoch: 4, status: "running" });
    expect(await run(repo.markProviderObservedStatus({ id: fenceId, providerVmId: fenceVmId, status: "paused", pauseReason: "idle", expectIdleEpoch: 4 }))).toBe(true);
    expect(await epoch()).toMatchObject({ epoch: 5, status: "paused" });
    // A stale fence never records, whatever the row's status.
    expect(await run(repo.markProviderObservedStatus({ id: fenceId, providerVmId: fenceVmId, status: "running", expectIdleEpoch: 4 }))).toBe(false);

    const resumed = await run(repo.reservePausedResume({ id: fenceId, userId: owner, billingTeamId: owner, providerVmId: fenceVmId, maxActiveVms: null }));
    expect(resumed?.status).toBe("running");
    expect(await epoch()).toMatchObject({ epoch: 6, status: "running" });
    // An observation from before the resume is stale.
    expect(await observe(at(T0 - 90 * MIN), 5)).toBe(false);
    expect(await run(repo.markProviderObservedStatus({ id: fenceId, providerVmId: fenceVmId, status: "running" }))).toBe(true);
    expect(await epoch()).toMatchObject({ epoch: 7, observation: undefined });
  });

  dbTest("the pause claim is left in the row until a write settles it; a person's pause is stamped with its fence", async () => {
    const vmId = `fs-idle-${intentId}`;
    const meta = async () => {
      const [row] = await sql<{ metadata: Record<string, unknown>; status: string }[]>`
        select provider_metadata as metadata, status from cloud_vms where id = ${intentId}`;
      return { ...row.metadata, status: row.status } as Record<string, unknown>;
    };
    expect(await run(repo.claimIdlePause!({ id: intentId, providerVmId: vmId, epoch: 0 }))).toBe(1);
    expect(await meta()).toMatchObject({ cmuxIdleEpoch: 1, cmuxIdlePauseClaim: 1 });
    // The next run's observation write settles a claim it found the machine running under.
    expect(await run(repo.recordIdleObservation!({ id: intentId, providerVmId: vmId, observation: null, probedAt: T0, epoch: 1 }))).toBe(true);
    expect((await meta()).cmuxIdlePauseClaim).toBeUndefined();

    expect(await run(repo.claimIdlePause!({ id: intentId, providerVmId: vmId, epoch: 2 }))).toBe(3);
    // A person's pause: reason user, stamped with the fence its write set; the claim is settled.
    expect(await run(repo.markProviderObservedStatus({ id: intentId, providerVmId: vmId, status: "paused", pauseReason: "user" }))).toBe(true);
    let row = await meta();
    expect(row).toMatchObject({ status: "paused", cmuxIdleEpoch: 4, cmuxPauseReason: "user", cmuxPauseIntentEpoch: 4 });
    expect(row.cmuxIdlePauseClaim).toBeUndefined();
    // The status reconciler's paused write keeps the person's stamp and adds none of its own.
    expect(await run(repo.markProviderObservedStatus({ id: intentId, providerVmId: vmId, status: "paused" }))).toBe(true);
    expect(await meta()).toMatchObject({ cmuxIdleEpoch: 5, cmuxPauseReason: "user", cmuxPauseIntentEpoch: 4 });

    // The compensating resume claims any live status at its fence, and records running only at the claimed one.
    expect(await run(repo.claimIdleResume!({ id: intentId, providerVmId: vmId, epoch: 4 }))).toBeNull();
    expect(await run(repo.claimIdleResume!({ id: intentId, providerVmId: vmId, epoch: 5 }))).toBe(6);
    expect(await run(repo.markProviderObservedStatus({ id: intentId, providerVmId: vmId, status: "running", expectIdleEpoch: 6 }))).toBe(true);
    row = await meta();
    expect(row).toMatchObject({ status: "running", cmuxIdleEpoch: 7 });
    expect(row.cmuxPauseReason).toBeUndefined();
    expect(row.cmuxPauseIntentEpoch).toBeUndefined();
  });

  dbTest("the status reconciler's write keeps an unresolved claim, and a claimed row stays a candidate while paused", async () => {
    const vmId = `fs-idle-${keptId}`;
    const meta = async () => {
      const [row] = await sql<{ metadata: Record<string, unknown>; status: string }[]>`
        select provider_metadata as metadata, status from cloud_vms where id = ${keptId}`;
      return { ...row.metadata, status: row.status } as Record<string, unknown>;
    };
    expect(await run(repo.claimIdlePause!({ id: keptId, providerVmId: vmId, epoch: 0 }))).toBe(1);
    expect(await run(repo.markProviderObservedStatus({ id: keptId, providerVmId: vmId, status: "paused" }))).toBe(true);
    expect(await meta()).toMatchObject({ status: "paused", cmuxIdleEpoch: 2, cmuxIdlePauseClaim: 1 });
    const candidates = await run(repo.idlePauseCandidates!({ limit: 10_000 }));
    expect(candidates.map((c) => c.id)).toContain(keptId);
    // The cron's fenced running record settles it; the row is no longer a candidate once paused without one.
    expect(await run(repo.claimIdleResume!({ id: keptId, providerVmId: vmId, epoch: 2 }))).toBe(3);
    expect(await run(repo.markProviderObservedStatus({ id: keptId, providerVmId: vmId, status: "running", expectIdleEpoch: 3 }))).toBe(true);
    expect((await meta()).cmuxIdlePauseClaim).toBeUndefined();
    expect(await run(repo.markProviderObservedStatus({ id: keptId, providerVmId: vmId, status: "paused" }))).toBe(true);
    expect((await run(repo.idlePauseCandidates!({ limit: 10_000 }))).map((c) => c.id)).not.toContain(keptId);

    // A deliberate pause's intent moves the fence before its provider effects; its own paused write still
    // lands (it is not fenced) and replaces the intent with its stamp.
    expect(await meta()).toMatchObject({ cmuxIdleEpoch: 5 });
    expect(await run(repo.recordPauseIntent!({ id: keptId, providerVmId: vmId, cause: "user" }))).toBe(6);
    expect(await meta()).toMatchObject({ cmuxIdleEpoch: 6, cmuxPendingPause: { cause: "user", epoch: 6 } });
    expect(await run(repo.claimIdleResume!({ id: keptId, providerVmId: vmId, epoch: 5 }))).toBeNull();
    // Outstanding: no idle resume claim even at the current fence.
    expect(await run(repo.claimIdleResume!({ id: keptId, providerVmId: vmId, epoch: 6 }))).toBeNull();
    // A pause's own clear is fenced on its epoch: an older one clears nothing.
    await run(repo.clearPauseIntent!({ id: keptId, epoch: 5 }));
    expect((await meta()).cmuxPendingPause).toBeDefined();
    expect(await run(repo.markProviderObservedStatus({ id: keptId, providerVmId: vmId, status: "paused", pauseReason: "user" }))).toBe(true);
    const settled = await meta();
    expect(settled).toMatchObject({ cmuxIdleEpoch: 7, cmuxPauseReason: "user", cmuxPauseIntentEpoch: 7 });
    expect(settled.cmuxPendingPause).toBeUndefined();

    // A pause that failed clears its intent, and claims work again.
    expect(await run(repo.recordPauseIntent!({ id: keptId, providerVmId: vmId, cause: "user" }))).toBe(8);
    await run(repo.clearPauseIntent!({ id: keptId, epoch: 8 }));
    expect((await meta()).cmuxPendingPause).toBeUndefined();
    expect(await run(repo.claimIdleResume!({ id: keptId, providerVmId: vmId, epoch: 8 }))).toBe(9);
    expect(await run(repo.markProviderObservedStatus({ id: keptId, providerVmId: vmId, status: "running", expectIdleEpoch: 9 }))).toBe(true);
    // No idle pause claim over an outstanding intent on a running machine; an abandoned one no longer holds.
    expect(await run(repo.recordPauseIntent!({ id: keptId, providerVmId: vmId, cause: "allowance" }))).toBe(11);
    expect(await run(repo.claimIdlePause!({ id: keptId, providerVmId: vmId, epoch: 11 }))).toBeNull();
    await sql`update cloud_vms set provider_metadata = jsonb_set(provider_metadata, '{cmuxPendingPause,requestedAt}', ${String(Date.now() - 2 * 60 * MIN)}::jsonb) where id = ${keptId}`;
    expect(await run(repo.claimIdlePause!({ id: keptId, providerVmId: vmId, epoch: 11 }))).toBe(12);
  });
});





describe("idle pause diagnostics", () => {
  test("each decision is readable through status without changing the activity fence", async () => {
    const rows = [machineRow()];
    const before = rows[0].updatedAt;
    const { layer } = cronFakes(rows, () => ({ exitCode: 0, stdout: probeLine() }));
    await Effect.runPromise(enforceVmIdlePause({ now: () => T0, policy: stubPolicy }).pipe(Effect.provide(layer)));
    expect(rows[0].updatedAt).toEqual(before);
    expect(epochOf(rows[0])).toBe(1); // Only the observation advances it.
    const entry = await Effect.runPromise(getVm({ userId: "user-1", billingTeamId: "team-1", teamIds: ["team-1"], providerVmId: VM }).pipe(Effect.provide(layer)));
    expect(entry).toMatchObject({ idlePause: {
      minutes: 30, lastCheckedAt: T0, idleSince: T0, lastApiActivityAt: null, privateAddressKnown: true,
      lastDecision: { at: T0, outcome: "idle", reason: "idle", run: { checked: 1 } },
    } });
    expect(typeof entry.idlePause.lastDecision?.run.elapsedMs).toBe("number");
  });

  test("a failed diagnostics write does not cancel checks of other machines", async () => {
    const rows = [machineRow({ providerMetadata: { cmuxIdlePauseMinutes: 0 } }), machineRow({ id: "row-2", providerVmId: "fs-2" })];
    const { repo, layer } = cronFakes(rows, () => ({ exitCode: 0, stdout: probeLine() }));
    let failedWrites = 0;
    const unreliableRepo: VmRepositoryShape = { ...repo, recordIdleDecision: (input) => {
      if (input.id !== "row-1") return repo.recordIdleDecision!(input);
      failedWrites += 1;
      return Effect.fail(new VmDatabaseError({ operation: "recordIdleDecision", cause: new Error("simulated write failure") }));
    } };
    const summary = await Effect.runPromise(enforceVmIdlePause({ now: () => T0, policy: stubPolicy }).pipe(
      Effect.provideService(VmRepository, unreliableRepo), Effect.provide(layer),
    ));
    expect(failedWrites).toBe(2); // The injected layer must handle both writes.
    expect(summary).toMatchObject({ checked: 2, off: 1, idle: 1 });
    expect(rows[1].providerMetadata?.cmuxIdleLastDecision).toMatchObject({ outcome: "idle", run: { checked: 2 } });
  });

  test("status handles missing and malformed diagnostics and exposes only the documented fields", async () => {
    const rows = [machineRow({ providerMetadata: {} })];
    const { layer } = cronFakes(rows, () => "fails");
    const read = () => Effect.runPromise(getVm({ userId: "user-1", billingTeamId: "team-1", teamIds: ["team-1"], providerVmId: VM }).pipe(Effect.provide(layer)));
    expect((await read()).idlePause).toEqual({ minutes: 30, lastCheckedAt: null, idleSince: null,
      lastApiActivityAt: null, privateAddressKnown: false, lastDecision: null });
    for (const invalid of [null, {}, { at: T0, outcome: "invented", reason: "idle", run: { checked: 1, elapsedMs: 2 } }]) {
      rows[0] = { ...rows[0], providerMetadata: { cmuxIdleLastDecision: invalid } };
      expect((await read()).idlePause.lastDecision).toBeNull();
    }
    rows[0] = { ...rows[0], providerMetadata: { cmuxIdleLastDecision: {
      at: T0, outcome: "idle", reason: "idle", internal: "omit", run: { checked: 1, elapsedMs: 2, internal: "omit" },
    } } };
    expect((await read()).idlePause.lastDecision).toEqual({ at: T0, outcome: "idle", reason: "idle", run: { checked: 1, elapsedMs: 2 } });
  });

  test.each([
    ["off", { cmuxIdlePauseMinutes: 0 }, probeLine(), "off"],
    ["unknown", { networkIpv4: "" }, probeLine(), "unknown:address"],
    ["unknown", {}, "garbled", "unknown:probe"],
    ["active", {}, probeLine({ busy_terminals: 1 }), "active:busy_terminals"],
  ] as const)("stores %s with its reason", async (outcome, metadata, stdout, reason) => {
    const rows = [machineRow({ providerMetadata: { networkIpv4: "10.192.0.5", ...metadata } })];
    const { layer } = cronFakes(rows, () => ({ exitCode: 0, stdout }));
    await Effect.runPromise(enforceVmIdlePause({ now: () => T0, policy: stubPolicy }).pipe(Effect.provide(layer)));
    expect(rows[0].providerMetadata?.cmuxIdleLastDecision).toMatchObject({ at: T0, outcome, reason, run: { checked: 1 } });
  });

  test("a rejected claim has its own outcome and fence reason instead of reporting guest activity", async () => {
    const rows = [machineRow({ providerMetadata: { networkIpv4: "10.192.0.5", cmuxIdleObservation: {
      providerVmId: VM, idleSince: T0 - 40 * MIN, observedAt: T0 - 5 * MIN, cpuBusyMs: CPU0,
    } } })];
    const { layer } = cronFakes(rows, () => ({ exitCode: 0, stdout: probeLine() }), {
      duringProbe: (repo) => Effect.runSync(repo.recordVmApiActivity!({ id: "row-1", providerVmId: VM, at: T0 })),
    });
    expect(await Effect.runPromise(enforceVmIdlePause({ now: () => T0, policy: stubPolicy }).pipe(Effect.provide(layer))))
      .toMatchObject({ paused: 0, claim_refused: 1, active: 0 });
    expect(rows[0].providerMetadata?.cmuxIdleLastDecision).toMatchObject({ outcome: "claim_refused", reason: "api_activity_changed" });
    expect(rows[0].providerMetadata?.cmuxIdleProbedAt).toBe(T0);
  });

  test("provider errors and a lost observation fence remain visible", async () => {
    const rows = [machineRow({ providerMetadata: { networkIpv4: "10.192.0.5", cmuxIdleObservation: {
      providerVmId: VM, idleSince: T0 - 40 * MIN, observedAt: T0 - 5 * MIN, cpuBusyMs: CPU0,
    } } })];
    const failing = cronFakes(rows, () => ({ exitCode: 0, stdout: probeLine() }), { pauseFails: "refused", statusFailures: 1 });
    await Effect.runPromise(enforceVmIdlePause({ now: () => T0, policy: stubPolicy }).pipe(Effect.provide(failing.layer)));
    expect(rows[0].providerMetadata?.cmuxIdleLastDecision).toMatchObject({ outcome: "error", reason: "check_failed" });
    const fresh = [machineRow()];
    const overlapping = cronFakes(fresh, () => ({ exitCode: 0, stdout: probeLine() }), {
      duringProbe: (repo) => Effect.runSync(repo.recordVmApiActivity!({ id: "row-1", providerVmId: VM, at: T0 })),
    });
    await Effect.runPromise(enforceVmIdlePause({ now: () => T0, policy: stubPolicy }).pipe(Effect.provide(overlapping.layer)));
    expect(fresh[0].providerMetadata?.cmuxIdleLastDecision).toMatchObject({ outcome: "aborted", reason: "observation_fence_changed" });
  });

  test("a paused row still records the check and all checked rows carry final run counts", async () => {
    const rows = [machineRow({ providerMetadata: { networkIpv4: "10.192.0.5", cmuxIdleObservation: {
      providerVmId: VM, idleSince: T0 - 40 * MIN, observedAt: T0 - 5 * MIN, cpuBusyMs: CPU0,
    } } }), machineRow({ id: "row-2", providerVmId: "fs-2" })];
    const { layer } = cronFakes(rows, () => ({ exitCode: 0, stdout: probeLine() }));
    await Effect.runPromise(enforceVmIdlePause({ now: () => T0, policy: stubPolicy }).pipe(Effect.provide(layer)));
    expect(rows[0].providerMetadata?.cmuxIdleLastDecision).toMatchObject({ outcome: "paused", reason: "idle_timeout" });
    for (const row of rows) {
      expect(row.providerMetadata?.cmuxIdleProbedAt).toBe(T0);
      const decision = row.providerMetadata?.cmuxIdleLastDecision as { run: { checked: number; elapsedMs: number } };
      expect(decision).toMatchObject({ run: { checked: 2 } });
      expect(typeof decision.run.elapsedMs).toBe("number");
    }
  });
});
