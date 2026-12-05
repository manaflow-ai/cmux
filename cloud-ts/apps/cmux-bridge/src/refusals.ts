import type { Refusal } from "@cloud-ts/protocol/ext/plan";

// A backend's refusal, in the code the cmux app's Cloud start card already has a state for.
//
// Two backends answer the bridge. The local control plane (cloud-ts/server, features/plans.ts)
// answers in the card's own codes. The hosted backend verifies the bearer itself and answers
// `{error, code}` in its own: `auth.required`, `auth.sso_required`, `team.not_member`,
// `build_space.invalid`, `build_space.forbidden`, `owner.unreachable` (401, 403, 503), and its
// plan codes on a thread's `error` event. The page reads one vocabulary (webviews acpmux
// cloudStartProgress.ts), so the bridge maps here and nowhere else.

const CODES: Readonly<Record<string, string>> = {
  // No account, or one that must sign in again: the card offers Sign in.
  "auth.required": "not_signed_in",
  "auth.sso_required": "not_signed_in",
  // The plan: the pricing card, the size line, the limits.
  "cloud.plan.required": "cloud_plan_required",
  "cloud.size.locked": "cloud_size_locked",
  "cloud.limit.active": "cloud_machine_limit",
  "cloud.limit.saved": "cloud_saved_limit",
  "cloud.hours.exhausted": "cloud_hours_exhausted",
  // The account's owner could not be reached: nothing is known of the plan, and a retry may pass.
  "owner.unreachable": "cloud_plan_unavailable",
  // A team switch under way in the app: the token named a team the person is not in (yet). The card retries.
  "team.not_member": "cloud_team_switching",
};

/** The card's code for a backend's code; a code the card knows already, or one with no state of its own, is kept. */
export function gateCode(code: string): string {
  return Object.hasOwn(CODES, code) ? CODES[code]! : code;
}

/** `refusal` in the card's code, its words and details as the backend said them. */
export function gateRefusal(refusal: Refusal): Refusal {
  const code = gateCode(refusal.code);
  return code === refusal.code ? refusal : { ...refusal, code };
}
