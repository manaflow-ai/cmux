import { describe, expect, setDefaultTimeout, test } from "bun:test";
import { mkdirSync, mkdtempSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import * as Effect from "effect/Effect";
import * as Layer from "effect/Layer";
import { VmBillingGateway, noOpVmBillingGateway } from "../services/vms/billingGateway";
import {
  FREESTYLE_NON_PRODUCTION_IDLE_TIMEOUT_SECONDS,
  FREESTYLE_PERSISTENT_IDLE_TIMEOUT_SECONDS,
  freestyleAutomaticRestart,
  freestyleIdleTimeoutSeconds,
} from "../services/vms/drivers/freestyle";
import type { ProviderInventoryVm } from "../services/vms/health/types";
import {
  decideVmIdlePause,
  parseVmIdleProbe,
  vmIdlePauseEffectiveMinutesFromRow,
  vmIdleProbeCommand,
  VM_IDLE_PROBE_SCRIPT,
  type VmIdleObservation,
  type VmIdleProbe,
} from "../services/vms/idlePause";
import {
  PROVIDER_IDLE_BACKSTOP_SECONDS,
  VM_IDLE_PAUSE_V2_DEFAULT_MINUTES,
  vmIdlePauseV2Enabled,
} from "../services/vms/idlePausePolicy";
import { VmProviderGateway, type VmProviderGatewayShape } from "../services/vms/providerGateway";
import { VmRepository, type CloudVmRow, type VmRepositoryShape } from "../services/vms/repository";
import { reconcileVmProviderStatuses } from "../services/vms/workflows";
import { runChild } from "./helpers/run-child";

// Classic Cloud's real-idle pause (CMUX_VM_IDLE_PAUSE_V2). Machines stayed up
// for two reasons: paused rows woken by traffic that the status cron never
// reached, and an agent CLI idle at its own prompt for days read as a "busy
// terminal". These pin the switch's rules: never pause mid-turn, a person at
// the machine keeps it up, real idleness pauses within minutes, and a woken
// machine is paused again.

setDefaultTimeout(30_000);

const MIN = 60_000;
const T0 = Date.parse("2026-12-03T06:00:00Z");
const VM = "fs-real-idle";
const CPU0 = 4_000_000;

function probe(overrides: Partial<VmIdleProbe> = {}): VmIdleProbe {
  return {
    daemon: "legacy",
    acpmux: { busySessions: 0, lastUpdatedAt: null },
    busyTerminals: 0,
    sshSessions: 0,
    inboundConnections: 0,
    cpuBusyMs: CPU0,
    ...overrides,
  };
}

/** The decision every 5 minutes from T0, the way the cron runs it, with the switch on. */
function runCron(probeAt: (now: number) => VmIdleProbe | null, forMinutes: number, minutes = VM_IDLE_PAUSE_V2_DEFAULT_MINUTES) {
  let previous: VmIdleObservation | null = null;
  for (let t = 0; t <= forMinutes; t += 5) {
    const now = T0 + t * MIN;
    const decision = decideVmIdlePause({ providerVmId: VM, minutes, probe: probeAt(now), previous, now, quietTerminals: true });
    if (decision.pause) return { pausedAfterMinutes: t, decision };
    previous = decision.observation;
  }
  return { pausedAfterMinutes: null, decision: null };
}

describe("the switch", () => {
  test("reads CMUX_VM_IDLE_PAUSE_V2; anything but 1, true or on is off", () => {
    expect(vmIdlePauseV2Enabled({})).toBe(false);
    expect(vmIdlePauseV2Enabled({ CMUX_VM_IDLE_PAUSE_V2: "0" })).toBe(false);
    expect(vmIdlePauseV2Enabled({ CMUX_VM_IDLE_PAUSE_V2: "1" })).toBe(true);
    expect(vmIdlePauseV2Enabled({ CMUX_VM_IDLE_PAUSE_V2: " TRUE " })).toBe(true);
    expect(vmIdlePauseV2Enabled({ CMUX_VM_IDLE_PAUSE_V2: "on" })).toBe(true);
  });

  test("the default timeout drops to a few minutes; a person's own choice and Off stay", () => {
    expect(vmIdlePauseEffectiveMinutesFromRow({ providerMetadata: {} }, false)).toBe(30);
    expect(vmIdlePauseEffectiveMinutesFromRow({ providerMetadata: {} }, true)).toBe(VM_IDLE_PAUSE_V2_DEFAULT_MINUTES);
    expect(VM_IDLE_PAUSE_V2_DEFAULT_MINUTES).toBeLessThanOrEqual(5);
    expect(vmIdlePauseEffectiveMinutesFromRow({ providerMetadata: { cmuxIdlePauseMinutes: 60 } }, true)).toBe(60);
    expect(vmIdlePauseEffectiveMinutesFromRow({ providerMetadata: { cmuxIdlePauseMinutes: 0 } }, true)).toBe(0);
  });
});

describe("real idleness", () => {
  test("an agent CLI idle at its own prompt for days pauses within minutes", () => {
    // The terminal's last output and input were two days ago.
    const quietAgent = probe({ busyTerminals: 1, busyTerminalsIoAt: T0 - 2 * 24 * 60 * MIN });
    const run = runCron(() => quietAgent, 60);
    expect(run.pausedAfterMinutes).toBe(5);
    expect(run.decision?.reason).toBe("idle_timeout;legacy_daemon;quiet_terminals");
    // With the switch off the same terminal is busy forever.
    expect(decideVmIdlePause({ providerVmId: VM, minutes: 30, probe: quietAgent, previous: null, now: T0 }).reason)
      .toBe("active:busy_terminals;legacy_daemon");
  });

  test("never pauses mid-turn: an agent redrawing its spinner every second stays up for hours", () => {
    const midTurn = (now: number) => probe({ busyTerminals: 1, busyTerminalsIoAt: now - 1_000 });
    expect(runCron(midTurn, 6 * 60).pausedAfterMinutes).toBeNull();
    // A turn that ends at minute 47: paused one timeout after its last output.
    const endsAt = T0 + 47 * MIN;
    const run = runCron((now) => probe({ busyTerminals: 1, busyTerminalsIoAt: Math.min(now - 1_000, endsAt) }), 6 * 60);
    expect(run.pausedAfterMinutes).toBe(55);
    // An acpmux turn or a hook-reported agent is never idle, however quiet its terminal.
    expect(runCron(() => probe({ acpmux: { busySessions: 1, lastUpdatedAt: null } }), 6 * 60).pausedAfterMinutes).toBeNull();
    expect(runCron(() => probe({ daemon: { attachedClients: 0, liveAgents: 1, lastUserInputAt: null, lastAgentActionAt: null } }), 6 * 60).pausedAfterMinutes).toBeNull();
  });

  test("a terminal whose I/O time could not be read stays busy", () => {
    expect(runCron(() => probe({ busyTerminals: 1 }), 6 * 60).pausedAfterMinutes).toBeNull();
    expect(runCron(() => probe({ busyTerminals: 1, busyTerminalsIoAt: null }), 6 * 60).pausedAfterMinutes).toBeNull();
  });

  test("a person at the machine keeps it up: typing, an ssh login, a forwarded port, a build on the CPU", () => {
    const typing = (now: number) => probe({ daemon: { attachedClients: 1, liveAgents: 0, lastUserInputAt: now - MIN, lastAgentActionAt: null } });
    expect(runCron(typing, 6 * 60).pausedAfterMinutes).toBeNull();
    const typingInTerminal = (now: number) => probe({ busyTerminals: 1, busyTerminalsIoAt: now - 30_000 });
    expect(runCron(typingInTerminal, 6 * 60).pausedAfterMinutes).toBeNull();
    expect(runCron(() => probe({ sshSessions: 1 }), 6 * 60).pausedAfterMinutes).toBeNull();
    expect(runCron(() => probe({ inboundConnections: 1 }), 6 * 60).pausedAfterMinutes).toBeNull();
    // One core busy the whole time.
    expect(runCron((now) => probe({ cpuBusyMs: CPU0 + (now - T0) }), 6 * 60).pausedAfterMinutes).toBeNull();
  });

  test("a machine set to Off never pauses", () => {
    expect(runCron(() => probe(), 24 * 60, 0).pausedAfterMinutes).toBeNull();
  });
});

describe("the probe's terminal I/O time", () => {
  const PTS3 = (136 << 8) | 3;
  const stat = (pid: number, comm: string, pgrp: number, sid: number, tty: number, tpgid: number) =>
    `${pid} (${comm}) S 1 ${pgrp} ${sid} ${tty} ${tpgid} 4194560 0 0 0 0 0 0 0 0 20 0 1 0 0 0 0\n`;
  const TCP_HEADER = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n";

  async function run(options: { readonly terminalIo: boolean; readonly ptsMtimeSec?: number }) {
    const root = mkdtempSync(path.join(tmpdir(), "cmux-idle-real-"));
    const files: Record<string, string> = {
      "proc/200/stat": stat(200, "bash", 200, 200, PTS3, 210),
      "proc/200/cmdline": "-bash\0",
      "proc/210/stat": stat(210, "claude", 210, 200, PTS3, 210),
      "proc/210/cmdline": "claude\0",
      "proc/net/tcp": TCP_HEADER,
      "proc/net/tcp6": TCP_HEADER,
      "acpmux.json": "NONE",
    };
    for (const [rel, text] of Object.entries(files)) {
      mkdirSync(path.dirname(path.join(root, rel)), { recursive: true });
      writeFileSync(path.join(root, rel), text);
    }
    if (options.ptsMtimeSec !== undefined) {
      mkdirSync(path.join(root, "dev", "pts"), { recursive: true });
      const node = path.join(root, "dev", "pts", "3");
      writeFileSync(node, "");
      utimesSync(node, options.ptsMtimeSec - 60, options.ptsMtimeSec);
    }
    const result = await runChild("python3", ["-I", "-c", VM_IDLE_PROBE_SCRIPT], {
      env: {
        PATH: process.env.PATH ?? "/usr/bin:/bin",
        CMUX_IDLE_PROC_ROOT: path.join(root, "proc"),
        CMUX_IDLE_DEV_ROOT: path.join(root, "dev"),
        CMUX_IDLE_ACPMUX: path.join(root, "acpmux.json"),
        CMUX_IDLE_DAEMON_SOCKET_FILE: path.join(root, "no-socket"),
        CMUX_IDLE_PRIVATE_ADDRESSES: "10.192.0.5",
        CMUX_IDLE_DAEMON_PORT: "1337",
        ...(options.terminalIo ? { CMUX_IDLE_TERMINAL_IO: "1" } : {}),
      },
      timeout: 30_000,
    });
    expect(result.status).toBe(0);
    return result.stdout;
  }

  test("reports the busy terminal's last output or input, from its pty node", async () => {
    const at = Math.floor(T0 / 1000);
    const out = await run({ terminalIo: true, ptsMtimeSec: at });
    expect(JSON.parse(out.trim().split("\n").at(-1)!).busy_terminals_io_ms).toBe(at * 1000);
    expect(parseVmIdleProbe(out)?.busyTerminalsIoAt).toBe(at * 1000);
    expect(parseVmIdleProbe(out)?.busyTerminals).toBe(1);
  });

  test("an unreadable pty node is no time (the terminal stays busy); without the switch the line is unchanged", async () => {
    const missing = await run({ terminalIo: true });
    expect(JSON.parse(missing.trim().split("\n").at(-1)!).busy_terminals_io_ms).toBeNull();
    expect(parseVmIdleProbe(missing)?.busyTerminalsIoAt).toBeUndefined();
    const off = await run({ terminalIo: false, ptsMtimeSec: Math.floor(T0 / 1000) });
    expect("busy_terminals_io_ms" in JSON.parse(off.trim().split("\n").at(-1)!)).toBe(false);
  });

  test("the cron's command asks for it only with the switch on", () => {
    expect(vmIdleProbeCommand(["10.0.0.5"], { terminalIo: true })).toContain("CMUX_IDLE_TERMINAL_IO=1 ");
    expect(vmIdleProbeCommand(["10.0.0.5"])).not.toContain("CMUX_IDLE_TERMINAL_IO=1 ");
  });
});

describe("provider idle timer and automatic restart", () => {
  const production = { VERCEL_ENV: "production" };
  const on = { VERCEL_ENV: "production", CMUX_VM_IDLE_PAUSE_V2: "1" };

  test("with the switch on, a new machine gets the backstop and no automatic restart; Off keeps no timer", () => {
    expect(freestyleIdleTimeoutSeconds(on, {})).toBe(PROVIDER_IDLE_BACKSTOP_SECONDS);
    expect(freestyleIdleTimeoutSeconds(on, { cmuxIdlePauseMinutes: 0 })).toBe(FREESTYLE_PERSISTENT_IDLE_TIMEOUT_SECONDS);
    expect(freestyleAutomaticRestart(on)).toBe(false);
  });

  test("with the switch off nothing changes", () => {
    expect(freestyleIdleTimeoutSeconds(production, {})).toBe(FREESTYLE_PERSISTENT_IDLE_TIMEOUT_SECONDS);
    expect(freestyleIdleTimeoutSeconds({ VERCEL_ENV: "preview", CMUX_VM_IDLE_PAUSE_V2: "1" }, {})).toBe(FREESTYLE_NON_PRODUCTION_IDLE_TIMEOUT_SECONDS);
    expect(freestyleAutomaticRestart(production)).toBe(true);
  });

  test("the backstop is long enough that a quiet stretch inside a turn is not cut", () => {
    expect(PROVIDER_IDLE_BACKSTOP_SECONDS).toBeGreaterThanOrEqual(30 * 60);
  });
});

describe("status cron with the provider list", () => {
  function row(id: string, providerVmId: string, overrides: Partial<CloudVmRow> = {}): CloudVmRow {
    const now = new Date(T0);
    return {
      id,
      userId: "user-real-idle",
      billingTeamId: "team-real-idle",
      billingPlanId: "pro",
      provider: "freestyle",
      providerVmId,
      displayName: null,
      slug: null,
      imageId: "snapshot-test",
      imageVersion: null,
      status: "running",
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
      ownerTeamId: "team-real-idle",
      coderouterPoolId: null,
      ...overrides,
    };
  }
  const listed = (id: string, state: ProviderInventoryVm["state"], idleTimeoutSeconds: number | null): ProviderInventoryVm => ({
    id, state, metadata: { cmux: "cloud" }, snapshot: null, cpu: 2, memoryMib: 4096, storageMib: 20480,
    idleTimeoutSeconds, vpcIds: [], createdAt: "2026-12-01T00:00:00Z", updatedAt: "2026-12-03T00:00:00Z",
  });

  function fixture() {
    // The oldest-updated row the cron already reads every run, unchanged.
    const old = row("00000000-0000-4000-8000-0000000000a1", "vm-old", { updatedAt: new Date(T0 - 60 * 24 * 60 * MIN) });
    // A paused row whose machine was woken by traffic: newer, so the old ordering never reaches it.
    const woken = row("00000000-0000-4000-8000-0000000000a2", "vm-woken", { status: "paused" });
    // Running here and there, with the provider timer off: gets the backstop.
    const running = row("00000000-0000-4000-8000-0000000000a3", "vm-running");
    // Running, set to Off by its person: keeps no provider timer.
    const persistent = row("00000000-0000-4000-8000-0000000000a4", "vm-persistent", { providerMetadata: { cmuxIdlePauseMinutes: 0 } });
    const rows = [old, woken, running, persistent];
    const pauses: string[] = [];
    const timers: Array<[string, number]> = [];
    const state = new Map<string, "running" | "paused">([["vm-old", "running"], ["vm-woken", "running"], ["vm-running", "running"], ["vm-persistent", "running"]]);
    const repo: Partial<VmRepositoryShape> = {
      reconciliationCandidates: () => Effect.succeed([old]),
      liveRowsByProviderVmIds: ({ providerVmIds }) => Effect.succeed(rows.filter((r) => providerVmIds.includes(r.providerVmId!))),
      findUserVm: ({ providerVmId }) => Effect.succeed(rows.find((r) => r.providerVmId === providerVmId) ?? null),
      claimUnexpectedWakeRepause: () => Effect.succeed(true),
      markProviderObservedStatus: () => Effect.succeed(true),
      recordUsageEvent: () => Effect.void,
    };
    const providers: Partial<VmProviderGatewayShape> = {
      listAccountVms: () => Effect.succeed({
        vms: [listed("vm-old", "running", PROVIDER_IDLE_BACKSTOP_SECONDS), listed("vm-woken", "running", null), listed("vm-running", "running", null), listed("vm-persistent", "running", null), listed("vm-not-ours", "running", null)],
        complete: true,
      }),
      getStatus: (_p, vmId) => Effect.succeed(state.get(vmId) ?? "running"),
      getPauseState: () => Effect.succeed("not_paused"),
      pause: (_p, vmId) => Effect.sync(() => {
        pauses.push(vmId);
        state.set(vmId, "paused");
      }),
      setIdleTimeout: (_p, vmId, seconds) => Effect.sync(() => {
        timers.push([vmId, seconds]);
      }),
    };
    const layer = Layer.mergeAll(
      Layer.succeed(VmRepository, repo as VmRepositoryShape),
      Layer.succeed(VmProviderGateway, providers as VmProviderGatewayShape),
      Layer.succeed(VmBillingGateway, noOpVmBillingGateway()),
    );
    const run = (realIdle: boolean) => Effect.runPromise(
      reconcileVmProviderStatuses({ unexpectedWakeConfirmMs: 0, realIdle }).pipe(Effect.provide(layer)),
    );
    return { run, pauses, timers };
  }

  test("finds a paused row woken by traffic outside the oldest-first batch, and pauses it again", async () => {
    const f = fixture();
    const result = await f.run(true);
    expect(f.pauses).toEqual(["vm-woken"]);
    expect(result).toMatchObject({ repaused: 1, providerMismatched: 1 });
  });

  test("gives running machines the provider backstop, never one set to Off, never a machine with no row", async () => {
    const f = fixture();
    const result = await f.run(true);
    expect(f.timers).toEqual([["vm-running", PROVIDER_IDLE_BACKSTOP_SECONDS]]);
    expect(result).toMatchObject({ idleTimersSet: 1 });
  });

  test("with the switch off the cron reads only its old batch", async () => {
    const f = fixture();
    const result = await f.run(false);
    expect(f.pauses).toEqual([]);
    expect(f.timers).toEqual([]);
    expect(result.providerMismatched).toBeUndefined();
  });
});
