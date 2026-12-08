/**
 * What the Worker's cron (wrangler.jsonc triggers, every 5 minutes in preview, staging and production) runs in each
 * environment, by the exact configured ENVIRONMENT (parseEnvironment reads a missing or unknown one as production, so
 * this never does).
 *
 *  - The tunnel sweep (src/upstream/orphan-sweep.ts) runs wherever the VM API runs: a revoke's 200 is final because
 *    this sweep deletes any device tunnel that lands after it. It deletes only on its own database's positive record
 *    (an attempt resolved, or an intent revoked, for that tenant and device), and device ids are fresh per create, so
 *    preview Workers, which share the environment name "preview" and its slugs, never delete one another's tunnels.
 *  - The VM sweep deletes VMs no ownership row records, the absence of a row: in preview another Worker's VM has no
 *    row here, so it runs only where one Worker owns the environment (staging and production).
 *  - The agent reaper runs in staging and production, as before the preview cron existed.
 *  - The idle sweep (src/upstream/idle-sweep.ts) deletes VMs paused or stopped for 24 h, in every tenant: staging only,
 *    where every VM is a test machine. Never production, where a user's paused machine is kept; never preview, whose
 *    Workers share one environment's slugs.
 *  - The address census (src/upstream/address-census.ts) reads only, and runs where one Worker owns the environment's
 *    provider key (staging and production): it logs the account's address use and alerts at 80% of any network.
 *  - The address release (src/upstream/address-release.ts, RFD 0250) detaches long-paused mesh VMs from their private
 *    network and re-attaches running ones that lost it: staging and production, where one Worker owns the provider key
 *    and the mesh rows. It does nothing until CMUX_VM_ADDRESS_RELEASE turns it on.
 */
export interface CronPlan {
  readonly reap: boolean;
  readonly sweepVms: boolean;
  readonly sweepTunnels: boolean;
  readonly sweepIdleVms: boolean;
  readonly census: boolean;
  readonly addressRelease: boolean;
}

export const cronPlan = (environment: string | undefined): CronPlan => {
  switch (environment) {
    case "staging":
      return { reap: true, sweepVms: true, sweepTunnels: true, sweepIdleVms: true, census: true, addressRelease: true };
    case "production":
      return { reap: true, sweepVms: true, sweepTunnels: true, sweepIdleVms: false, census: true, addressRelease: true };
    case "preview":
      return { reap: false, sweepVms: false, sweepTunnels: true, sweepIdleVms: false, census: false, addressRelease: false };
    default:
      return { reap: false, sweepVms: false, sweepTunnels: false, sweepIdleVms: false, census: false, addressRelease: false };
  }
};
