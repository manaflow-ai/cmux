import { expect, test } from "bun:test";
import {
  createWorkspacePrewarmTransport,
  resolveWorkspaceTerminalTarget,
  SpeculativePrewarmClient,
} from "@cloud-ts/client";

type FakeTimerEntry = {
  id: number;
  fireAt: number;
  fn: () => void;
  cancelled: boolean;
};

function makeFakeClock(startMs = 10_000) {
  let nowMs = startMs;
  let nextId = 1;
  const timers = new Map<number, FakeTimerEntry>();

  const setTimer = (fn: () => void, ms: number): ReturnType<typeof setTimeout> => {
    const id = nextId++;
    timers.set(id, { id, fireAt: nowMs + ms, fn, cancelled: false });
    return id as unknown as ReturnType<typeof setTimeout>;
  };

  const clearTimer = (handle: ReturnType<typeof setTimeout>) => {
    const id = handle as unknown as number;
    const entry = timers.get(id);
    if (entry) {
      entry.cancelled = true;
      timers.delete(id);
    }
  };

  const advance = (ms: number) => {
    const target = nowMs + ms;
    while (true) {
      let earliest: FakeTimerEntry | null = null;
      for (const entry of timers.values()) {
        if (!entry.cancelled && entry.fireAt <= target) {
          if (!earliest || entry.fireAt < earliest.fireAt) {
            earliest = entry;
          }
        }
      }
      if (!earliest) break;
      nowMs = earliest.fireAt;
      timers.delete(earliest.id);
      earliest.fn();
    }
    nowMs = target;
  };

  return {
    now: () => nowMs,
    setTimer,
    clearTimer,
    advance,
    pendingCount: () => timers.size,
  };
}

test("resolveWorkspaceTerminalTarget is strictly inert when cloudWorkspaceV3Enabled is false or omitted", () => {
  expect(
    resolveWorkspaceTerminalTarget({
      workspaceTarget: { kind: "cloud", workspaceId: "ws_123" },
    }),
  ).toEqual({ kind: "local" });

  expect(
    resolveWorkspaceTerminalTarget({
      workspaceTarget: { kind: "remote", hostId: "host_alpha" },
      cloudWorkspaceV3Enabled: false,
    }),
  ).toEqual({ kind: "local" });

  expect(
    resolveWorkspaceTerminalTarget({
      workspaceTarget: { kind: "cloud", workspaceId: "ws_123" },
      explicitOverride: { kind: "cloud", workspaceId: "ws_999" },
      cloudWorkspaceV3Enabled: false,
    }),
  ).toEqual({ kind: "local" });
});

test("resolveWorkspaceTerminalTarget inherits workspace target when cloudWorkspaceV3Enabled is true", () => {
  expect(
    resolveWorkspaceTerminalTarget({
      workspaceTarget: { kind: "local" },
      cloudWorkspaceV3Enabled: true,
    }),
  ).toEqual({ kind: "local" });

  expect(
    resolveWorkspaceTerminalTarget({
      workspaceTarget: { kind: "cloud", workspaceId: "ws_abc" },
      cloudWorkspaceV3Enabled: true,
    }),
  ).toEqual({ kind: "cloud", workspaceId: "ws_abc" });

  expect(
    resolveWorkspaceTerminalTarget({
      workspaceTarget: { kind: "remote", hostId: "host_dev_1" },
      cloudWorkspaceV3Enabled: true,
    }),
  ).toEqual({ kind: "remote", hostId: "host_dev_1" });

  expect(
    resolveWorkspaceTerminalTarget({
      workspaceTarget: null,
      cloudWorkspaceV3Enabled: true,
    }),
  ).toEqual({ kind: "local" });
});

test("resolveWorkspaceTerminalTarget honors explicit override pills and rejects invalid ids", () => {
  // Explicit local pill overrides cloud & remote workspaces.
  expect(
    resolveWorkspaceTerminalTarget({
      workspaceTarget: { kind: "cloud", workspaceId: "ws_1" },
      explicitOverride: "local",
      cloudWorkspaceV3Enabled: true,
    }),
  ).toEqual({ kind: "local" });

  expect(
    resolveWorkspaceTerminalTarget({
      workspaceTarget: { kind: "remote", hostId: "host_1" },
      explicitOverride: { kind: "local" },
      cloudWorkspaceV3Enabled: true,
    }),
  ).toEqual({ kind: "local" });

  // Explicit concrete target override wins over workspace target.
  expect(
    resolveWorkspaceTerminalTarget({
      workspaceTarget: { kind: "local" },
      explicitOverride: { kind: "cloud", workspaceId: "ws_pinned" },
      cloudWorkspaceV3Enabled: true,
    }),
  ).toEqual({ kind: "cloud", workspaceId: "ws_pinned" });

  expect(
    resolveWorkspaceTerminalTarget({
      workspaceTarget: { kind: "cloud", workspaceId: "ws_1" },
      explicitOverride: { kind: "remote", hostId: "host_gpu_2" },
      cloudWorkspaceV3Enabled: true,
    }),
  ).toEqual({ kind: "remote", hostId: "host_gpu_2" });

  // String "cloud" / "remote" pills use workspace id or explicit defaults, falling back safely to local.
  expect(
    resolveWorkspaceTerminalTarget({
      workspaceTarget: { kind: "local" },
      explicitOverride: "cloud",
      defaultCloudWorkspaceId: "ws_default",
      cloudWorkspaceV3Enabled: true,
    }),
  ).toEqual({ kind: "cloud", workspaceId: "ws_default" });

  expect(
    resolveWorkspaceTerminalTarget({
      workspaceTarget: { kind: "local" },
      explicitOverride: "remote",
      defaultRemoteHostId: "host_default",
      cloudWorkspaceV3Enabled: true,
    }),
  ).toEqual({ kind: "remote", hostId: "host_default" });

  expect(
    resolveWorkspaceTerminalTarget({
      workspaceTarget: { kind: "local" },
      explicitOverride: "cloud",
      cloudWorkspaceV3Enabled: true,
    }),
  ).toEqual({ kind: "local" });

  // Whitespace or path-traversal ids fail closed to local.
  for (const badId of ["", "   ", "../escape", "ws/bad", "ws with spaces"]) {
    expect(
      resolveWorkspaceTerminalTarget({
        workspaceTarget: { kind: "cloud", workspaceId: badId },
        cloudWorkspaceV3Enabled: true,
      }),
    ).toEqual({ kind: "local" });
  }
});

test("SpeculativePrewarmClient is a strict no-op when cloudWorkspaceV3Enabled is false", async () => {
  const clock = makeFakeClock();
  const calls: string[] = [];
  const client = new SpeculativePrewarmClient({
    cloudWorkspaceV3Enabled: false,
    now: clock.now,
    setTimer: clock.setTimer,
    clearTimer: clock.clearTimer,
    transport: {
      async prewarmWorkspace(id) {
        calls.push(id);
      },
    },
  });

  const res = await client.prewarmOnFocus("ws_1");
  expect(res).toEqual({ workspaceId: "ws_1", status: "disabled" });
  expect(clock.pendingCount()).toBe(0);
  expect(calls).toEqual([]);
});

test("SpeculativePrewarmClient debounces rapid tab switching and only warms the settled workspace", async () => {
  const clock = makeFakeClock();
  const calls: string[] = [];
  const client = new SpeculativePrewarmClient({
    cloudWorkspaceV3Enabled: true,
    debounceMs: 120,
    cooldownMs: 30_000,
    now: clock.now,
    setTimer: clock.setTimer,
    clearTimer: clock.clearTimer,
    transport: {
      async prewarmWorkspace(id) {
        calls.push(id);
      },
    },
  });

  const pA = client.prewarmOnFocus("ws_a");
  clock.advance(50);
  const pB = client.prewarmOnFocus("ws_b");
  clock.advance(50);
  const pC1 = client.prewarmOnFocus("ws_c");
  clock.advance(40);
  const pC2 = client.prewarmOnFocus("ws_c");

  // Nothing fired yet because ws_c debounce was reset at t+140 -> fires at t+260.
  expect(calls).toEqual([]);
  clock.advance(119);
  expect(calls).toEqual([]);
  clock.advance(1);

  expect(await pA).toEqual({ workspaceId: "ws_a", status: "debounced_replaced" });
  expect(await pB).toEqual({ workspaceId: "ws_b", status: "debounced_replaced" });
  expect(await pC1).toEqual({ workspaceId: "ws_c", status: "warmed" });
  expect(await pC2).toEqual({ workspaceId: "ws_c", status: "in_flight_joined" });
  expect(calls).toEqual(["ws_c"]);
});

test("SpeculativePrewarmClient enforces singleflight in-flight joining and cooldown window", async () => {
  const clock = makeFakeClock();
  let calls = 0;
  let release!: () => void;
  const client = new SpeculativePrewarmClient({
    cloudWorkspaceV3Enabled: true,
    debounceMs: 0,
    cooldownMs: 30_000,
    now: clock.now,
    setTimer: clock.setTimer,
    clearTimer: clock.clearTimer,
    transport: {
      prewarmWorkspace() {
        calls += 1;
        return new Promise<void>((res) => {
          release = res;
        });
      },
    },
  });

  // Two concurrent calls while the first request is in flight -> single backend request.
  const first = client.prewarmOnFocus("ws_hot");
  const second = client.prewarmOnFocus("ws_hot");
  expect(calls).toBe(1);
  release();

  expect(await first).toEqual({ workspaceId: "ws_hot", status: "warmed" });
  expect(await second).toEqual({ workspaceId: "ws_hot", status: "in_flight_joined" });

  // Inside cooldown window -> skipped without backend call.
  clock.advance(29_999);
  expect(await client.prewarmOnFocus("ws_hot")).toEqual({
    workspaceId: "ws_hot",
    status: "cooldown",
  });
  expect(calls).toBe(1);

  // After cooldown expires -> warms again cleanly.
  clock.advance(1);
  const third = client.prewarmOnFocus("ws_hot");
  expect(calls).toBe(2);
  release();
  expect(await third).toEqual({ workspaceId: "ws_hot", status: "warmed" });
});

test("SpeculativePrewarmClient swallows transient errors with backoff and supports runtime disable/dispose", async () => {
  const clock = makeFakeClock();
  let shouldFail = true;
  let calls = 0;
  const client = new SpeculativePrewarmClient({
    cloudWorkspaceV3Enabled: true,
    debounceMs: 50,
    cooldownMs: 30_000,
    errorBackoffMs: 5_000,
    now: clock.now,
    setTimer: clock.setTimer,
    clearTimer: clock.clearTimer,
    transport: {
      async prewarmWorkspace() {
        calls += 1;
        if (shouldFail) throw new Error("transient upstream timeout");
      },
    },
  });

  // Transient error must never reject; resolves with error_swallowed.
  const pErr = client.prewarmOnFocus("ws_flaky");
  clock.advance(50);
  expect(await pErr).toEqual({ workspaceId: "ws_flaky", status: "error_swallowed" });
  expect(calls).toBe(1);

  // Backoff prevents immediate retry spam.
  clock.advance(4_000);
  expect(await client.prewarmOnFocus("ws_flaky")).toEqual({
    workspaceId: "ws_flaky",
    status: "cooldown",
  });
  expect(calls).toBe(1);

  // After backoff expires and upstream recovers -> warms cleanly.
  shouldFail = false;
  clock.advance(1_000);
  const pOk = client.prewarmOnFocus("ws_flaky");
  clock.advance(50);
  expect(await pOk).toEqual({ workspaceId: "ws_flaky", status: "warmed" });
  expect(calls).toBe(2);

  // Disabling mid-debounce cancels pending timer cleanly.
  const pPending = client.prewarmOnFocus("ws_other");
  expect(clock.pendingCount()).toBe(1);
  client.setEnabled(false);
  expect(clock.pendingCount()).toBe(0);
  expect(await pPending).toEqual({ workspaceId: "ws_other", status: "disabled" });
  expect(calls).toBe(2);

  // Re-enabling and calling dispose cancels pending timer cleanly too.
  client.setEnabled(true);
  const pDisposed = client.prewarmOnFocus("ws_dispose");
  client.dispose();
  expect(await pDisposed).toEqual({ workspaceId: "ws_dispose", status: "disabled" });

  // Invalid workspace id rejected cleanly without scheduling a timer.
  expect(await client.prewarmOnFocus("../bad")).toEqual({
    workspaceId: "../bad",
    status: "invalid",
  });
});

test("createWorkspacePrewarmTransport posts to the neutral workspace prewarm endpoint", async () => {
  const seen: Array<{ method: string; path: string; body: unknown }> = [];
  const transport = createWorkspacePrewarmTransport({
    async call(method, path, body) {
      seen.push({ method, path, body });
      return { ok: true };
    },
  });

  await transport.prewarmWorkspace("ws_team_42");
  expect(seen).toEqual([
    { method: "POST", path: "/v1/workspaces/ws_team_42/prewarm", body: {} },
  ]);
});
