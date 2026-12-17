/**
 * Per-tenant policy: which tenants are dev/test, VM quotas, rate limits and
 * upload size. Configuration, not secrets: it comes from Worker vars.
 *
 * A tenant is dev/test when the Worker is not the production deployment
 * (local, preview and staging hold only dev/test machines), or when its id is
 * listed in DEV_TEST_TENANT_IDS on production. Dev/test VMs may not ask for an
 * idle timeout over 300 seconds and default to 300. Every other production VM
 * is a product machine: it defaults to -1 (never pause for idleness), because
 * the web app's CloudDO decides when product machines pause.
 *
 * The manaflow-team flag (cx-b4h.16): production tenants listed in
 * MANAFLOW_TEAM_TENANT_IDS may create without billing during the internal phase.
 * They stay product tenants (no dev/test idle cap). Who pays after the internal
 * phase is an open billing decision, changed here in its own PR.
 *
 * Entitled services (CMUX_VM_ENTITLED_SERVICE_IDS): a request made with one of
 * these service keys (CMUX_VM_SERVICE_KEYS ids) is entitled for the team it
 * acts for. The service (cmux-platform) has already decided that team's plan,
 * for example the company grant for @cmux.com members, so this Worker does not
 * keep a second, hand-written list of those teams. The key's own team list,
 * scopes and labels still apply.
 */
import { Context, Layer } from "effect";
import { httpsOrigin } from "./network-origin.ts";
import type { TenantId } from "./lib/ids.ts";
import type { RateClass, RateRule } from "./limits/ledger.ts";

export type Environment = "local" | "preview" | "staging" | "production";

export const DEV_TEST_MAX_IDLE_SECONDS = 300;
export const PRODUCT_DEFAULT_IDLE_SECONDS = -1;

export interface TenantPolicyService {
  /** Operator-approved proxy origins; an empty set disables HTTPS proxies. */
  readonly httpsProxyOrigins: ReadonlySet<string>;
  readonly environment: Environment;
  readonly isDevTest: (tenantId: TenantId) => boolean;
  /** Listed in MANAFLOW_TEAM_TENANT_IDS: entitled without billing (the manaflow-team flag), still a product tenant. */
  readonly isManaflowTeam: (tenantId: TenantId) => boolean;
  /** Listed in CMUX_VM_ENTITLED_SERVICE_IDS: this service key's requests are entitled for the team they act for. */
  readonly isEntitledService: (serviceId: string) => boolean;
  /**
   * Listed in CMUX_VM_SIZED_IMAGE_SERVICE_IDS: this service key's image creates boot the image's large snapshot when
   * they ask for exactly its size (proofs/vm-image.ts), so no resize follows the create. Unset: every create boots the
   * image's own snapshot and is resized, as before.
   */
  readonly bootsSizedImage: (serviceId: string) => boolean;
  /**
   * Listed in CMUX_VM_CREATE_NO_READS_SERVICE_IDS: this service key's creates send no provider read before the
   * create (upstream/live-create.ts): no exact-slug read when the VM id was minted in the request, and no boot image
   * read. Unset: both reads come first, as before.
   */
  readonly createsWithoutReads: (serviceId: string) => boolean;
  /** Live VMs a tenant may hold; NO_VM_COUNT_CAP for a product tenant with no TENANT_VM_QUOTAS entry. */
  readonly maxVms: (tenantId: TenantId) => number;
  /** Live snapshots per tenant; a budget separate from VMs. */
  readonly maxSnapshots: (tenantId: TenantId) => number;
  /** The per-minute budget for `rateClass`: DEV_TEST_RATE_PER_MINUTE off production, else the default. */
  readonly rate: (rateClass: RateClass) => RateRule;
  /** Largest file upload accepted, in bytes. */
  readonly maxUploadBytes: number;
}

export class TenantPolicy extends Context.Tag("cmux-vm/TenantPolicy")<TenantPolicy, TenantPolicyService>() {}

export interface PolicyConfig {
  readonly httpsProxyOrigins?: ReadonlyArray<string>;
  readonly environment: Environment;
  readonly devTestTenantIds?: ReadonlyArray<string>;
  /** Stack team ids under the manaflow-team flag (MANAFLOW_TEAM_TENANT_IDS). */
  readonly manaflowTenantIds?: ReadonlyArray<string>;
  /** Service key ids whose requests are entitled for the team they act for (CMUX_VM_ENTITLED_SERVICE_IDS). */
  readonly entitledServiceIds?: ReadonlyArray<string>;
  /** Service key ids whose image creates may boot a large snapshot (CMUX_VM_SIZED_IMAGE_SERVICE_IDS). */
  readonly sizedImageServiceIds?: ReadonlyArray<string>;
  /** Service key ids whose creates send no provider read first (CMUX_VM_CREATE_NO_READS_SERVICE_IDS). */
  readonly createNoReadsServiceIds?: ReadonlyArray<string>;
  /** Live VMs per tenant for every tenant (tests); overrides the defaults. */
  readonly maxVms?: number;
  /** Per-tenant live VM limits, by Stack team id, from TENANT_VM_QUOTAS. */
  readonly vmQuotas?: Readonly<Record<string, number>>;
  /** Live snapshots per tenant, for every tenant (tests and overrides). */
  readonly maxSnapshots?: number;
  readonly ratePerMinute?: Partial<Record<RateClass, number>>;
  readonly maxUploadBytes?: number;
}

/**
 * A product tenant has no machine-count cap: the ledger is handed this bound, which no tenant reaches, so the
 * reservation (and its idempotent create) still runs. Paid machines are metered (running compute per vCPU-hour and
 * GB-hour, saved and paused disk per GB-month) and the team's spending cap in cmux-platform is the only stop (Leo,
 * 2026-11-10: "you can have arbitrarily many VMs and we just build based off of that"). cmux-platform's own paid
 * machine guard (CLOUD_PAID_MAX_*) is the abuse brake; a TENANT_VM_QUOTAS entry still holds one tenant to a number.
 */
export const NO_VM_COUNT_CAP = Number.MAX_SAFE_INTEGER;
export const DEFAULT_MAX_VMS = NO_VM_COUNT_CAP;
/**
 * Dev/test tenants off production have no machine-count cap either, the same as a production product tenant. The
 * cap was 300 (NEXT Max's machines kept, #45892) so a leaked test loop stopped early, but it stopped the shared
 * staging test team instead: drills and journeys failed `cloud.quota.vm_limit` at 300 of 300 while the leftovers
 * waited for their reaper (2026-11-25). What
 * stops a leak now is what reclaims it, not a count: every dev/test VM pauses after at most DEV_TEST_MAX_IDLE_SECONDS
 * idle, the agent reaper (src/agents/reaper.ts, every 5 minutes) deletes expired and revoked agent keys' VMs,
 * cmux-platform's test reaper (CLOUD_TEST_REAP, 6 h on development and staging) deletes test machines, the team's
 * Cloud plan and spending cap (CLOUD_SPEND_CAP, development and staging) bound a team, and the cloud-journey sweep
 * deletes its own leftovers before each run. A TENANT_VM_QUOTAS entry still holds one tenant to a number.
 */
export const DEFAULT_DEV_TEST_MAX_VMS = NO_VM_COUNT_CAP;
/**
 * A production tenant listed in DEV_TEST_TENANT_IDS (the smoke service) runs on the real account, so a leaked smoke
 * loop still stops at 20 there; only off production does a dev/test tenant get DEFAULT_DEV_TEST_MAX_VMS.
 */
export const PRODUCTION_DEV_TEST_MAX_VMS = 20;
/** Warm-start pools keep many snapshots per team; snapshots cost storage, not compute. */
export const DEFAULT_MAX_SNAPSHOTS = 100;
/**
 * Off production a tenant has no snapshot-count cap, as DEFAULT_DEV_TEST_MAX_VMS has none for machines. The shared
 * staging test team reached 100 of 100: every snapshot was named by a cmux-platform record (its hourly
 * cloud.snapshot.census read listed 100, named 100, unnamed 0, 2026-12-01 06:08Z), so its unnamed-snapshot reaper had
 * nothing to take, and every fork on staging answered 503 cloud.snapshot.failed from 03:09Z (cmux runs 46574298222,
 * 46587870860). A person's deleted snapshot there is kept for its 7-day grace (cmux-platform SnapshotGrace.ts), so a
 * drill's deletes hold slots for a week. What bounds a leak off production is what reclaims it: the platform's grace
 * expiry, its snapshot reaper (CLOUD_SNAPSHOT_REAP) and the team's spending cap. Production keeps DEFAULT_MAX_SNAPSHOTS.
 */
export const DEFAULT_DEV_TEST_MAX_SNAPSHOTS = NO_VM_COUNT_CAP;
/**
 * `mesh` is its own bucket: mesh, device and ACL writes used to spend `write`, so a tenant's mesh churn (production ACL
 * PUTs 429ed on the shared bucket 05:00-05:25Z and 06:25-06:39Z, 2026-11-29) could starve its own VM creates and pauses.
 * `create` is its own bucket for the same reason (see RateClass).
 */
export const DEFAULT_RATE_PER_MINUTE: Readonly<Record<RateClass, number>> = { read: 600, write: 60, create: 60, exec: 300, files: 300, mesh: 60 };
/**
 * Off production every tenant is dev/test, and most of its traffic is one shared staging test team: every drill,
 * journey and benchmark spends that one team's bucket. At 60 writes/min, when creates still shared the write bucket
 * with pauses, resumes, deletes, resizes and mesh writes, a pause-resume drill starved a benchmark's creates: they
 * failed `VM API: HTTP 429` QuotaExceeded (rate) 943 ms into the create, before any provider call (2026-11-29 06:26Z,
 * cmuxterm-hq#40294), the same shape as the machine-count cap above (#56552). Creates now spend their own `create`
 * budget. Ten times the default keeps a brake on a runaway loop. Production is unchanged, its listed smoke tenant
 * included.
 */
export const DEV_TEST_RATE_PER_MINUTE: Readonly<Record<RateClass, number>> = { read: 6000, write: 600, create: 600, exec: 3000, files: 3000, mesh: 600 };
/** Workers accept request bodies up to 100 MB on most plans; stay under it. */
export const DEFAULT_MAX_UPLOAD_BYTES = 96 * 1024 * 1024;

export const makeTenantPolicy = (config: PolicyConfig): TenantPolicyService => {
  const listed = new Set(config.devTestTenantIds ?? []);
  const isDevTest = (tenantId: TenantId) => config.environment !== "production" || listed.has(tenantId);
  const manaflow = new Set(config.manaflowTenantIds ?? []);
  const entitledServices = new Set(config.entitledServiceIds ?? []);
  return {
    httpsProxyOrigins: new Set((config.httpsProxyOrigins ?? []).flatMap((value) => { const origin = httpsOrigin(value); return origin === null ? [] : [origin]; })),
    environment: config.environment,
    isDevTest,
    isManaflowTeam: (tenantId) => manaflow.has(tenantId),
    isEntitledService: (serviceId) => entitledServices.has(serviceId),
    // Read per call (the lists hold a few ids): the test harness changes them between two attempts of one create.
    bootsSizedImage: (serviceId) => (config.sizedImageServiceIds ?? []).includes(serviceId),
    createsWithoutReads: (serviceId) => (config.createNoReadsServiceIds ?? []).includes(serviceId),
    maxVms: (tenantId) =>
      config.maxVms ?? config.vmQuotas?.[tenantId] ?? (config.environment !== "production"
        ? DEFAULT_DEV_TEST_MAX_VMS
        : listed.has(tenantId)
          ? PRODUCTION_DEV_TEST_MAX_VMS
          : DEFAULT_MAX_VMS),
    maxSnapshots: () =>
      config.maxSnapshots ?? (config.environment !== "production" ? DEFAULT_DEV_TEST_MAX_SNAPSHOTS : DEFAULT_MAX_SNAPSHOTS),
    rate: (rateClass) => ({
      perMinute: config.ratePerMinute?.[rateClass]
        ?? (config.environment !== "production" ? DEV_TEST_RATE_PER_MINUTE[rateClass] : DEFAULT_RATE_PER_MINUTE[rateClass]),
    }),
    maxUploadBytes: config.maxUploadBytes ?? DEFAULT_MAX_UPLOAD_BYTES,
  };
};

export const tenantPolicyLayer = (config: PolicyConfig): Layer.Layer<TenantPolicy> => Layer.succeed(TenantPolicy, makeTenantPolicy(config));

/** Parses the ENVIRONMENT var; anything unknown is treated as production, the strictest setting. */
export const parseEnvironment = (value: string | undefined): Environment =>
  value === "local" || value === "preview" || value === "staging" ? value : "production";

/** Parses DEV_TEST_TENANT_IDS: comma or whitespace separated Stack team ids. */
export const parseTenantList = (value: string | undefined): ReadonlyArray<string> =>
  (value ?? "").split(/[\s,]+/u).filter((entry) => entry.length > 0);

/**
 * Parses TENANT_VM_QUOTAS, a JSON object of Stack team id to live VM limit
 * (for example a team that needs more than the default). Bad entries are
 * ignored, never widened.
 */
/**
 * The live-VM quota of each CI trust row's team is at most the row's maxVms. The tenant ledger enforces it atomically
 * with every create, so concurrent jobs cannot pass the row's own (read-then-create) budget check together.
 */
export const withCiTeamQuotas = (
  quotas: Readonly<Record<string, number>>,
  rows: ReadonlyArray<{ readonly team: string; readonly maxVms: number }>,
): Readonly<Record<string, number>> => {
  const merged: Record<string, number> = { ...quotas };
  for (const row of rows) merged[row.team] = Math.min(merged[row.team] ?? row.maxVms, row.maxVms);
  return merged;
};

export const parseVmQuotas = (value: string | undefined): Readonly<Record<string, number>> => {
  if (value === undefined || value.trim() === "") return {};
  let parsed: unknown;
  try {
    parsed = JSON.parse(value);
  } catch {
    return {};
  }
  if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) return {};
  return Object.fromEntries(
    Object.entries(parsed).filter(
      (entry): entry is [string, number] => typeof entry[1] === "number" && Number.isInteger(entry[1]) && entry[1] >= 0 && entry[1] <= 10_000,
    ),
  );
};

/** The idle timeout to create with, or an error message when the request is not allowed. */
export const resolveIdleTimeout = (
  policy: TenantPolicyService,
  tenantId: TenantId,
  requested: number | undefined,
): { readonly ok: true; readonly seconds: number } | { readonly ok: false; readonly message: string } => {
  if (!policy.isDevTest(tenantId)) return { ok: true, seconds: requested ?? PRODUCT_DEFAULT_IDLE_SECONDS };
  if (requested === undefined) return { ok: true, seconds: DEV_TEST_MAX_IDLE_SECONDS };
  if (requested < 1 || requested > DEV_TEST_MAX_IDLE_SECONDS) {
    return { ok: false, message: `Dev/test VMs need an idle timeout between 1 and ${DEV_TEST_MAX_IDLE_SECONDS} seconds` };
  }
  return { ok: true, seconds: requested };
};
