import { checkRateLimit } from "@vercel/firewall";
import { jsonResponse } from "./platform/routeHelpers";
import { reportMissingRateLimitRule } from "./rateLimitObservability";

/**
 * How long a throttled native client is told to wait. Long enough that an
 * unbounded retry loop stops costing us, short enough that a Mac whose routes
 * really did change republishes them promptly.
 */
const NATIVE_INGRESS_RETRY_AFTER_SECONDS = 60;

export type NativeIngressRateLimitCheck = (
  id: string,
  options: { request: Request; rateLimitKey?: string },
) => Promise<{ rateLimited: boolean; error?: string | null }>;

/**
 * Apply a per-IP firewall gate before native authentication reaches Stack Auth.
 * Native clients can retry or reconnect during lifecycle transitions, so this
 * boundary deliberately fails closed on an unavailable firewall and fails open
 * only when an operator has removed the configured rule.
 */
export async function enforceNativeIngressRateLimit(input: {
  readonly request: Request;
  readonly route: string;
  readonly ruleId: string | undefined;
  /** Bucket by something other than the caller's IP, e.g. the client behind a trusted proxy. */
  readonly rateLimitKey?: string;
  readonly check?: NativeIngressRateLimitCheck;
  readonly isVercel?: boolean;
}): Promise<Response | null> {
  if (!(input.isVercel ?? process.env.VERCEL === "1")) return null;
  const ruleId = input.ruleId?.trim();
  if (!ruleId) {
    void reportMissingRateLimitRule({ route: input.route, reason: "unset" });
    return null;
  }

  let result: { rateLimited: boolean; error?: string | null };
  try {
    result = await (input.check ?? checkRateLimit)(ruleId, {
      request: input.request,
      ...(input.rateLimitKey ? { rateLimitKey: input.rateLimitKey } : {}),
    });
  } catch {
    console.error("native ingress rate-limit unavailable", {
      route: input.route,
      failure: "check_failed",
    });
    return jsonResponse({ error: "rate_limit_unavailable" }, 503);
  }

  if (result.rateLimited || result.error === "blocked") {
    // A 429 with no Retry-After tells a client nothing, and the shipped iroh
    // broker client only backs off when we name a delay: it parses this header
    // into an account-scoped cooldown that survives relaunch. Sending it is
    // the one throttle signal that reaches builds we cannot update.
    return jsonResponse(
      { error: "rate_limited" },
      429,
      { "retry-after": String(NATIVE_INGRESS_RETRY_AFTER_SECONDS) },
    );
  }
  if (result.error === "not-found") {
    void reportMissingRateLimitRule({ route: input.route, reason: "not-found" });
    return null;
  }
  if (result.error) {
    console.error("native ingress rate-limit returned an error", {
      route: input.route,
      failure: "check_error",
    });
    return jsonResponse({ error: "rate_limit_unavailable" }, 503);
  }
  return null;
}
