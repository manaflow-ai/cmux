import { expect, test } from "bun:test";
import {
  ROLLUP_FIRST_DAY,
  daysToRoll,
  rollupQueries,
  rollupRowsFrom,
  runAnalyticsRollup,
  type RollupRow,
} from "../services/analytics/dailyRollup";

// Usage history is kept as anonymous daily counts in our own database, so it
// survives a later deletion of the raw, person-linked events in PostHog.

test("the queries return counts and distinct-user totals, never an identifier", () => {
  for (const sql of rollupQueries("2026-12-04")) {
    expect(sql).toContain("uniq(distinct_id)");
    expect(sql).toContain("toDateTime('2026-12-04 00:00:00', 'UTC')");
    expect(sql).toContain("toDateTime('2026-12-05 00:00:00', 'UTC')");
    const select = sql.slice(0, sql.indexOf(" from events"));
    expect(select.replace("uniq(distinct_id)", "")).not.toMatch(/distinct_id|person|\$ip|email|\$set/);
  }
});

test("rows keep the day, the dimensions and the two counts", () => {
  const [events, audience] = rollupRowsFrom("2026-12-04", [
    [["cmux_app_active", "posthog-ios", "1.2.3", 10, 4]],
    [["posthog-ios", "1.2.3", "macOS", "DE", 12, 5]],
  ]);
  const expectedEvents: RollupRow = {
    day: "2026-12-04", event: "cmux_app_active", lib: "posthog-ios", appVersion: "1.2.3",
    os: "", country: "", events: 10, users: 4,
  };
  const expectedAudience: RollupRow = {
    day: "2026-12-04", event: "", lib: "posthog-ios", appVersion: "1.2.3",
    os: "macOS", country: "DE", events: 12, users: 5,
  };
  expect(events).toEqual(expectedEvents);
  expect(audience).toEqual(expectedAudience);
});

test("the backfill takes the oldest missing days first, then refreshes recent days", () => {
  const now = new Date("2025-11-06T12:00:00Z");
  const rolled = new Map([
    ["2025-11-01", new Date("2025-11-06T11:00:00Z")],
    ["2025-11-04", new Date("2025-11-06T11:00:00Z")],
    ["2025-11-05", new Date("2025-11-05T06:00:00Z")],
  ]);
  expect(ROLLUP_FIRST_DAY).toBe("2025-11-01");
  // 11-02 and 11-03 are missing; 11-05 is recent and was rolled more than 20 h
  // ago; 11-04 is recent but fresh; today is never rolled.
  expect(daysToRoll(now, rolled, 10)).toEqual(["2025-11-02", "2025-11-03", "2025-11-05"]);
  expect(daysToRoll(now, rolled, 1)).toEqual(["2025-11-02"]);
});

test("a run rolls each planned day and stores its rows", async () => {
  const stored: Array<[string, number]> = [];
  const result = await runAnalyticsRollup({
    now: () => new Date("2025-11-03T01:00:00Z"),
    rolledDays: async () => new Map(),
    query: async (sql) => (sql.includes("group by event") ? [["e", "web", "", 1, 1]] : [["web", "", "", "", 1, 1]]),
    replaceDay: async (day, rows) => void stored.push([day, rows.length]),
    maxDays: 5,
  });
  expect(stored).toEqual([["2025-11-01", 2], ["2025-11-02", 2]]);
  expect(result).toEqual({ days: ["2025-11-01", "2025-11-02"], rows: 4 });
});
