import { getVercelOidcToken } from "@vercel/functions/oidc";
import { platformBaseUrl } from "../../app/extensions/_lib/link";
import { VM_IDLE_OBSERVATION_KEY, vmIdleObservationFromRow, type VmIdleDecision, type VmIdleObservation } from "./idlePause";

/**
 * The idle-pause policy: the guest probe script, the activity rules and their
 * thresholds. They live in the Cloud platform (POST
 * /internal/v1/classic/idle-policy); the cron (idlePauseJob.ts) keeps the
 * claim, the fences and the pause. This deployment proves itself with its
 * Vercel OIDC token, the same one db/client.ts trades for AWS credentials, so
 * no secret is stored. A platform that does not answer, or answers with
 * anything malformed, is unknown, and unknown never pauses.
 */
export interface VmIdlePolicy {
  /** The guest probe script and the guest's timeout for it; null when the platform did not answer. */
  readonly probeScript: () => Promise<VmIdleProbeScript | null>;
  /** The decision for one probe; `unknown:policy` when the platform did not answer. */
  readonly decide: (input: VmIdleDecideInput) => Promise<VmIdleDecision>;
}

export type VmIdleProbeScript = { readonly script: string; readonly timeoutMs: number };

export type VmIdleDecideInput = {
  readonly providerVmId: string;
  readonly minutes: number;
  /** The probe's stdout, or null when the exec failed or timed out. */
  readonly probeStdout: string | null;
  readonly previous: VmIdleObservation | null;
  readonly lastApiActivityAt: number | null;
  readonly privateAddressKnown: boolean;
  readonly now: number;
};

export const VM_IDLE_POLICY_PATH = "/internal/v1/classic/idle-policy";
/** Bounds one policy call; the cron route has 300 s for up to 500 machines at 8 at a time. */
const POLICY_TIMEOUT_MS = 10_000;
/** The probe's stdout is a JSON line; anything longer than this is not one. */
const MAX_STDOUT_CHARS = 16 * 1024;

const UNKNOWN: VmIdleDecision = { pause: false, reason: "unknown:policy", observation: null };

type Fetch = (input: string, init: RequestInit) => Promise<Response>;

/** The live policy. `token` and `fetchImpl` are for tests. */
export function platformVmIdlePolicy(options: {
  readonly baseUrl?: string;
  readonly token?: () => Promise<string>;
  readonly fetchImpl?: Fetch;
} = {}): VmIdlePolicy {
  const url = `${options.baseUrl ?? platformBaseUrl()}${VM_IDLE_POLICY_PATH}`;
  const token = options.token ?? (() => getVercelOidcToken());
  const fetchImpl: Fetch = options.fetchImpl ?? ((input, init) => fetch(input, init));
  const call = async (body: Record<string, unknown>): Promise<Record<string, unknown> | null> => {
    try {
      const response = await fetchImpl(url, {
        method: "POST",
        headers: { authorization: `Bearer ${await token()}`, "content-type": "application/json" },
        body: JSON.stringify(body),
        signal: AbortSignal.timeout(POLICY_TIMEOUT_MS),
        cache: "no-store",
      });
      if (!response.ok) {
        console.warn("[VM] idle policy refused", JSON.stringify({ op: body.op, status: response.status }));
        return null;
      }
      const parsed: unknown = await response.json();
      return parsed && typeof parsed === "object" && !Array.isArray(parsed) ? (parsed as Record<string, unknown>) : null;
    } catch (error) {
      console.warn("[VM] idle policy unavailable", JSON.stringify({ op: body.op, error: String(error) }));
      return null;
    }
  };
  return {
    probeScript: async () => {
      const answer = await call({ op: "probe_script" });
      const script = answer?.script;
      const timeoutMs = answer?.timeout_ms;
      if (typeof script !== "string" || script === "") return null;
      if (typeof timeoutMs !== "number" || !Number.isFinite(timeoutMs) || timeoutMs <= 0 || timeoutMs > 60_000) return null;
      return { script, timeoutMs };
    },
    decide: async (input) => {
      if (input.probeStdout !== null && input.probeStdout.length > MAX_STDOUT_CHARS) return { ...UNKNOWN, reason: "unknown:probe" };
      const answer = await call({
        op: "decide",
        provider_vm_id: input.providerVmId,
        minutes: input.minutes,
        probe_stdout: input.probeStdout,
        previous: input.previous,
        last_api_activity_at: input.lastApiActivityAt,
        private_address_known: input.privateAddressKnown,
        now: input.now,
      });
      return decisionFrom(answer, input.providerVmId);
    },
  };
}

/** The platform's answer, or unknown for anything malformed. An observation for another machine is dropped. */
export function decisionFrom(answer: Record<string, unknown> | null, providerVmId: string): VmIdleDecision {
  if (!answer || typeof answer.pause !== "boolean" || typeof answer.reason !== "string" || answer.reason === "") return UNKNOWN;
  const observation = answer.observation === null || answer.observation === undefined
    ? null
    : vmIdleObservationFromRow({ providerVmId, providerMetadata: { [VM_IDLE_OBSERVATION_KEY]: answer.observation } });
  if (answer.observation != null && observation === null) return UNKNOWN;
  return { pause: answer.pause, reason: answer.reason, observation };
}
