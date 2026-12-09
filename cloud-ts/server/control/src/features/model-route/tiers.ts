import {
  INFERENCE_CONSENT_CODE,
  INFERENCE_LIMIT_CODE,
  INFERENCE_MACOS_REQUIRED_CODE,
  INFERENCE_MACOS_REQUIRED_MESSAGE,
  INFERENCE_SPEND_CAP_CODE,
  INFERENCE_UNAVAILABLE_CODE,
  INFERENCE_UNAVAILABLE_MESSAGE,
  type InferenceRefusalDetails,
} from "@cloud-ts/protocol/ext/model-route";

// The cmux model router's refusals of an included call (cmux-platform src/server/inference: PlanInclusion.ts and
// RetainedTier.ts), in the codes a client's card has a state for. The router's words are kept: they name the plan,
// the provider and the reset.
//
//   cloud_inference_consent_needed  the model is served only by a provider that may retain and use prompts and
//                                   outputs, and the person has not agreed (`reason: "consent"`) or their team's
//                                   admin has not turned it on (`reason: "team"`); carries `zdr_trial_*` when the
//                                   free 5-prompt ZDR trial was exhausted
//   cloud_inference_limit           a quota is used: `tier: "retained"` (a rolling window, `window_hours`, or the
//                                   month) or `tier: "zdr"` (the plan's allowance); `resets_at` where the router said
//   cloud_spend_cap                 billed overage reached the person's own cap, their budget or the team's cap
//   cloud_inference_unavailable     no provider could take the call now (down, full, or cmux's own balance with it
//                                   ran out): not a limit of the person's, `retryable: true`, one fixed message
//   cloud_inference_macos_required  the free tier / ZDR trial requires the cmux macOS app

export type TierRefusal = { code: string; message: string; details: InferenceRefusalDetails };

const num = (o: Record<string, unknown>, k: string) => (typeof o[k] === "number" && Number.isFinite(o[k]) ? { [k]: o[k] as number } : {});
const bool = (o: Record<string, unknown>, k: string) => (typeof o[k] === "boolean" ? { [k]: o[k] as boolean } : {});

/** The card's refusal for the router's answer `text` to an included call, or null when it is not one of these. */
export function tierRefusal(status: number, text: string): TierRefusal | null {
  if (status !== 402 && status !== 403 && status !== 429 && status !== 503) return null;
  let error: { code?: unknown; message?: unknown; details?: unknown };
  try {
    error = ((JSON.parse(text) as { error?: unknown }).error ?? {}) as typeof error;
  } catch {
    return null;
  }
  const code = typeof error.code === "string" ? error.code : "";
  const message = typeof error.message === "string" && error.message ? error.message : "The included model usage refused this call.";
  const d = (error.details && typeof error.details === "object" ? error.details : {}) as Record<string, unknown>;
  const at = { ...num(d, "resets_at"), ...num(d, "limit_usd") };
  const trial = {
    ...num(d, "zdr_trial_used"),
    ...num(d, "zdr_trial_limit"),
    ...bool(d, "zdr_trial_exhausted"),
  };
  if (status === 503) return code === "inference.included.unavailable" ? { code: INFERENCE_UNAVAILABLE_CODE, message: INFERENCE_UNAVAILABLE_MESSAGE, details: { retryable: true } } : null;
  switch (code) {
    case "inference.retention.consent_needed":
      return { code: INFERENCE_CONSENT_CODE, message, details: { reason: "consent", ...trial } };
    case "inference.retention.team_off":
      return { code: INFERENCE_CONSENT_CODE, message, details: { reason: "team", ...trial } };
    case "inference.macos_required":
      return status === 403
        ? { code: INFERENCE_MACOS_REQUIRED_CODE, message: INFERENCE_MACOS_REQUIRED_MESSAGE, details: { reason: "macos_required" } }
        : null;
    case "inference.retained.window":
      return { code: INFERENCE_LIMIT_CODE, message, details: { tier: "retained", ...num(d, "window_hours"), ...at } };
    case "inference.retained.reached":
      return { code: INFERENCE_LIMIT_CODE, message, details: { tier: "retained", ...at } };
    case "inference.included.window":
      return { code: INFERENCE_LIMIT_CODE, message, details: { tier: "zdr", scope: "person", ...num(d, "window_hours"), ...at } };
    case "inference.included.person_reached":
      return { code: INFERENCE_LIMIT_CODE, message, details: { tier: "zdr", scope: "person", ...at } };
    case "inference.included.reached":
    case "inference.included.daily_spend":
    case "inference.included.daily_limit":
      return { code: INFERENCE_LIMIT_CODE, message, details: { tier: "zdr", ...at, ...num(d, "included_usd") } };
    case "inference.overage.cap_reached":
    case "inference.spend_cap.reached":
    case "inference.member_budget.reached":
      return { code: INFERENCE_SPEND_CAP_CODE, message, details: { ...num(d, "cap_usd"), ...num(d, "spent_usd"), ...num(d, "resets_at") } };
    default:
      return null;
  }
}
