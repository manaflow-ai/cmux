/**
 * Wire and persisted names of the account gateway. Each value is read by a
 * deployment, an upstream server, a client, or a stored row, so it keeps its
 * exact spelling until the other side accepts a neutral one. Code refers to
 * these constants instead of repeating the strings.
 *
 * Also wire but not expressible here: the `app/api/<name>/` route folder
 * (Next.js derives the public path from it), the keys in `app/env.ts` and
 * `.env.example`, and applied migrations under `db/migrations/`.
 */
/** Deployment environment variables. */
export const GATEWAY_ENV = {
  hostedUrl: "SUBROUTER_HOSTED_URL",
  stackTenantDeleteToken: "SUBROUTER_STACK_TENANT_DELETE_TOKEN",
  stackAuthTimeoutMs: "SUBROUTER_STACK_AUTH_TIMEOUT_MS",
  legacyBaseUrl: "SUBROUTER_BASE_URL",
  legacyAdminToken: "SUBROUTER_ADMIN_TOKEN",
  removedEnforceStackPermissions: "SUBROUTER_ENFORCE_STACK_PERMISSIONS",
  removedAllowedTeamIds: "SUBROUTER_ALLOWED_TEAM_IDS",
} as const;

/** HTTP headers sent to the hosted gateway. */
export const GATEWAY_HEADER = {
  stackControlToken: "x-subrouter-stack-control-token",
  tenantDeleteToken: "x-subrouter-tenant-delete-token",
} as const;

/** Upstream path prefix on the hosted gateway. */
export const GATEWAY_UPSTREAM_PREFIX = "/_subrouter" as const;

/** Public route paths this app serves (see the route folder note above). */
export const GATEWAY_API_PREFIX = "/api/subrouter";
export const GATEWAY_LEGACY_DASHBOARD_PATH = "/dashboard/subrouter";

/** Legacy service origin, production only. */
export const GATEWAY_LEGACY_ORIGIN = "https://subrouter.cmux.dev";

/** Persisted CLI auth client ID (`vault_cli_auth` rows, a DB check). */
export const GATEWAY_CLI_CLIENT_ID = "subrouter";

/** DB table, index and column names (applied migrations). */
export const GATEWAY_DB = {
  tenantsTable: "subrouter_tenants",
  tenantsTenantIdUnique: "subrouter_tenants_tenant_id_unique",
  legacyRetiredTenantIdsColumn: "legacy_subrouter_retired_tenant_ids",
  hostedDeletedTeamIdsColumn: "hosted_subrouter_deleted_team_ids",
} as const;

/** Persisted or client-visible codes. */
export const GATEWAY_CODE = {
  deletionStage: "hosted_subrouter",
  migrationPending: "subrouter_migration_pending",
  authFlow: "subrouter_request",
  cliConfigKey: "subrouter",
} as const;
