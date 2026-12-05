import { type MachineInfo, type MachineSize, type Principal, SIZES } from "@cloud-ts/protocol";
import type { AdmitRequest, PlanLimits, PlanResponse, SetPlanRequest } from "@cloud-ts/protocol/ext/plan";
import { PLAN_PRICING, SIZE_WEIGHT, type LimitDetails, type PricedPlanId } from "@cloud-ts/protocol/ext/pricing";
import { Refused, refusalFields } from "../refusal.ts";
import type { Feature, FeatureCtx, MachineAdmission, RouteHandler, Routes } from "./types.ts";

// Plans: the cmux account's plan decides what its team may run, as the current Cloud decides it
// (backend/apps/api/src/domains/cloud-plan.ts and cloud-vm-plan.ts in the cmux repo).
//
// A team's plan is read from the sign-in service's record of it (the same record web billing
// writes from Stripe: `cmuxPlan`, `cmuxNextPlan`, and the operator grants `cmuxVmPlan` and
// `cmuxNextVmPlan`), kept for PLAN_FRESH_MS, and mapped to limits here. Nothing here talks to
// Stripe, takes a payment or changes a plan: subscribing stays the app's (`cloud.plan.subscribe`).
//
// Env:
//   CLOUD_TS_PLAN_ENTITLEMENTS  "on": starts are gated by plan. Anything else: nothing is gated
//                               (a local control plane, tests of other features).
//   CLOUD_TS_PLAN_DEFAULT       the plan id of a team whose record names none (dogfood: "max").
//                               Unset: such a team has no plan and a start answers cloud_plan_required.
//   CLOUD_TS_STACK_PROJECT_ID, CLOUD_TS_STACK_SECRET_SERVER_KEY, CLOUD_TS_STACK_API_URL
//                               the sign-in service to read records from. Without them only an
//                               operator's pin (`PUT /v1/teams/:teamId/plan`) and the default apply.
//   CLOUD_TS_PLAN_REFUSED_FRESH_MS  how soon a refused team's plan is read again (15000).
//   CLOUD_TS_PLAN_SWEEP_MS      how often running machines' time is added to the month's hours (60000).
//   CLOUD_TS_PLAN_PRICING       "proposed": the cmux NEXT plans take their machine limits from the pricing proposal
//                               (protocol ext/pricing.ts PLAN_PRICING): machine time becomes a number, counted in
//                               minutes weighted by size, and machine-minute credits extend it. Development only;
//                               anything else leaves PLAN_LIMITS as they are.

export const PLAN_FRESH_MS = 10 * 60_000;
/** After a plan refusal the team's copy is read again this soon, for PLAN_FRESH_MS: a person who just subscribed or upgraded is let in on the retry. */
export const PLAN_REFUSED_FRESH_MS = 15_000;

/** The entitlement key of a record whose plan is set but grants no machines (an operator's "free", an unknown id). */
export const RESTRICTED = "restricted";

const PRO: Omit<PlanLimits, "planId" | "upgradePlan"> = { maxActive: 5, maxSaved: 20, sizes: ["sm", "md", "lg"], hoursIncluded: null };
const MAX: Omit<PlanLimits, "planId" | "upgradePlan"> = { maxActive: 5, maxSaved: 50, sizes: ["sm", "md", "lg", "xl", "2xl"], hoursIncluded: null };
const NO_CAP = Number.MAX_SAFE_INTEGER;

/**
 * Each plan id's limits. The classic ids are the current Cloud's PAID_PLAN_LIMITS in this
 * server's size ladder (4, 8 and 16 GB are sm, md and lg). The cmux NEXT ids follow what the
 * app's pricing card says each includes (webviews acpmux cloudPlans.ts CLOUD_PLANS: Plus up to
 * 4 vCPU, Pro up to 8, Max up to 32); the company keys are a company account's grant.
 */
export const PLAN_LIMITS: Readonly<Record<string, PlanLimits>> = {
  go: { planId: "go", ...PRO, maxActive: 1, upgradePlan: "pro" },
  pro: { planId: "pro", ...PRO, upgradePlan: "max" },
  founders: { planId: "founders", ...PRO, upgradePlan: "max" },
  team: { planId: "team", ...PRO, upgradePlan: null },
  max: { planId: "max", ...MAX, upgradePlan: null },
  next_plus: { planId: "next_plus", ...PRO, maxActive: 1, sizes: ["sm", "md"], upgradePlan: "next_pro" },
  next_pro: { planId: "next_pro", ...PRO, upgradePlan: "next_max" },
  next_max: { planId: "next_max", ...MAX, upgradePlan: null },
  company: { planId: "team", ...PRO, maxActive: NO_CAP, upgradePlan: null },
  company_max: { planId: "max", ...MAX, maxActive: NO_CAP, upgradePlan: null },
};

/** The plans the pricing card offers a team with none, smallest first. */
export const OFFERED_PLANS = ["next_plus", "next_pro", "next_max"] as const;

export const COMPANY_EMAIL_DOMAINS: ReadonlySet<string> = new Set(["cmux.com", "manaflow.ai", "manaflow.com"]);

/** How far a grant reaches, for comparing two: none or a restriction 0, Plus 1, Pro 2, Max 3. */
export function grantRank(plan: string | null | undefined): number {
  switch (plan) {
    case "go":
    case "next_plus":
      return 1;
    case "pro":
    case "founders":
    case "team":
    case "next_pro":
      return 2;
    case "max":
    case "next_max":
      return 3;
    default:
      return 0;
  }
}

/** A company account's email: a plain local part and exactly one of the company domains. */
export function isCompanyEmail(email: string | null | undefined): boolean {
  if (typeof email !== "string") return false;
  const e = email.trim();
  if (!e || e.length > 254 || !/^[\x21-\x7e]+$/.test(e)) return false;
  const at = e.lastIndexOf("@");
  if (at <= 0 || at === e.length - 1) return false;
  const local = e.slice(0, at);
  if (local.length > 64 || !/^[A-Za-z0-9!#$%&'*+/=?^_`{|}~.-]+$/.test(local)) return false;
  return COMPANY_EMAIL_DOMAINS.has(e.slice(at + 1).toLowerCase());
}

/** What one sign-in record says: the paid plans web billing wrote and the operator's grants. `null`: not set. */
export type PlanRecord = { plan: string | null; nextPlan: string | null; vmPlan: string | null; nextVmPlan: string | null };

const text = (v: unknown): string | null => (typeof v === "string" ? v : null);
const NEXT_PAID = new Set(["next_plus", "next_pro", "next_max"]);

/** A record's plan fields from its `client_read_only_metadata` (the server and web billing write it; a client cannot). */
export function recordOf(metadata: unknown): PlanRecord {
  const m = metadata && typeof metadata === "object" && !Array.isArray(metadata) ? (metadata as Record<string, unknown>) : {};
  const next = text(m.cmuxNextPlan);
  const nextVm = text(m.cmuxNextVmPlan)?.trim().toLowerCase() ?? null;
  return {
    plan: text(m.cmuxPlan),
    // An entry plan (next_intro, next_taste) is no paid plan.
    nextPlan: next && NEXT_PAID.has(next) ? next : null,
    // Any present value is the operator's word, a blank or malformed one included (a restriction).
    vmPlan: "cmuxVmPlan" in m ? (text(m.cmuxVmPlan) ?? "") : null,
    nextVmPlan: nextVm && NEXT_PAID.has(nextVm) ? nextVm : null,
  };
}

/**
 * The entitlement key of one record, as the current Cloud reads it: the higher of the paid plans;
 * an operator's grant wins over it, except that a lower paid grant never hides a paid Max; a grant
 * that names no plan with machines ("free", blank, unknown) is a restriction. A company account
 * with no restriction is Team, or Max when its own plan is Max. `null`: the record names no plan.
 */
export function planKey(r: PlanRecord, company = false): string | null {
  const paid = grantRank(r.nextPlan) >= grantRank(r.plan) && r.nextPlan ? r.nextPlan : r.plan;
  // The operator's grant: the NEXT one unless the classic one reaches further.
  const grant = r.nextVmPlan === null ? r.vmPlan : r.vmPlan === null || grantRank(r.vmPlan.trim().toLowerCase()) <= grantRank(r.nextVmPlan) ? r.nextVmPlan : r.vmPlan;
  let key: string | null;
  if (grantRank(paid) === 3 && (grant === null || grantRank(grant.trim().toLowerCase()) >= 2)) key = paid;
  else if (grant !== null) key = grant.trim().toLowerCase() || "free";
  else key = paid ? paid.trim().toLowerCase() : null;
  if (key !== null && !Object.hasOwn(PLAN_LIMITS, key)) key = RESTRICTED;
  if (company && key !== RESTRICTED) return grantRank(key) === 3 ? "company_max" : "company";
  return key;
}

export const limitsOf = (key: string | null | undefined): PlanLimits | null => (key && Object.hasOwn(PLAN_LIMITS, key) ? PLAN_LIMITS[key]! : null);

/** Who to read a team's plan for at the sign-in service. */
export type PlanSubject = { kind: "user"; id: string } | { kind: "team"; id: string };

/** Reads a record's metadata from the sign-in service. `null`: the service has no such record. Throws when it cannot say. */
export type PlanSource = (subject: PlanSubject) => Promise<unknown | null>;

/** The sign-in service as a source, or none when it is not configured. Read-only: two GETs, nothing written. */
export function stackSource(env: Record<string, string | undefined>, fetchFn: typeof fetch = fetch): PlanSource | null {
  const project = env.CLOUD_TS_STACK_PROJECT_ID;
  const key = env.CLOUD_TS_STACK_SECRET_SERVER_KEY;
  if (!project || !key) return null;
  const api = (env.CLOUD_TS_STACK_API_URL || "https://api.stack-auth.com/api/v1").replace(/\/+$/, "");
  return async (subject) => {
    const r = await fetchFn(`${api}/${subject.kind === "user" ? "users" : "teams"}/${encodeURIComponent(subject.id)}`, {
      headers: { "x-stack-access-type": "server", "x-stack-project-id": project, "x-stack-secret-server-key": key },
    });
    if (r.status === 404) return null;
    if (!r.ok) throw new Error(`the sign-in service answered ${r.status}`);
    const j = (await r.json()) as { client_read_only_metadata?: unknown };
    return j.client_read_only_metadata ?? {};
  };
}

/** End of the current UTC month (the usage period). */
export const periodEnd = (now: number) => {
  const d = new Date(now);
  return Date.UTC(d.getUTCFullYear(), d.getUTCMonth() + 1, 1);
};
const periodOf = (now: number) => new Date(now).toISOString().slice(0, 7);

const json = (v: unknown, status = 200) => Response.json(v, { status });
const isSize = (s: unknown): s is MachineSize => typeof s === "string" && s in SIZES;
const SPARE_TEAM = "~spares";

export type PlansOpts = { source?: PlanSource | null; now?: () => number };
export type Plans = Feature & {
  /** One pass of the hours meter (the timer calls it too). */
  meter(now?: number): void;
  /** Weighted machine minutes bought with credits, added to the team's month. */
  addMinutes(teamId: string, minutes: number): void;
};

export function createPlans(o: PlansOpts = {}): Plans {
  let ctx!: FeatureCtx;
  let source: PlanSource | null = null;
  let stop: (() => void) | null = null;
  let lastMeter = 0;
  const now = o.now ?? Date.now;
  const reads = new Map<string, Promise<string | null>>(); // one read of a team at a time
  const refusedAt = new Map<string, number>(); // team -> its last plan refusal

  const enforced = () => ctx.env.CLOUD_TS_PLAN_ENTITLEMENTS === "on";
  /** The operator and the machines themselves are not customers: a service principal, the single local admin, the spares. */
  const exempt = (teamId: string | null | undefined, p?: Principal | null) =>
    !teamId || teamId === SPARE_TEAM || teamId === "local" || p?.kind === "service" || p?.kind === "machine";

  const isRunning = (m: MachineInfo) => m.state !== "paused" && m.state !== "pausing" && m.state !== "error" && m.state !== "deleted";
  const proposed = () => ctx.env.CLOUD_TS_PLAN_PRICING === "proposed";
  /** A plan's limits: under the pricing proposal a cmux NEXT plan's machines are PLAN_PRICING's, and its time a number. */
  const limits = (key: string | null): PlanLimits | null => {
    const plan = limitsOf(key);
    if (!plan || !proposed() || !Object.hasOwn(PLAN_PRICING, plan.planId)) return plan;
    const m = PLAN_PRICING[plan.planId as PricedPlanId].machines;
    return { ...plan, maxActive: m.max_active, maxSaved: m.max_saved, sizes: [...m.sizes], hoursIncluded: m.minutes_included / 60 };
  };
  const usage = (teamId: string) => {
    const mine = ctx.control.listMachines(null).filter((m) => m.teamId === teamId && !m.pooled);
    const row = ctx.sql.get<{ ms: number; weighted_ms: number | null; extra_minutes: number | null }>("SELECT ms, weighted_ms, extra_minutes FROM plans_hours WHERE team_id = ? AND period = ?", teamId, periodOf(now()));
    // Under the proposal an hour is 60 weighted minutes (an `sm` hour), and bought minutes are taken off what is used.
    const hoursUsed = proposed() ? Math.max(0, (row?.weighted_ms ?? 0) / 3_600_000 - (row?.extra_minutes ?? 0) / 60) : (row?.ms ?? 0) / 3_600_000;
    return { active: mine.filter(isRunning).length, saved: mine.length, hoursUsed, periodEnd: periodEnd(now()) };
  };
  /** `details.limit` of a plan refusal (pricing.ts LimitDetails): what ran out and the plan that lifts it. */
  const limitDetails = (plan: PlanLimits, l: Pick<LimitDetails, "kind" | "unit" | "used" | "limit" | "resets_at" | "credits">): LimitDetails => ({
    ...l,
    scope: "team",
    plan: plan.planId,
    ...(plan.upgradePlan && Object.hasOwn(PLAN_PRICING, plan.upgradePlan) ? { upgrade_to: plan.upgradePlan as PricedPlanId } : {}),
  });

  /** Who the sign-in service knows this team as, with the company grant of a personal team's owner. Read from the accounts feature's tables. */
  const subjectOf = (teamId: string): { subject: PlanSubject | null; company: boolean } => {
    try {
      const t = ctx.sql.get<{ external_id: string | null; personal_of: string | null }>("SELECT external_id, personal_of FROM accounts_teams WHERE id = ?", teamId);
      if (!t) return { subject: null, company: false };
      if (t.personal_of) {
        const u = ctx.sql.get<{ external_id: string | null; email: string | null; email_verified: number }>(
          "SELECT external_id, email, email_verified FROM accounts_users WHERE id = ?",
          t.personal_of,
        );
        // `<issuer>|<subject>`: the subject is the sign-in service's user id.
        const id = u?.external_id?.slice(u.external_id.lastIndexOf("|") + 1);
        return { subject: id ? { kind: "user", id } : null, company: !!u?.email_verified && isCompanyEmail(u.email) };
      }
      return { subject: t.external_id ? { kind: "team", id: t.external_id } : null, company: false };
    } catch {
      return { subject: null, company: false }; // no accounts feature on this server
    }
  };

  const pinned = (teamId: string) => ctx.sql.get<{ plan_id: string }>("SELECT plan_id FROM plans_pins WHERE team_id = ?", teamId)?.plan_id;
  const cached = (teamId: string) => ctx.sql.get<{ plan_key: string | null; checked_at: number }>("SELECT plan_key, checked_at FROM plans_cache WHERE team_id = ?", teamId);
  const withDefault = (key: string | null) => key ?? (ctx.env.CLOUD_TS_PLAN_DEFAULT || null);

  /** The team's entitlement key as last known, with no read: the pin, else the kept copy, else the default. `undefined`: never read. */
  const keyNow = (teamId: string): string | null | undefined => {
    const pin = pinned(teamId);
    if (pin !== undefined) return pin;
    const c = cached(teamId);
    if (c) return withDefault(c.plan_key);
    return source && subjectOf(teamId).subject ? undefined : withDefault(subjectOf(teamId).company ? "company" : null);
  };

  /** The team's entitlement key, read again when the kept copy is older than PLAN_FRESH_MS. Throws `cloud_plan_unavailable` when it cannot be read and no copy stands. */
  const keyFresh = (teamId: string): Promise<string | null> => {
    const pin = pinned(teamId);
    if (pin !== undefined) return Promise.resolve(pin);
    const c = cached(teamId);
    const refused = refusedAt.get(teamId);
    const freshFor = refused !== undefined && now() - refused < PLAN_FRESH_MS ? Number(ctx.env.CLOUD_TS_PLAN_REFUSED_FRESH_MS ?? PLAN_REFUSED_FRESH_MS) : PLAN_FRESH_MS;
    if (c && now() - c.checked_at < freshFor) return Promise.resolve(withDefault(c.plan_key));
    const { subject, company } = subjectOf(teamId);
    if (!source || !subject) return Promise.resolve(withDefault(company ? "company" : null));
    let read = reads.get(teamId);
    if (!read) {
      read = (async () => {
        try {
          const metadata = await source!(subject);
          // A record the service no longer has keeps its last copy (a delete is not a downgrade).
          const key = metadata === null ? (c?.plan_key ?? null) : planKey(recordOf(metadata), company);
          ctx.sql.run("INSERT OR REPLACE INTO plans_cache (team_id, plan_key, checked_at) VALUES (?, ?, ?)", teamId, key, now());
          return withDefault(key);
        } catch (e) {
          if (c) return withDefault(c.plan_key);
          throw new Refused("cloud_plan_unavailable", "Cloud could not read this account's plan. Try again.", { retryable: true, reason: String((e as Error).message).slice(0, 160) }, 503);
        } finally {
          reads.delete(teamId);
        }
      })();
      reads.set(teamId, read);
    }
    return read;
  };

  const largest = (plan: PlanLimits) => plan.sizes[plan.sizes.length - 1] ?? null;

  /** Throws the refusal for one more machine of `size` under `key`, or returns when it is let in. */
  const check = (teamId: string, key: string | null, a: { action: "create" | "resume"; size: MachineSize; pooled?: boolean }) => {
    const plan = key === RESTRICTED ? null : limits(key);
    // What a new plan would lift is read again soon (keyFresh).
    if (!plan || !plan.sizes.includes(a.size)) {
      if (refusedAt.size >= 5000) refusedAt.clear();
      refusedAt.set(teamId, now());
    }
    if (!plan) throw new Refused("cloud_plan_required", "This account has no plan with Cloud machines.", { team: teamId, plans: [...OFFERED_PLANS], upgrade_plan: OFFERED_PLANS[0] });
    if (!plan.sizes.includes(a.size))
      throw new Refused("cloud_size_locked", `This plan does not include a ${SIZES[a.size].vcpu} vCPU machine.`, { needed: a.size, allowed: largest(plan), upgrade_plan: plan.upgradePlan, plan: plan.planId, limit: limitDetails(plan, { kind: "size", unit: "size" }) });
    const u = usage(teamId);
    if (plan.hoursIncluded !== null && u.hoursUsed >= plan.hoursIncluded)
      throw new Refused("cloud_hours_exhausted", `This plan's ${plan.hoursIncluded} machine hours for this month are used.`, {
        used: u.hoursUsed,
        included: plan.hoursIncluded,
        period_end: u.periodEnd,
        upgrade_plan: plan.upgradePlan,
        // The balance is the model router's to say (`GET /v1/model-route/credits`); here only that credits lift this.
        limit: limitDetails(plan, { kind: "machine_minutes", unit: "minutes", used: Math.round(u.hoursUsed * 60), limit: Math.round(plan.hoursIncluded * 60), resets_at: u.periodEnd, ...(proposed() ? { credits: { kind: "machine_minutes" as const, balance: 0, can_buy: true } } : {}) }),
      });
    if (u.active >= plan.maxActive)
      throw new Refused("cloud_machine_limit", `This plan runs ${plan.maxActive} Cloud ${plan.maxActive === 1 ? "machine" : "machines"} at once and ${u.active} ${u.active === 1 ? "is" : "are"} running. Pause or delete one first.`, { active: u.active, max_active: plan.maxActive, upgrade_plan: plan.upgradePlan, limit: limitDetails(plan, { kind: "machines", unit: "machines", used: u.active, limit: plan.maxActive }) }, 409);
    if (a.action === "create" && u.saved >= plan.maxSaved)
      throw new Refused("cloud_saved_limit", `This plan keeps ${plan.maxSaved} Cloud machines and ${u.saved} exist. Delete one first.`, { saved: u.saved, max_saved: plan.maxSaved, upgrade_plan: plan.upgradePlan, limit: limitDetails(plan, { kind: "saved_machines", unit: "machines", used: u.saved, limit: plan.maxSaved }) }, 409);
  };

  const view = (teamId: string | null, key: string | null): PlanResponse => {
    const plan = key === RESTRICTED ? null : limits(key);
    const u = teamId ? usage(teamId) : { active: 0, saved: 0, hoursUsed: 0, periodEnd: periodEnd(now()) };
    return {
      teamId,
      enforced: enforced(),
      planId: plan?.planId ?? "none",
      upgradePlan: plan ? plan.upgradePlan : OFFERED_PLANS[0],
      limits: plan ? { maxActive: plan.maxActive, maxSaved: plan.maxSaved, sizes: [...plan.sizes], hoursIncluded: plan.hoursIncluded } : null,
      usage: u,
    };
  };

  const route =
    (fn: RouteHandler): RouteHandler =>
    async (req, rc) => {
      try {
        return await fn(req, rc);
      } catch (e) {
        return e instanceof Refused ? json({ error: e.message, ...refusalFields(e) }, e.status) : json({ error: (e as Error).message }, 400);
      }
    };

  const meter = (at = now()) => {
    const elapsed = lastMeter ? Math.min(at - lastMeter, 10 * 60_000) : 0; // a long gap (a sleep) is not billed as running
    lastMeter = at;
    if (elapsed <= 0) return;
    // Wall time, and the same weighted by size (pricing.ts SIZE_WEIGHT: a minute of `2xl` is 16 of `sm`).
    const teams = new Map<string, { ms: number; weighted: number }>();
    for (const m of ctx.control.listMachines(null))
      if (m.teamId && !m.pooled && m.teamId !== SPARE_TEAM && isRunning(m)) {
        const t = teams.get(m.teamId) ?? { ms: 0, weighted: 0 };
        t.ms += elapsed;
        t.weighted += elapsed * (SIZE_WEIGHT[m.size] ?? 1);
        teams.set(m.teamId, t);
      }
    const period = periodOf(at);
    for (const [teamId, t] of teams)
      ctx.sql.run(
        "INSERT INTO plans_hours (team_id, period, ms, weighted_ms) VALUES (?, ?, ?, ?) ON CONFLICT (team_id, period) DO UPDATE SET ms = ms + excluded.ms, weighted_ms = COALESCE(weighted_ms, 0) + excluded.weighted_ms",
        teamId,
        period,
        t.ms,
        t.weighted,
      );
  };
  const addMinutes = (teamId: string, minutes: number) => {
    if (!Number.isFinite(minutes) || minutes <= 0) return;
    ctx.sql.run(
      "INSERT INTO plans_hours (team_id, period, ms, weighted_ms, extra_minutes) VALUES (?, ?, 0, 0, ?) ON CONFLICT (team_id, period) DO UPDATE SET extra_minutes = COALESCE(extra_minutes, 0) + excluded.extra_minutes",
      teamId,
      periodOf(now()),
      minutes,
    );
  };

  return {
    name: "plans",
    meter,
    addMinutes,
    init(c) {
      ctx = c;
      source = o.source === undefined ? stackSource(c.env) : o.source;
      c.sql.run("CREATE TABLE IF NOT EXISTS plans_cache (team_id TEXT PRIMARY KEY, plan_key TEXT, checked_at INTEGER NOT NULL)");
      c.sql.run("CREATE TABLE IF NOT EXISTS plans_pins (team_id TEXT PRIMARY KEY, plan_id TEXT NOT NULL)");
      c.sql.run("CREATE TABLE IF NOT EXISTS plans_hours (team_id TEXT NOT NULL, period TEXT NOT NULL, ms INTEGER NOT NULL, PRIMARY KEY (team_id, period))");
      // Added later: time weighted by size, and minutes bought with credits.
      for (const col of ["weighted_ms INTEGER", "extra_minutes REAL"]) {
        try {
          c.sql.run(`ALTER TABLE plans_hours ADD COLUMN ${col}`);
        } catch {}
      }
      lastMeter = now();
      stop = c.timers.every(Number(c.env.CLOUD_TS_PLAN_SWEEP_MS ?? 60_000), () => meter());
    },
    shutdown() {
      stop?.();
      stop = null;
    },

    /** A new thread: the plan is read (again when stale) and the start refused before any machine is claimed, a pooled one included. */
    async placeThread(req, principal) {
      const teamId = principal?.teamId;
      if (!enforced() || exempt(teamId, principal)) return null;
      const key = await keyFresh(teamId!);
      if (req.machineId) {
        // An existing machine: its size is what it is; only a resume adds a running machine (admitMachine checks it).
        if (key === RESTRICTED || !limitsOf(key)) check(teamId!, key, { action: "resume", size: "sm" });
        return null;
      }
      check(teamId!, key, { action: "create", size: isSize(req.size) ? req.size : "sm" });
      return null;
    },

    /** A create or a resume by any path (the machines API, a snapshot, a fork): checked against the plan as last known. */
    admitMachine(a: MachineAdmission) {
      if (!enforced() || a.pooled || exempt(a.teamId)) return;
      const key = keyNow(a.teamId!);
      // Never read: read it, then check. A hook that awaits can race another create; the caps feature's own count still holds.
      if (key === undefined) return keyFresh(a.teamId!).then((k) => check(a.teamId!, k, a));
      check(a.teamId!, key, a);
    },

    routes(): Routes {
      return {
        "GET /v1/plan": route(async (_req, rc) => {
          const teamId = rc.principal?.teamId ?? null;
          if (!enforced() || exempt(teamId, rc.principal)) return json({ ...view(teamId, null), enforced: false } satisfies PlanResponse);
          return json(view(teamId, await keyFresh(teamId!)));
        }),
        "POST /v1/plan/admit": route(async (req, rc) => {
          const teamId = rc.principal?.teamId ?? null;
          if (!enforced() || exempt(teamId, rc.principal)) return json({ ok: true });
          const b = ((await req.json().catch(() => ({}))) ?? {}) as AdmitRequest;
          const key = await keyFresh(teamId!);
          const m = typeof b.machineId === "string" ? ctx.control.listMachines(rc.principal).find((x) => x.id === b.machineId) : undefined;
          if (m) {
            // A running machine takes one more chat with nothing new; a paused one is a resume.
            if (key === RESTRICTED || !limitsOf(key) || !isRunning(m)) check(teamId!, key, { action: "resume", size: m.size });
          } else check(teamId!, key, { action: "create", size: isSize(b.size) ? b.size : "sm" });
          return json({ ok: true });
        }),
        "PUT /v1/teams/:teamId/plan": route(async (req, rc) => {
          const p = rc.principal;
          // A plan is the operator's to pin: a service principal, or the single local admin. Never a customer's own call.
          if (!p || !(p.kind === "service" || (p.role === "admin" && p.userId === "local" && p.teamId === "local"))) throw new Refused("forbidden", "only an operator can set a plan", undefined, 403);
          const b = ((await req.json().catch(() => ({}))) ?? {}) as SetPlanRequest;
          const teamId = req.params.teamId!;
          if (b.planId === null) ctx.sql.run("DELETE FROM plans_pins WHERE team_id = ?", teamId);
          else if (typeof b.planId === "string" && (b.planId === RESTRICTED || Object.hasOwn(PLAN_LIMITS, b.planId))) ctx.sql.run("INSERT OR REPLACE INTO plans_pins (team_id, plan_id) VALUES (?, ?)", teamId, b.planId);
          else throw new Refused("bad_request", "planId must be a known plan id, \"restricted\" or null", undefined, 400);
          return json(view(teamId, pinned(teamId) ?? keyNow(teamId) ?? null));
        }),
      };
    },
  };
}

// The registered feature keeps one instance per control plane, so two in one process (tests) never share state.
const instances = new WeakMap<object, Plans>();
const of = (ctx: FeatureCtx) => {
  let f = instances.get(ctx.control);
  if (!f) instances.set(ctx.control, (f = createPlans()));
  return f;
};
/** This control plane's plans feature (tests drive its meter). */
export const plansFor = (ctx: FeatureCtx) => of(ctx);
export const plans: Feature = {
  name: "plans",
  // Bun only: a team's account is read from the accounts feature's tables, which are Bun only.
  runtimes: ["bun"],
  init: (ctx) => of(ctx).init!(ctx),
  shutdown: (ctx) => of(ctx).shutdown!(ctx),
  routes: (ctx) => of(ctx).routes!(ctx),
  placeThread: (req, principal, ctx) => of(ctx).placeThread!(req, principal, ctx),
  admitMachine: (a, ctx) => of(ctx).admitMachine!(a, ctx),
};
