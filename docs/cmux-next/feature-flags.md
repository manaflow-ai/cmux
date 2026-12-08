# cmux-next Feature Flags

cmux-next feature flags are backed by PlanetScale Vitess (`cmux-next-vitess`) and evaluated at the
edge by the `cmux-api` Cloudflare Worker (`cloud-api.cmux.dev` / `cloud-api-staging.cmux.dev`),
with lazy `$feature_flag_called` + `$feature/<key>` exposure forwarding to PostHog so funnels and
experiments continue working without paying PostHog for flag evaluation requests.

## Architecture

- **Source of truth (PlanetScale Vitess):** `backend/db/drizzle-mysql/0006_feature_flags.sql` and
  `backend/db/schema-mysql/index.ts` (`feature_flags`, `feature_flag_configs`,
  `feature_flag_overrides`, `feature_flag_segments`, `feature_flag_revisions`).
- **Edge evaluator (`backend/apps/api/src/feature-flags/`):**
  - `POST /v1/flags/evaluate` and `GET /v1/flags/evaluate` (strong ETag + `304`, in-isolate 30 s
    compiled snapshot cache → zero DB queries on the hot path; optional verified `Authorization:
    Bearer` authoritatively resolves `userId`, `teamId`, `email`, `emailDomain`).
  - `POST /v1/flags/exposures` forwards lazy deduped exposures to PostHog `/batch/`.
  - `/internal/v1/flags/*` operator admin API protected by `FEATURE_FLAGS_ADMIN_TOKEN`.
- **Swift client (`CmuxNextCloud/FeatureFlags/CmuxFeatureFlags.swift`):**
  - Prefetched off the critical path at launch (`AppDelegate.swift` → `AppServices.featureFlags`).
  - Cached in `UserDefaults` per channel for instant offline defaults, overridable via
    `CMUX_FEATURE_FLAGS="key=true,other=false"`.
  - Wired into `ImmersiveOnboardingState.featureFlags` (`pricingWall`, `mobileQR`, `cloud`) and
    exposed on `cmux.onboarding.state`.

## Control Plane (CLI & MCP)

Credentials: set `FEATURE_FLAGS_ADMIN_TOKEN` (or per-env `FEATURE_FLAGS_ADMIN_TOKEN_PRODUCTION` /
`_STAGING` / `_DEVELOPMENT`) in the environment or `~/.secrets/cmux-next-flags.env`.

### CLI (`scripts/cmux-flags`)

```bash
# List flags (or stale flags past reviewBy)
scripts/cmux-flags list --env prod
scripts/cmux-flags list --env prod --stale

# Rollout 0% -> 25% -> 100%
scripts/cmux-flags rollout onboarding-pricing-wall-release --env staging --percent 25 --reason "staged beta"
scripts/cmux-flags promote onboarding-pricing-wall-release --from staging --to prod --reason "staging verified"

# Subject override (dogfooding / debugging)
scripts/cmux-flags override onboarding-mobile-qr-release --env prod --subject install:inst_abc --value true --ttl 7d --reason "dogfood"

# Simulate any user/channel/version/timestamp
scripts/cmux-flags simulate --env prod --install-id inst_1 --channel nightly --platform macos --app-version 0.95.0

# Audit history and instant rollback
scripts/cmux-flags history onboarding-pricing-wall-release --env prod
scripts/cmux-flags rollback onboarding-pricing-wall-release --env prod --revision 1 --reason "revert"
```

### MCP Server (`scripts/cmux-next/flags/mcp.ts`)

Run as a stdio MCP server (`bun scripts/cmux-next/flags/mcp.ts`). Exposes `flags_list`, `flags_get`,
`flags_simulate`, `flags_history`, `flags_create`, `flags_rollout`, `flags_set_config`,
`flags_override`, `flags_unoverride`, `flags_rollback`, `flags_promote`, `flags_segment_list`, and
`flags_segment_set`. Set `CMUX_FLAGS_MCP_READONLY_PROD=1` to block production writes from MCP.
