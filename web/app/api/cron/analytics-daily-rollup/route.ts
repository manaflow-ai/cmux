import { eq, sql } from "drizzle-orm";

import { cloudDb } from "../../../../db/client";
import { analyticsDailyRollups, analyticsRollupDays } from "../../../../db/schema";
import { runAnalyticsRollup, type RollupRow } from "../../../../services/analytics/dailyRollup";
import { authorizeCronRequest } from "../../../../services/cronAuth";
import { reportCronFailure, runMonitoredCron } from "../../../../services/observability/cronMonitor";
import { jsonResponse } from "../../../../services/vms/routeHelpers";

export const maxDuration = 300;

const CRON = "analytics-daily-rollup";
// Hourly runs of up to 12 days backfill the history in about a day and a half,
// then refresh only the last few days. A run starts no new day after 150 s,
// leaving headroom for a day's two sequential 60 s queries plus DB storage
// inside maxDuration (300 s).
const MAX_DAYS_PER_RUN = 12;
const START_BUDGET_MS = 150_000;
const INSERT_CHUNK = 1_000;

// The same settings as account deletion (app/api/account/route.ts).
function postHogQueryConfig() {
  const key = process.env.POSTHOG_PERSONAL_API_KEY?.trim();
  const project = (process.env.POSTHOG_ENVIRONMENT_ID ?? process.env.POSTHOG_PROJECT_ID)?.trim();
  return key && project ? { key, project } : null;
}

async function queryPostHog(hogql: string) {
  const config = postHogQueryConfig();
  if (!config) throw new Error("PostHog query credentials are not configured");
  const { key, project } = config;
  const host = (process.env.POSTHOG_API_HOST ?? "https://us.posthog.com").replace(/\/$/, "");
  const response = await fetch(`${host}/api/projects/${encodeURIComponent(project)}/query/`, {
    method: "POST",
    headers: { Authorization: `Bearer ${key}`, "Content-Type": "application/json" },
    body: JSON.stringify({ query: { kind: "HogQLQuery", query: hogql } }),
    signal: AbortSignal.timeout(60_000),
  });
  if (!response.ok) throw new Error(`PostHog query failed with ${response.status}`);
  const body = (await response.json()) as { results?: ReadonlyArray<ReadonlyArray<string | number | null>> };
  return body.results ?? [];
}

async function rolledDays() {
  const rows = await cloudDb()
    .select({ day: analyticsRollupDays.day, rolledAt: analyticsRollupDays.rolledAt })
    .from(analyticsRollupDays);
  return new Map(rows.map((row) => [row.day, row.rolledAt]));
}

async function replaceDay(day: string, rows: RollupRow[]) {
  await cloudDb().transaction(async (tx) => {
    // One writer per day: two overlapping runs (a retried cron, a manual call)
    // would otherwise both delete nothing and both insert, doubling the day.
    await tx.execute(sql`select pg_advisory_xact_lock(hashtext(${`analytics-rollup:${day}`}))`);
    await tx.delete(analyticsDailyRollups).where(eq(analyticsDailyRollups.day, day));
    for (let start = 0; start < rows.length; start += INSERT_CHUNK) {
      await tx.insert(analyticsDailyRollups).values(rows.slice(start, start + INSERT_CHUNK));
    }
    await tx
      .insert(analyticsRollupDays)
      .values({ day, rows: rows.length })
      .onConflictDoUpdate({
        target: analyticsRollupDays.day,
        set: { rows: rows.length, rolledAt: sql`now()` },
      });
  });
}

export async function GET(request: Request): Promise<Response> {
  const auth = authorizeCronRequest(request);
  if (!auth.ok && auth.reason === "cron_secret_missing") {
    return jsonResponse({ error: "service_unavailable" }, 503);
  }
  if (!auth.ok) return jsonResponse({ error: "unauthorized" }, 401);
  return runMonitoredCron(CRON, async () => {
    if (!postHogQueryConfig()) {
      // Preview and local deployments have no PostHog query key: nothing to do.
      return { response: jsonResponse({ ok: true, skipped: "not_configured" }), checkInStatus: "ok" };
    }
    try {
      const startedAt = Date.now();
      const result = await runAnalyticsRollup({
        now: () => new Date(),
        deadline: new Date(startedAt + START_BUDGET_MS),
        reportDayFailure: (day, error) => reportCronFailure(CRON, error, { day }),
        rolledDays,
        query: queryPostHog,
        replaceDay,
        maxDays: MAX_DAYS_PER_RUN,
      });
      return jsonResponse({ ok: result.failed.length === 0, ...result }, result.failed.length === 0 ? 200 : 500);
    } catch (error) {
      reportCronFailure(CRON, error);
      return jsonResponse({ error: "analytics_rollup_failed" }, 500);
    }
  });
}
