import { expect, test } from "bun:test";
import type { Translate } from "./i18n";
import {
  planAheadOfPace,
  planEvenPace,
  planLimitRows,
  planWindowName,
  usageLimitsLabel,
  usageLimitsOf,
} from "./usageLimits";

const NOW = Date.UTC(2026, 10, 23, 12, 0);
const s = NOW / 1000;
const key = ((name: string) => name) as Translate;

test("even pace is the elapsed share of a reported window length", () => {
  // 300-minute window resetting in 3 hours: 2 of 5 hours elapsed.
  expect(planEvenPace({ id: "x", usedPercent: 10, windowMins: 300, resetsAt: s + 3 * 3600 }, NOW)).toBeCloseTo(0.4);
});

test("even pace falls back to Claude's window lengths by id", () => {
  expect(planEvenPace({ id: "session", usedPercent: 10, resetsAt: s + 4 * 3600 }, NOW)).toBeCloseTo(0.2);
  expect(planEvenPace({ id: "weekly", usedPercent: 10, resetsAt: s + 3.5 * 86_400 }, NOW)).toBeCloseTo(0.5);
  expect(planEvenPace({ id: "weekly_opus", usedPercent: 10, resetsAt: s + 7 * 86_400 }, NOW)).toBeCloseTo(0);
  expect(planEvenPace({ id: "weekly_sonnet", usedPercent: 10, resetsAt: s + 86_400 }, NOW)).toBeCloseTo(6 / 7);
  expect(planEvenPace({ id: "weekly_fable", usedPercent: 10, resetsAt: s + 86_400 }, NOW)).toBeCloseTo(6 / 7);
});

test("Fable usage windows have model-specific labels", () => {
  expect(planWindowName({ id: "weekly_fable", usedPercent: 37 }, key)).toBe("planUsage.window.weeklyFable");
  expect(
    usageLimitsLabel({ windows: [{ id: "weekly_fable", usedPercent: 37 }] }, (name, values) =>
      name === "status.usageLimit.used" ? `${values?.name} ${values?.percent}%` : name,
    ),
  ).toBe("status.usageLimit.weeklyFable 37%");
});

test("Session Info shows the Fable limit only when reported, with its own reset", () => {
  const limits = usageLimitsOf({
    windows: [
      { id: "weekly", usedPercent: 14 },
      { id: "weekly_fable", usedPercent: 72.9, resetsAt: s + 86400 * 2 },
      { id: "weekly_opus", usedPercent: 31 },
    ],
  });
  const rows = planLimitRows(
    limits,
    (name, values) => (name === "planUsage.percentUsed" ? `${values?.percent}%` : name),
    NOW,
    "en",
  );
  expect(rows.map(({ id }) => id)).toEqual(["weekly", "weekly_fable", "weekly_opus"]);
  expect(rows[1]).toEqual({
    id: "weekly_fable",
    name: "planUsage.window.weeklyFable",
    value: "73% · planUsage.resetsOn",
  });
  expect(planLimitRows(usageLimitsOf({ windows: [{ id: "weekly_fable", usedPercent: "unknown" }] }), key)).toEqual([]);
});

test("even pace is unset without a reset time or a known length", () => {
  expect(planEvenPace({ id: "session", usedPercent: 10 }, NOW)).toBeUndefined();
  expect(planEvenPace({ id: "monthly", usedPercent: 10, resetsAt: s + 3600 }, NOW)).toBeUndefined();
  expect(planEvenPace({ id: "session", usedPercent: 10, resetsAt: s + 3600 }, Number.NaN)).toBeUndefined();
});

test("even pace clamps to 0..1", () => {
  expect(planEvenPace({ id: "session", usedPercent: 10, resetsAt: s - 60 }, NOW)).toBe(1);
  expect(planEvenPace({ id: "session", usedPercent: 10, resetsAt: s + 10 * 3600 }, NOW)).toBe(0);
});

test("ahead of pace only past the margin", () => {
  const at = (usedPercent: number) => ({ id: "session", usedPercent });
  expect(planAheadOfPace(at(44), 0.4)).toBe(false);
  expect(planAheadOfPace(at(46), 0.4)).toBe(true);
  expect(planAheadOfPace(at(99), undefined)).toBe(false);
});
