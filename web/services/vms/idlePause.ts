import { CMUX_TUI_PORT, cmuxTuiAsDaemonUser, cmuxTuiLayoutSelector } from "./drivers/cmuxTuiDaemon";

/**
 * Idle auto-pause for Cloud machines (pilot blocker 1a). Freestyle's own idle
 * timer is off on every machine (FREESTYLE_PERSISTENT_IDLE_TIMEOUT_SECONDS), so
 * the server decides: the `vm-idle-pause` cron (every 5 minutes) runs
 * {@link vmIdleProbeCommand} on each running machine through the provider's
 * exec (read-only; nothing is installed or started), asks the Cloud platform
 * for the decision (idlePolicyClient.ts), and pauses an idle machine through
 * the same pause path the Pause Machine action uses (workflows.ts pauseVm),
 * with pause reason `idle`. The probe script, the activity rules and their
 * thresholds live in the platform. Anything unknown (a failed exec, a platform
 * that does not answer, a row without a private address) never pauses.
 *
 * This file keeps the per-machine setting, the row's stored state and its
 * fences.
 */

/**
 * Minutes of idleness before a machine without its own setting pauses. The
 * single switch for the default: 0 turns auto-pause off for every machine that
 * has not chosen a value. Leo, 2026-10-21: on, 30 minutes.
 */
export const VM_IDLE_PAUSE_DEFAULT_MINUTES = 30;

/** The per-machine choices, in minutes; 0 is Off. */
export const VM_IDLE_PAUSE_CHOICES = [0, 15, 30, 60, 120] as const;
export type VmIdlePauseMinutes = (typeof VM_IDLE_PAUSE_CHOICES)[number];

/** providerMetadata keys; control-plane state, never written by a driver. */
export const VM_IDLE_PAUSE_MINUTES_KEY = "cmuxIdlePauseMinutes";
export const VM_IDLE_OBSERVATION_KEY = "cmuxIdleObservation";
export const VM_PAUSE_REASON_KEY = "cmuxPauseReason";
/** When a person last used the machine through the API (exec, files, attach), epoch ms. */
export const VM_LAST_API_ACTIVITY_KEY = "cmuxLastApiActivityAt";
/** When the idle cron last checked the machine, epoch ms; the cron checks the least recent first. */
export const VM_IDLE_PROBED_AT_KEY = "cmuxIdleProbedAt";
/** Last cron verdict, independent of lifecycle/activity fences. */
export const VM_IDLE_LAST_DECISION_KEY = "cmuxIdleLastDecision";
export type VmIdleOutcome = "paused" | "idle" | "active" | "unknown" | "off" | "aborted" | "error" | "claim_refused";
export type VmIdleLastDecision = {
  readonly at: number;
  readonly outcome: VmIdleOutcome;
  readonly reason: string;
  readonly run: { readonly checked: number; readonly elapsedMs: number };
};
export type VmIdlePauseDiagnostics = {
  readonly minutes: VmIdlePauseMinutes;
  readonly lastCheckedAt: number | null;
  readonly idleSince: number | null;
  readonly lastApiActivityAt: number | null;
  readonly privateAddressKnown: boolean;
  readonly lastDecision: VmIdleLastDecision | null;
};

/**
 * The idle fence: a counter every write that can change the idle verdict
 * moves (an observation, API activity, the setting, any status write, a
 * resume, the cron's pause claim). The cron's observation write, its pause
 * claim and its pause record each require the value it read, so a probe that
 * overlapped any of those writes loses instead of restoring a stale stretch or
 * pausing a machine someone just used.
 */
export const VM_IDLE_EPOCH_KEY = "cmuxIdleEpoch";
/**
 * The fence the idle cron claimed for a provider pause it has not settled yet.
 * Set by the claim; removed by any status write and by the cron's observation
 * write. Still there on a later run means the pause's answer was lost: that
 * run reads the provider back and records or undoes it.
 */
export const VM_IDLE_PAUSE_CLAIM_KEY = "cmuxIdlePauseClaim";
/**
 * The fence a pause that said why (a person's Pause Machine, or the cron's own
 * idle pause) set when it recorded. The status reconciler's paused write says
 * nothing and stamps nothing, so a row it paused is nobody's decision.
 */
export const VM_PAUSE_INTENT_EPOCH_KEY = "cmuxPauseIntentEpoch";

/**
 * A deliberate pause under way: a person's Pause Machine or the allowance
 * enforcer writes `{ cause, epoch }` with a fence bump before any provider
 * effect (a zero runtime cap, the provider pause), so an idle recovery that
 * read the row earlier loses its fence, and one that already holds a fence
 * sees the pause as newer than it. Kept until the pause's own paused write.
 */
export const VM_PENDING_PAUSE_KEY = "cmuxPendingPause";

/** API activity is written at most this often per machine. */
export const VM_API_ACTIVITY_MIN_INTERVAL_MS = 60_000;

/** Why the control plane paused a machine: the idle timer, or a person or client asking. */
export type VmPauseReason = "idle" | "user";
/**
 * What a paused write may store as its cause: a reason, or the allowance
 * enforcer (goPause.ts), whose pause is deliberate but shows no reason.
 */
export type VmPauseCause = VmPauseReason | "allowance";

/** The cron's period (vercel.json `/api/cron/vm-idle-pause`). */
export const VM_IDLE_PROBE_INTERVAL_MS = 5 * 60_000;
export function isVmIdlePauseMinutes(value: unknown): value is VmIdlePauseMinutes {
  return typeof value === "number" && (VM_IDLE_PAUSE_CHOICES as readonly number[]).includes(value);
}

type MetadataRow = { readonly providerMetadata?: Record<string, unknown> | null };

/** The row's idle fence (VM_IDLE_EPOCH_KEY); 0 when never written. */
export function vmIdleEpochFromRow(row: MetadataRow): number {
  const stored = row.providerMetadata?.[VM_IDLE_EPOCH_KEY];
  return typeof stored === "number" && Number.isSafeInteger(stored) && stored >= 0 ? stored : 0;
}

/** The fence of an idle pause the cron claimed but has not settled (VM_IDLE_PAUSE_CLAIM_KEY), or null. */
export function vmIdlePauseClaimFromRow(row: MetadataRow): number | null {
  const stored = row.providerMetadata?.[VM_IDLE_PAUSE_CLAIM_KEY];
  return typeof stored === "number" && Number.isSafeInteger(stored) && stored >= 0 ? stored : null;
}

/** The fence a paused row's stated pause set (VM_PAUSE_INTENT_EPOCH_KEY), or null for nobody's decision. */
export function vmPauseIntentEpochFromRow(row: MetadataRow): number | null {
  const stored = row.providerMetadata?.[VM_PAUSE_INTENT_EPOCH_KEY];
  return typeof stored === "number" && Number.isSafeInteger(stored) && stored >= 0 ? stored : null;
}

/** The machine's own choice, else the default. A stored value outside the choices is ignored. */
export function vmIdlePauseMinutesFromRow(row: MetadataRow): VmIdlePauseMinutes {
  const stored = row.providerMetadata?.[VM_IDLE_PAUSE_MINUTES_KEY];
  return isVmIdlePauseMinutes(stored) ? stored : VM_IDLE_PAUSE_DEFAULT_MINUTES;
}

/** The fence a deliberate pause under way set (VM_PENDING_PAUSE_KEY), or null. */
export function vmPendingPauseEpochFromRow(row: MetadataRow): number | null {
  const epoch = pendingPauseField(row, "epoch");
  return epoch !== null && epoch >= 0 ? epoch : null;
}

function pendingPauseField(row: MetadataRow, field: "epoch" | "requestedAt"): number | null {
  const stored = row.providerMetadata?.[VM_PENDING_PAUSE_KEY];
  if (!stored || typeof stored !== "object") return null;
  const value = (stored as Record<string, unknown>)[field];
  return typeof value === "number" && Number.isSafeInteger(value) ? value : null;
}

/**
 * How long a pending pause (VM_PENDING_PAUSE_KEY) holds the idle cron back.
 * A pause clears its own intent when it fails, so only a process that died
 * mid-pause leaves one behind. The pause callers run inside the pause route
 * (maxDuration 300 s) and the runtime-limits cron (60 s), and every route in
 * web/app is capped at 960 s; the provider pause itself times out at 30 s.
 * Twenty minutes is past all of them.
 */
export const VM_PAUSE_INTENT_TTL_MS = 20 * 60_000;

/**
 * The one check every idle claim, recovery and compensation consults: a
 * person's or the allowance enforcer's pause is under way (its intent is
 * written; its zero cap and provider pause may still be in flight), whatever
 * its fence relative to the cron's. While it holds, the cron takes no claim,
 * clears no cap and resumes nothing; leaving a zero cap is the safe side.
 * An intent older than VM_PAUSE_INTENT_TTL_MS is abandoned. The repository's
 * claims check the same thing in SQL (noOutstandingPauseIntent).
 */
export function hasOutstandingPauseIntent(row: MetadataRow, now: number): boolean {
  const requestedAt = pendingPauseField(row, "requestedAt");
  return requestedAt !== null && now - requestedAt < VM_PAUSE_INTENT_TTL_MS;
}

/** The stored cause of a paused machine's pause, including the allowance enforcer's; null otherwise. */
export function vmPauseCauseFromRow(row: MetadataRow & { readonly status: string }): VmPauseCause | null {
  if (row.status !== "paused") return null;
  const stored = row.providerMetadata?.[VM_PAUSE_REASON_KEY];
  return stored === "idle" || stored === "user" || stored === "allowance" ? stored : null;
}

/** Why a paused machine is paused, when the control plane paused it; null otherwise. */
export function vmPauseReasonFromRow(row: MetadataRow & { readonly status: string }): VmPauseReason | null {
  if (row.status !== "paused") return null;
  const stored = row.providerMetadata?.[VM_PAUSE_REASON_KEY];
  return stored === "idle" || stored === "user" ? stored : null;
}

/**
 * The first probe of the current idle stretch, and the last probe that saw it
 * with its busy CPU time (absent when that probe could not read it).
 */
export type VmIdleObservation = {
  readonly providerVmId: string;
  readonly idleSince: number;
  readonly observedAt: number;
  readonly cpuBusyMs?: number;
};

export function vmIdleObservationFromRow(row: MetadataRow & { readonly providerVmId?: string | null }): VmIdleObservation | null {
  const stored = row.providerMetadata?.[VM_IDLE_OBSERVATION_KEY];
  if (!stored || typeof stored !== "object" || Array.isArray(stored)) return null;
  const { providerVmId, idleSince, observedAt, cpuBusyMs } = stored as Record<string, unknown>;
  if (typeof providerVmId !== "string" || providerVmId !== row.providerVmId) return null;
  if (!isTime(idleSince) || !isTime(observedAt) || idleSince > observedAt) return null;
  return { providerVmId, idleSince, observedAt, ...(isCpuMs(cpuBusyMs) ? { cpuBusyMs } : {}) };
}

/** The last exec, files or attach call through the API, epoch ms; null when none is stored. */
export function vmLastApiActivityFromRow(row: MetadataRow): number | null {
  const stored = row.providerMetadata?.[VM_LAST_API_ACTIVITY_KEY];
  return isTime(stored) ? stored : null;
}

/**
 * The machine's private addresses (providerMetadata networkIpv4/networkIpv6).
 * Without one the probe cannot tell the app's link into the machine from
 * nothing, so the machine is unknown and never pauses.
 */
export function vmIdlePrivateAddressesFromRow(row: MetadataRow): string[] {
  const metadata = row.providerMetadata ?? {};
  return [metadata["networkIpv4"], metadata["networkIpv6"]].filter((a): a is string => typeof a === "string" && a !== "");
}

/** Only the diagnostic fields leave the row; never expose arbitrary provider metadata. */
export function vmIdlePauseDiagnosticsFromRow(row: MetadataRow & { readonly providerVmId: string | null }): VmIdlePauseDiagnostics {
  const checked = row.providerMetadata?.[VM_IDLE_PROBED_AT_KEY];
  return {
    minutes: vmIdlePauseMinutesFromRow(row),
    lastCheckedAt: isTime(checked) ? checked : null,
    idleSince: vmIdleObservationFromRow(row)?.idleSince ?? null,
    lastApiActivityAt: vmLastApiActivityFromRow(row),
    privateAddressKnown: vmIdlePrivateAddressesFromRow(row).length > 0,
    lastDecision: lastDecisionFromMetadata(row.providerMetadata?.[VM_IDLE_LAST_DECISION_KEY]),
  };
}

function lastDecisionFromMetadata(raw: unknown): VmIdleLastDecision | null {
  if (!raw || typeof raw !== "object") return null;
  const { at, outcome, reason, run } = raw as Record<string, unknown>;
  if (!isTime(at) || typeof outcome !== "string" || typeof reason !== "string" || !run || typeof run !== "object") return null;
  if (!["paused", "idle", "active", "unknown", "off", "aborted", "error", "claim_refused"].includes(outcome)) return null;
  const { checked, elapsedMs } = run as Record<string, unknown>;
  if (count(checked) === null || count(elapsedMs) === null) return null;
  return { at, outcome: outcome as VmIdleOutcome, reason, run: { checked: checked as number, elapsedMs: elapsedMs as number } };
}

export type VmIdleDecision = {
  readonly pause: boolean;
  /** `off`, `unknown:<what>`, `active:<what>[,<what>]`, `idle` or `idle_timeout`; for logs and tests. */
  readonly reason: string;
  /** What to store for the next run; null clears it. */
  readonly observation: VmIdleObservation | null;
};

/**
 * The whole probe as one root shell command: pick the daemon user's layout,
 * read acpmux's session list as that user (only when its daemon already runs,
 * so the probe never starts one), then run `script`, the guest probe the
 * platform serves (idlePolicyClient.ts). `privateAddresses` are the machine's
 * VPC addresses (providerMetadata); only literal IP addresses pass. A script
 * that would end the heredoc early is refused (null).
 */
export function vmIdleProbeCommand(script: string, privateAddresses: readonly string[]): string | null {
  if (script.split("\n").some((line) => line.trim() === "CMUX_IDLE_PY")) return null;
  const addresses = privateAddresses.filter((a) => /^[0-9a-fA-F.:]+$/.test(a)).join(",");
  const acp = (args: string) => cmuxTuiAsDaemonUser(`"$CMUX_TUI_BIN" acp --json ${args}`);
  return [
    cmuxTuiLayoutSelector(),
    `t=$(mktemp) || exit 1`,
    // LC_ALL=C keeps an unknown-subcommand refusal in English for acp_missing().
    `s=$(${cmuxTuiAsDaemonUser(`LC_ALL=C "$CMUX_TUI_BIN" acp --json daemon status`)} </dev/null 2>"$t.err")`,
    `case "$s" in *'"pid":'[0-9]*|*'"pid": '[0-9]*) ${acp("ls")} </dev/null >"$t" 2>/dev/null || printf ERR >"$t" ;; *'"running":false'*|*'"running": false'*) printf NONE >"$t" ;; *) printf ERR >"$t" ;; esac`,
    `CMUX_IDLE_ACPMUX="$t" CMUX_IDLE_ACPMUX_ERR="$t.err" CMUX_IDLE_DAEMON_UID="$(id -u "$CMUX_TUI_USER")" CMUX_IDLE_DAEMON_PORT=${CMUX_TUI_PORT} CMUX_IDLE_PRIVATE_ADDRESSES='${addresses}' python3 -I - <<'CMUX_IDLE_PY'\n${script}\nCMUX_IDLE_PY`,
    `rc=$?; rm -f "$t" "$t.err"; exit $rc`,
  ].join("\n");
}

function count(value: unknown): number | null {
  return typeof value === "number" && Number.isInteger(value) && value >= 0 ? value : null;
}

function isCpuMs(value: unknown): value is number {
  return typeof value === "number" && Number.isFinite(value) && value >= 0;
}

function isTime(value: unknown): value is number {
  return typeof value === "number" && Number.isFinite(value) && value > 0;
}
