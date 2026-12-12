// Runs once before any test module loads (see bunfig.toml `[test].preload`).
//
// `@/app/env` builds its `env` object from `process.env` at module-load time
// via t3-env's createEnv. bun runs every test file in one process, so whichever
// test file first imports `@/app/env` (directly or through a route) freezes
// those values for the whole run. That made env-dependent suites order-dependent
// and flaky in CI. Pinning the deterministic test env here, before any import,
// removes the ordering dependency. Individual suites may still override these
// at their own top level.
process.env.SKIP_ENV_VALIDATION = "1";
// Billing analytics has a production key/host fallback. Mark every Bun test
// process so the analytics transport fails closed before any test module loads.
process.env.CMUX_ANALYTICS_TEST_MODE = "1";
// Also replace the fallback credentials and host. This protects analytics
// senders that do not yet use the module-level test guard.
process.env.POSTHOG_PROJECT_KEY = "phc_test_only";
process.env.POSTHOG_HOST = "https://127.0.0.1:1";
process.env.RESEND_API_KEY ??= "re_test";
process.env.STRIPE_FOUNDERS_WEBHOOK_SECRET ??= "whsec_founders_test";
process.env.CMUX_FEEDBACK_FROM_EMAIL ??= "founders@cmux.com";
process.env.CMUX_FEEDBACK_RATE_LIMIT_ID ??= "feedback-test";
process.env.CMUX_FEEDBACK_TRACKER_URL ??= "https://feedback-tracker.test/api/feedback";
process.env.CMUX_FEEDBACK_TRACKER_API_KEY ??= "tracker-test-key";
process.env.STACK_SECRET_SERVER_KEY ??= "stack-secret";
process.env.NEXT_PUBLIC_STACK_PROJECT_ID ??= "00000000-0000-4000-8000-000000000000";
process.env.NEXT_PUBLIC_STACK_PUBLISHABLE_CLIENT_KEY ??= "test-publishable-client-key";
process.env.SLACK_ENTERPRISE_WEBHOOK_URL ??= "https://slack.test/enterprise";
process.env.SUBROUTER_STACK_TENANT_DELETE_TOKEN ??=
  "0123456789abcdef0123456789abcdef-test";
