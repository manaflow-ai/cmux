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
  // The person's model login is missing, expired or refused and nobody sent it again (the model route's
  // `cloud_model_login_needed`): the same way on as a start nothing serves, Set up Cloud for that agent.
  cloud_model_login_needed: "cloud_setup_required",
};

/** The model route names an API family; the Set up Cloud card names the agent that signs in to it. */
const SETUP_FAMILY: Readonly<Record<string, string>> = { anthropic: "claude", openai: "codex" };

/**
 * The details Set up Cloud reads (`{family}`, the agent: cmux webviews cloudSetup.ts). The model route says its API
 * family, or none: the card gets the agent of that family, else the chat's own agent.
 */
function setupDetails(details: Refusal["details"], agent?: string): Refusal["details"] {
  const said = typeof details?.family === "string" ? details.family : undefined;
  const family = said ? (Object.hasOwn(SETUP_FAMILY, said) ? SETUP_FAMILY[said]! : said) : agent;
  return family ? { ...details, family } : details;
}

/** The card's code for a backend's code; a code the card knows already, or one with no state of its own, is kept. */
export function gateCode(code: string): string {
  return Object.hasOwn(CODES, code) ? CODES[code]! : code;
}

/**
 * A turn that ended because Cloud does not hold the chat's model login. Said only of a chat a login was sent for (the
 * model route's `model_route_own`). The chat and its machine go on.
 */
export function signInLost(refusal: Refusal): boolean {
  return refusal.code === "cloud_model_login_needed" && refusal.details?.reason === "missing";
}

/**
 * That refusal where this computer has the login to send again (`details.held`): the next prompt brings it, so the page
 * offers Continue. Without one here it stays `gateRefusal`'s, Set up Cloud.
 */
export function heldRefusal(refusal: Refusal, agent?: string): Refusal {
  const said = gateRefusal(refusal, agent);
  const login = said.details?.family === "codex" ? "OpenAI key" : "Claude sign-in";
  return {
    ...said,
    message: `Cloud lost your ${login} while this was running, so the work stopped. Your message is still here.`,
    details: { ...said.details, held: true },
  };
}

/**
 * `refusal` in the card's code, its words as the backend said them. `agent`: the chat's agent, for a refusal whose
 * card names one and whose details name none.
 */
export function gateRefusal(refusal: Refusal, agent?: string): Refusal {
  const code = gateCode(refusal.code);
  if (code === "cloud_setup_required") {
    const details = setupDetails(refusal.details, agent);
    return { ...refusal, code, ...(details ? { details } : {}) };
  }
  return code === refusal.code ? refusal : { ...refusal, code };
}
