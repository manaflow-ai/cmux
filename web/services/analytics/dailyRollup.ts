// Anonymous daily usage counts, copied from PostHog into our own database
// (`analytics_daily_rollups`) so usage history survives a later deletion of
// the raw, person-linked events. Each row is a day and a few dimensions with
// two numbers: how many events and how many distinct people (PostHog person
// ids, so one person's anonymous and signed-in events count once). No identifier,
// IP address, or person property leaves PostHog through this path.

/** First day with real event volume in the project (measured 2026-12-06). */
export const ROLLUP_FIRST_DAY = "2025-11-01";
/** Days that can still receive late events (offline apps flush later). */
const RECENT_DAYS = 3;
const REFRESH_AFTER_MS = 20 * 60 * 60 * 1000;
const DAY_MS = 24 * 60 * 60 * 1000;
/** PostHog's row cap for one query; a day at the cap would be incomplete. */
const MAX_ROWS = 50_000;

export type RollupRow = {
  day: string;
  event: string;
  lib: string;
  appVersion: string;
  os: string;
  country: string;
  events: number;
  users: number;
};

type QueryRow = ReadonlyArray<string | number | null>;

export type RollupDependencies = {
  readonly now: () => Date;
  /** Stop starting new days after this instant (the function's time limit). */
  readonly deadline: Date;
  /** A day that failed; the run goes on with the next day. */
  readonly reportDayFailure: (day: string, error: unknown) => void;
  /** Days already rolled, with when. */
  readonly rolledDays: () => Promise<Map<string, Date>>;
  readonly query: (hogql: string) => Promise<ReadonlyArray<QueryRow>>;
  /** Replaces the day's rows and records that the day was rolled. */
  readonly replaceDay: (day: string, rows: RollupRow[]) => Promise<void>;
  readonly maxDays: number;
};

function isoDay(date: Date): string {
  return date.toISOString().slice(0, 10);
}

function nextDay(day: string): string {
  return isoDay(new Date(Date.parse(`${day}T00:00:00Z`) + DAY_MS));
}

function dayWindow(day: string): string {
  return `timestamp >= toDateTime('${day} 00:00:00', 'UTC') and timestamp < toDateTime('${nextDay(day)} 00:00:00', 'UTC')`;
}

/** The two HogQL queries for a day: by event, and by audience (OS, country). */
export function rollupQueries(day: string): [string, string] {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(day)) throw new Error("invalid rollup day");
  const lib = "coalesce(properties.$lib, '') as lib";
  const version = "coalesce(properties.$app_version, '') as app_version";
  return [
    `select event, ${lib}, ${version}, count(), uniqExact(person_id) from events where ${dayWindow(day)} group by event, lib, app_version limit ${MAX_ROWS}`,
    `select ${lib}, ${version}, coalesce(properties.$os, '') as os, coalesce(properties.$geoip_country_code, '') as country, count(), uniqExact(person_id) from events where ${dayWindow(day)} group by lib, app_version, os, country limit ${MAX_ROWS}`,
  ];
}

const text = (value: string | number | null | undefined) => (value == null ? "" : String(value));
const count = (value: string | number | null | undefined) => Number(value ?? 0);

export function rollupRowsFrom(
  day: string,
  [byEvent, byAudience]: [ReadonlyArray<QueryRow>, ReadonlyArray<QueryRow>],
): RollupRow[] {
  return [
    ...byEvent.map(([event, lib, appVersion, events, users]) => ({
      day, event: text(event), lib: text(lib), appVersion: text(appVersion),
      os: "", country: "", events: count(events), users: count(users),
    })),
    ...byAudience.map(([lib, appVersion, os, country, events, users]) => ({
      day, event: "", lib: text(lib), appVersion: text(appVersion),
      os: text(os), country: text(country), events: count(events), users: count(users),
    })),
  ];
}

/** Recent days that may have late events first, then missing days oldest first. */
export function daysToRoll(now: Date, rolled: Map<string, Date>, maxDays: number): string[] {
  const today = isoDay(now);
  const recentFrom = isoDay(new Date(now.getTime() - RECENT_DAYS * DAY_MS));
  const missing: string[] = [];
  const stale: string[] = [];
  for (let day = ROLLUP_FIRST_DAY; day < today; day = nextDay(day)) {
    const at = rolled.get(day);
    if (!at) missing.push(day);
    else if (day >= recentFrom && now.getTime() - at.getTime() > REFRESH_AFTER_MS) stale.push(day);
  }
  return [...stale, ...missing].slice(0, maxDays);
}

export async function runAnalyticsRollup(deps: RollupDependencies) {
  const planned = daysToRoll(deps.now(), await deps.rolledDays(), deps.maxDays);
  const days: string[] = [];
  const failed: string[] = [];
  let rows = 0;
  for (const day of planned) {
    if (deps.now() >= deps.deadline) break;
    try {
      rows += await rollDay(day, deps);
      days.push(day);
    } catch (error) {
      // One bad day (a provider error, a day at the row cap) must not stop
      // every later day; it stays unrolled and is tried again next run.
      failed.push(day);
      deps.reportDayFailure(day, error);
    }
  }
  return { days, failed, rows };
}

async function rollDay(day: string, deps: RollupDependencies): Promise<number> {
  const [byEvent, byAudience] = rollupQueries(day);
  const results: [ReadonlyArray<QueryRow>, ReadonlyArray<QueryRow>] = [
    await deps.query(byEvent),
    await deps.query(byAudience),
  ];
  if (results.some((result) => result.length >= MAX_ROWS)) {
    throw new Error(`analytics rollup for ${day} reached the ${MAX_ROWS}-row cap`);
  }
  const dayRows = rollupRowsFrom(day, results);
  await deps.replaceDay(day, dayRows);
  return dayRows.length;
}
