# cmux-next Feature Flags

All `cmux-next` feature flags live **exclusively** in our own PlanetScale Vitess database
(`cmux-next-vitess`) and are evaluated at the edge by the `cmux-api` Cloudflare Worker
(`cloud-api.cmux.dev` / `cloud-api-staging.cmux.dev`).

> **Rule for agents:** Never create, query, or wire **PostHog feature flags** for `cmux-next`.
> All `cmux-next` flag definitions, rollouts, overrides, and segments go through PlanetScale
> (`scripts/cmux-flags` / `scripts/cmux-next/flags/mcp.ts` / `CmuxFeatureFlags`). PostHog is
> used strictly as a downstream analytics/funnel sink fed by our Worker bridge.

## Architecture

- **Source of truth (PlanetScale Vitess):** `backend/db/drizzle-mysql/0006_feature_flags.sql` and
  `backend/db/schema-mysql/index.ts` (`feature_flags`, `feature_flag_configs`,
  `feature_flag_overrides`, `feature_flag_segments`, `feature_flag_revisions`).
- **Edge evaluator & analytics bridge (`backend/apps/api/src/feature-flags/`):**
  - `POST /v1/flags/evaluate` and `GET /v1/flags/evaluate` (strong ETag + `304`, in-isolate 5 s
    compiled snapshot cache → zero DB queries on the hot path; optional verified `Authorization:
    Bearer` authoritatively resolves `userId`, `teamId`, `email`, `emailDomain`).
  - `POST /v1/flags/exposures` forwards lazy deduped `$feature_flag_called` exposures (plus
    `$identify` when signed in) to PostHog `/batch/` and emits structured logs to Axiom.
  - `POST /v1/flags/events` accepts closed-schema onboarding funnel events (`onboarding_started`,
    `onboarding_stage_viewed`, `onboarding_cta_clicked`, `onboarding_finished`), enriched with
    `$feature/<key>`, `$active_feature_flags`, `crash_install_id`, `commit`, and verified
    `user_id` (`$identify` stitches anonymous `inst_*` to `user_*`), forwarded to PostHog + Axiom.
  - `/internal/v1/flags/*` operator admin API protected by `FEATURE_FLAGS_ADMIN_TOKEN`; every
    mutation emits a structured `feature_flags.admin.mutation` log to Axiom.
- **Swift client (`CmuxNextCloud/FeatureFlags/CmuxFeatureFlags.swift`):**
  - Prefetched off the critical path at launch (`AppDelegate.swift` → `AppServices.featureFlags`).
  - Cached in `UserDefaults` per channel for instant offline defaults, overridable via
    `CMUX_FEATURE_FLAGS="key=true,other=false"`.
  - Synced automatically into `CrashReporter.setFeatureFlags(_:)` (`CmuxNextCrashReporting`) so
    every Sentry crash, hang, and non-fatal carries `contexts.flags.values` (Suspect Flags),
    `feature_flags_env`, Scope-persisted KSCrash context, and `feature_flag` change breadcrumbs.
  - Wired into `ImmersiveOnboardingState.featureFlags` (`pricingWall`, `mobileQR`, `cloud`) and
    exposed on `cmux.onboarding.state`.

## Cross-System Correlation Keys

| System | Flag Field | Install / User Join Keys |
| --- | --- | --- |
| **Sentry** | `contexts.flags.values` + `feature_flags_env` tag + `feature_flag` breadcrumbs | `tags.install` (`CrashReportIdentity.installID`), `tags.commit` |
| **PostHog** | `$feature/<key>`, `$active_feature_flags`, `$feature_flag_called` | `distinct_id` (`user_*` when signed in + `$identify` from `inst_*`), `crash_install_id`, `install_id`, `commit` |
| **Axiom** (`cmux-api-*-logs`) | `feature_flags.{admin.mutation,evaluate,exposure,event,posthog.forward_failed}` | `crash_install_id`, `install_id`, `commit`, `active_flags`, `authenticated` |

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
