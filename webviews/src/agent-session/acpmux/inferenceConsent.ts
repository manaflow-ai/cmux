// Shared-data mode for included models: what the consent sheet shows and how the person's answer is recorded.
//
// Zero data retention is the default. A model that only a provider which may retain and use prompts and outputs
// serves (today Particle's) runs only after the person agreed, once. Everything shown is the backend's answer
// (`cloud_inference status` through the Cloud bridge: cloud-ts protocol ext/model-route.ts InferenceStatus): the
// provider's name, how many times more usage the mode gives, about how many prompts that is. No number lives here.
//
// The agreement is recorded by the bridge (`cloud_inference agree`), and only on the person's own press: the press
// is reserved as a ticket the moment it lands (as cloudV2Moves.ts reserves a move's), and the option is set with
// that ticket. A key press on a default button, or code with no press, has no ticket and records nothing.

export const CLOUD_INFERENCE_OPTION = "cloud_inference";

export type InferenceQuota = {
  kind: "five_hours" | "week" | "month";
  used_usd: number;
  limit_usd: number;
  resets_at: number | null;
};
/** Free-tier Zero Data Retention trial: `limit` ZDR prompts before choosing shared-data or paid ZDR. */
export type ZdrTrial = {
  readonly limit: number;
  readonly used: number;
  readonly remaining: number;
};
/** The part of the backend's inference status the sheet reads. */
export type InferenceTiers = {
  state: string;
  tier?: "zdr" | "retained";
  default?: { agent: string; model: string; tier: "zdr" | "retained"; consent_needed: boolean };
  offer?: {
    id: string;
    name: string;
    provider: string;
    tier: "zdr" | "retained";
    rank: number;
    /** The agent that runs it and the model its calls go to (the Cloud picker's included row). */
    agent?: string;
    model?: string;
    preselect?: string;
    /** The model's reasoning levels and the one it runs at with none picked (the picker's Reasoning column). */
    efforts?: string[];
    default_effort?: string;
  }[];
  included?: {
    plan?: string | null;
    zdr_trial?: ZdrTrial;
  };
  zdr_trial?: ZdrTrial;
  retention?: {
    available: boolean;
    providers: string[];
    models: { id: string; name: string }[];
    consented_at: number | null;
    team_required: boolean;
    team_enabled: boolean;
    can_manage_team: boolean;
    active: boolean;
    quota: InferenceQuota[];
    /** Shared-data mode is free for everyone signed in (cmux issue https://github.com/manaflow-ai/cmux/issues/74496). */
    free?: boolean;
    retained_multiplier?: number | null;
    estimated_prompts?: { zdr: number | null; retained: number | null };
    zdr_trial?: ZdrTrial;
  } | null;
};

/** The free-tier ZDR trial reported anywhere on `tiers`, if valid. */
export function zdrTrialOf(tiers: InferenceTiers | undefined): ZdrTrial | undefined {
  const trial = tiers?.zdr_trial ?? tiers?.included?.zdr_trial ?? tiers?.retention?.zdr_trial;
  if (
    !trial ||
    typeof trial.limit !== "number" ||
    typeof trial.used !== "number" ||
    typeof trial.remaining !== "number"
  ) {
    return undefined;
  }
  return trial;
}

/** True when the account is on the free plan (not a paid NEXT plan): paid plans also carry `retention.free = true`
 *  because shared-data mode is free for everyone signed in. */
export function isFreeInferencePlan(tiers: InferenceTiers | undefined): boolean {
  if (tiers?.included && "plan" in tiers.included) return tiers.included.plan === "free";
  return tiers?.retention?.free === true;
}

/** The active 5-prompt free ZDR trial while on the free plan, not in shared-data mode, with prompts remaining. */
export function activeZdrTrial(tiers: InferenceTiers | undefined): ZdrTrial | undefined {
  if (!tiers || tiers.state === "unavailable" || tiers.retention?.active || !isFreeInferencePlan(tiers))
    return undefined;
  const trial = zdrTrialOf(tiers);
  return trial && trial.remaining > 0 ? trial : undefined;
}

/** True when the free plan's ZDR trial has 0 prompts left and shared-data mode is off. */
export function isZdrTrialExhausted(tiers: InferenceTiers | undefined): boolean {
  if (!tiers || tiers.state === "unavailable" || tiers.retention?.active || !isFreeInferencePlan(tiers)) return false;
  const trial = zdrTrialOf(tiers);
  return trial !== undefined && trial.remaining <= 0;
}

export type ConsentView =
  /** Nothing to ask: the mode is not offered, or the person already agreed and it is on. */
  | { show: false; reason: "unavailable" | "agreed" }
  | {
      show: true;
      provider: string;
      models: string[];
      /** "5x more included usage": the number, or null when the backend says none. */
      multiplier: number | null;
      /** The backend says shared-data mode is free for everyone signed in, and cmux keeps the data to train models. */
      free: boolean;
      /** "About N agent prompts a month" in this mode, or null. */
      prompts: number | null;
      /** The same for zero data retention, so a sheet can say the two side by side; null when the backend says none. */
      promptsZdr: number | null;
      /** A shared team whose admin has not turned the mode on: only an admin's press can, and it turns it on for the team. */
      team: "none" | "ask_admin" | "admin_enables";
      /** Whether "Agree and use" can be pressed. */
      canAgree: boolean;
      /** Free-tier ZDR trial info, when reported by the backend. */
      zdrTrial: ZdrTrial | null;
      /** Free-tier 5-prompt ZDR trial is exhausted: present both Free · Non-ZDR opt-in and Pay for ZDR. */
      zdrTrialExhausted: boolean;
    };

/** What the sheet shows for the backend's answer. */
export function consentView(tiers: InferenceTiers | undefined, options?: { zdrTrialExhausted?: boolean }): ConsentView {
  const r = tiers?.retention;
  if (!tiers || tiers.state === "unavailable" || !r?.available) return { show: false, reason: "unavailable" };
  if (r.active) return { show: false, reason: "agreed" };
  const teamOff = r.team_required && !r.team_enabled;
  const team = !teamOff ? "none" : r.can_manage_team ? "admin_enables" : "ask_admin";
  const zdrTrial = zdrTrialOf(tiers) ?? null;
  const zdrTrialExhausted = options?.zdrTrialExhausted === true || isZdrTrialExhausted(tiers);
  return {
    show: true,
    provider: r.providers.join(", "),
    // The sheet names the provider once: a model the backend names with it ("GLM 5.3 Flash (Particle)") drops it here.
    models: r.models.map((m) =>
      r.providers.reduce((name, by) => (name.endsWith(` (${by})`) ? name.slice(0, -by.length - 3) : name), m.name),
    ),
    multiplier: typeof r.retained_multiplier === "number" && r.retained_multiplier > 1 ? r.retained_multiplier : null,
    free: r.free === true,
    prompts: r.estimated_prompts?.retained ?? null,
    promptsZdr: r.estimated_prompts?.zdr ?? null,
    team,
    canAgree: team !== "ask_admin",
    zdrTrial,
    zdrTrialExhausted,
  };
}

/** The host's side of an option set (the pane's transport), as cloudV2Moves.ts's port has it. */
export type ConsentPort = {
  /** Reserves the press for one later option set; undefined when there was no press to reserve. */
  ticket(configId: string, value: string): Promise<string | undefined>;
  set(configId: string, value: string, to: { ticket: string }): Promise<{ inference?: InferenceTiers } | undefined>;
};

export type AgreeResult =
  | { ok: true; tiers: InferenceTiers | undefined }
  | { ok: false; reason: "no_press" | "failed"; message?: string };

/**
 * Records the person's agreement. Call it synchronously from the press's own handler: the ticket is taken first,
 * before anything is awaited on. A press is spent once (one ticket), so an admin of a team that has the mode off
 * sends one ask, `agree:team`: the mode on for the team and their own agreement together. With no ticket nothing is
 * sent.
 */
export async function agreeToSharedData(
  port: ConsentPort,
  view: Extract<ConsentView, { show: true }>,
): Promise<AgreeResult> {
  if (!view.canAgree) return { ok: false, reason: "failed" };
  const value = view.team === "admin_enables" ? "agree:team" : "agree";
  const asked = port.ticket(CLOUD_INFERENCE_OPTION, value);
  try {
    const ticket = await asked;
    if (!ticket) return { ok: false, reason: "no_press" };
    const meta = await port.set(CLOUD_INFERENCE_OPTION, value, { ticket });
    return { ok: true, tiers: meta?.inference };
  } catch (e) {
    return { ok: false, reason: "failed", message: e instanceof Error ? e.message : undefined };
  }
}
