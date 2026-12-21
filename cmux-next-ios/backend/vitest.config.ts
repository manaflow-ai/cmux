import { cloudflareTest } from "@cloudflare/vitest-pool-workers"
import { exportJWK, generateKeyPair } from "jose"
import { readdirSync, readFileSync } from "node:fs"
import { dirname, join } from "node:path"
import { fileURLToPath } from "node:url"
import { defineConfig } from "vitest/config"
import { tmpdir } from "node:os"
import { unstable_readConfig } from "wrangler"

// workerd's SQLite writes its temp files to SQLITE_TMPDIR, else TMPDIR, else /var/tmp: on a runner whose /var/tmp was
// unlinked that failed Durable Object writes with SQLITE_CANTOPEN (backend/apps/api/vitest.config.ts has the runs).
process.env.SQLITE_TMPDIR ||= process.env.RUNNER_TEMP || tmpdir()

// Test-only fake Stack signing key: its JWKS replaces Stack's published keys when ENVIRONMENT=test.
const stack = await generateKeyPair("ES256", { extractable: true })
const stackPublic = { ...(await exportJWK(stack.publicKey)), kid: "stack-test", alg: "ES256" }
const stackPrivate = { ...(await exportJWK(stack.privateKey)), kid: "stack-test" }

// The APNS_TOPICS each deployed environment declares in wrangler.jsonc: the tests run on the top level,
// so test/apns-topics.test.ts reads these to pin the bundles dev and prod push to.
const wranglerPath = join(dirname(fileURLToPath(import.meta.url)), "wrangler.jsonc")
const deployedApnsTopics = Object.fromEntries(
  ["dev", "prod"].map((name) => [name, String(unstable_readConfig({ config: wranglerPath, env: name }, { hideWarnings: true }).vars.APNS_TOPICS ?? "")])
)

// test/telemetry.test.ts: the catalog files as they sit on disk (the fixtures are generated from them, so a catalog
// change moves the tests) and the Swift side's histogram bounds and record kinds (so the Worker's copy cannot drift).
const catalogDir = join(dirname(fileURLToPath(import.meta.url)), "../contract/telemetry")
const catalogFiles = Object.fromEntries(readdirSync(catalogDir).filter((f) => f.endsWith(".json")).map((f) => [f, JSON.parse(readFileSync(join(catalogDir, f), "utf8"))]))
const uplinkDir = join(dirname(fileURLToPath(import.meta.url)), "../../Packages/Shared/CmuxTelemetryUplink/Sources/CmuxTelemetryUplink")
const histogramSource = readFileSync(join(uplinkDir, "LogHistogram.swift"), "utf8")
const recordSource = readFileSync(join(uplinkDir, "TelemetryRecord.swift"), "utf8")
const swiftBounds = (histogramSource.match(/boundsV1: \[Double\] = \[([^\]]*)\]/)?.[1] ?? "").split(",").map((n) => Number(n.replace(/_/g, "").trim()))
const kindBlock = recordSource.match(/enum Kind:[^{]*\{([\s\S]*?)\n    \}/)?.[1] ?? ""
const swiftKinds = [...kindBlock.matchAll(/^\s*case (\w+)(?: = "([a-z_]+)")?\s*$/gm)].map((m) => m[2] ?? m[1])

// test/live-activity.test.ts: the Swift `Headline` enum's words without an agent or a count (the Worker writes only
// those), so src/live-activity.ts HEADLINES cannot drift from the app's.
const activityPlanSource = readFileSync(join(dirname(fileURLToPath(import.meta.url)), "../CmuxMobileKit/Sources/CmuxMobileSurfaces/ActivityPlan.swift"), "utf8")
const headlineBlock = activityPlanSource.slice(activityPlanSource.indexOf("public enum Headline"))
const swiftHeadlines = [...headlineBlock.matchAll(/String\(localized: "([^"\\]*)"/g)].map((m) => m[1])

// test/telemetry.test.ts: what each deployed environment binds (rate limits, Durable Objects, vars).
const deployedBindings = Object.fromEntries(
  ["dev", "prod"].map((name) => {
    const c = unstable_readConfig({ config: wranglerPath, env: name }, { hideWarnings: true }) as any
    return [name, { ratelimits: c.ratelimits ?? [], durableObjects: (c.durable_objects?.bindings ?? []).map((b: any) => b.name), migrations: (c.migrations ?? []).map((m: any) => m.tag), vars: c.vars }]
  })
)

export default defineConfig({
  plugins: [
    cloudflareTest({
      wrangler: { configPath: "./wrangler.jsonc" },
      miniflare: {
        bindings: {
          ENVIRONMENT: "test",
          TEAM_HUB_RETIRE_RETRY_MS: "0",
          // test/mac-standby.test.ts: a wake the helper never answers comes back `sent` after this, not 8 s.
          STANDBY_WAKE_WAIT_MS: "1500",
          // The suite's presence tests expect a closed Mac socket announced at once; test/offline-grace.test.ts
          // turns the grace on for its own hubs (`setOfflineGraceForTest`).
          OFFLINE_GRACE_MS: "0",
          // test/link-relay.test.ts: a small per-user relay budget, so its cap shows within a few MiB.
          LINK_RELAY_USER_MIB_PER_MIN: "2",
          // A fake server key for the primary (dev) project: team creation runs its real Stack requests,
          // which test/teams.test.ts answers with a fake Stack fetch. Membership and invites stay on the
          // ENVIRONMENT=test fixtures below.
          STACK_SECRET_SERVER_KEY: "test-server-key",
          STACK_TEST_JWKS: JSON.stringify({ keys: [stackPublic] }),
          STACK_TEST_PRIVATE_JWK: JSON.stringify(stackPrivate),
          TEST_DEPLOYED_APNS_TOPICS: JSON.stringify(deployedApnsTopics),
          TEST_DEPLOYED_BINDINGS: JSON.stringify(deployedBindings),
          TEST_TELEMETRY_CATALOGS: JSON.stringify(catalogFiles),
          TEST_SWIFT_HISTOGRAM_BOUNDS: JSON.stringify(swiftBounds),
          TEST_SWIFT_TELEMETRY_KINDS: JSON.stringify(swiftKinds),
          TEST_SWIFT_HEADLINES: JSON.stringify(swiftHeadlines),
          // test/connectivity-alerts.test.ts: the Slack app and its two channels (the Slack call is faked).
          SLACK_BOT_TOKEN: "xoxb-test",
          CONNECTIVITY_ALERT_CHANNEL: "CTEAM",
          CONNECTIVITY_ALERT_TEST_CHANNEL: "CTEST",
          CONNECTIVITY_ALERT_EXCLUDED_EMAILS: "ops-bot@cmux.com",
          // userId -> the primary email Stack reports (test/connectivity-alerts.test.ts).
          STACK_TEST_EMAILS: JSON.stringify({
            tina: { email: "tina@manaflow.ai", verified: true },
            ted: { email: "ted@cmux.com", verified: true },
            tom: { email: "tom@manaflow.com", verified: true },
            sub: { email: "sam@eng.manaflow.ai", verified: true },
            una: { email: "una@manaflow.ai", verified: false },
            look: { email: "x@notmanaflow.ai", verified: true },
            pre: { email: "x@manaflow.ai.example.com", verified: true },
            out: { email: "olive@example.com", verified: true },
            agent: { email: "cmux-agent-development@manaflow.ai", verified: true },
            agent2: { email: "cmux-agent-staging@cmux.com", verified: true },
            ops: { email: "ops-bot@cmux.com", verified: true },
            "9790718f-14cd-4f7e-824d-eaf527a82b82:tina": { email: "tina@manaflow.ai", verified: true }
          }),
          // userId -> teams (dev project); alice and bob share team-a, mallory is only in team-m.
          // "<prod project>:<userId>" -> teams (prod project): prod alice and pat share team-p.
          STACK_TEST_TEAMS: JSON.stringify({
            alice: ["team-a"],
            bob: ["team-a"],
            mallory: ["team-m"],
            carol: ["team-c"],
            dave: ["team-c"],
            erin: ["team-e"],
            // test/isolation.test.ts: uma and vic share team-u (two users on one team).
            uma: ["team-u", "team-u2", "team-legacy", "team-legacy-3", "team-legacy-4"],
            yan: [],
            vic: ["team-u"],
            "9790718f-14cd-4f7e-824d-eaf527a82b82:alice": ["team-p"],
            "9790718f-14cd-4f7e-824d-eaf527a82b82:pat": ["team-p"]
          })
        }
      }
    })
  ]
})
