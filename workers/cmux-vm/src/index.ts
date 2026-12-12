/**
 * Cloudflare Worker entry. Secrets arrive as Worker secrets and are wrapped in
 * Redacted immediately; they are never logged or returned.
 */
import { Effect, Layer, Redacted } from "effect";
import { setCloudCreatorRule } from "./domain/principal.ts";
import { makeWebHandler } from "./app.ts";
import { stackLayers } from "./auth/credentials.ts";
import { ciTrustLayer, parseCiTrust } from "./auth/ci-trust.ts";
import { parseServiceKeys, serviceKeysLayer } from "./auth/service-keys.ts";
import { checkSchema, makeSchemaGate } from "./db/schema-check.ts";
import { hyperdriveSqlLayer, withRequestConnection } from "./db/sql.ts";
import { parseDbFault, withDbFault } from "./db/fault.ts";
import { sqlStoresLayer } from "./db/stores.ts";
import type { TenantLimitsObject } from "./limits/durable-object.ts";
import type { PausedReplicaObject } from "./replica/durable-object.ts";
import { durableObjectReplicaLayer } from "./replica/store.ts";
import { durableObjectLimitsLayer } from "./limits/service.ts";
import { durableObjectCreateAdmission, parseCreateAdmission, parseInternalBackground, PROVIDER_CREATE_QUEUE_NAME } from "./limits/create-admission.ts";
import { CREATE_QUEUE_READ_PATH, handleCreateQueueRead } from "./handlers/create-queue-read.ts";
import { parseEnvironment, parseTenantList, parseVmQuotas, tenantPolicyLayer, withCiTeamQuotas } from "./policy.ts";
import { parseHttpsProxyOrigins } from "./network-origin.ts";
import { entitlementsFromPolicyLayer } from "./proofs/tenant-may-create.ts";
import { upstreamLayer } from "./upstream/live.ts";
import { parseCustomerNetwork } from "./upstream/live-create.ts";
import { vmImagesLayer } from "./upstream/live-images.ts";
import { sqlSnapshotStoreLayer } from "./db/snapshots.ts";
import { sqlApiKeyAdminStoreLayer } from "./db/api-keys.ts";
import { sqlAgentStoreLayer } from "./db/agents.ts";
import { stackTeamAdminLayer } from "./auth/team-admin.ts";
import { upstreamSnapshotsLayer } from "./upstream/live-snapshots.ts";
import { upstreamTerminalsLayer } from "./upstream/live-terminals.ts";
import { sqlMeshStoreLayer } from "./db/mesh.ts";
import { meshConfigLayer, parseMeshExperiment, parseReceiverPolicyLease } from "./mesh/config.ts";
import { upstreamMeshLayer } from "./upstream/live-mesh.ts";
import { sqlMembershipCacheLayer, sqlWebhookDeliveryStoreLayer } from "./db/identity.ts";
import { deletedVmIds, recordedVmIds, sweepableTunnelDevices } from "./db/orphans.ts";
import { sweepOrphanTunnels, sweepOrphanVms } from "./upstream/orphan-sweep.ts";
import { addressCensus, censusLogLines, parseDefaultNetworkAddresses } from "./upstream/address-census.ts";
import { parseAddressReserve } from "./limits/address-reserve.ts";
import { sweepIdleVms } from "./upstream/idle-sweep.ts";
import { parseAddressRelease, releasePausedAddresses } from "./upstream/address-release.ts";
import { clearNetworkHeld, memberNetworks } from "./db/address-release.ts";
import { cronPlan } from "./cron-plan.ts";
import type { DeferringHandler } from "./after-response.ts";

/** The per-tenant counters Durable Object; wrangler binds it as TENANT_LIMITS. */
export { TenantLimitsObject } from "./limits/durable-object.ts";
/** The per-VM paused-read replica (RFD 0144 piece 2); wrangler binds it as PAUSED_REPLICAS. */
export { PausedReplicaObject } from "./replica/durable-object.ts";

export interface Env {
  /** Approved service boot images; provider snapshot ids stay server-side. Default: none. */
  readonly VM_BOOT_IMAGES?: string;
  /** JSON array of exact HTTPS origins approved for creation-time proxies. Default: none. */
  readonly VM_HTTPS_PROXY_ORIGINS?: string;
  readonly HYPERDRIVE: Hyperdrive;
  readonly UPSTREAM_API_URL: string;
  readonly UPSTREAM_API_KEY: string;
  readonly STACK_API_URL: string;
  readonly STACK_PROJECT_ID: string;
  readonly STACK_SECRET_SERVER_KEY: string;
  readonly TENANT_LIMITS: DurableObjectNamespace<TenantLimitsObject>;
  readonly PAUSED_REPLICAS: DurableObjectNamespace<PausedReplicaObject>;
  /** local, preview, staging or production; anything else counts as production. */
  readonly ENVIRONMENT?: string;
  /** "off" restores the team-wide rule for Cloud machines (domain/principal.ts reachesCloudResource); unset keeps the creator rule. */
  readonly CMUX_VM_CLOUD_CREATOR_RULE?: string;
  /** Production tenants (Stack team ids) treated as dev/test: comma or space separated. */
  readonly DEV_TEST_TENANT_IDS?: string;
  /** The manaflow-team flag (cx-b4h.16): Stack team ids entitled without billing; comma or space separated. */
  readonly MANAFLOW_TEAM_TENANT_IDS?: string;
  /** Service key ids (CMUX_VM_SERVICE_KEYS `id`) whose requests are entitled for the team they act for; comma or space separated. */
  readonly CMUX_VM_ENTITLED_SERVICE_IDS?: string;
  /** Service key ids whose image creates boot the image's large snapshot when they ask for exactly its size; comma or space separated. Default: none. */
  readonly CMUX_VM_SIZED_IMAGE_SERVICE_IDS?: string;
  /** Service key ids whose creates send no provider read before the create; comma or space separated. Default: none. */
  readonly CMUX_VM_CREATE_NO_READS_SERVICE_IDS?: string;
  /** JSON object of Stack team id to live VM limit, overriding the default. */
  readonly TENANT_VM_QUOTAS?: string;
  /** Mesh experiment (cx-0op): "1" turns it on for the tenants in CMUX_VM_MESH_TENANT_IDS; anything else is off. */
  readonly CMUX_VM_MESH_EXPERIMENT?: string;
  /** Stack team ids allowed into the mesh experiment: comma or space separated. */
  readonly CMUX_VM_MESH_TENANT_IDS?: string;
  /** Service key ids (CMUX_VM_SERVICE_KEYS `id`) that have the mesh experiment for every team they act for, when CMUX_VM_MESH_EXPERIMENT is "1". */
  readonly CMUX_VM_MESH_SERVICE_IDS?: string;
  /** Receiving-policy lease in ms (1000..120000, default 30000); raise it only once every VM runs a receiver from cmux#35467 or later. */
  readonly CMUX_VM_RECEIVER_POLICY_LEASE_MS?: string;
  /** Stack Auth webhook signing secret (whsec_...); optional, the webhook answers 503 without it (G1, cx-0op.6). */
  readonly STACK_WEBHOOK_SECRET?: string;
  /** The commit this Worker was deployed from (scripts/deploy.sh `--var COMMIT_SHA:$GITHUB_SHA`); /healthz names it. */
  readonly COMMIT_SHA?: string;
  /** Service keys (cx-b4h.13): JSON array of { id, sha256, scopes, labels, teams? }; hashes only. See src/auth/service-keys.ts. */
  readonly CMUX_VM_SERVICE_KEYS?: string;
  /** JSON object of service key id to extra scopes, limited to acl:read and acl:write. See src/auth/service-keys.ts. */
  readonly CMUX_VM_SERVICE_KEY_SCOPE_GRANTS?: string;
  /** GitHub Actions jobs trusted by their OIDC token, a JSON array of trust rows (no secret). See src/auth/ci-trust.ts. */
  readonly CMUX_VM_CI_TRUST?: string;
  /** Team keys: a JSON array of { id, team, sha256[], scopes, labels, maxVms, maxUsdPerHour }; hashes only. See src/auth/team-keys.ts. */
  readonly CMUX_VM_TEAM_KEYS?: string;
  /** Provider creates in flight per environment; the rest queue (src/limits/create-admission.ts). Default 3 (measured); "none" turns the queue off. */
  readonly PROVIDER_CREATE_CONCURRENCY?: string;
  /** "adaptive": the create limit is learned between PROVIDER_CREATE_FLOOR and PROVIDER_CREATE_CEILING, starting at PROVIDER_CREATE_CONCURRENCY (limits/create-admission.ts AdaptiveSettings). Unset or "fixed": the fixed cap. */
  readonly PROVIDER_CREATE_ADMISSION?: string;
  /** Adaptive only: the limit's floor (default 3), its ceiling (default 24) and how many creates past their soft deadline stop counting (default twice the ceiling). */
  readonly PROVIDER_CREATE_FLOOR?: string;
  readonly PROVIDER_CREATE_CEILING?: string;
  readonly PROVIDER_CREATE_SLOW_LANE?: string;
  /** Slots for a person's start beside the create slots (limits/create-admission.ts startSlots); unset or 0 is off. */
  readonly PROVIDER_START_SLOTS?: string;
  /** The longest a create waits in that queue before a retryable 503, in ms (0..120000). Default 25000 (the platform's 270 s create budget less 245 s of create work). */
  readonly PROVIDER_CREATE_QUEUE_WAIT_MS?: string;
  /** Usable addresses of a provider network every VM outside a listed private network shares (src/upstream/address-census.ts). Unset: none is assumed, and the address reserve has nothing to keep. */
  readonly PROVIDER_DEFAULT_NETWORK_ADDRESSES?: string;
  /** The share (0..0.9) of that default network kept for customers: ours and spares may not take it (src/limits/address-reserve.ts). Default 0.2; "0" turns it off. */
  readonly CUSTOMER_ADDRESS_RESERVE?: string;
  /** RFD 0250: a provider network id (a /20 made ahead) every customer create joins; mesh creates keep their mesh's. Unset: off. */
  readonly CMUX_VM_CUSTOMER_NETWORK?: string;
  /** "1": MANAFLOW_TEAM_TENANT_IDS tenants' creates and starts queue as background, keeping the provider create queue's last slot for customers (limits/create-admission.ts). Unset: off. */
  readonly INTERNAL_CREATES_BACKGROUND?: string;
  /** Staging only: the database fault switch, off unless set (src/db/fault.ts). Every other environment ignores it. */
  readonly CMUX_VM_DB_FAULT?: string;
  /** RFD 0250 paused-VM address release (src/upstream/address-release.ts): unset or "off" is off; "reattach" re-attaches only; minutes (>= 5) also releases mesh VMs paused that long. */
  readonly CMUX_VM_ADDRESS_RELEASE?: string;
}

const liveServices = (env: Env) => {
  setCloudCreatorRule(env.CMUX_VM_CLOUD_CREATOR_RULE !== "off");
  const sql = withDbFault(
    hyperdriveSqlLayer(env.HYPERDRIVE.connectionString),
    parseDbFault(env.CMUX_VM_DB_FAULT, parseEnvironment(env.ENVIRONMENT)),
  );
  const policy = tenantPolicyLayer({
    httpsProxyOrigins: parseHttpsProxyOrigins(env.VM_HTTPS_PROXY_ORIGINS),
    environment: parseEnvironment(env.ENVIRONMENT),
    devTestTenantIds: parseTenantList(env.DEV_TEST_TENANT_IDS),
    manaflowTenantIds: parseTenantList(env.MANAFLOW_TEAM_TENANT_IDS),
    entitledServiceIds: parseTenantList(env.CMUX_VM_ENTITLED_SERVICE_IDS),
    sizedImageServiceIds: parseTenantList(env.CMUX_VM_SIZED_IMAGE_SERVICE_IDS),
    createNoReadsServiceIds: parseTenantList(env.CMUX_VM_CREATE_NO_READS_SERVICE_IDS),
    vmQuotas: withCiTeamQuotas(parseVmQuotas(env.TENANT_VM_QUOTAS), parseCiTrust(env.CMUX_VM_CI_TRUST).rows),
  });
  return Layer.mergeAll(
    // Snapshot rows and API key management (slice S3a) share the request's connection with the other stores.
    Layer.mergeAll(sqlStoresLayer, sqlSnapshotStoreLayer, sqlApiKeyAdminStoreLayer, sqlAgentStoreLayer, sqlMeshStoreLayer, sqlWebhookDeliveryStoreLayer).pipe(
      Layer.provide(sql),
    ),
    policy,
    vmImagesLayer(env.VM_BOOT_IMAGES),
    serviceKeysLayer(env.CMUX_VM_SERVICE_KEYS, env.CMUX_VM_SERVICE_KEY_SCOPE_GRANTS, env.CMUX_VM_TEAM_KEYS),
    ciTrustLayer(env.CMUX_VM_CI_TRUST),
    // TODO(cx-b4h, owner: Lawrence Chen): the real billing source; see Entitlements.
    entitlementsFromPolicyLayer.pipe(Layer.provide(policy)),
    durableObjectLimitsLayer(env.TENANT_LIMITS),
    durableObjectReplicaLayer(env.PAUSED_REPLICAS),
    upstreamLayer({ baseUrl: env.UPSTREAM_API_URL, apiKey: env.UPSTREAM_API_KEY, environment: parseEnvironment(env.ENVIRONMENT), ...createAdmissionOf(env), ...customerNetworkOf(env) }),
    // The shared positive membership cache (mesh M4) lives in Postgres, so the webhook revokes it for every isolate.
    Layer.provideMerge(
      stackLayers({
        apiUrl: env.STACK_API_URL,
        projectId: env.STACK_PROJECT_ID,
        serverKey: Redacted.make(env.STACK_SECRET_SERVER_KEY),
      }),
      sqlMembershipCacheLayer.pipe(Layer.provide(sql)),
    ),
    s3aServices(env),
    meshServices(env),
    stackTeamAdminLayer({
      apiUrl: env.STACK_API_URL,
      projectId: env.STACK_PROJECT_ID,
      serverKey: Redacted.make(env.STACK_SECRET_SERVER_KEY),
    }),
  );
};

const createAdmissionSettingsOf = (env: Env) =>
  parseCreateAdmission(env.PROVIDER_CREATE_CONCURRENCY, env.PROVIDER_CREATE_QUEUE_WAIT_MS, env.PROVIDER_START_SLOTS, env.PROVIDER_CREATE_ADMISSION, env.PROVIDER_CREATE_FLOOR, env.PROVIDER_CREATE_CEILING, env.PROVIDER_CREATE_SLOW_LANE);

/** The environment's one provider create queue (limits/create-admission.ts), unless PROVIDER_CREATE_CONCURRENCY is "none". */
const createAdmissionOf = (env: Env) => {
  const settings = createAdmissionSettingsOf(env);
  if (settings === null) return {};
  const namespace = env.TENANT_LIMITS;
  const reserve = { internalTenants: new Set(parseTenantList(env.MANAFLOW_TEAM_TENANT_IDS)), ratio: parseAddressReserve(env.CUSTOMER_ADDRESS_RESERVE), internalBackground: parseInternalBackground(env.INTERNAL_CREATES_BACKGROUND) };
  return { createAdmission: durableObjectCreateAdmission(() => namespace.get(namespace.idFromName(PROVIDER_CREATE_QUEUE_NAME)), settings, reserve) };
};

/** RFD 0250: customer creates join CMUX_VM_CUSTOMER_NETWORK; MANAFLOW_TEAM_TENANT_IDS tenants' do not. Unset: off. */
const customerNetworkOf = (env: Env) => {
  const id = parseCustomerNetwork(env.CMUX_VM_CUSTOMER_NETWORK);
  return id === null ? {} : { customerNetwork: { id, internalTenants: new Set(parseTenantList(env.MANAFLOW_TEAM_TENANT_IDS)) } };
};

/** The provider snapshot and terminal clients (slice S3a). */
const s3aServices = (env: Env) => {
  const upstream = { baseUrl: env.UPSTREAM_API_URL, apiKey: env.UPSTREAM_API_KEY, environment: parseEnvironment(env.ENVIRONMENT) };
  return Layer.mergeAll(upstreamSnapshotsLayer(upstream), upstreamTerminalsLayer(upstream));
};

/** The mesh experiment's provider client and its gate (off unless both vars say otherwise). */
const meshServices = (env: Env) =>
  Layer.mergeAll(
    upstreamMeshLayer({ baseUrl: env.UPSTREAM_API_URL, apiKey: env.UPSTREAM_API_KEY, environment: parseEnvironment(env.ENVIRONMENT) }),
    meshConfigLayer({
      experiment: parseMeshExperiment(env.CMUX_VM_MESH_EXPERIMENT),
      tenantIds: parseTenantList(env.CMUX_VM_MESH_TENANT_IDS),
      serviceIds: parseTenantList(env.CMUX_VM_MESH_SERVICE_IDS),
      budgets: { receiverPolicyLeaseMs: parseReceiverPolicyLease(env.CMUX_VM_RECEIVER_POLICY_LEASE_MS) },
      reattachAddresses: parseAddressRelease(env.CMUX_VM_ADDRESS_RELEASE).reattach,
    }),
  );

interface Served {
  /** Answers one request; `defer` (waitUntil) keeps it alive for the work it does after answering (its audit rows). */
  readonly handler: DeferringHandler;
  /** One agent reaper run, or nothing when the service is not configured, its schema is not applied, or the environment does not reap (src/cron-plan.ts). */
  readonly reap: () => Promise<void>;
  /** One run of the orphan sweeps this environment runs (src/cron-plan.ts), or nothing when the schema is not applied. */
  readonly sweep: () => Promise<void>;
}

let cached: ({ readonly env: Env } & Served) | undefined;

/** A missing secret or binding answers 503 instead of crashing every request. */
const notConfigured = (): Promise<Response> =>
  Promise.resolve(
    Response.json({ _tag: "ServiceUnavailable", message: "The cmux VM service is not configured" }, { status: 503 }),
  );

const unconfigured: Served = { handler: notConfigured, reap: () => Promise.resolve(), sweep: () => Promise.resolve() };

/**
 * One cron run of the orphan sweeps (src/upstream/orphan-sweep.ts) this environment runs (src/cron-plan.ts): provider
 * VMs no ownership row protects, and device tunnels nothing can use. Each is its own run, so a failure of one never
 * skips the other.
 */
const runOrphanSweep = async (env: Env) => {
  const plan = cronPlan(env.ENVIRONMENT);
  const addressMode = parseAddressRelease(env.CMUX_VM_ADDRESS_RELEASE);
  if (!plan.sweepVms && !plan.sweepTunnels && !plan.sweepIdleVms && !(plan.addressRelease && addressMode.reattach)) return;
  const config = { baseUrl: env.UPSTREAM_API_URL, apiKey: Redacted.make(env.UPSTREAM_API_KEY), environment: parseEnvironment(env.ENVIRONMENT) };
  const tunnels = !plan.sweepTunnels
    ? Promise.resolve()
    : Effect.runPromise(
      withRequestConnection(sweepOrphanTunnels(config, { dryRun: false, sweepable: sweepableTunnelDevices })).pipe(
        Effect.provide(hyperdriveSqlLayer(env.HYPERDRIVE.connectionString)),
      ),
    ).then(
      (report) => {
        if (report.orphans.length > 0 || report.skipped.length > 0) {
          console.log(JSON.stringify({
            event: "cmux_vm_tunnel_sweep", listed: report.listed, orphans: report.orphans.length, skipped: report.skipped,
            deleted: report.deleted, failed: report.failed,
          }));
        }
      },
      () => console.error(JSON.stringify({ event: "cmux_vm_tunnel_sweep_failed" })),
    );
  // Staging VMs paused or stopped for 24 h, every tenant (src/upstream/idle-sweep.ts); provider calls only, no database.
  const idle = !plan.sweepIdleVms
    ? Promise.resolve()
    : Effect.runPromise(sweepIdleVms(config, { nowMs: Date.now(), dryRun: false })).then(
      (report) => {
        if (report.idle.length > 0 || !report.complete) {
          console.log(JSON.stringify({
            event: "cmux_vm_idle_sweep", listed: report.listed, complete: report.complete, idle: report.idle.length,
            deleted: report.deleted, kept: report.kept, failed: report.failed,
          }));
        }
      },
      () => console.error(JSON.stringify({ event: "cmux_vm_idle_sweep_failed" })),
    );
  // RFD 0250: long-paused mesh VMs give their private-network address back; running ones that lost it get it back.
  const addresses = !plan.addressRelease || !addressMode.reattach
    ? Promise.resolve()
    : Effect.runPromise(
      withRequestConnection(releasePausedAddresses(config, { nowMs: Date.now(), mode: addressMode, members: memberNetworks,
        beforeRelease: (vm) => clearNetworkHeld(vm.tenant, vm.cmuxId), dryRun: false })).pipe(
        Effect.provide(hyperdriveSqlLayer(env.HYPERDRIVE.connectionString)),
      ),
    ).then(
      (report) => {
        if (report.candidates.length > 0 || report.healed.length > 0 || report.failed.length > 0 || !report.complete) {
          console.log(JSON.stringify({
            event: "cmux_vm_address_release", listed: report.listed, complete: report.complete, candidates: report.candidates.length,
            released: report.released.length, kept: report.kept.length, healed: report.healed.length, failed: report.failed.length,
          }));
        }
      },
      () => console.error(JSON.stringify({ event: "cmux_vm_address_release_failed" })),
    );
  try {
    if (!plan.sweepVms) return;
    const report = await Effect.runPromise(
      withRequestConnection(sweepOrphanVms(config, { nowMs: Date.now(), dryRun: false, recorded: recordedVmIds, deletedRows: deletedVmIds })).pipe(
        Effect.provide(hyperdriveSqlLayer(env.HYPERDRIVE.connectionString)),
      ),
    );
    if (report.orphans.length > 0 || !report.complete) {
      console.log(JSON.stringify({
        event: "cmux_vm_orphan_sweep", listed: report.listed, complete: report.complete, orphans: report.orphans.length,
        deleted_row: report.orphans.filter((vm) => vm.reason === "deleted_row").length, deleted: report.deleted, failed: report.failed,
      }));
    }
  } finally {
    await tunnels;
    await idle;
    await addresses;
  }
};

/**
 * One address census (src/upstream/address-census.ts) where the cron plan runs it: provider reads only, no database,
 * so it runs even when the schema gate holds the sweeps. Logs `cmux_vm_address_census` every pass and
 * `cmux_vm_address_alert` per network at 80% or more, and keeps the census in the provider create queue's object.
 */
const runAddressCensus = async (env: Env) => {
  if (!cronPlan(env.ENVIRONMENT).census || !env.UPSTREAM_API_KEY) return;
  const environment = parseEnvironment(env.ENVIRONMENT);
  const config = { baseUrl: env.UPSTREAM_API_URL, apiKey: Redacted.make(env.UPSTREAM_API_KEY), environment };
  const defaultNetworkAddresses = parseDefaultNetworkAddresses(env.PROVIDER_DEFAULT_NETWORK_ADDRESSES);
  const census = await Effect.runPromise(addressCensus(config, {
    nowMs: Date.now(), internalTenants: parseTenantList(env.MANAFLOW_TEAM_TENANT_IDS), ...(defaultNetworkAddresses === undefined ? {} : { defaultNetworkAddresses }),
  }));
  for (const { level, line } of censusLogLines(census, environment)) console[level](line);
  if (env.TENANT_LIMITS) {
    const queue = env.TENANT_LIMITS.get(env.TENANT_LIMITS.idFromName(PROVIDER_CREATE_QUEUE_NAME));
    await queue.recordAddressCensus(census);
  }
};

const makeServed = (env: Env): Served => {
  try {
    if (!env.HYPERDRIVE || !env.TENANT_LIMITS || !env.PAUSED_REPLICAS || !env.UPSTREAM_API_KEY || !env.STACK_PROJECT_ID || !env.STACK_SECRET_SERVER_KEY) {
      return unconfigured;
    }
    const secret = env.STACK_WEBHOOK_SECRET?.trim();
    const { handler, reap } = makeWebHandler(liveServices(env), {
      perRequest: withRequestConnection,
      perWebhook: withRequestConnection,
      ...(secret === undefined || secret.length === 0 ? {} : { stackWebhookSecret: Redacted.make(secret) }),
    });
    // A deploy must never run ahead of its migration: 503 "schema not applied" until the tables this build needs exist.
    const check = () => Effect.runPromise(Effect.provide(checkSchema, hyperdriveSqlLayer(env.HYPERDRIVE.connectionString)));
    return {
      handler: makeSchemaGate(check, (incoming, defer) => handler(incoming, defer)),
      // The reaper deletes VMs: it runs only against the schema this build was written for.
      reap: async () => {
        if (!cronPlan(env.ENVIRONMENT).reap) return;
        const problems = await check();
        if (problems.length > 0) {
          console.error(JSON.stringify({ event: "cmux_vm_reaper_skipped", reason: "schema", problems }));
          return;
        }
        await reap();
      },
      // The sweep deletes VMs too: same schema gate as the reaper.
      sweep: async () => {
        const problems = await check();
        if (problems.length > 0) {
          console.error(JSON.stringify({ event: "cmux_vm_orphan_sweep_skipped", reason: "schema", problems }));
          return;
        }
        await runOrphanSweep(env);
      },
    };
  } catch {
    console.error("cmux-vm configuration invalid");
    return unconfigured;
  }
};

const served = (env: Env): Served => {
  if (cached === undefined || cached.env !== env) cached = { env, ...makeServed(env) };
  return cached;
};

/**
 * /healthz names the commit it serves in `x-cmux-commit`, so NOW's cloud_deploy_gate can pair the live Worker with a
 * journey verdict on that same commit (cmuxterm-hq goals/cloud-deploy-checked.md). No commit set: no header.
 */
export const withCommit = (response: Response, env: Pick<Env, "COMMIT_SHA">): Response => {
  const commit = env.COMMIT_SHA ?? "";
  if (!/^[0-9a-f]{40}$/.test(commit)) return response;
  const named = new Response(response.body, response);
  named.headers.set("x-cmux-commit", commit);
  return named;
};

/** The operator read of the provider create queue (handlers/create-queue-read.ts); platform-wide service keys only. */
const readCreateQueue = (request: Request, env: Env): Promise<Response> => {
  const namespace = env.TENANT_LIMITS;
  const queue = () => namespace.get(namespace.idFromName(PROVIDER_CREATE_QUEUE_NAME));
  return handleCreateQueueRead(request, {
    serviceKeys: parseServiceKeys(env.CMUX_VM_SERVICE_KEYS).keys,
    settings: createAdmissionSettingsOf(env),
    read: () => queue().readCreateQueue(),
    addresses: () => queue().addressCensus(),
    now: () => Date.now(),
  });
};

export default {
  async fetch(request: Request, env: Env, context: ExecutionContext): Promise<Response> {
    if (new URL(request.url).pathname === CREATE_QUEUE_READ_PATH) return readCreateQueue(request, env);
    const response = await served(env).handler(request, (work) => context.waitUntil(work));
    return new URL(request.url).pathname === "/healthz" ? withCommit(response, env) : response;
  },
  /** Cron (wrangler.jsonc triggers): the agent reaper, the orphan sweep and the address census. */
  scheduled(_controller: ScheduledController, env: Env, context: ExecutionContext): void {
    context.waitUntil(
      served(env)
        .reap()
        .catch(() => console.error(JSON.stringify({ event: "cmux_vm_reaper_failed" }))),
    );
    context.waitUntil(
      served(env)
        .sweep()
        .catch(() => console.error(JSON.stringify({ event: "cmux_vm_orphan_sweep_failed" }))),
    );
    context.waitUntil(runAddressCensus(env).catch(() => console.error(JSON.stringify({ event: "cmux_vm_address_census_failed" }))));
  },
} satisfies ExportedHandler<Env>;
