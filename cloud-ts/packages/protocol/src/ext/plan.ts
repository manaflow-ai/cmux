import type { MachineSize } from "../index.ts";

// Plans: what a team's cmux plan lets it run on Cloud, and the refusals a start gets when it asks
// for more. HTTP bodies only; `ns` is reserved for later use.

export const PLAN_NS = "plan";

/**
 * Why Cloud refused a start. The codes are the ones the cmux app's Cloud start card already knows
 * (webviews acpmux cloudStartProgress.ts), so a refusal draws the card the current Cloud draws:
 * - `not_signed_in`: no cmux account (the card offers Sign in).
 * - `cloud_plan_required`: the acting team has no plan with Cloud machines (the pricing card).
 * - `cloud_size_locked`: the plan has machines, not one this large (the size and the plan with it).
 * - `cloud_machine_limit`: the plan's machines at once are all running (pause or delete one).
 * - `cloud_saved_limit`: the plan's kept machines are all used (delete one).
 * - `cloud_hours_exhausted`: the plan's machine hours for this period are used.
 * - `cloud_plan_unavailable`: the plan could not be read and no earlier answer stands (retry).
 */
export type PlanRefusalCode =
  | "not_signed_in"
  | "cloud_plan_required"
  | "cloud_size_locked"
  | "cloud_machine_limit"
  | "cloud_saved_limit"
  | "cloud_hours_exhausted"
  | "cloud_plan_unavailable";

export const PLAN_REFUSAL_CODES: readonly PlanRefusalCode[] = [
  "not_signed_in",
  "cloud_plan_required",
  "cloud_size_locked",
  "cloud_machine_limit",
  "cloud_saved_limit",
  "cloud_hours_exhausted",
  "cloud_plan_unavailable",
];

/** A refusal as it travels: an HTTP error body (`{error, code, details}`), a thread's `error` event, the bridge's `_meta`. */
export type Refusal = { code: string; message: string; details?: Record<string, unknown> };

/** What one plan allows. `null` hours: no cap. */
export type PlanLimits = {
  planId: string;
  /** Machines running at once. */
  maxActive: number;
  /** Machines kept (running or paused). */
  maxSaved: number;
  /** The machine sizes the plan includes, smallest first. */
  sizes: MachineSize[];
  /** Machine hours a calendar month (UTC), or null for no cap. */
  hoursIncluded: number | null;
  /** The plan that lifts these limits, or null when none does. */
  upgradePlan: string | null;
};

/** `GET /v1/plan`: the acting team's plan and what it has used. `enforced` false: this server gates nothing by plan. */
export type PlanResponse = {
  teamId: string | null;
  enforced: boolean;
  /** "none" when the team has no plan with Cloud machines. */
  planId: string;
  upgradePlan: string | null;
  limits: Omit<PlanLimits, "planId" | "upgradePlan"> | null;
  usage: { active: number; saved: number; hoursUsed: number; periodEnd: number };
};

/** `POST /v1/plan/admit`: would a start of this size be let in now. 200 `{ok: true}`, else an error body with a `Refusal`. */
export type AdmitRequest = { size?: MachineSize; machineId?: string };

/** `PUT /v1/teams/:teamId/plan` (operator): pins a team's plan id, or `null` to read it from the account again. */
export type SetPlanRequest = { planId: string | null };
