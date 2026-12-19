// Feature-flagged workspace-bound terminal target resolver and speculative pre-wake controller.
//
// When `cloudWorkspaceV3Enabled` is false (the default), both helpers are strictly inert:
// - `resolveWorkspaceTerminalTarget` always resolves to `{ kind: "local" }`.
// - `SpeculativePrewarmClient.prewarmOnFocus` immediately returns `{ status: "disabled" }`
//   without scheduling timers or issuing network requests.

export type WorkspaceTarget =
  | { kind: "local" }
  | { kind: "cloud"; workspaceId: string }
  | { kind: "remote"; hostId: string };

export type TerminalTargetOverride =
  | "local"
  | "cloud"
  | "remote"
  | WorkspaceTarget
  | null
  | undefined;

export type ResolvedTerminalTarget =
  | { kind: "local" }
  | { kind: "cloud"; workspaceId: string }
  | { kind: "remote"; hostId: string };

export type ResolveWorkspaceTerminalTargetInput = {
  /** Target associated with the active workspace. */
  workspaceTarget?: WorkspaceTarget | null;
  /** Optional explicit user override pill (`"local" | "cloud" | "remote"` or concrete target). */
  explicitOverride?: TerminalTargetOverride;
  /** Feature flag. Default false: always returns `{ kind: "local" }`. */
  cloudWorkspaceV3Enabled?: boolean;
  /** Fallback cloud workspace id when `explicitOverride === "cloud"` on a non-cloud workspace. */
  defaultCloudWorkspaceId?: string | null;
  /** Fallback remote host id when `explicitOverride === "remote"` on a non-remote workspace. */
  defaultRemoteHostId?: string | null;
};

function cleanTargetId(value: string | null | undefined): string | null {
  if (typeof value !== "string") return null;
  const trimmed = value.trim();
  if (!trimmed || /[\s/\\]/.test(trimmed) || trimmed.includes("..")) return null;
  return trimmed;
}

/**
 * Resolve which execution target a terminal should attach to for the active workspace.
 *
 * Strictly inert when `cloudWorkspaceV3Enabled` is not `true` (returns `{ kind: "local" }`).
 * When enabled, terminals follow `workspaceTarget` unless an explicit override is supplied.
 */
export function resolveWorkspaceTerminalTarget(
  input: ResolveWorkspaceTerminalTargetInput,
): ResolvedTerminalTarget {
  if (input.cloudWorkspaceV3Enabled !== true) {
    return { kind: "local" };
  }

  const override = input.explicitOverride;
  if (override !== null && override !== undefined) {
    if (override === "local") {
      return { kind: "local" };
    }
    if (override === "cloud") {
      const wsId =
        input.workspaceTarget?.kind === "cloud"
          ? cleanTargetId(input.workspaceTarget.workspaceId)
          : cleanTargetId(input.defaultCloudWorkspaceId);
      return wsId ? { kind: "cloud", workspaceId: wsId } : { kind: "local" };
    }
    if (override === "remote") {
      const hostId =
        input.workspaceTarget?.kind === "remote"
          ? cleanTargetId(input.workspaceTarget.hostId)
          : cleanTargetId(input.defaultRemoteHostId);
      return hostId ? { kind: "remote", hostId } : { kind: "local" };
    }
    if (override.kind === "local") {
      return { kind: "local" };
    }
    if (override.kind === "cloud") {
      const wsId = cleanTargetId(override.workspaceId);
      return wsId ? { kind: "cloud", workspaceId: wsId } : { kind: "local" };
    }
    if (override.kind === "remote") {
      const hostId = cleanTargetId(override.hostId);
      return hostId ? { kind: "remote", hostId } : { kind: "local" };
    }
  }

  const ws = input.workspaceTarget;
  if (ws?.kind === "cloud") {
    const wsId = cleanTargetId(ws.workspaceId);
    return wsId ? { kind: "cloud", workspaceId: wsId } : { kind: "local" };
  }
  if (ws?.kind === "remote") {
    const hostId = cleanTargetId(ws.hostId);
    return hostId ? { kind: "remote", hostId } : { kind: "local" };
  }
  return { kind: "local" };
}

export type PrewarmTransport = {
  prewarmWorkspace(workspaceId: string): Promise<void>;
};

export type SpeculativePrewarmStatus =
  | "disabled"
  | "invalid"
  | "cooldown"
  | "debounced_replaced"
  | "in_flight_joined"
  | "warmed"
  | "error_swallowed";

export type SpeculativePrewarmResult = {
  workspaceId: string;
  status: SpeculativePrewarmStatus;
};

export type SpeculativePrewarmOptions = {
  /** Feature flag. Default false: all calls are immediate no-ops. */
  cloudWorkspaceV3Enabled?: boolean;
  /** Debounce delay before issuing a speculative pre-wake (default 120ms). */
  debounceMs?: number;
  /** Cooldown window per workspace after a successful pre-wake (default 30_000ms). */
  cooldownMs?: number;
  /** Backoff window per workspace after a swallowed transient error (default 5_000ms). */
  errorBackoffMs?: number;
  /** Clock function (injectable for deterministic tests). */
  now?: () => number;
  /** Timer scheduler (injectable for deterministic tests). */
  setTimer?: (fn: () => void, ms: number) => ReturnType<typeof setTimeout>;
  /** Timer canceller (injectable for deterministic tests). */
  clearTimer?: (handle: ReturnType<typeof setTimeout>) => void;
  /** Backend transport used to fire the idempotent pre-wake request. */
  transport: PrewarmTransport;
};

type PendingDebounce = {
  workspaceId: string;
  timer: ReturnType<typeof setTimeout>;
  waiters: Array<(res: SpeculativePrewarmResult) => void>;
};

/**
 * Create a runtime-neutral `PrewarmTransport` backed by any `CloudClient`-like HTTP caller.
 */
export function createWorkspacePrewarmTransport(client: {
  call(method: string, path: string, body?: unknown): Promise<unknown>;
}): PrewarmTransport {
  return {
    async prewarmWorkspace(workspaceId: string): Promise<void> {
      await client.call("POST", `/v1/workspaces/${encodeURIComponent(workspaceId)}/prewarm`, {});
    },
  };
}

/**
 * Debounced, singleflight, idempotent speculative pre-wake controller triggered on workspace focus.
 *
 * - Strictly no-op when `cloudWorkspaceV3Enabled` is false.
 * - Rapid focus changes cancel superseded debounced requests so only the settled workspace wakes.
 * - Identical concurrent requests join a single in-flight promise (singleflight).
 * - Per-workspace cooldown prevents repeated pre-wakes during rapid tab switching.
 * - Transient transport errors are swallowed silently so UI focus never rejects or stalls.
 */
export class SpeculativePrewarmClient {
  private enabled: boolean;
  private readonly debounceMs: number;
  private readonly cooldownMs: number;
  private readonly errorBackoffMs: number;
  private readonly now: () => number;
  private readonly setTimer: (fn: () => void, ms: number) => ReturnType<typeof setTimeout>;
  private readonly clearTimer: (handle: ReturnType<typeof setTimeout>) => void;
  private readonly transport: PrewarmTransport;

  private pending: PendingDebounce | null = null;
  private readonly inFlight = new Map<string, Promise<"warmed" | "error_swallowed">>();
  private readonly lastWarmedAt = new Map<string, number>();
  private readonly lastErrorAt = new Map<string, number>();

  constructor(opts: SpeculativePrewarmOptions) {
    this.enabled = opts.cloudWorkspaceV3Enabled === true;
    this.debounceMs = Math.max(0, opts.debounceMs ?? 120);
    this.cooldownMs = Math.max(0, opts.cooldownMs ?? 30_000);
    this.errorBackoffMs = Math.max(0, opts.errorBackoffMs ?? 5_000);
    this.now = opts.now ?? (() => Date.now());
    this.setTimer = opts.setTimer ?? ((fn, ms) => setTimeout(fn, ms));
    this.clearTimer = opts.clearTimer ?? ((h) => clearTimeout(h));
    this.transport = opts.transport;
  }

  /** Enable or disable speculative pre-waking at runtime. Disabling cancels pending timers. */
  setEnabled(enabled: boolean): void {
    this.enabled = enabled === true;
    if (!this.enabled) {
      this.cancelPending("disabled");
    }
  }

  isEnabled(): boolean {
    return this.enabled;
  }

  /** Cancel any pending debounced request cleanly (e.g. on unmount). */
  dispose(): void {
    this.cancelPending("disabled");
  }

  /**
   * Speculatively pre-wake `workspaceId` when its workspace tab gains focus.
   * Never throws or rejects.
   */
  prewarmOnFocus(workspaceId: string): Promise<SpeculativePrewarmResult> {
    if (!this.enabled) {
      return Promise.resolve({ workspaceId, status: "disabled" });
    }
    const id = cleanTargetId(workspaceId);
    if (!id) {
      return Promise.resolve({ workspaceId, status: "invalid" });
    }

    if (this.isInCooldown(id)) {
      return Promise.resolve({ workspaceId: id, status: "cooldown" });
    }

    const active = this.inFlight.get(id);
    if (active) {
      return active.then(() => ({ workspaceId: id, status: "in_flight_joined" as const }));
    }

    if (this.debounceMs === 0) {
      this.cancelPending("debounced_replaced");
      return this.executeSingleflight(id);
    }

    return new Promise<SpeculativePrewarmResult>((resolve) => {
      if (this.pending && this.pending.workspaceId === id) {
        this.clearTimer(this.pending.timer);
        this.pending.waiters.push(resolve);
        this.pending.timer = this.setTimer(() => this.flushPending(id), this.debounceMs);
        return;
      }

      if (this.pending) {
        this.cancelPending("debounced_replaced");
      }

      const timer = this.setTimer(() => this.flushPending(id), this.debounceMs);
      this.pending = { workspaceId: id, timer, waiters: [resolve] };
    });
  }

  private isInCooldown(id: string): boolean {
    const t = this.now();
    const warmedAt = this.lastWarmedAt.get(id);
    if (warmedAt !== undefined && t - warmedAt < this.cooldownMs) {
      return true;
    }
    const errAt = this.lastErrorAt.get(id);
    if (errAt !== undefined && t - errAt < this.errorBackoffMs) {
      return true;
    }
    return false;
  }

  private cancelPending(status: "disabled" | "debounced_replaced"): void {
    const cur = this.pending;
    if (!cur) return;
    this.pending = null;
    this.clearTimer(cur.timer);
    for (const w of cur.waiters) {
      w({ workspaceId: cur.workspaceId, status });
    }
  }

  private flushPending(expectedId: string): void {
    const cur = this.pending;
    if (!cur || cur.workspaceId !== expectedId) return;
    this.pending = null;
    const waiters = cur.waiters;

    if (!this.enabled) {
      for (const w of waiters) w({ workspaceId: expectedId, status: "disabled" });
      return;
    }
    if (this.isInCooldown(expectedId)) {
      for (const w of waiters) w({ workspaceId: expectedId, status: "cooldown" });
      return;
    }

    const active = this.inFlight.get(expectedId);
    if (active) {
      void active.then(() => {
        for (const w of waiters) w({ workspaceId: expectedId, status: "in_flight_joined" });
      });
      return;
    }

    void this.executeSingleflight(expectedId).then((res) => {
      const [first, ...rest] = waiters;
      if (first) first(res);
      const joinedStatus: SpeculativePrewarmStatus =
        res.status === "warmed" ? "in_flight_joined" : res.status;
      for (const w of rest) w({ workspaceId: expectedId, status: joinedStatus });
    });
  }

  private executeSingleflight(id: string): Promise<SpeculativePrewarmResult> {
    const existing = this.inFlight.get(id);
    if (existing) {
      return existing.then(() => ({ workspaceId: id, status: "in_flight_joined" as const }));
    }

    const run: Promise<"warmed" | "error_swallowed"> = (async () => {
      try {
        await this.transport.prewarmWorkspace(id);
        this.lastWarmedAt.set(id, this.now());
        this.lastErrorAt.delete(id);
        return "warmed" as const;
      } catch {
        this.lastErrorAt.set(id, this.now());
        return "error_swallowed" as const;
      } finally {
        this.inFlight.delete(id);
      }
    })();

    this.inFlight.set(id, run);
    return run.then((status) => ({ workspaceId: id, status }));
  }
}
